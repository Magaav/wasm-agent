"""Offline integration drill using disposable WA keys outside the checkout."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def run(*args, ok=True):
    r = subprocess.run(args, text=True, capture_output=True)
    if (r.returncode == 0) != ok:
        raise RuntimeError(r.stderr or r.stdout)
    return json.loads(r.stdout) if ok else None


with tempfile.TemporaryDirectory(dir="/tmp") as d:
    base = Path(d)
    keys = [run('wa', 'fleet', 'keygen', '--out', base / str(i)) for i in range(3)]
    members = [f"node{i}:{k['node_id']}:{k['public_key']}" for i, k in enumerate(keys)]
    cmd = [sys.executable, Path(__file__).with_name('fleet-bootstrap.py'), 'drill',
           '--commander', members[0], '--guest', members[1]]
    run(*cmd, '--guest', members[0], ok=False)
    run(*cmd[:-1], members[1] + '0', ok=False)
    draft, signed = base / 'draft.json', base / 'signed.json'
    draft.write_text(json.dumps(run(*cmd)))
    run('wa', 'fleet', 'sign', draft, '--key', base / '2', '--expires-days', '1', '--out', signed)
    check = ['--check', signed, keys[2]['public_key']]
    if run(*cmd, *check)['installed'] is not False:
        raise RuntimeError('unexpected installation')
    run(*cmd, *check[:-1], keys[0]['public_key'], ok=False)
    run(*cmd[:4], members[1], '--guest', members[0], *check, ok=False)
    signed.write_text(signed.read_text().replace('node1', 'other'))
    run(*cmd, *check, ok=False)
    print('PASS: signed pair, duplicate, invalid ID, wrong signer, swapped roles, tampering')
