"""Compare signed WA syntax shards with local F6 verdicts. No landing path."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import importlib
import json
from pathlib import Path
import re
import sqlite3
import subprocess as sp
import sys
import tempfile
import time
from time import sleep

f = importlib.import_module('fabric-dispatch')

# Keep the signer outside the resource-limited syntax subprocess. No candidate
# code runs here. The signed id covers commit, file bytes, worker and pins.
SIGNED = 'worker = ' + repr(f.WORKER) + '\n' + '''
import base64, json, subprocess, sys, tempfile
request = json.loads(sys.argv[1])
job = json.loads(base64.b64decode(request['manifest']))
reply = json.loads(subprocess.check_output([sys.executable, '-ISB', '-c', worker, sys.argv[1]]))
record = dict(kind='factory.shadow.v1', node=request['signer'], commit=job['commit'],
              checked=sorted(job['items']), reply=reply)
with tempfile.NamedTemporaryFile(mode='w') as out:
    json.dump(record, out)
    out.flush()
    subprocess.run(['wa', 'vault', 'fleet', 'sign-proof', '--from', out.name], check=True)
'''


def partition(lines, width):
    # LPT in integer nanoseconds: equal durations by path, equal loads by index.
    times = {}
    for line in lines:
        name, ns = line.split('\t')
        f.require(name not in times and int(ns) > 0, 'duplicate or invalid timing')
        times[name] = int(ns)
    f.require(times and width > 0, 'empty plan')
    bins = [[] for _ in range(min(width, len(times)))]
    loads = [0] * len(bins)
    for name in sorted(times, key=lambda n: (-times[n], n)):
        i = min(range(len(bins)), key=loads.__getitem__)
        bins[i].append(name)
        loads[i] += times[name]
    return bins


def verified(envelope, signer, commit, files):
    with tempfile.NamedTemporaryFile(mode='w') as out:
        json.dump(envelope, out)
        out.flush()
        record = json.loads(sp.check_output(['wa', 'vault', 'fleet', 'verify-proof', out.name], timeout=8))
    f.require(isinstance(record, dict) and envelope['node'] == record['node'] == signer
              and record['kind'] == 'factory.shadow.v1' and record['commit'] == commit
              and record['checked'] == sorted(files) and isinstance(record['reply'], dict),
              'wrong signer, candidate or coverage')
    return record['reply']


def local(db, key):
    done = db.execute('SELECT result IS NOT NULL FROM jobs WHERE id=?', (key,)).fetchone()[0]
    request = f.take(db, key, 'local', replay=bool(done))
    return f.settle(db, request, f.call('local', request))['failed']


def baseline(database, commit, pins, bins, manifest=f.manifest):
    with closing(f.open_db(database)) as db:
        keys = [f.submit(db, manifest(commit, files, pins)) for files in bins]
        return [dict(id=k, files=files, local_failed=local(db, k), attempts=[])
                for k, files in zip(keys, bins)]


def compare(database, commit, pins, signers, lines, manifest=f.manifest):
    peers = sorted(signers)
    f.require(set(pins) == {'local', *peers} and all(re.fullmatch('[0-9a-f]{32}', p) for p in peers)
              and all(isinstance(n, str) and n for n in signers.values())
              and len(set(signers.values())) == len(peers), 'need one distinct roster name per peer')
    bins = partition(lines, len(peers))
    shards = baseline(database, commit, pins, bins, manifest)

    def attempt(i):
        shard = shards[i]
        peer = peers[(i + len(shard['attempts'])) % len(peers)]
        event = dict(peer=peer)
        shard['attempts'].append(event)
        with closing(sqlite3.connect(database)) as db:
            try:
                request = f.take(db, shard['id'], peer, replay=True)
                request['signer'] = signers[peer]
                envelope = f.call(peer, request, worker=SIGNED)
                reply = verified(envelope, signers[peer], commit, shard['files'])
                # F6 checks exact manifest id, pin, target, live token and failed subset.
                report = f.settle(db, request, reply)
                # Compare this run, not an earlier F6 baseline in the same DB.
                failed = report['failed']
                shard.update(envelope=envelope, failed=failed, matches=failed == shard['local_failed'])
            except (KeyError, TypeError, ValueError, OSError, sp.SubprocessError) as error:
                event['refused'] = type(error).__name__  # never log source-bearing argv

    with ThreadPoolExecutor(max_workers=len(bins)) as pool:
        list(pool.map(attempt, range(len(bins))))
        missing = [i for i, s in enumerate(shards) if 'matches' not in s]
        if missing:
            # Do not free a lost worker's slot early. Rotate once after expiry.
            with closing(sqlite3.connect(database)) as db:
                leases = dict(db.execute('SELECT id, until FROM leases'))
                until = max(leases.get(shards[i]['id'], 0) for i in missing)
            sleep(max(0, until - time.time()))
            list(pool.map(attempt, missing))
    complete = all('matches' in s for s in shards)
    return dict(mode='shadow', commit=commit, shards=shards, complete=complete,
                matches=all(s['matches'] for s in shards) if complete else None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('database')
    parser.add_argument('commit')
    sub = parser.add_subparsers(required=True, dest='action')
    sub.add_parser('measure').add_argument('files', nargs='+')
    run = sub.add_parser('compare')
    for name in ('pins', 'signers', 'timings'):
        run.add_argument(name, type=Path)
    args = parser.parse_args()
    if args.action == 'measure':
        pins = {'local': f.call('local')}
        with closing(f.open_db(args.database)) as db:
            for name in args.files:
                key = f.submit(db, f.manifest(args.commit, [name], pins))
                start = time.monotonic_ns()
                local(db, key)
                print(name, time.monotonic_ns() - start, sep='\t')
        return
    result = compare(args.database, args.commit, json.loads(args.pins.read_text()),
                     json.loads(args.signers.read_text()), args.timings.read_text().splitlines())
    print(f.canonical(result))
    return int(not result['matches'] or any(s['local_failed'] for s in result['shards']))


if __name__ == '__main__':
    try:
        sys.exit(main())
    except sp.SubprocessError as error:
        sys.exit(type(error).__name__)
