#!/usr/bin/env python3
"""Stage (never upload) stable GitHub Latest Windows client assets."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import shutil
import zipfile

ASSET = 'wa-windows-x64.zip'
REQUIRED = {'wa.exe', 'wa-term.exe', 'wa-operations-supervisor.exe',
            'wa-window.exe', 'WebView2Loader.dll', 'ui/index.html', 'scripts/lib/windows-bash.ps1', 'LICENSE',
            'assets/terminal/WA-Mono-Regular.ttf', 'assets/terminal/profile.json', 'assets/terminal/LICENSE.txt',
            'scripts/terminal-profile.ps1'}


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('duplicate candidate manifest key')
    return result


def members(package):
    names = set()
    for entry in package.infolist():
        name = entry.filename
        if (name != entry.orig_filename or not re.fullmatch(r'[\w.-]+(?:/[\w.-]+)*', name, re.ASCII)
                or any(part.endswith('.') for part in name.split('/'))):
            raise ValueError(f'unsafe archive member: {name!r}')
        if name.lower() in names:
            raise ValueError(f'duplicate archive member: {name}')
        names.add(name.lower())
    paths = set(package.namelist())
    # A partial view can have a consistent manifest and checksum. Require the
    # whole payload on both sides of staging, but keep pre-view clients valid.
    view = {'ui/omni.js', 'ui/terminal/display.wasm', 'ui/terminal/profile.json',
            'ui/terminal/WA-Mono-Regular.ttf', 'ui/terminal/LICENSE.txt'}
    if (any(p == 'ui/omni.js' or p.startswith('ui/terminal/') for p in names)
            or ('ui/app.js' in paths and b'./omni.js' in package.read('ui/app.js'))):
        for path in sorted(view | {'ui/app.js'}):
            if path not in paths or not package.getinfo(path).file_size:
                raise ValueError(f'incomplete Windows terminal view: {path}')
    return paths


def binding(commit, version):
    # Covered by the signed ZIP digest, without adding an installable member.
    return f'wa-windows-x64 {commit} {version}'.encode('ascii')


def read_receipt(receipt, version):
    line = receipt.read_bytes().decode('utf-8')
    if not re.fullmatch(r'windows-channel\tbuilt\t' + re.escape(version) +
                        r'\t[0-9a-f]{64}\t[^\0\r\n\t]+\n', line):
        raise ValueError('expected exactly one Windows build receipt')
    _, _, _, digest, path = line[:-1].split('\t')
    candidate = Path(path)
    if not candidate.is_absolute() or candidate.name != f'wasm-agent-{version}-windows-x64.zip':
        raise ValueError('unexpected Windows candidate path')
    return candidate, digest


def stage(candidate, commit, output, version=None, receipt_digest=None):
    # Parse the very bytes measured against the builder receipt, not a reopened cache path.
    checksum = Path(str(candidate) + '.sha256')
    if candidate.is_symlink() or checksum.is_symlink() or not candidate.is_file() or not checksum.is_file():
        raise ValueError('missing or indirect candidate')
    raw = candidate.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    if ((receipt_digest is not None and digest != receipt_digest) or
            checksum.read_bytes() != f'{digest}  {candidate.name}\n'.encode()):
        raise ValueError('candidate archive checksum mismatch')
    with zipfile.ZipFile(io.BytesIO(raw)) as package:
        names = members(package)
        manifest = json.loads(package.read('manifest.json'), object_pairs_hook=unique_object)
        if (type(manifest['schema']) is not int or manifest['schema'] != 1 or manifest['source_commit'] != commit
                or manifest['target'] not in ('x86_64-pc-windows-msvc', 'x86_64-pc-windows-gnu')
                or (version and (manifest.get('version', version) != version
                                 or manifest['target'] != 'x86_64-pc-windows-gnu'))):
            raise ValueError('candidate manifest does not match the release commit, version or target')
        records = {row['path']: row for row in manifest['files']}
        if (len(records) != len(manifest['files']) or set(records) != names - {'manifest.json'}
                or not REQUIRED <= records.keys()):
            raise ValueError('duplicate, missing or unlisted candidate member')
        output.mkdir()
        try:
            with zipfile.ZipFile(output / ASSET, 'w', zipfile.ZIP_DEFLATED) as client:
                if version:
                    client.comment = binding(commit, version)
                for name, row in sorted(records.items()):
                    data = package.read(name)
                    if (not data or type(row['bytes']) is not int or len(data) != row['bytes']
                            or hashlib.sha256(data).hexdigest() != row['sha256']):
                        raise ValueError(f'bad candidate member: {name}')
                    if name in REQUIRED or name.startswith('ui/'):
                        client.writestr(zipfile.ZipInfo(name), data, compress_type=zipfile.ZIP_DEFLATED)
            sha = hashlib.sha256((output / ASSET).read_bytes()).hexdigest()
            (output / (ASSET + '.sha256')).write_text(f'{sha}  {ASSET}\n', encoding='ascii')
            shutil.copyfile(Path(__file__).with_name('install-windows.ps1'), output / 'install-windows.ps1')
        except Exception:
            shutil.rmtree(output)
            raise


def check_client(output, commit, version):
    # Consistency only. The publisher separately requires the trusted signature
    # and compares every signed row against the exact files it uploads.
    archive = output / ASSET
    with zipfile.ZipFile(archive) as client:
        names = members(client)
        if (client.comment != binding(commit, version) or not REQUIRED <= names
                or any(not name.startswith('ui/') for name in names - REQUIRED) or client.testzip()):
            raise ValueError('wrong or corrupt Windows client')
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if (output / (ASSET + '.sha256')).read_bytes() != f'{digest}  {ASSET}\n'.encode('ascii'):
        raise ValueError('wrong Windows client checksum')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('candidate', type=Path, nargs='?', help='archive, or build receipt with --version')
    parser.add_argument('commit', help='full source commit of the GitHub release tag')
    parser.add_argument('output', type=Path, help='client directory')
    parser.add_argument('--version', help='expected factory version, including the commit suffix')
    parser.add_argument('--check', action='store_true', help='check existing assets without staging')
    args = parser.parse_args()
    if not re.fullmatch(r'[0-9a-f]{40}', args.commit):
        parser.error('expected a full release commit SHA')
    if args.check != (args.candidate is None) or (args.check and not args.version):
        parser.error('provide a candidate or --check --version VERSION')
    try:
        if args.check:
            check_client(args.output, args.commit, args.version)
        elif args.version:
            candidate, digest = read_receipt(args.candidate, args.version)
            stage(candidate, args.commit, args.output, args.version, digest)
        else:
            stage(args.candidate, args.commit, args.output)
    except (OSError, KeyError, TypeError, ValueError, zipfile.BadZipFile) as error:
        parser.exit(1, f'windows-client: {error}\n')


if __name__ == '__main__':
    main()
