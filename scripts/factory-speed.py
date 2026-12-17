"""Factory speed queue: immutable inputs and a transactional verdict/alert inbox."""
import argparse
import fcntl
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent / 'lib'))
from importlib import import_module

journal = import_module('speed-journal')


def optional(path):
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return b''


def enqueue(db, args):
    sha, tree, result, missions = args
    def git(*cmd):
        return subprocess.check_output(['git', '-C', tree, *cmd])
    if git('rev-parse', 'HEAD').decode().strip() != sha:
        raise ValueError('health tree does not match full SHA')
    proof = Path(result).read_bytes()
    record = json.loads(proof)
    env = record['env']
    commit = env['commit']
    if (not record['summary']['ok'] or record['summary']['failed'] != 0
            or not re.fullmatch(r'[0-9a-f]{7,64}', commit)
            or git('rev-parse', '--verify', commit + '^{commit}').decode().strip() != sha):
        raise ValueError('fast proof does not establish correctness for SHA')
    binary = Path(env['bin'])
    if not os.access(binary, os.X_OK):
        raise ValueError('proved executable missing')
    executable = binary.read_bytes()
    if journal.digest(executable) != env['bin_sha256']:
        raise ValueError('proved executable changed')
    if os.environ.get('WA_SPEED_PROBES'):
        raise ValueError('deferred mode requires the committed probe suite')
    settings = {key: os.environ[key] for key in ('WA_SPEED_SAMPLES', 'WA_SPEED_LOAD', 'PATH')
                if key in os.environ}
    history = Path(os.environ.get('WA_SPEED_HISTORY') or Path(missions) / 'speed-history.jsonl')
    landings = Path(os.environ.get('WA_SPEED_LANDINGS') or Path(missions) / '_quick/landings.jsonl')
    releases = (Path.home() / '.wasm-agent/land').glob('release-*/journal.json')
    release = max(releases, key=lambda p: (p.stat().st_mtime_ns, p.name, p.parent.name), default=None)
    files = {
        'suite': git('archive', sha, 'scripts/speed-board.sh', 'scripts/speed',
                     'scripts/lib/speed-stats.lua', 'lua', 'ui', 'skills'),
        'wa': executable, 'proof': proof, 'baseline': optional(history),
        'landings': optional(landings), 'release': release.read_bytes() if release else b'',
        'settings': journal.encode(settings).encode(),
    }
    manifest = {'sha': sha, 'version': 1, 'release': release.parent.name if release else None,
                'files': {key: journal.digest(value) for key, value in files.items()}}
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w', zipfile.ZIP_DEFLATED, compresslevel=1) as bundle:
        for key, value in files.items():
            bundle.writestr(zipfile.ZipInfo(key), value, zipfile.ZIP_DEFLATED, compresslevel=1)
        bundle.writestr(zipfile.ZipInfo('manifest'), journal.encode(manifest))
    # Byte-identical retries collapse; a different proof or set of inputs is a new job.
    packed = buf.getvalue()
    return db.enqueue(journal.digest(packed), sha, packed)


def measure(db, job, lock_fd):
    outer, packed = db.inputs(job)
    with zipfile.ZipFile(io.BytesIO(packed)) as bundle:
        manifest = json.loads(bundle.read('manifest'))
        keys = {'suite', 'wa', 'proof', 'baseline', 'landings', 'release', 'settings'}
        if (manifest['version'] != 1 or manifest['sha'] != outer['sha']
                or set(manifest['files']) != keys or set(bundle.namelist()) != keys | {'manifest'}):
            raise ValueError('invalid snapshot manifest')
        files = {name: bundle.read(name) for name in keys}
        if any(journal.digest(value) != manifest['files'][name] for name, value in files.items()):
            raise ValueError('snapshot input digest mismatch')
    with tempfile.TemporaryDirectory(prefix='factory-speed-') as tmp:
        work = Path(tmp)
        tree = work / 'tree'
        tree.mkdir()
        with tarfile.open(fileobj=io.BytesIO(files['suite'])) as archive:
            archive.extractall(tree, filter='data')
        binary = work / 'wa'
        binary.write_bytes(files['wa'])
        binary.chmod(0o700)
        home = work / 'home'
        home.mkdir()
        history = work / 'speed-history.jsonl'
        history.write_bytes(files['baseline'])
        landings = work / 'landings.jsonl'
        landings.write_bytes(files['landings'])
        if manifest['release']:
            release = home / '.wasm-agent/land' / manifest['release'] / 'journal.json'
            release.parent.mkdir(parents=True)
            release.write_bytes(files['release'])
        env = {**json.loads(files['settings']), 'HOME': str(home), 'WA_MISSIONS_ROOT': tmp,
               'WA_SPEED_LANDINGS': str(landings), 'LC_ALL': 'C', 'TMPDIR': tmp}
        run = subprocess.run(['bash', tree / 'scripts/speed-board.sh', '--measure', '--root', tree,
                              '--sha', outer['sha'], '--bin', binary, '--history', history],
                             cwd=tree, env=env, pass_fds=(lock_fd,),
                             capture_output=True, text=True, errors='replace')
        if run.returncode not in (0, 3):
            raise ValueError(f'board exit {run.returncode}: {run.stdout}{run.stderr}')
        verdict = json.loads((work / 'speed-verdict.json').read_bytes())
        alerts = verdict['red']
        entry = json.loads(history.read_bytes().splitlines()[-1])
        if (entry['sha'] != outer['sha'] or verdict['sha'] != outer['sha']
                or bool(alerts) != (run.returncode == 3)):
            raise ValueError('board outputs disagree')
        return ('red' if alerts else 'green', alerts,
                {'entry': entry, 'verdict': verdict, 'output': run.stdout + run.stderr})


def drain(db):
    # Serialize measurements to avoid duplicate workers contaminating one another's load.
    # A killed worker releases the lock; an uncommitted verdict remains pending.
    with open(str(db.path) + '.lock', 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        while pending := db.pending():
            for job in pending:
                try:
                    outcome = measure(db, job, lock.fileno())
                except (OSError, ValueError, KeyError, tarfile.TarError, zipfile.BadZipFile) as exc:
                    outcome = ('worker_failed', [{'reason': str(exc)}])
                db.publish(job, *outcome)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('database', type=Path)
    sub = p.add_subparsers(dest='command', required=True)
    producer = sub.add_parser('enqueue')
    producer.add_argument('inputs', nargs=4, metavar='INPUT', help='SHA TREE FAST_RESULT MISSIONS')
    for cmd in ('kick', 'drain', 'status'):
        sub.add_parser(cmd)
    args = p.parse_args()
    os.umask(0o077)
    if args.command == 'kick':
        if args.database.is_file():
            with open(str(args.database) + '.worker.log', 'a') as log:
                subprocess.Popen([sys.executable, '-B', __file__, args.database, 'drain'],
                                 stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
        return
    db = journal.Journal(args.database)
    if args.command == 'enqueue':
        print(journal.encode(enqueue(db, args.inputs)))
    elif args.command == 'drain':
        drain(db)
    else:
        rows = db.status()
        for row in rows:
            if row['verdict'] is not None:
                row['verdict'] = json.loads(row['verdict'])
        print(journal.encode({'pending': sum(row['verdict'] is None for row in rows), 'jobs': rows}))


if __name__ == '__main__':
    main()
