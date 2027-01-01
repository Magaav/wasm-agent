"""Shadow build results on a shared POSIX filesystem. See docs/FACTORY-FLEET.md."""
import argparse
from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import stat
import subprocess as sp
import sys
import tempfile


MAX_PROOF = 256 * 1024


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':')).encode()


def transfer(source, dest=None):
    digest = hashlib.sha256()
    size = 0
    while chunk := source.read(1024 * 1024):
        size += len(chunk)
        digest.update(chunk)
        if dest is not None:
            dest.write(chunk)
    require(size, 'empty input or artifact')
    return digest.hexdigest()


def fingerprint(inputs, toolchain):
    with inputs.open('rb') as src, toolchain.open('rb') as tools:
        return dict(inputs=transfer(src), toolchain=transfer(tools),
                    platform=[sys.platform, platform.machine(), sys.byteorder, *platform.libc_ver()])


def address(build):
    return hashlib.sha256(canonical(build)).hexdigest()


def vault(action, data):
    with tempfile.TemporaryDirectory() as tmp:
        file = Path(tmp) / 'proof.json'
        file.write_bytes(data)
        args = ['--from'] if action == 'sign-proof' else []
        return sp.check_output(['wa', 'vault', 'fleet', action, *args, file], timeout=30).strip()


def record(build, node, digest):
    return dict(kind='wa-fabric-artifact-v1', build=build, node=node, sha256=digest)


def verify(proof, build, digest):
    signed = json.loads(vault('verify-proof', proof))
    node = signed['node']
    require(isinstance(node, str) and node and canonical(signed) == canonical(record(build, node, digest)),
            'artifact provenance or payload mismatch')
    return node


@contextmanager
def locked(store):
    with (store / 'budget').open('r+') as config:
        fcntl.flock(config, fcntl.LOCK_EX)
        yield int(config.read())


def locate(store, key):
    require(re.fullmatch('[0-9a-f]{64}', key), 'invalid build key')
    found = None
    for name in (key, key + '.pin'):
        path = store / name
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, 'foreign artifact')
        require(found is None, 'duplicate artifact')
        found = path
    return found


def make_room(store, staged, cap):
    # Called under the budget lock. No new readers until the unlink completes.
    excess = staged.stat().st_size - cap
    entries = []
    for path in store.iterdir():
        if path == staged or path.name == 'budget':
            continue
        require(locate(store, path.stem) == path, 'unknown store entry')
        info = path.stat()
        excess += info.st_size
        if path.suffix != '.pin':
            entries.append((info.st_mtime_ns, path, info.st_size))
    victims = []
    for _, path, size in sorted(entries):
        if excess <= 0:
            break
        with path.open('r+b') as candidate:
            try:
                fcntl.flock(candidate, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
        victims.append(path)
        excess -= size
    require(excess <= 0, 'budget exhausted: pinned or active artifacts')
    for path in victims:
        path.unlink()
    return [path.name for path in victims]


def publish(store, build, node, source):
    key = address(build)
    with source.open('rb') as src:
        digest = transfer(src)
        proof = vault('sign-proof', canonical(record(build, node, digest)))
        require(len(proof) <= MAX_PROOF and b'\n' not in proof and verify(proof, build, digest) == node,
                'invalid publisher')
        with locked(store) as cap:
            require(not locate(store, key), 'already published')
            require(os.fstat(src.fileno()).st_size + len(proof) + 1 <= cap, 'artifact exceeds budget')
            temp = tempfile.NamedTemporaryFile(dir=store, delete=False)
            staged = Path(temp.name)
            try:
                with temp as out:
                    out.write(proof + b'\n')
                    src.seek(0)
                    require(transfer(src, out) == digest, 'source changed')
                evicted = make_room(store, staged, cap)
                staged.rename(store / key)
            finally:
                staged.unlink(missing_ok=True)
    return dict(key=key, sha256=digest, node=node, evicted=evicted)


@contextmanager
def reader(store, key):
    with ExitStack() as stack:
        with locked(store):
            path = locate(store, key)
            src = None
            if path:
                src = stack.enter_context(path.open('rb'))
                fcntl.flock(src, fcntl.LOCK_SH)
        yield src


def fetch(store, build, dest):
    key = address(build)
    with reader(store, key) as src:
        if src is None:
            return dict(key=key, hit=False)
        proof = src.readline(MAX_PROOF + 1)
        require(proof.endswith(b'\n'), 'invalid artifact header')
        with tempfile.NamedTemporaryFile(dir=dest.parent) as tmp:
            digest = transfer(src, tmp)
            tmp.flush()
            node = verify(proof, build, digest)
            os.link(tmp.name, dest)  # atomic, never replace an existing output
    return dict(key=key, hit=True, node=node, sha256=digest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('store', type=Path)
    actions = parser.add_subparsers(required=True, dest='action')
    actions.add_parser('init').add_argument('budget', type=int)
    for action in ('pin', 'unpin'):
        actions.add_parser(action).add_argument('key')
    for action in ('put', 'get'):
        sub = actions.add_parser(action)
        for name in ('inputs', 'toolchain', 'artifact'):
            sub.add_argument(name, type=Path)
        if action == 'put':
            sub.add_argument('node')
    a = parser.parse_args()
    store = a.store
    if a.action == 'init':
        require(a.budget > 0, 'invalid budget')
        store.mkdir(mode=0o700)
        (store / 'budget').write_text(str(a.budget))
        return
    if a.action in ('pin', 'unpin'):
        with locked(store):
            path = locate(store, a.key)
            require(path, 'missing artifact')
            path.rename(store / (a.key + ('.pin' if a.action == 'pin' else '')))
        return
    build = fingerprint(a.inputs, a.toolchain)
    if a.action == 'put':
        result = publish(store, build, a.node, a.artifact)
    else:
        result = fetch(store, build, a.artifact)
    print(json.dumps(result))
    return int(result.get('hit') is False)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, TypeError, KeyError, OSError, sp.SubprocessError) as error:
        print(f'artifact refused: {error}', file=sys.stderr)
        sys.exit(2)
