#!/usr/bin/env python3
"""Stage (never upload) stable GitHub Latest Windows client assets."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import zipfile

ASSET = 'wa-windows-x64.zip'
REQUIRED = {'wa.exe', 'wa-term.exe', 'wa-operations-supervisor.exe',
            'wa-window.exe', 'WebView2Loader.dll', 'ui/index.html', 'scripts/lib/windows-bash.ps1', 'LICENSE'}


def stage(candidate, commit, output):
    checksum = Path(str(candidate) + '.sha256').read_text().split()
    with candidate.open('rb') as source:
        digest = hashlib.sha256()
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(chunk)
        if checksum != [digest.hexdigest(), candidate.name]:
            raise ValueError('candidate archive checksum mismatch')
        source.seek(0)
        with zipfile.ZipFile(source) as package:
            names = package.namelist()
            if len(set(names)) != len(names):
                raise ValueError('duplicate candidate archive member')
            manifest = json.loads(package.read('manifest.json'))
            if (manifest['schema'] != 1 or manifest['source_commit'] != commit or
                    manifest['target'] not in ('x86_64-pc-windows-msvc', 'x86_64-pc-windows-gnu')):
                raise ValueError('candidate manifest does not match the release commit or target')
            records = {row['path']: row for row in manifest['files']}
            files = REQUIRED | {name for name in records if re.fullmatch(r'ui/(?:[\w.-]+/)*[\w.-]+', name, re.ASCII)
                                and not {'.', '..'}.intersection(name.split('/'))}
            output.mkdir()
            try:
                with zipfile.ZipFile(output / ASSET, 'w', zipfile.ZIP_DEFLATED) as client:
                    for name in sorted(files):
                        data = package.read(name)
                        row = records[name]
                        if not data or len(data) != row['bytes'] or hashlib.sha256(data).hexdigest() != row['sha256']:
                            raise ValueError(f'bad candidate member: {name}')
                        client.writestr(zipfile.ZipInfo(name), data, compress_type=zipfile.ZIP_DEFLATED)
                sha = hashlib.sha256((output / ASSET).read_bytes()).hexdigest()
                (output / (ASSET + '.sha256')).write_text(f'{sha}  {ASSET}\n', encoding='ascii')
                shutil.copyfile(Path(__file__).with_name('install-windows.ps1'), output / 'install-windows.ps1')
            except Exception:
                shutil.rmtree(output)
                raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('candidate', type=Path)
    parser.add_argument('commit', help='full source commit of the GitHub release tag')
    parser.add_argument('output', type=Path, help='new output directory')
    args = parser.parse_args()
    if not re.fullmatch(r'[0-9a-f]{40}', args.commit):
        parser.error('expected a full release commit SHA')
    try:
        stage(args.candidate, args.commit, args.output)
    except (OSError, KeyError, ValueError, zipfile.BadZipFile) as error:
        parser.exit(1, f'windows-client: {error}\n')
    print(f'Staged Windows client assets in {args.output}; nothing uploaded.')


if __name__ == '__main__':
    main()
