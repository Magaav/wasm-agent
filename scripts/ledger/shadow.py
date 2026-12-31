"""Diagnostic fingerprints for the Lua ledger, never a cache key.

Hypothesis: changing only Rust implementation files of *unlinked* workspace
crates needn't invalidate a Lua row. Keep everything else (including manifests,
build scripts, lockfile and unknown paths). A direct read by the row still
binds. Cargo edges alone cannot prove absence of e.g. include! across crates:
measure against fresh executions, never grant a pass from this projection.
"""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tomllib


def unlinked():
    lock = tomllib.loads(Path('rust/Cargo.lock').read_text())
    if lock['version'] != 4:
        raise ValueError('unknown lock schema')
    graph, local = {}, set()
    for package in lock['package']:
        name = package['name']
        # Union versions and include dev/build/optional dependencies: ambiguity
        # widens the host closure rather than dropping a possible edge.
        graph.setdefault(name, set()).update(dep.split()[0] for dep in package.get('dependencies', []))
        if 'source' not in package:
            local.add(name)
    if any(deps - graph.keys() for deps in graph.values()):
        raise ValueError('unresolved dependency')
    if ('wa-host' not in local or
            tomllib.loads(Path('rust/wa-host/Cargo.toml').read_text())['package']['name'] != 'wa-host'):
        raise ValueError('missing root')
    reached, pending = set(), {'wa-host'}
    while pending:
        name = pending.pop()
        reached.add(name)
        pending.update(graph[name] - reached)  # unresolved reference raises
    result = set()
    for manifest in Path('rust').glob('*/Cargo.toml'):
        name = manifest.parent.name
        if name in local - reached and tomllib.loads(manifest.read_text())['package']['name'] == name:
            result.add(name)
    return result


def projection():
    # Never mix a dirty or untracked graph with the committed projection.
    if subprocess.check_output(['git', 'status', '--porcelain', '--untracked-files=no'], timeout=3):
        raise ValueError('dirty tree')
    ignored = unlinked()
    listing = subprocess.check_output(['git', 'ls-tree', '-rz', '--full-tree', 'HEAD'], timeout=5)
    if not listing or not listing.endswith(b'\0'):
        raise ValueError('missing tree')
    required = {b'rust/Cargo.lock', b'rust/wa-host/Cargo.toml'}
    required.update(f'rust/{name}/Cargo.toml'.encode() for name in ignored)
    digest = hashlib.sha256()
    for entry in listing[:-1].split(b'\0'):
        meta, path = entry.split(b'\t', 1)
        if meta.startswith(b'100644 blob '):
            required.discard(path)
        parts = path.decode().split('/')
        if (len(parts) >= 4 and parts[0] == 'rust' and parts[1] in ignored and parts[2] == 'src'
                and path.endswith(b'.rs') and meta.startswith(b'100644 blob ')):
            continue
        digest.update(entry + b'\0')
    if required:
        raise ValueError('untracked or unsupported graph input')
    return digest.hexdigest()


def environment(table):
    # Stable facts of the fast environment, not scratch names or caller secrets.
    facts = dict(line.split('\t', 1) for line in table.read_text().splitlines())
    digest = hashlib.sha256()
    for key in ('node', 'node_sqlite', 'lua', 'cargo', 'wasi_sdk'):
        if facts[key] in ('', 'unknown'):
            raise ValueError('unknown environment')
        digest.update(facts[key].encode() + b'\0')
    for key in ('LANG', 'LC_ALL', 'TZ', 'PATH', 'WA_FAST_CLEARED', 'FAST_COMPONENT_NAMES'):
        value = os.getenv(key)
        if key == 'PATH' and value is not None:
            # fast.sh prepends this proof's unique scratch directory. Preserve
            # whether wa was pinned and the entire caller search path.
            prefix = str(table.parent / 'row-bin') + os.pathsep
            if value.startswith(prefix):
                value = ('pinned-wa', value[len(prefix):])
        digest.update(repr(value).encode() + b'\0')
    if source := os.getenv('FAST_COMPONENT_SOURCE'):
        for file in sorted(Path(source).iterdir()):
            if not file.is_file():
                raise ValueError('unknown component')
            with file.open('rb') as component:
                digest.update(file.name.encode() + b'\0' + hashlib.file_digest(component, 'sha256').digest())
    return digest.hexdigest()


if __name__ == '__main__':
    print(projection() + ':' + environment(Path(sys.argv[1])))
