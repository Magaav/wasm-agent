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
    if proof.get('sig') != tag(proof['record']) or json.loads(proof['record'])['node'] != 'builder':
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
        self.builder = root / 'builder'
        self.consumer = root / 'consumer'
        for home in (self.builder, self.consumer):
            home.mkdir()
            (home / 'inputs').write_bytes(b'source and plan A')
            (home / 'tools').write_bytes(b'cc A')
        self.inputs = self.builder / 'inputs'
        self.tools = self.builder / 'tools'
        self.output = self.consumer / 'output'
        self.src = self.builder / 'binary'
        self.src.write_bytes(bytes(range(256)) * 16)
        self.cli('init', '15000')  # three 4096-byte results including headers
        self.first = self.put()

    def cli(self, *args, code=0):
        home = self.consumer if args[0] == 'get' else self.builder
        p = sp.run([sys.executable, '-B', f.__file__, self.store, *args], capture_output=True,
                   cwd=home, env=dict(os.environ, HOME=str(home), TMPDIR=str(home)))
        self.assertEqual(p.returncode, code, p.stderr)
        return json.loads(p.stdout) if p.stdout else None

    def put(self, code=0, node='builder'):
        return self.cli('put', self.inputs, self.tools, self.src, node, code=code)

    def get(self, code=0):
        result = self.cli('get', self.consumer / 'inputs', self.consumer / 'tools', self.output, code=code)
        if code:
            self.assertFalse(self.output.exists())
        return result

    def test_reuse(self):
        self.put(code=2)  # immutable
        self.builder.rename(self.builder.with_suffix('.gone'))
        report = self.get()
        self.assertTrue(report['hit'])
        self.assertEqual(report['key'], self.first['key'])
        self.assertEqual(report['node'], 'builder')
        self.assertEqual(report['sha256'], self.first['sha256'])
        self.assertEqual(self.output.read_bytes(), bytes(range(256)) * 16)

    def test_invalidation(self):
        inputs, tools = self.consumer / 'inputs', self.consumer / 'tools'
        for file in (inputs, tools):
            before = file.read_bytes()
            file.write_bytes(before + b'!')
            self.assertFalse(self.get(code=1)['hit'])
            file.write_bytes(before)
        with patch.object(f.platform, 'machine', return_value='another-arch'):
            build = f.fingerprint(inputs, tools)
            self.assertFalse(f.fetch(self.store, build, self.output)['hit'])

    def test_corruption(self):
        path = self.store / self.first['key']
        raw = path.read_bytes()
        header, payload = raw.split(b'\n', 1)
        proof = json.loads(header)
        del proof['sig']
        unsigned = json.dumps(proof).encode() + b'\n' + payload
        for damaged in (unsigned, raw[:-1], raw.replace(b'builder', b'impostor'), b'broken'):
            path.write_bytes(damaged)
            self.get(code=2)
        path.write_bytes(raw)
        self.inputs.write_bytes(b'other plan')
        self.put(code=2, node='guest')
        other = self.put()
        (self.consumer / 'inputs').write_bytes(b'other plan')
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
