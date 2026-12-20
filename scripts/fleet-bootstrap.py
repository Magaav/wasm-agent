#!/usr/bin/env python3
"""Prepare or check a separate first-enrollment roster. Never install or change pins."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('fleet')
    p.add_argument('--commander', required=True, metavar='NAME:ID:PUBLIC')
    p.add_argument('--guest', action='append', required=True, metavar='NAME:ID:PUBLIC')
    p.add_argument('--check', nargs=2, metavar=('SIGNED', 'EXPECTED_PUBLIC'))
    a = p.parse_args()
    names, ids, nodes = set(), set(), []
    label = re.compile('[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}')
    if not label.fullmatch(a.fleet):
        p.error('invalid fleet name')
    for index, spec in enumerate([a.commander, *a.guest]):
        parts = spec.split(':')
        if len(parts) != 3:
            p.error('expected NAME:ID:PUBLIC')
        name, ident, key = parts
        if not label.fullmatch(name) or name.lower() in names or ident in ids:
            p.error('invalid name or duplicate member')
        if not re.fullmatch('[0-9a-f]{64}', key) or hashlib.sha256(bytes.fromhex(key)).hexdigest()[:32] != ident:
            p.error('public key does not match node ID')
        names.add(name.lower())
        ids.add(ident)
        nodes.append(dict(name=name, node_id=ident, public_key=key, level=2 if index else 0,
                          revoked_at=0, addresses=[]))
    draft = dict(version=1, fleet=a.fleet, revision=1, prev_hash='', issued_at=0, nodes=nodes)
    if not a.check:
        print(json.dumps(draft, indent=2))
        return
    path, pin = a.check
    if not re.fullmatch('[0-9a-f]{64}', pin):
        p.error('expected independently verified public key hex')
    result = subprocess.run(['wa', 'fleet', 'show', str(Path(path).resolve()), '--key', pin],
                            stdout=subprocess.PIPE, text=True)
    if result.returncode:
        p.error('signature or validity check failed')
    report = json.loads(result.stdout)
    if report.get('verified') is not True or report.get('key') != pin or report.get('fleet') != a.fleet:
        p.error('unexpected signer or fleet')
    if report.get('nodes') != [dict(n, revoked=False) for n in nodes]:
        p.error('signed membership differs from approved identities or roles')
    if not report.get('expires_at'):
        p.error('use a finite expiry')
    print(json.dumps(dict(verified=True, fingerprint=report['fingerprint'], installed=False)))


if __name__ == '__main__':
    main()
