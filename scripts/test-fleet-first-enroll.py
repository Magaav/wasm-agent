"""Linux CLI regression: run with python3 scripts/test-fleet-first-enroll.py /path/to/wa.
Only disposable test identities and a new temporary signer; no server is started.
"""
import json
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path


binary = Path(sys.argv[1]).resolve(strict=True)
with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
    root = Path(tmp)

    def run(home, *args, answer=None, refusal=None):
        directory = root / home
        directory.mkdir(exist_ok=True)
        command = [str(binary), 'fleet', *map(str, args)]
        if answer is not None:
            command = ['script', '-qec', shlex.join(command), '/dev/null']
        result = subprocess.run(command, cwd=root, input=answer or '', capture_output=True,
                                text=True, timeout=30, env=dict(HOME=str(directory),
                                WASM_AGENT_HOME=str(directory), PATH='/usr/bin:/bin', TERM='dumb'))
        if refusal is not None:
            assert result.returncode and refusal in result.stdout + result.stderr, result
            return
        result.check_returncode()
        return json.loads([line for line in result.stdout.splitlines() if line.startswith('{')][-1])

    nodes = []
    for name, level in [('primary', 0), ('guest', 2)]:
        identity = run(name, 'first-enroll', 'init', answer='')
        assert not (root / name / '.wasm-agent/memory.db').exists()
        nodes.append(dict(name=name, level=level, node_id=identity['node_id'],
                          public_key=identity['public_key'], addresses=[], revoked_at=0))
    key = run('operator', 'keygen', '--out', root / 'test.key')['public_key']
    (root / 'draft.json').write_text(json.dumps(dict(version=1, fleet='isolated',
                                                 issued_at=0, revision=1, nodes=nodes)))
    run('operator', 'sign', 'draft.json', '--key', root / 'test.key',
        '--expires-days', '1', '--out', 'signed.json')
    chain = run('operator', 'recovery-check', 'signed.json', '--expected-key', key,
                '--unpinned')['chain_hash']
    install = ['first-enroll', 'install', 'signed.json', '--expected-key', key, '--chain-hash', chain]
    for node in nodes:
        name = node['name']
        state = root / name / '.wasm-agent'
        run(name, *install, refusal='interactive local terminal required')
        run(name, *install, answer='NO\n', refusal='local approval required')
        assert not (state / 'policy.json').exists()
        assert run(name, *install, answer='ENROLL\n')['installed']
        report = run(name, 'show', state / 'mesh-roster.json')
        assert report['verified'] and report['key'] == key and len(report['nodes']) == 2
        print(name, 'installed and verified', report['fingerprint'])
