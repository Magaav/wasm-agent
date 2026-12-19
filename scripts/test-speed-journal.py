"""Isolated process-crash and concurrency checks for the speed journal."""
import importlib.util
import json
import multiprocessing as mp
import os
from pathlib import Path
import signal
import tempfile

spec = importlib.util.spec_from_file_location('journal', Path(__file__).parent / 'lib/speed-journal.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
SHA = 'a' * 40
BUNDLE = b'fixture suite, executable, settings and baseline'
ALERTS = ['startup regression', 'remote regression']


def crash():
    os.kill(os.getpid(), signal.SIGKILL)


def child(path, action):
    journal = module.Journal(path)
    if action == 'before-enqueue':
        with journal.connect() as db:
            db.execute("INSERT INTO jobs(id, sha, manifest, bundle) VALUES('lost', ?, '', X'')", (SHA,))
            crash()
    if action in ('after-enqueue', 'retry-enqueue'):
        journal.enqueue('one', SHA, BUNDLE)
        if action == 'after-enqueue':
            crash()
    if action == 'execution':
        assert journal.inputs('one')[1] == BUNDLE
        crash()
    if action == 'before-publish':
        with journal.connect() as db:
            db.execute("UPDATE jobs SET verdict='incomplete' WHERE id='one'")
            crash()
    if action == 'race-publish':
        raise SystemExit(7 if journal.publish('race', 'red', ALERTS) else 0)
    if action in ('after-publish', 'retry-publish'):
        journal.publish('one', 'red', ALERTS, {'rows': ['start', 'remote']})
        if action == 'after-publish':
            crash()


def run(path, action, count=1, expected=0):
    workers = [mp.get_context('fork').Process(target=child, args=(path, action)) for _ in range(count)]
    for worker in workers:
        worker.start()
    for worker in workers:
        worker.join(10)
        if worker.is_alive():
            worker.kill()
            worker.join()
            raise AssertionError(f'{action} timed out')
    codes = expected if isinstance(expected, list) else [expected] * count
    assert sorted(w.exitcode for w in workers) == sorted(codes)


with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / 'jobs.db'
    journal = module.Journal(path)
    run(path, 'before-enqueue', expected=-signal.SIGKILL)
    assert journal.status() == []
    run(path, 'after-enqueue', expected=-signal.SIGKILL)
    run(path, 'retry-enqueue', count=5)
    assert len(journal.status()) == 1
    assert journal.inputs('one')[0]['bundle_sha256'] == module.digest(BUNDLE)
    try:
        journal.enqueue('one', SHA, b'changed settings')
    except ValueError:
        pass
    else:
        raise AssertionError('changed snapshot accepted')
    for action in ('execution', 'before-publish'):
        run(path, action, expected=-signal.SIGKILL)
        assert journal.status()[0]['verdict'] is None
    journal.enqueue('newer', 'b' * 40, BUNDLE)
    assert journal.publish('newer', 'green', [])
    run(path, 'after-publish', expected=-signal.SIGKILL)
    run(path, 'retry-publish', count=5)
    one, newer = journal.status()
    assert json.loads(one['verdict'])['alerts'] == ALERTS
    assert json.loads(newer['verdict'])['state'] == 'green'
    assert not journal.publish('one', 'worker_failed', ['should not overwrite'])
    journal.enqueue('race', SHA, BUNDLE)
    run(path, 'race-publish', count=5, expected=[0, 0, 0, 0, 7])
    assert json.loads(journal.status()[-1]['verdict'])['alerts'] == ALERTS
    journal.enqueue('failed', SHA, BUNDLE)
    assert journal.publish('failed', 'worker_failed', ['probe failed'])
    assert json.loads(journal.status()[-1]['verdict'])['alerts'] == ['probe failed']
print('speed journal: crash recovery, competing retries, late red and worker failure passed')
