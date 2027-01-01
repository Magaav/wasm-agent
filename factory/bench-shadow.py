"""Paired syntax shadow benchmark on historical two-parent merges. Never lands."""
import argparse
import hashlib
import importlib
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess as sp
import sys
import tempfile
import threading
from time import monotonic_ns

s = importlib.import_module('shadow-shards')
f = s.f
v = importlib.import_module('verification-pool')


def git(*args, **kwargs):
    return sp.check_output(['git', '--no-replace-objects', *args], text=True, **kwargs).strip()


def disk(root, stop, samples):
    while not stop.wait(.005):
        try:
            samples.append(v.measure(root))
        except FileNotFoundError:  # journal or staging file disappeared
            continue


def pair(commit, pins, signers, lines, mode):
    f.require(re.fullmatch('[0-9a-f]{40}', commit), 'expected full merge SHA')
    tree, base, tip = git('show', '-s', '--format=%T %P', commit).split()
    objects = git('rev-parse', '--path-format=absolute', '--git-path', 'objects')
    bins = s.partition(lines, len(signers))
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        pool = root / 'pool'
        db = root / 'db'
        (root / 'objects').mkdir()
        env = dict(os.environ, GIT_OBJECT_DIRECTORY=str(root / 'objects'),
                   GIT_ALTERNATE_OBJECT_DIRECTORIES=objects)
        args = argparse.Namespace(slots=1, peak=60000, floor=1, cache_bytes=0, idle_seconds=None,
                                  input_bytes=len(bins) << 20, state=root, action='run')
        v.initialize(pool, args)
        # Benchmark only the pool's immutable input path, not checkout or admission.
        # Producer prepares exact locked inputs before either timed pass.
        inputs = {}
        for files in bins:
            data = f.manifest(commit, files, pins)
            digest = hashlib.sha256(data).hexdigest()
            inputs[tuple(files)] = digest
            (root / digest).write_bytes(data)

        def stage(candidate, files, targets):
            f.require(candidate == commit and targets == pins, 'plan changed')
            key = inputs[tuple(files)]
            args.input = root / key
            out = dict(shortfall_bytes=0)
            with v.lease(pool):
                v.inputs(pool, v.load(pool / 'config.json'), args, out, True, key, set())
            f.require(out['inputs']['hit'] == (cache == 'warm'), 'unexpected cache state')
            return (pool / 'inputs' / key).read_bytes()

        rows = []
        for cache in ('cold', 'warm'):
            samples = [v.measure(root)]
            stop = threading.Event()
            monitor = threading.Thread(target=disk, args=(root, stop, samples))
            monitor.start()
            try:
                start = monotonic_ns()
                f.require(git('merge-tree', '--write-tree', base, tip, env=env) == tree, 'merge tree drift')
                merged = monotonic_ns()
                if mode == 'local':
                    shards = s.baseline(db, commit, pins, bins, stage)
                    report = dict(complete=True, shards=shards)
                else:
                    report = s.compare(db, commit, pins, signers, lines, stage)
                end = monotonic_ns()
            finally:
                stop.set()
                monitor.join()
            rows.append(dict(mode=mode, cache=cache, commit=commit, report=report,
                             integration_ms=(merged - start)/1e6, proof_ms=(end - merged)/1e6,
                             total_ms=(end - start)/1e6, peak_bytes=max(*samples, v.measure(root))))
        return rows


def parity(local, shadow):
    if not shadow['complete']:
        return 'missing'
    expected = [(x['id'], x['local_failed']) for x in local['shards']]
    actual = [(x['id'], x['failed']) for x in shadow['shards']]
    return 'match' if shadow['matches'] and expected == actual else 'drift'


def summary(rows):
    n = len(rows)
    result = dict(n=n, peak_bytes=max(r['peak_bytes'] for r in rows),
                  completed_per_s=1000 * sum(r['report']['complete'] for r in rows) / sum(r['total_ms'] for r in rows))
    for key in ('integration_ms', 'proof_ms', 'total_ms'):
        values = sorted(r[key] for r in rows)
        result[key] = dict(median=statistics.median(values), p90=values[(9 * n - 1) // 10])
    for verdict in ('match', 'missing', 'drift'):
        result[verdict] = sum(r['parity'] == verdict for r in rows)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rounds', type=int, default=1)
    parser.add_argument('--times', type=Path, required=True)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--fixture', action='store_true')
    group.add_argument('--wa', nargs=2, type=Path, metavar=('PINS', 'SIGNERS'))
    parser.add_argument('merges', nargs='+')
    args = parser.parse_args()
    f.require(args.rounds > 0, 'need positive rounds')
    lines = args.times.read_text().splitlines()
    if args.fixture:
        fixture = importlib.import_module('test-shadow-shards')
        signers = {fixture.A: 'one', fixture.B: 'two'}
        pins = dict.fromkeys(['local', *signers], f.call('local'))
        tools = tempfile.TemporaryDirectory()
        wa = Path(tools.name).resolve() / 'wa'
        wa.write_text(fixture.WA)
        wa.chmod(0o700)
        os.environ['PATH'] = str(wa.parent) + ':' + os.environ['PATH']
        f.require(shutil.which('wa') == str(wa), 'fixture wa not executable')
    else:
        pins, signers = (json.loads(p.read_text()) for p in args.wa)
    rows = []
    for i, commit in enumerate(args.merges * args.rounds):
        order = ['local', 'shadow'] if i % 2 == 0 else ['shadow', 'local']
        runs = {m: pair(commit, pins, signers, lines, m) for m in order}
        for a, b in zip(runs['local'], runs['shadow']):
            a['parity'] = b['parity'] = parity(a['report'], b['report'])
            rows.extend([a, b])
    groups = {m + '_' + c: summary([r for r in rows if r['mode'] == m and r['cache'] == c])
              for m in ('local', 'shadow') for c in ('cold', 'warm')}
    print(json.dumps(dict(transport='fixture' if args.fixture else 'wa', pins=pins, signers=signers,
                          timings=lines, summary=groups, samples=rows)))
    return int(any(r['parity'] != 'match' for r in rows))


if __name__ == '__main__':
    try:
        sys.exit(main())
    except sp.SubprocessError as error:
        sys.exit(type(error).__name__)  # never echo source-bearing argv
