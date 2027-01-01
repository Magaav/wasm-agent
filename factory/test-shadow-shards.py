"""Real F6 workers and ledger; fixture WA transport and signature boundary."""
import importlib
import json
import os
import shlex
from pathlib import Path
import subprocess as sp
import tempfile
import unittest
from unittest.mock import patch

s = importlib.import_module('shadow-shards')
f = s.f
A, B = 'a' * 32, 'b' * 32
FILES = ['factory/a.py', 'factory/b.py', 'factory/c.py']
ROWS = [f'{name}\t{ns}' for name, ns in zip(FILES, [2, 2, 1])]

# Simulate the two CLI contracts, not the production roster or Ed25519.
WA = '''#!/usr/bin/env python3
import hashlib, json, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
def tag(text):
    return hashlib.sha256(text.encode()).hexdigest()
if args[0] == 'call':
    out = subprocess.check_output(['bash', '-c', json.loads(args[3])['command']], text=True)
    print(json.dumps(dict(ok=True, settled=True, code=0, output_complete=True, stdout=out)))
elif args[:3] == ['vault', 'fleet', 'sign-proof']:
    text = Path(args[-1]).read_text()
    print(json.dumps(dict(node=json.loads(text)['node'], record=text, sig=tag(text))))
else:
    assert args[:3] == ['vault', 'fleet', 'verify-proof']
    proof = json.loads(Path(args[-1]).read_text())
    if proof.get('sig') != tag(proof['record']): sys.exit(1)
    print(proof['record'])
'''


class Transport(unittest.TestCase):
    def compare(self, second):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        database = Path(tmp.name) / 'db'
        pins = dict.fromkeys(['local', A, B], 'pin')
        clock = [100]

        def lease():
            with s.closing(s.sqlite3.connect(database)) as db:
                return db.execute('SELECT node, until FROM leases').fetchall()

        def expire(delay):
            self.assertGreater(delay, 0)
            self.assertEqual(lease(), [(A, clock[0] + delay)])
            clock[0] += delay

        def output(argv, **kwargs):
            if argv[:3] == ['wa', 'vault', 'fleet']:
                return Path(argv[-1]).read_bytes()
            if argv[0] == 'python3':
                request = json.loads(argv[-1])
            else:
                self.assertEqual(argv[:2], ['wa', 'call'])
                command = json.loads(argv[-1])['command']
                request = json.loads(shlex.split(command)[-1])
            result = 'pin'
            if request:
                result = dict(request, pin='pin', failed=[])
                if request['node'] == A:
                    return b'null'
                if request['node'] == B:
                    if second is not None:
                        return second
                    result = dict(kind='factory.shadow.v1', node='two', commit='0' * 40,
                                  checked=FILES[:1], reply=result)
            if argv[0] == 'wa':
                result = dict(ok=True, settled=True, code=0, output_complete=True,
                              stdout=json.dumps(result))
            return json.dumps(result).encode()

        def manifest(commit, files, targets):
            return f.canonical(dict(worker=f.PLAN, targets=targets, items={files[0]: ''})).encode()

        with (patch.object(sp, 'check_output', output), patch.object(s, 'sleep', expire),
                patch.object(s.time, 'time', lambda: clock[0])):
            report = s.compare(database, '0' * 40, pins, {A: 'one', B: 'two'}, ROWS[:1], manifest)
        self.assertEqual(report['shards'][0]['attempts'][0], dict(peer=A, refused='ValueError'))
        return report, lease()

    def test_rotates_after_null(self):
        report, leases = self.compare(None)
        self.assertEqual(report['shards'][0]['attempts'][1], dict(peer=B))
        self.assertTrue(report['complete'] and report['matches'])
        self.assertEqual(leases, [])

    def test_null_then_array(self):
        report, leases = self.compare(b'[]')
        self.assertEqual(report['shards'][0]['attempts'][1], dict(peer=B, refused='ValueError'))
        self.assertIs(report['complete'], False)
        self.assertIsNone(report['matches'])
        self.assertEqual([node for node, _ in leases], [B])


