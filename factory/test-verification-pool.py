"""Real detached worktrees, tiny synthetic outputs, no outside repo or board."""
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
POOL = HERE / 'verification-pool.py'


class Fixture(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.state = self.home / '.wasm-agent'
        self.state.mkdir()
        self.pool = self.state / 'factory/verification-v1'
        self.slot = self.pool / 'slot-1'
        self.repo = self.home / 'repo'
        self.repo.mkdir()
        self.env = dict(PATH=os.environ['PATH'], HOME=str(self.home), TMPDIR=str(self.home),
                        WASM_AGENT_HOME=str(self.home), GIT_ALLOW_PROTOCOL='file',
                        GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1')
        self.git('init', '-qb', 'main')
        self.git('config', 'user.name', 'fixture')
        self.git('config', 'user.email', 'fixture@localhost')
        self.tip = self.commit('main')
        self.git('checkout', '-qb', 'draft')
        self.draft = self.commit('draft')
        (self.repo / 'value').write_text('uncommitted')
        self.cli = [sys.executable, str(POOL), '--state', str(self.state)]

    def git(self, *args):
        return sp.check_output(['git', *args], cwd=self.repo, env=self.env, text=True).strip()

    def commit(self, value):
        (self.repo / 'value').write_text(value)
        self.git('add', 'value')
        self.git('commit', '-qm', value)
        return self.git('rev-parse', 'HEAD')

    def call(self, *args, code=0):
        r = sp.run(self.cli + list(args), text=True, capture_output=True, env=self.env, timeout=10)
        self.assertEqual(r.returncode, code, r.stderr + r.stdout)
        return json.loads(r.stderr.splitlines()[-1])

    def init(self, slots=1, peak=1048576, cap=65536):
        self.call('init', '--slots', str(slots), '--peak', str(peak), '--floor', '1', '--cache-bytes', str(cap))

    def job(self, script, tip=None):
        return ['run', '--repo', str(self.repo), '--commit', tip or self.tip,
                '--owner', 'fixture', '--', 'bash', '-ec', script]

    def test_account_before_admission(self):
        receipt = self.state / 'proof.json'
        receipt.write_text('durable')
        report = self.call('report', '--backlog', str(self.repo), '--evidence', str(receipt))
        self.assertGreater(report['backlog'][0]['bytes'], 0)
        self.assertEqual(report['evidence'][0]['bytes'], receipt.stat().st_blocks * 512)
        self.assertFalse(self.pool.exists())

    def test_plateau(self):
        self.init()
        sizes = []
        for i in range(8):
            tip = self.tip if i % 2 == 0 else self.draft
            r = self.call(*self.job('test "$(git rev-parse HEAD)" = ' + tip + '''
                test ! -e "$TMPDIR/waste"
                head -c 8192 /dev/zero > "$TMPDIR/waste"
                head -c 16384 /dev/zero > "$CARGO_TARGET_DIR/cache-''' + str(i) + '"', tip))
            self.assertGreaterEqual(r['reclaimed_bytes'], 8192)
            row = self.call('report')['slots'][0]
            self.assertEqual(row['owner'], 'fixture')
            self.assertLessEqual(row['cache_bytes'], 65536)
            sizes.append(row['tree_bytes'] + row['scratch_bytes'] + row['cache_bytes'])
        print('8 alternating jobs; bytes retained:', sizes, flush=True)
        self.assertLessEqual(max(sizes) - min(sizes), 65536)
        self.assertEqual(self.git('rev-parse', 'draft'), self.draft)
        self.assertEqual((self.repo / 'value').read_text(), 'uncommitted')
        self.assertEqual(self.git('worktree', 'list').count('detached'), 1)

    def test_concurrent(self):
        self.init(2)
        with sp.Popen(self.cli + self.job('echo held; read release'), env=self.env,
                      stdin=sp.PIPE, stdout=sp.PIPE, text=True) as child:
            try:
                self.assertEqual(child.stdout.readline().strip(), 'held')
                self.assertEqual(self.call('reconcile', '--apply')['reserved_bytes'], 1048576)
                self.assertEqual(self.call(*self.job('true'))['slot'], 'slot-2')
            finally:
                child.communicate('release\n', timeout=5)
        self.assertEqual(child.returncode, 0)

    def test_ambiguous_cache(self):
        self.init()
        draft = self.slot / 'cache/notes'
        draft.write_text('unowned' * 20000)
        self.call('reconcile', '--apply')
        self.assertTrue(draft.exists())

    def test_descriptor_closed(self):
        self.init()
        # Some runtimes close all non-stdio descriptors. The proof process group is still active.
        command = '''exec python3 -c 'import os; os.closerange(3, 256); print("ready", flush=True); input()' '''
        with sp.Popen(self.cli + self.job(command), env=self.env, stdin=sp.PIPE,
                      stdout=sp.PIPE, text=True) as child:
            try:
                self.assertEqual(child.stdout.readline().strip(), 'ready')
                child.kill()
                child.wait(timeout=5)
                self.assertEqual(self.call('reconcile', '--apply')['reserved_bytes'], 1048576)
            finally:
                child.communicate('release\n', timeout=5)

    def test_reserve_before_second_job(self):
        v = os.statvfs(self.state)
        peak = v.f_bavail * v.f_frsize * 3 // 4
        self.init(2, peak=peak)
        with sp.Popen(self.cli + self.job('echo ready; read release'), env=self.env,
                      stdin=sp.PIPE, stdout=sp.PIPE, text=True) as child:
            try:
                self.assertEqual(child.stdout.readline().strip(), 'ready')
                report = self.call(*self.job('exit 23'), code=75)
                self.assertEqual(report['refused'], 'disk_pressure')
                self.assertEqual(report['reserved_bytes'], peak)
                self.assertGreater(report['shortfall_bytes'], 0)
            finally:
                child.communicate('release\n', timeout=5)

    def test_pressure(self):
        self.init(peak=10**18)
        r = self.call(*self.job('exit 23'), code=75)
        self.assertEqual(r['refused'], 'disk_pressure')
        self.assertGreater(r['shortfall_bytes'], 0)
        self.assertFalse((self.slot / 'tree').exists())

    def test_crash(self):
        self.init()
        with sp.Popen(self.cli + self.job('head -c 8192 /dev/zero > "$TMPDIR/waste"; kill -KILL "$PPID"; echo held; read release; echo done'),
                      env=self.env, stdin=sp.PIPE, stdout=sp.PIPE, text=True) as child:
            try:
                self.assertEqual(child.stdout.readline().strip(), 'held')
                self.assertEqual(child.wait(timeout=5), -9)
                self.assertEqual(self.call(*self.job('false'), code=75)['refused'], 'no_slot')
                self.assertTrue((self.slot / 'scratch/waste').exists())
            finally:
                child.communicate('release\n', timeout=5)
        self.assertEqual(self.call('reconcile')['reclaimed_bytes'], 0)
        self.assertTrue((self.slot / 'scratch/waste').exists())
        self.assertGreaterEqual(self.call('reconcile', '--apply')['reclaimed_bytes'], 8192)
        self.assertEqual(self.call('reconcile', '--apply')['reclaimed_bytes'], 0)
        self.call(*self.job('exit 1'), code=1)
        self.assertEqual(self.call('report')['reserved_bytes'], 0)

    def test_refuse_dirty(self):
        self.init()
        self.call(*self.job('echo draft > value'), code=75)
        self.call(*self.job('true', self.draft), code=75)
        self.assertEqual((self.slot / 'tree/value').read_text(), 'draft\n')

    def test_pins_and_receipts(self):
        self.init()
        self.call(*self.job('echo keep > "$CARGO_TARGET_DIR/cache"'))
        (self.state / 'clean').mkdir()
        (self.state / 'clean/pins').write_text('factory/verification-v1/slot-1/cache/cache\n')
        self.call(*self.job('true'), code=75)
        (self.state / 'clean/pins').write_text('')
        self.call(*self.job('echo keep > "$TMPDIR/receipt.json"'), code=75)
        self.call('reconcile', '--apply')
        self.assertTrue((self.slot / 'scratch/receipt.json').exists())

    def test_queue(self):
        self.init()
        # No manager, even when an ancestor would normally place a proof in a unit.
        stub = self.home / 'systemd-run'
        stub.write_text('#!/bin/sh\nexit 1\n')
        stub.chmod(0o700)
        env = dict(self.env, PATH=str(self.home) + ':' + self.env['PATH'], WA_VERIFICATION_STATE=str(self.state))
        r = sp.run(['node', '--input-type=module', '-e', '''
            import {createQueueFixture} from './scripts/lib/landing-queue-fixture.mjs';
            const f = createQueueFixture({part:'pool'});
            f.fixture();
            f.branch('change/pool', 'scripts/ship-check.sh', `#!/bin/bash
                if [ "$1" = --plan ]; then echo plan narrow; exit 0; fi
                echo "$PWD" > "$HOME/ran"
                echo green > "$WA_SHIP_RESULT"
                echo stub ship-check green
            `);
            const tree = f.WORK + '/draft';
            f.git(f.CANONICAL,'worktree','add','-q',tree,'change/pool');
            const r = f.q(['prove','--branch','change/pool','--worktree',tree,'--owner',f.SESSION]);
            console.log(r.stdout, r.stderr);
            process.exitCode = r.status;
        '''], cwd=HERE.parent, env=env, capture_output=True, text=True, timeout=20)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((self.home / 'ran').read_text().strip(), str(self.slot / 'tree'))

    def test_fleet(self):
        self.init()
        board = self.home / 'board'
        (board / 'jobs').mkdir(parents=True)
        ref = 'refs/spec/fixture'
        self.git('update-ref', ref, self.tip)
        for job in ('a', 'b'):
            (board / f'jobs/{job}.json').write_text(json.dumps(dict(id=job, candidate='c', commit=self.tip,
                ref=ref, shard=1, shards=1, items=['row'])))
        worker = HERE.parent / 'scripts/fleet-prove.mjs'
        cmd = '''test "$(cat "$WA_FLEET_ITEMS")" = row && test "$PWD" = "$HOME/.wasm-agent/factory/verification-v1/slot-1/tree" || exit 2
            if [ "$WA_FLEET_JOB" = b ]; then echo row > "$WA_FLEET_FAILED"; exit 1; fi'''
        r = sp.run(['node', worker, '--board', board, '--node', 'fixture', '--mirror', self.repo,
                    '--verification-state', self.state, '--cmd', cmd, '--idle-exit-s', '0.1'],
                   env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertEqual(json.loads((board / 'results/a.json').read_text())['verdict'], 'green')
        self.assertEqual(json.loads((board / 'results/b.json').read_text())['failed'], ['row'])
        self.assertFalse(any((self.slot / 'scratch').iterdir()))
        # The same ref with the wrong SHA is not a red or a green result.
        job = dict(id='c', candidate='c', commit=self.draft, ref=ref, shard=1, shards=1, items=['row'])
        (board / 'jobs/c.json').write_text(json.dumps(job))
        retry = sp.run(r.args, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertIn('wrong candidate', retry.stdout)
        self.assertTrue((board / 'jobs/c.json').exists())
        self.assertFalse((board / 'results/c.json').exists())

    def test_evict_under_floor(self):
        self.init()
        self.call(*self.job('head -c 8192 /dev/zero > "$CARGO_TARGET_DIR/warm"'))
        # Simulate a new node floor above available space; never fill the filesystem.
        cfg = self.pool / 'config.json'
        cfg.write_text(json.dumps(dict(json.loads(cfg.read_text()), floor=10**18)))
        dry = self.call('reconcile')
        self.assertEqual(dry['slots'][0]['candidates'], ['cache'])
        self.assertTrue((self.slot / 'cache/warm').exists())
        pressure = self.call(*self.job('exit 23'), code=75)
        self.assertEqual(pressure['refused'], 'disk_pressure')
        self.assertGreaterEqual(pressure['reclaimed_bytes'], 8192)
        self.assertFalse((self.slot / 'cache/warm').exists())

    def test_unmerged_and_ignored(self):
        self.init()
        self.call(*self.job('git switch -qc change/saved; echo keep > value; git commit -qam keep'), code=75)
        saved = self.git('rev-parse', 'change/saved')
        self.call(*self.job('true', self.draft), code=75)
        self.assertEqual(self.git('rev-parse', 'change/saved'), saved)
        self.assertEqual((self.slot / 'tree/value').read_text(), 'keep\n')

    def test_ignored(self):
        self.init()
        (self.repo / '.git/info/exclude').write_text('ignored\n')
        self.call(*self.job('echo draft > ignored'), code=75)
        self.call(*self.job('true'), code=75)
        self.assertEqual((self.slot / 'tree/ignored').read_text(), 'draft\n')

    def test_foreign(self):
        self.init()
        (self.slot / 'cache').rename(self.slot / 'original')
        (self.slot / 'cache').symlink_to(self.repo)
        self.call(*self.job('true'), code=75)
        self.assertEqual((self.repo / 'value').read_text(), 'uncommitted')


if __name__ == '__main__':
    unittest.main()
