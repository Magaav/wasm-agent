"""Offline by default. Explicit --peer ID also exercises two real WA targets."""
import importlib
import json
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time
import unittest

f = importlib.import_module('fabric-dispatch')
PEER = None


class Dispatch(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / 'db'
        self.db = f.open_db(self.path)
        self.addCleanup(self.db.close)
        self.targets = {'local': f.call('local')}
        self.raw = self.shard()
        self.key = f.submit(self.db, self.raw)

    def shard(self):
        return f.manifest(self.commit, ['factory/check.py'], self.targets)

    @classmethod
    def setUpClass(cls):
        import os
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.addClassCleanup(os.chdir, os.getcwd())
        os.chdir(tmp.name)
        Path('factory').mkdir()
        source = Path('factory/check.py')
        source.write_text('raise Exception("not executed")\n')
        sp.check_call(['git', 'init', '-q'])
        sp.check_call(['git', 'add', '.'])
        sp.check_call(['git', '-c', 'user.name=test', '-c', 'user.email=test@example.org',
                       '-c', 'commit.gpgsign=false', 'commit', '-qm', 'syntax'])
        cls.commit = sp.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
        source.write_text('dirty: (')

    def test_immutable(self):
        self.assertEqual(self.key, f.submit(self.db, self.shard()))
        req = f.take(self.db, self.key, 'local')
        self.assertEqual(f.call('local', req)['failed'], [])
        with self.db:
            self.db.execute('UPDATE jobs SET manifest=?', (self.raw + b' ',))
        with self.assertRaisesRegex(ValueError, 'corrupt'):
            f.take(self.db, self.key, 'local')

    def test_pins(self):
        for field in ('platform', 'executable'):
            self.targets['local'] = dict(f.call('local'), **{field: 'other'})
            key = f.submit(self.db, self.shard())
            self.assertNotEqual(key, self.key)
            with self.assertRaisesRegex(ValueError, 'unmatched'):
                f.take(self.db, key, 'local')
        self.assertEqual(self.db.execute('SELECT count(*) FROM leases').fetchone()[0], 0)

    def test_slot_and_red(self):
        other = json.loads(self.raw)
        other['items']['factory/check.py'] = f.encode(b'(')
        key = f.submit(self.db, f.canonical(other).encode())
        request = f.take(self.db, key, 'local')
        db = f.open_db(self.path)
        self.addCleanup(db.close)
        with self.assertRaisesRegex(ValueError, 'reserved'):
            f.take(db, self.key, 'local')
        answer = f.call('local', request)
        self.assertEqual(f.settle(db, request, answer)['failed'], ['factory/check.py'])
        f.take(db, self.key, 'local')

    def test_expired_before_reclaim(self):
        request = f.take(self.db, self.key, 'local', ttl=0)
        with self.assertRaisesRegex(ValueError, 'stale'):
            f.settle(self.db, request, f.call('local', request))

    def test_recovery(self):
        self.recover('local', 'local')

    def recover(self, first, second):
        old = f.take(self.db, self.key, first, ttl=1)
        late = f.call(first, old)  # lose reply before settlement
        self.db.close()
        time.sleep(1.01)
        db = f.open_db(self.path)
        self.addCleanup(db.close)
        fresh = f.take(db, self.key, second)
        with self.assertRaisesRegex(ValueError, 'stale'):
            f.settle(db, old, late)
        report = f.settle(db, fresh, f.call(second, fresh))
        self.assertEqual(report['failed'], [])
        with self.assertRaisesRegex(ValueError, 'invalid reply'):
            f.settle(db, fresh, late)
        with self.assertRaisesRegex(ValueError, 'need replay'):
            f.take(db, self.key, first)
        replay = f.take(db, self.key, first, replay=True)
        result = f.settle(db, replay, f.call(first, replay))
        self.assertTrue(result['matches'] and result['replay'])
        print('recovered on', second, 'replayed on', first, self.key)

    def test_drift_preserves_baseline(self):
        for i in range(3):
            req = f.take(self.db, self.key, 'local', replay=i > 0)
            answer = f.call('local', req)
            if i == 1:
                answer['failed'] = ['factory/check.py']
            self.assertEqual(f.settle(self.db, req, answer)['matches'], i != 1)


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--peer':
        PEER = sys.argv.pop()
        sys.argv.pop()

        def cross(self, first, second):
            self.targets[PEER] = f.call(PEER)
            self.key = f.submit(self.db, self.shard())
            self.recover(first, second)

        Dispatch.test_to_peer = lambda self: cross(self, 'local', PEER)
        Dispatch.test_from_peer = lambda self: cross(self, PEER, 'local')
    unittest.main()
