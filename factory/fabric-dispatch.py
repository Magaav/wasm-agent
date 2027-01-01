"""Opt-in shadow dispatch of bounded Factory Python syntax shards. See FACTORY-FLEET.md."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import secrets
import shlex
import sqlite3
import subprocess as sp
import sys
import time

WORKER = Path(__file__).with_name('fabric-worker.py').read_text()
PLAN = hashlib.sha256(WORKER.encode()).hexdigest()


def encode(data):
    return base64.b64encode(data).decode()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'))


def require(ok, message):
    if not ok:
        raise ValueError(message)


def call(node, request=None, *, worker=WORKER):
    argv = ['python3', '-ISB', '-c', worker, canonical(request)]
    if node == 'local':
        return json.loads(sp.check_output(argv, cwd='/tmp', timeout=15))
    require(re.fullmatch('[a-f0-9]{32}', node), 'use a WA node ID or local')
    args = dict(command='cd /tmp && ' + shlex.join(argv), timeout_ms=15000)
    answer = json.loads(sp.check_output(['wa', 'call', node, 'bash', canonical(args)], timeout=20))
    require(isinstance(answer, dict), 'invalid WA capability result')
    require(answer.get('ok') and answer.get('settled') and answer.get('code') == 0
            and answer.get('output_complete'), 'incomplete WA capability result')
    return json.loads(answer['stdout'])


def manifest(commit, files, targets):
    require(re.fullmatch('[0-9a-f]{40}', commit), 'expected full commit')
    git = ['git', '--no-replace-objects']
    require(sp.check_output(git + ['cat-file', '-t', commit]).strip() == b'commit', 'not commit')
    require(isinstance(targets, dict) and targets, 'expected probe map')
    items = {}
    for name in files:
        require(re.fullmatch(r'factory/[\w-]+\.py', name), 'expected factory/*.py')
        items[name] = encode(sp.check_output(git + ['cat-file', 'blob', f'{commit}:{name}']))
    job = dict(kind='factory.python-syntax.v1', worker=PLAN, commit=commit, items=items,
               targets=targets, resources=dict(cores=1, memory_mib=128))
    raw = canonical(job).encode()
    require(len(raw) <= 60000, 'split into smaller shards')
    return raw


def open_db(path):
    db = sqlite3.connect(path)
    db.executescript('''
        CREATE TABLE IF NOT EXISTS jobs(id TEXT PRIMARY KEY, manifest BLOB NOT NULL, result TEXT);
        CREATE TABLE IF NOT EXISTS leases(id TEXT PRIMARY KEY, node TEXT UNIQUE, token TEXT, until REAL);
        CREATE TABLE IF NOT EXISTS history(id TEXT, reply TEXT);
    ''')
    return db


def submit(db, raw):
    key = hashlib.sha256(raw).hexdigest()
    with db:
        db.execute('INSERT OR IGNORE INTO jobs(id,manifest) VALUES(?,?)', (key, raw))
    return key


def take(db, key, node, replay=False, ttl=30):
    row = db.execute('SELECT manifest FROM jobs WHERE id=?', (key,)).fetchone()
    require(row and hashlib.sha256(row[0]).hexdigest() == key, 'missing or corrupt manifest')
    job = json.loads(row[0])
    require(job['worker'] == PLAN, 'worker changed')
    require(node in job['targets'] and call(node) == job['targets'][node], 'unmatched platform/toolchain')
    token = secrets.token_hex(16)
    with db:
        db.execute('BEGIN IMMEDIATE')
        now = time.time()
        db.execute('DELETE FROM leases WHERE until<=?', (now,))
        done = db.execute('SELECT result IS NOT NULL FROM jobs WHERE id=?', (key,)).fetchone()[0]
        require(done == replay, 'completed jobs need replay; unfinished jobs need run')
        # One whole slot per target, across every dispatcher sharing this producer DB.
        claimed = db.execute('INSERT OR IGNORE INTO leases VALUES(?,?,?,?)', (key, node, token, now + ttl))
        require(claimed.rowcount == 1, 'job or target reserved')
    return dict(id=key, node=node, token=token, manifest=encode(row[0]))


def settle(db, request, reply):
    key, node = request['id'], request['node']
    raw = base64.b64decode(request['manifest'])
    job = json.loads(raw)
    failed = reply['failed']
    require(hashlib.sha256(raw).hexdigest() == key and reply['pin'] == job['targets'][node]
            and all(reply[k] == request[k] for k in ('id', 'node', 'token'))
            and isinstance(failed, list) and failed == sorted(set(failed) & job['items'].keys()),
            'invalid reply')
    with db:
        db.execute('BEGIN IMMEDIATE')
        won = db.execute('DELETE FROM leases WHERE id=? AND node=? AND token=? AND until>?',
                         (key, node, request['token'], time.time()))
        require(won.rowcount == 1, 'stale lease')
        baseline = db.execute('SELECT result FROM jobs WHERE id=?', (key,)).fetchone()[0]
        if baseline is None:
            db.execute('UPDATE jobs SET result=? WHERE id=?', (canonical(failed), key))
        db.execute('INSERT INTO history VALUES(?,?)', (key, canonical(reply)))
    return dict(id=key, node=node, failed=failed, replay=baseline is not None,
                matches=baseline is None or json.loads(baseline) == failed)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(required=True, dest='action')
    actions.add_parser('probe').add_argument('nodes', nargs='+')
    for action in ('submit', 'run', 'replay'):
        sub = actions.add_parser(action)
        sub.add_argument('database')
        if action == 'submit':
            sub.add_argument('targets', type=Path)
            sub.add_argument('commit')
            sub.add_argument('files', nargs='+')
        else:
            sub.add_argument('id')
            sub.add_argument('node')
    args = parser.parse_args()
    if args.action == 'probe':
        print(canonical({node: call(node) for node in args.nodes}))
        return
    db = open_db(args.database)
    if args.action == 'submit':
        print(submit(db, manifest(args.commit, args.files, json.loads(args.targets.read_text()))))
        return
    request = take(db, args.id, args.node, args.action == 'replay')
    report = settle(db, request, call(args.node, request))
    print(canonical(report))
    return int(bool(report['failed']) or not report['matches'])


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, KeyError, OSError, sqlite3.Error, sp.SubprocessError) as error:
        # A subprocess error's argv may contain the entire source shard.
        reason = type(error).__name__ if isinstance(error, sp.SubprocessError) else error
        sys.exit(f'dispatch refused: {reason}')
