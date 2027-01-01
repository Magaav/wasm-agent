"""Offline shared-directory workers; fixture vault, real file locks and CLI."""
import importlib
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import unittest
from unittest.mock import patch

f = importlib.import_module('fabric-artifacts')

# Fixture only: stand in for the roster-backed signer and verifier, not a fleet key.
VAULT = '''#!/usr/bin/env python3
import hashlib, hmac, json, sys
from pathlib import Path

def tag(record):
    return hmac.new(b'fixture', record.encode(), hashlib.sha256).hexdigest()

data = Path(sys.argv[-1]).read_text().strip()
if sys.argv[1:-1] == ['vault', 'fleet', 'sign-proof', '--from']:
    print(json.dumps(dict(record=data, sig=tag(data))))
elif sys.argv[1:-1] == ['vault', 'fleet', 'verify-proof']:
    proof = json.loads(data)
    if proof['sig'] != tag(proof['record']) or json.loads(proof['record'])['node'] != 'builder':
        sys.exit('bad signature or unauthorized node')
    print(proof['record'])
else:
    sys.exit('unexpected command')
'''


class Artifacts(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        wa = root / 'wa'
        wa.write_text(VAULT)
        wa.chmod(0o700)
        env = patch.dict(os.environ, PATH=str(root) + os.pathsep + os.environ['PATH'])
        env.start()
        self.addCleanup(env.stop)
        self.store = root / 'store'
        self.inputs = root / 'inputs'
        self.tools = root / 'tools'
        self.output = root / 'output'
        self.src = root / 'binary'
        self.inputs.write_bytes(b'source and plan A')
        self.tools.write_bytes(b'cc A')
        self.src.write_bytes(bytes(range(256)) * 16)
        self.cli('init', '15000')  # three 4096-byte results including headers
        self.first = self.put()

    def cli(self, *args, code=0):
        p = sp.run([sys.executable, '-B', f.__file__, self.store, *args], capture_output=True)
        self.assertEqual(p.returncode, code, p.stderr)
        return json.loads(p.stdout) if p.stdout else None

    def put(self, code=0, node='builder'):
        return self.cli('put', self.inputs, self.tools, self.src, node, code=code)

    def get(self, code=0):
        result = self.cli('get', self.inputs, self.tools, self.output, code=code)
        if code:
            self.assertFalse(self.output.exists())
        return result

    def test_reuse(self):
        self.put(code=2)  # immutable
        self.src.rename(self.src.with_suffix('.gone'))
        report = self.get()
        self.assertEqual(report['node'], 'builder')
        self.assertEqual(report['sha256'], self.first['sha256'])
        self.assertEqual(self.output.read_bytes(), bytes(range(256)) * 16)

    def test_invalidation(self):
        for file in (self.inputs, self.tools):
            before = file.read_bytes()
            file.write_bytes(before + b'!')
            self.assertFalse(self.get(code=1)['hit'])
            file.write_bytes(before)
        with patch.object(f.platform, 'machine', return_value='another-arch'):
            build = f.fingerprint(self.inputs, self.tools)
            self.assertFalse(f.fetch(self.store, build, self.output)['hit'])

    def test_corruption(self):
        path = self.store / self.first['key']
        raw = path.read_bytes()
        for damaged in (raw[:-1], raw.replace(b'builder', b'impostor'), b'broken'):
            path.write_bytes(damaged)
            self.get(code=2)
        path.write_bytes(raw)
        self.inputs.write_bytes(b'other plan')
        self.put(code=2, node='guest')
        other = self.put()
        (self.store / other['key']).write_bytes(raw)  # valid signature, wrong input
        self.get(code=2)

    def test_eviction(self):
        pinned = self.first['key']
        self.cli('pin', pinned)
        self.inputs.write_bytes(b'B')
        active = self.put()['key']
        self.inputs.write_bytes(b'C')
        idle = self.put()['key']
        self.inputs.write_bytes(b'D')
        with f.reader(self.store, active) as src:
            self.assertEqual(self.put()['evicted'], [idle])
            self.assertTrue((self.store / active).exists())
            self.assertTrue(src.read())
            self.inputs.write_bytes(b'E')
            self.src.write_bytes(b'x' * 8000)
            self.put(code=2)  # idle alone cannot make room
            self.assertEqual(len(list(self.store.iterdir())), 4)
        self.assertIn(active, self.put()['evicted'])
        self.cli('unpin', pinned)
        self.assertTrue((self.store / pinned).exists())
        self.assertLessEqual(sum(p.stat().st_size for p in self.store.iterdir() if p.name != 'budget'), 15000)


if __name__ == '__main__':
    unittest.main()
