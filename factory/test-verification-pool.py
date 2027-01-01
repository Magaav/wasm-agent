"""Real detached worktrees, tiny synthetic outputs, no outside repo or board."""
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess as sp
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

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

    def init(self, slots=1, peak=1048576, cap=65536, idle=None):
        self.call('init', '--slots', str(slots), '--peak', str(peak), '--floor', '1', '--cache-bytes', str(cap),
                  *(['--idle-seconds', str(idle)] if idle else []))

    def job(self, script, tip=None, owner='fixture'):
        return ['run', '--repo', str(self.repo), '--commit', tip or self.tip,
                '--owner', owner, '--', 'bash', '-ec', script]

    def test_input_budget(self):
        mib = 1024 * 1024
        self.call('init', '--slots', '2', '--peak', str(4 * mib), '--floor', '1', '--cache-bytes', '0',
                  '--input-bytes', str(3 * mib))
        source = self.home / 'archive'
        store = self.pool / 'inputs'

        def job(key, cmd='test -s "$WA_VERIFICATION_INPUT"'):
            return ['run', '--input', source, '--input-sha256', key, *self.job(cmd)[1:]]

        def create():
            source.write_bytes(os.urandom(mib))
            return hashlib.sha256(source.read_bytes()).hexdigest()

        keys = []
        for _ in range(3):
            keys.append(create())
            cold = self.call(*job(keys[-1]))['admission']['inputs']
            self.assertEqual((cold['source_bytes'], cold['written_bytes']), (mib, mib))
        pinned, idle, active = keys
        (self.state / 'clean').mkdir()
        (self.state / 'clean/pins').write_text(str(store / pinned) + '\n')
        source.unlink()  # concurrent jobs share one copy even with upstream gone
        cmd = 'echo ready; read release; test -s "$WA_VERIFICATION_INPUT"'
        with sp.Popen(self.cli + job(active, cmd), env=self.env, stdin=sp.PIPE, stdout=sp.PIPE,
                      stderr=sp.PIPE, text=True) as child:
            try:
                if child.stdout.readline().strip() != 'ready':
                    self.fail(child.stderr.read())
                warm = self.call(*job(active))['admission']['inputs']
                self.assertEqual((warm['source_bytes'], warm['written_bytes'], warm['verified_bytes']), (0, 0, mib))
                self.assertEqual(warm['retained_bytes'], 3 * mib)
                new = create()
                self.assertIn('digest mismatch', self.call(*job('a' * 64), code=75)['refused'])
                eviction = self.call(*job(new))['admission']['inputs']
                self.assertEqual(eviction['candidates'], [idle])
                self.assertEqual(eviction['retained_bytes'], 3 * mib)
                pins = self.state / 'clean/pins'
                pins.write_text(str(store / pinned) + '\n' + str(store / new))
                other = self.home / 'other'
                other.write_bytes(os.urandom(mib))
                held = job(hashlib.sha256(other.read_bytes()).hexdigest())
                held[2] = other
                self.assertEqual(self.call(*held, code=75)['refused'], 'input budget held')
                pins.write_text(str(store / pinned))
                cfg = self.pool / 'config.json'
                cfg.write_text(json.dumps(dict(json.loads(cfg.read_text()), floor=10**18)))
                self.assertEqual(self.call('reconcile')['inputs']['candidates'], [new])
                self.assertTrue((store / new).exists())
                gc = self.call('reconcile', '--apply')['inputs']
                self.assertEqual(gc['protected'], {pinned: 'pinned', active: 'leased'})
                self.assertEqual(gc['retained_bytes'], 2 * mib)
            finally:
                _, err = child.communicate('release\n', timeout=5)
                self.assertEqual(child.returncode, 0, err)
        report = self.call('report')
        self.assertEqual(report['by_lifecycle']['inputs'], mib)
        self.assertEqual(list(store.iterdir()), [store / pinned])
        self.assertEqual(hashlib.sha256((store / pinned).read_bytes()).hexdigest(), pinned)
        self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(), new)
        cfg.write_text(json.dumps(dict(json.loads(cfg.read_text()), floor=1)))
        post = self.call(*job(pinned))['admission']['inputs']
        self.assertEqual((post['source_bytes'], post['written_bytes'], post['verified_bytes']), (0, 0, mib))
        print('input bytes cold source/write:', cold['source_bytes'], cold['written_bytes'],
              'warm source/write/verify:', warm['source_bytes'], warm['written_bytes'], warm['verified_bytes'],
              'post-GC source/write/verify:', post['source_bytes'], post['written_bytes'], post['verified_bytes'],
              'held/released:', gc['retained_bytes'], report['by_lifecycle']['inputs'], flush=True)
        (store / pinned).chmod(0o600)
        self.assertIn('foreign input', self.call('reconcile', '--apply', code=75)['refused'])

    def test_inventory(self):
        # Match the real build-target key for a registered, dirty, unmerged authoring tree.
        tree = self.state / 'worktrees/change.one'
        self.git('worktree', 'add', '-qb', 'change/held', str(tree), self.draft)
        (tree / 'value').write_text('dirty')
        script = HERE.parent / 'scripts/lib/build-target.sh'
        name = sp.check_output(['bash', '-c', 'source "$1"; wa_build_tree_name "$2"', '_', script, tree],
                               env=self.env, text=True).strip()
        target = self.state / 'build/target' / name
        target.mkdir(parents=True)
        (target / 'object').write_bytes(b'x' * 65536)
        os.link(target / 'object', target / 'link')
        queue = self.repo / '.git/wa-landing-queue'
        queue.mkdir()
        (queue / 'proof-receipt.json').write_text('retained')
        facts = self.repo / '.git/wa-factory'
        facts.mkdir()
        (facts / 'items.tsv').write_text('proof')
        report = self.call('report', '--inventory', '--repo', str(self.repo))
        def du(path):
            return int(sp.check_output(['du', '-s', '-B1', path], env=self.env).split()[0])
        self.assertEqual(report['by_owner']['worktrees/change.one'], du(tree) + du(target))
        self.assertEqual(report['by_lifecycle']['build'], du(target))
        self.assertEqual(report['by_lifecycle']['evidence'], du(queue) + du(facts / 'items.tsv'))
        self.assertFalse(self.pool.exists())
        self.init()
        self.call('reconcile', '--apply')
        self.assertEqual((tree / 'value').read_text(), 'dirty')
        self.assertEqual(self.git('rev-parse', 'change/held'), self.draft)
        self.assertEqual((queue / 'proof-receipt.json').read_text(), 'retained')
        self.assertEqual(du(target), report['by_lifecycle']['build'])

    def test_account_before_admission(self):
        receipt = self.state / 'proof.json'
        receipt.write_text('durable')
        report = self.call('report', '--backlog', str(self.repo), '--evidence', str(receipt))
        self.assertGreater(report['backlog'][0]['bytes'], 0)
        self.assertEqual(report['evidence'][0]['bytes'], receipt.stat().st_blocks * 512)
        self.assertFalse(self.pool.exists())

    def test_plateau(self):
        # Real compile + run, two simultaneous leases, distinct outputs on every build.
        mib = 1024 * 1024
        cap = 3 * mib
        self.init(slots=2, peak=8 * mib, cap=cap)
        retained = []
        released = 0
        for batch in range(6):
            with ExitStack() as stack:
                workers = []
                for n in range(2):
                    tip = (self.tip, self.draft)[(batch + n) % 2]
                    owner = f'build-{batch}-{n}'
                    cmd = f'''test "$(git rev-parse HEAD)" = {tip}
                        test ! -e "$TMPDIR/waste"
                        printf 'int main(void) {{return 0;}}' > "$TMPDIR/probe.c"
                        cc -o "$CARGO_TARGET_DIR/{owner}" "$TMPDIR/probe.c"
                        "$CARGO_TARGET_DIR/{owner}"
                        head -c {mib} /dev/zero > "$TMPDIR/waste"
                        head -c {mib} /dev/zero > "$CARGO_TARGET_DIR/{owner}.bin"
                        echo ready; read release'''
                    workers.append(stack.enter_context(sp.Popen(self.cli + self.job(cmd, tip, owner),
                        env=self.env, stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.PIPE, text=True)))
                try:
                    for worker in workers:
                        if worker.stdout.readline().strip() != 'ready':
                            self.fail(worker.stderr.read())
                    live = self.call('report')
                    self.assertEqual(live['reserved_bytes'], 16 * mib)
                    self.assertEqual({r['owner'] for r in live['slots']}, {f'build-{batch}-0', f'build-{batch}-1'})
                    self.assertGreaterEqual(live['by_lifecycle']['scratch'], 2 * mib)
                    self.assertEqual(self.call(*self.job('exit 23'), code=75)['refused'], 'no_slot')
                finally:
                    for worker in workers:
                        _, err = worker.communicate('release\n', timeout=10)
                        self.assertEqual(worker.returncode, 0, err)
                        released += json.loads(err.splitlines()[-1])['reclaimed_bytes']
            report = self.call('report')
            self.assertEqual(report['reserved_bytes'], 0)
            self.assertEqual(len(report['slots']), 2)
            for row in report['slots']:
                self.assertLessEqual(row['cache_bytes'], cap)
                self.assertEqual(row['phase'], 'idle')
                self.assertFalse(any((self.pool / row['slot'] / 'scratch').iterdir()))
            retained.append(sum(report['by_owner'].values()))
        print('12 builds, concurrency 2; retained:', retained, 'reclaimed:', released, flush=True)
        self.assertGreaterEqual(released, 24 * mib)
        self.assertLessEqual(max(retained) - min(retained), 2 * cap)
        self.assertEqual(self.git('rev-parse', 'draft'), self.draft)
        self.assertEqual((self.repo / 'value').read_text(), 'uncommitted')
        self.assertEqual(self.git('worktree', 'list').count('detached'), 2)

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

    def test_periodic_local(self):
        self.init()
        with sp.Popen(self.cli + ['reconcile', '--apply', '--interval-seconds', '1'],
                      env=self.env, stderr=sp.PIPE, text=True) as timer:
            try:
                self.assertEqual(json.loads(timer.stderr.readline())['reclaimed_bytes'], 0)
                self.call(*self.job('echo ok > "$TMPDIR/note"'))
                self.assertEqual(json.loads(timer.stderr.readline())['reclaimed_bytes'], 0)
            finally:
                timer.terminate()
                timer.wait(timeout=5)

    def test_periodic_recovery(self):
        self.init()
        # No more jobs arrive: the worker's timer alone must converge after supervisor death.
        crashed = sp.run(self.cli + self.job('head -c 8192 /dev/zero > "$TMPDIR/waste"; kill -KILL "$PPID"'),
                         env=self.env, capture_output=True, timeout=5)
        self.assertEqual(crashed.returncode, -9)
        self.assertTrue((self.slot / 'scratch/waste').exists())
        worker = HERE.parent / 'scripts/fleet-prove.mjs'
        r = sp.run(['node', worker, '--board', self.home / 'board', '--node', 'fixture', '--mirror', self.repo,
                    '--verification-state', self.state, '--cmd', 'exit 23', '--idle-exit-s', '1.5', '--reconcile-ms', '200'],
                   env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        passes = [json.loads(line.split('reconcile (0): ')[1]) for line in r.stdout.splitlines() if 'reconcile (0): ' in line]
        self.assertGreaterEqual(len(passes), 2, r.stdout)
        self.assertEqual(passes[0]['slots'][0]['transition'], 'recovered')
        self.assertGreaterEqual(passes[0]['reclaimed_bytes'], 8192)
        self.assertTrue(all(not p['reclaimed_bytes'] and not p['reserved_bytes'] for p in passes[1:]))
        self.assertFalse((self.slot / 'scratch/waste').exists())
        self.call(*self.job('true'))

    def test_partial_checkout(self):
        self.init()
        run = runpy.run_path(str(POOL))['run']
        args = SimpleNamespace(action='run', state=self.state, repo=self.repo, commit=self.draft,
                               owner='candidate', command=['--', 'false'], fleet_ref=None,
                               input=None, input_sha256=None)
        admin = self.repo / '.git/worktrees/partial'

        def interrupt(repo, *cmd, fd=None):
            if cmd[0] == 'rev-parse':
                return str(self.repo / '.git')
            self.assertEqual(cmd[:2], ('worktree', 'add'))
            admin.mkdir(parents=True)
            (admin / 'locked').write_text(str(self.slot))
            held = self.call('reconcile', '--apply')
            self.assertEqual(held['slots'][0]['refused'], 'leased')
            self.assertEqual(held['reserved_bytes'], held['peak_bytes'])
            raise SystemExit

        with patch.dict(run.__globals__, git=interrupt), self.assertRaises(SystemExit):
            run(self.pool, args, dict(reclaimed_bytes=0))
        for _ in range(2):
            result = self.call('reconcile', '--apply')
            self.assertEqual(result['slots'][0].get('refused'), 'interrupted checkout')
            self.assertEqual(result['reclaimed_bytes'], 0)
        self.assertEqual(self.call(*self.job('false'), code=75)['refused'], 'no_slot')
        self.assertEqual((admin / 'locked').read_text(), str(self.slot))
        self.assertEqual(self.git('rev-parse', 'draft'), self.draft)
        self.assertEqual((self.repo / 'value').read_text(), 'uncommitted')

    def test_idle_eviction_crash(self):
        self.init()
        self.call(*self.job('echo x > "$CARGO_TARGET_DIR/a"; echo y > "$CARGO_TARGET_DIR/b"'))
        cfg = self.pool / 'config.json'
        cfg.write_text(json.dumps(dict(json.loads(cfg.read_text()), floor=10**18)))
        args = SimpleNamespace(action='reconcile', state=self.state, apply=True)
        main = runpy.run_path(str(POOL))['main']
        cache = self.slot / 'cache'
        unlink = Path.unlink

        def crash(path):
            unlink(path)
            raise SystemExit

        with patch.dict(os.environ, self.env, clear=True), patch.object(Path, 'unlink', crash), self.assertRaises(SystemExit):
            main(args, dict(reclaimed_bytes=0))
        remaining, = cache.iterdir()
        for _ in range(2):
            retry = self.call(*self.job('false'), code=75)
            self.assertEqual(retry['refused'], 'disk_pressure')
            self.assertGreater(retry['shortfall_bytes'], 0)
            self.assertEqual(retry['slots'][0]['refused'], 'cache changed while idle')
            self.assertEqual(retry['reclaimed_bytes'], 0)
            self.assertTrue(remaining.exists())

    def test_partial_eviction(self):
        self.init(cap=0)
        self.call(*self.job('echo x > "$CARGO_TARGET_DIR/a"; echo y > "$CARGO_TARGET_DIR/b"; touch dirty'), code=75)
        (self.slot / 'tree/dirty').unlink()
        main = runpy.run_path(str(POOL))['main']
        args = SimpleNamespace(action='reconcile', state=self.state, apply=True)
        cache = self.slot / 'cache'
        unlink = Path.unlink

        def interrupt(path):
            if path.parent == cache and len(list(cache.iterdir())) == 1:
                raise OSError('interrupted unlink')
            unlink(path)

        result = dict(reclaimed_bytes=0)
        with patch.dict(os.environ, self.env, clear=True), patch.object(Path, 'unlink', interrupt):
            main(args, result)
        row = result['slots'][0]
        self.assertEqual(row['refused'], 'interrupted unlink')
        remaining, = cache.iterdir()
        report = self.call('report')
        delta = row['cache_bytes'] - report['by_lifecycle']['cache']
        self.assertGreater(delta, 0)
        self.assertEqual(result['reclaimed_bytes'], delta)
        self.assertEqual(row['reclaimed']['cache'], delta)
        remaining.write_text('unknown after interruption')
        for _ in range(2):
            retry = self.call('reconcile', '--apply')
            self.assertEqual(retry['slots'][0]['refused'], 'interrupted cache eviction')
            self.assertEqual(retry['reclaimed_bytes'], 0)
            self.assertEqual(remaining.read_text(), 'unknown after interruption')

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

    def test_idle_eviction(self):
        self.init(idle=3600)
        self.call(*self.job('head -c 8192 /dev/zero > "$CARGO_TARGET_DIR/warm"'))
        cache = self.slot / 'cache/warm'
        self.assertEqual(self.call('reconcile', '--apply')['reclaimed_bytes'], 0)
        fact = self.slot / 'state.json'
        fact.write_text(json.dumps(dict(json.loads(fact.read_text()), released=1)))
        dry = self.call('reconcile')
        self.assertEqual(dry['slots'][0]['eviction'], 'idle')
        for marker in (self.state / '.wa-pin', self.pool / '.wa-pin', self.slot / '.wa-pin'):
            marker.touch()
            self.assertEqual(self.call('reconcile', '--apply')['slots'][0]['refused'], 'pinned')
            marker.unlink()
            self.assertTrue(cache.exists())
        applied = self.call('reconcile', '--apply')
        self.assertGreaterEqual(applied['slots'][0]['reclaimed']['cache'], 8192)
        self.assertFalse(cache.exists())
        self.assertEqual(self.call('reconcile', '--apply')['reclaimed_bytes'], 0)

    def test_nested_marker(self):
        self.init(cap=0)
        self.call(*self.job('mkdir "$CARGO_TARGET_DIR/d"; touch "$CARGO_TARGET_DIR/d/.wa-pin"'), code=75)
        self.assertIn('protected', self.call('reconcile', '--apply')['slots'][0]['refused'])
        self.assertTrue((self.slot / 'cache/d/.wa-pin').exists())

    def test_external_hardlink(self):
        self.init(cap=0)
        self.call(*self.job('ln "$HOME/repo/value" "$CARGO_TARGET_DIR/build"'), code=75)
        self.assertIn('external hard link', self.call('reconcile', '--apply')['slots'][0]['refused'])
        self.assertEqual((self.slot / 'cache/build').read_text(), 'uncommitted')

    def test_crashed_dirty_slot_under_pressure(self):
        self.init()
        self.call(*self.job('echo save > "$TMPDIR/note"; echo new > value'), code=75)
        cfg = self.pool / 'config.json'
        cfg.write_text(json.dumps(dict(json.loads(cfg.read_text()), floor=10**18)))
        result = self.call('reconcile', '--apply')
        self.assertEqual(result['slots'][0]['refused'], 'dirty checkout')
        self.assertEqual(result['reclaimed_bytes'], 0)
        self.assertGreater(result['shortfall_bytes'], 0)
        self.assertEqual((self.slot / 'scratch/note').read_text(), 'save\n')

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
            const fs = await import('node:fs');
            const args = ['prove','--branch','change/pool','--worktree',tree,'--owner',f.SESSION];
            const pin = process.env.WA_VERIFICATION_STATE + '/.wa-pin';
            fs.writeFileSync(pin, 'keep');
            const denied = f.q(args);
            if (denied.status !== 75 || !/verification planning failed.*no_slot/.test(denied.stdout + denied.stderr)
                || fs.existsSync(process.env.HOME + '/ran')) throw Error(denied.stdout + denied.stderr);
            fs.unlinkSync(pin);
            const r = f.q(args);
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
