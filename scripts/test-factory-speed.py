"""Real producer and board with deterministic offline probes."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile

root = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory(prefix='test-factory-speed-') as tmp:
    work = Path(tmp)
    repo = work / 'repo'
    repo.mkdir()
    env = dict(PATH=os.environ['PATH'], HOME=tmp, TMPDIR=tmp, WA_SPEED_LOAD='0')

    def run(*args, check=True):
        return sp.run(args, cwd=repo, env=env, check=check, text=True, stdout=sp.PIPE, timeout=30)

    for name in ('scripts/speed-board.sh', 'scripts/lib/speed-stats.lua', 'lua/vendor/json.lua'):
        target = repo / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, target)
    for name in ('ui', 'skills', 'scripts/speed'):
        target = repo / name
        target.mkdir()
        (target / '.keep').touch()
    for probe in ('cold-start', 'first-token', 'tool-roundtrip', 'remote', 'esc-stop', 'piped-start'):
        (repo / 'scripts/speed' / f'probe-{probe}.sh').write_text(
            'printf "sample 1 100\\nsample 2 100\\nsample 3 100\\n"\n')
    baseline = ''.join(json.dumps({'sha': str(i) * 40, 'rows': {
        'start': {'ms': 10, 'load': 0, 'state': 'ok'}}}) + '\n' for i in range(1, 5))
    (work / 'speed-history.jsonl').write_text(baseline)
    run('git', 'init', '-q')
    run('git', 'add', '.')
    run('git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'suite')
    sha = run('git', 'rev-parse', 'HEAD').stdout.strip()
    binary = work / 'wa'
    binary.write_text('#!/bin/sh\nexit 0\n')
    binary.chmod(0o700)
    proof = work / 'proof'
    proof.write_text(json.dumps({'summary': {'ok': True, 'failed': 0}, 'env': {
        'commit': sha, 'bin': str(binary), 'bin_sha256': hashlib.sha256(binary.read_bytes()).hexdigest()}}))
    cli = [sys.executable, '-B', root / 'scripts/factory-speed.py', work / 'jobs.sqlite3']
    enqueue = [*cli, 'enqueue', sha, repo, proof, work]
    # Kill at the actual CLI's journal boundaries, without production fault switches.
    def crash(command, method, after):
        wrapper = """
import os, runpy, signal, sys
script, method, after = sys.argv[1:4]
sys.argv = [script, *sys.argv[4:]]
module = runpy.run_path(script)
cls = module['journal'].Journal
original = getattr(cls, method)
def kill(*args, **kwargs):
    if after == 'True':
        original(*args, **kwargs)
    os.kill(os.getpid(), signal.SIGKILL)
setattr(cls, method, kill)
module['main']()
"""
        killed = run(sys.executable, '-B', '-c', wrapper, cli[2], method, str(after),
                     cli[3], *command, check=False)
        assert killed.returncode == -9, killed

    crash(enqueue[4:], 'enqueue', False)
    assert json.loads(run(*cli, 'status').stdout)['jobs'] == []
    crash(enqueue[4:], 'enqueue', True)
    producers = [sp.Popen(enqueue, env=env, stdout=sp.PIPE, text=True) for _ in range(3)]
    receipts = [p.communicate(timeout=30)[0] for p in producers]
    assert all(p.returncode == 0 for p in producers) and len(set(receipts)) == 1

    def status():
        return json.loads(run(*cli, 'status').stdout)

    assert status()['pending'] == 1
    inline = work / 'inline' / 'history.jsonl'
    inline.parent.mkdir()
    inline.write_text(baseline)
    result = run('bash', repo / 'scripts/speed-board.sh', '--measure', '--sha', sha,
                 '--bin', binary, '--history', inline, check=False)
    assert result.returncode == 3, result
    expected = json.loads(inline.with_name('speed-verdict.json').read_text())['red']
    binary.unlink()
    proof.unlink()
    newer = work / 'main-health.json'
    newer.write_text('{"sha":"newer","ok":true}\n')
    crash(['drain'], 'publish', False)
    assert status()['pending'] == 1
    crash(['drain'], 'publish', True)
    assert status()['pending'] == 0
    workers = [sp.Popen([*cli, 'drain'], env=env) for _ in range(3)]
    assert all(p.wait(timeout=30) == 0 for p in workers)
    jobs = status()['jobs']
    assert len(jobs) == 1 and status()['pending'] == 0
    verdict = jobs[0]['verdict']
    assert verdict['alerts'] == expected and verdict['state'] == 'red', verdict
    assert verdict['measurement']['entry']['sha'] == sha
    assert newer.read_text() == '{"sha":"newer","ok":true}\n'
    run(*cli, 'drain')
    assert status()['jobs'] == jobs
print('test-factory-speed ok: snapshots, racing retries/workers, alert parity, late red and drain')
