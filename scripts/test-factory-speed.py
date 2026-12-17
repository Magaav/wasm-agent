"""Real producer and board with deterministic offline probes."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import select
import signal
import time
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
    fifo = work / 'probe-active'
    hold = work / 'hold-probe'
    os.mkfifo(fifo)
    for probe in ('cold-start', 'first-token', 'tool-roundtrip', 'remote', 'esc-stop', 'piped-start'):
        (repo / 'scripts/speed' / f'probe-{probe}.sh').write_text(
            (f'if [ -f {hold} ]; then echo active > {fifo}; sleep 60; fi\n'
             if probe == 'esc-stop' else '') +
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
    cli = [sys.executable, '-B', root / 'scripts/factory-speed.py', work / 'speed-jobs.sqlite3']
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
    newer = work / 'main-health.json'
    newer.write_text('{"sha":"newer","ok":true}\n')
    crash(['drain'], 'publish', False)
    assert status()['pending'] == 1
    hold.touch()
    fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
    active = sp.Popen([*cli, 'serve', '--interval', '0.1'], env=env, start_new_session=True)
    try:
        assert select.select([fd], [], [], 20)[0], 'worker never entered the probe'
        assert os.read(fd, 100) == b'active\n'
    finally:
        os.killpg(active.pid, signal.SIGKILL)
        active.wait(timeout=10)
        os.close(fd)
        hold.unlink()
    assert status()['pending'] == 1
    # No admission mode and no new health/landing invocation: resume on process startup.
    resumed = sp.Popen([*cli, 'serve', '--interval', '0.1'], env=env, start_new_session=True)
    try:
        deadline = time.monotonic() + 20
        while status()['pending'] and time.monotonic() < deadline:
            time.sleep(0.15)
        assert status()['pending'] == 0
    finally:
        os.killpg(resumed.pid, signal.SIGTERM)
        resumed.wait(timeout=10)
    workers = [sp.Popen([*cli, 'drain'], env=env) for _ in range(3)]
    assert all(p.wait(timeout=30) == 0 for p in workers)
    jobs = status()['jobs']
    assert len(jobs) == 1 and status()['pending'] == 0
    verdict = jobs[0]['verdict']
    assert verdict['alerts'] == expected and verdict['state'] == 'red', verdict
    assert verdict['measurement']['entry']['sha'] == sha
    assert newer.read_text() == '{"sha":"newer","ok":true}\n'
    assert run(*enqueue).stdout == receipts[0]  # Baseline now includes this job.
    inline_history = work / 'speed-history.jsonl'
    assert inline_history.read_text() == baseline
    assert not (work / 'speed-verdict.json').exists()
    view = [json.loads(line) for line in run(*cli, 'history', inline_history).stdout.splitlines()]
    assert view[-1]['sha'] == sha
    board = root / 'scripts/speed-board.sh'
    env['WA_MISSIONS_ROOT'] = tmp
    assert '100' in run('bash', board, '--print', '--sha', sha).stdout
    delivered = [json.loads(line) for line in run('bash', board, '--alerts', '--sha', sha).stdout.splitlines()]
    assert [item['alert'] for item in delivered] == expected
    assert len({item['id'] for item in delivered}) == len(expected)
    # An inline re-measurement published later wins the view, but does not erase the late red.
    inline_history.write_text(baseline + json.dumps({**view[-1], 'at': '2099-01-01T00:00:00Z'}) + '\n')
    assert json.loads(run(*cli, 'history', inline_history).stdout.splitlines()[-1])['at'].startswith('2099')
    assert run('bash', board, '--alerts', '--sha', sha).stdout == run(*cli, 'alerts').stdout
    run(*cli, 'drain')
    assert status()['jobs'] == jobs
print('test-factory-speed ok: snapshots, racing retries/workers, alert parity, late red and drain')