class Shadow(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(tmp.name)
        Path('wa').write_text(WA)
        Path('wa').chmod(0o700)
        env = patch.dict(os.environ, PATH=tmp.name + ':' + os.environ['PATH'])
        env.start()
        self.addCleanup(env.stop)
        Path('factory').mkdir()
        for name in FILES:
            Path(name).write_text('(' if name == FILES[1] else 'raise Exception()')
        sp.check_call(['git', 'init', '-q'])
        sp.check_call(['git', 'add', 'factory'])
        sp.check_call(['git', '-c', 'user.name=test', '-c', 'user.email=test@example.org',
                       '-c', 'commit.gpgsign=false', 'commit', '-qm', 'fixture'])
        self.commit = sp.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
        Path(FILES[1]).write_text('pass')
        self.pins = dict.fromkeys(['local', A, B], f.call('local'))

    def compare(self):
        return s.compare('db', self.commit, self.pins, {B: 'two', A: 'one'}, ROWS)

    def test_benchmark(self):
        bench = importlib.import_module('bench-shadow')
        # Add a second parent, retaining the syntax error in the merge tree.
        git = ['git', '-c', 'user.name=test', '-c', 'user.email=test@example.org',
               '-c', 'commit.gpgsign=false']
        sp.check_call(git + ['commit', '--allow-empty', '-qm', 'tip'])
        tip = sp.check_output(git + ['rev-parse', 'HEAD'], text=True).strip()
        merge = sp.check_output(git + ['commit-tree', 'HEAD^{tree}', '-p', self.commit,
                                      '-p', tip, '-m', 'merge'], text=True).strip()
        args = (merge, self.pins, {A: 'one', B: 'two'}, ROWS)
        local = bench.pair(*args, 'local')
        shadow = bench.pair(*args, 'shadow')
        self.assertEqual([r['cache'] for r in shadow], ['cold', 'warm'])
        for left, right in zip(local, shadow):
            self.assertGreater(right['peak_bytes'], 0)
            self.assertAlmostEqual(right['total_ms'], right['integration_ms'] + right['proof_ms'])
            a, b = left['report'], right['report']
            self.assertEqual(bench.parity(a, b), 'match')
            self.assertEqual(b['shards'][1]['failed'], [FILES[1]])
            a['shards'][1]['local_failed'] = []
            self.assertEqual(bench.parity(a, b), 'drift')
            b['complete'] = False
            self.assertEqual(bench.parity(a, b), 'missing')
        stats = bench.summary([dict(shadow[0], parity='missing', total_ms=i) for i in range(1, 11)])
        self.assertEqual(stats['total_ms'], dict(median=5.5, p90=9))
        self.assertEqual(stats['completed_per_s'], 0)
        self.assertEqual(stats['missing'], 10)

    def test_lpt(self):
        for rows in (ROWS, ROWS[::-1]):
            self.assertEqual(s.partition(rows, 2), [[FILES[0], FILES[2]], [FILES[1]]])
        for bad in ([], ROWS * 2, ['x\t0']):
            with self.assertRaises(ValueError):
                s.partition(bad, 2)

    def test_signed_red_and_refusals(self):
        report = self.compare()
        self.assertTrue(report['complete'] and report['matches'])
        green, red = report['shards']
        self.assertEqual([green['failed'], red['failed']], [[], [FILES[1]]])
        proof = green['envelope']
        for signer, commit, files in [('two', self.commit, green['files']),
                                      ('one', '0' * 40, green['files']), ('one', self.commit, FILES)]:
            with self.assertRaises(ValueError):
                s.verified(proof, signer, commit, files)
        del proof['sig']
        with self.assertRaises(sp.CalledProcessError):
            s.verified(proof, 'one', self.commit, green['files'])

    def test_green_then_stale_replay(self):
        def run():
            return s.compare('db', self.commit, {'local': self.pins[A], A: self.pins[A]},
                             {A: 'one'}, ROWS[:1])

        report = run()
        self.assertTrue(report['matches'] and report['complete'])
        old = report['shards'][0]['envelope']
        call = f.call

        def replay(node, request=None, **kwargs):
            return old if kwargs else call(node, request)

        with patch.object(f, 'call', replay), patch.object(s, 'sleep'):
            self.assertFalse(run()['complete'])

    def test_loss_and_drift(self):
        call = f.call
        lost = []

        def dispatch(node, request=None, **kwargs):
            answer = call(node, request, **kwargs)
            if kwargs and node == A:
                lost.append(request)
                raise TimeoutError()
            if kwargs and lost and request['id'] == lost[0]['id']:
                self.assertNotEqual(request['token'], lost[0]['token'])
                # Fixture peer signs a different verdict on retry.
                record = json.loads(answer['record'])
                record['reply']['failed'] = [FILES[0]]
                Path('drift').write_text(json.dumps(record))
                return json.loads(sp.check_output(['wa', 'vault', 'fleet', 'sign-proof', '--from', 'drift']))
            return answer

        def expire(_):
            with s.closing(s.sqlite3.connect('db')) as db, db:
                db.execute('UPDATE leases SET until=0')

        with patch.object(f, 'call', dispatch), patch.object(s, 'sleep', expire):
            report = self.compare()
        self.assertTrue(report['complete'])
        self.assertIs(report['matches'], False)
        self.assertEqual([a['peer'] for a in report['shards'][0]['attempts']], [A, B])

    def test_missing_never_matches(self):
        call = f.call

        def offline(node, *args, **kwargs):
            if node != 'local':
                raise TimeoutError()
            return call(node, *args, **kwargs)

        with patch.object(f, 'call', offline):
            report = self.compare()
        self.assertFalse(report['complete'])
        self.assertIsNone(report['matches'])
        self.assertEqual([len(s['attempts']) for s in report['shards']], [2, 2])


if __name__ == '__main__':
    unittest.main()
