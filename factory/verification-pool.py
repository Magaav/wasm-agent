#!/usr/bin/env python3
"""Local Factory verification pool. No branch retirement, adoption or TTL authority."""
import argparse
from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import json
import signal
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess as sp
import sys
import tempfile
import time


def require(condition, why):
    if not condition:
        raise ValueError(why)


def identity(p):
    s = p.lstat()
    require(stat.S_ISDIR(s.st_mode) and s.st_uid == os.getuid() and p.resolve() == p, f'foreign directory: {p}')
    return [s.st_dev, s.st_ino]


def load(p):
    s = p.lstat()
    require(stat.S_ISREG(s.st_mode) and s.st_uid == os.getuid() and s.st_nlink == 1, f'foreign manifest: {p}')
    return json.loads(p.read_text())


def save(p, data):
    with tempfile.NamedTemporaryFile('w', dir=p.parent, delete=False) as tmp:
        json.dump(data, tmp)
    os.replace(tmp.name, p)


@contextmanager
def lease(directory, wait=False):
    fd = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        yield fd
    finally:
        # Never LOCK_UN: a proof that outlives its supervisor inherits this open file description.
        os.close(fd)


def measure(p, disposable=False, stamp=None, seen=None):
    """Allocated bytes. Count each inode once, don't follow symlinks."""
    dev = p.lstat().st_dev
    if seen is None:
        seen = set()
    links = {}
    pending = [p]
    total = 0
    while pending:
        entry = pending.pop()
        s = entry.lstat()
        require(s.st_dev == dev, f'foreign filesystem: {entry}')
        key = (dev, s.st_ino)
        if disposable:
            require(s.st_uid == os.getuid(), f'foreign: {entry}')
            if stamp is not None:
                stamp.update(os.fsencode(entry))
                stamp.update(str((s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns)).encode())
            require(entry.name.lower() not in {'.git', '.pin', '.wa-pin', 'pins', 'evidence', 'proofs'} and
                    'receipt' not in entry.name.lower(), f'protected: {entry}')
            # Cargo hard-links within a target. A link outside our boundary isn't ours to price or evict.
            if not stat.S_ISDIR(s.st_mode) and s.st_nlink > 1:
                links[key] = links.get(key, s.st_nlink) - 1
        if key in seen:
            continue
        seen.add(key)
        total += s.st_blocks * 512
        if stat.S_ISDIR(s.st_mode):
            pending.extend(sorted(entry.iterdir()))
    require(not any(links.values()), f'external hard link: {p}')
    return total


def cache_seal(slot):
    digest = hashlib.sha256()
    measure(slot / 'cache', disposable=True, stamp=digest)
    return digest.hexdigest()


def group_active(state):
    if 'pgid' not in state:
        return False
    require(state['pgid'] > 1, 'bad process group')
    try:
        os.killpg(state['pgid'], 0)
    except ProcessLookupError:
        return False
    return True  # even a reused group is ambiguous


def git(repo, *args, fd=None):
    r = sp.run(['git', '--no-optional-locks', '-C', repo, *args], capture_output=True, text=True,
               pass_fds=() if fd is None else (fd,))
    require(r.returncode == 0, 'git: ' + r.stderr.strip())
    return r.stdout.strip()


def common(repo):
    return git(repo, 'rev-parse', '--path-format=absolute', '--git-common-dir')


def verify(slot, state):
    tree = slot / 'tree'
    if 'tree' not in state:
        require(not os.path.lexists(tree), 'unowned checkout')
        return
    require(identity(tree) == state['tree'] and common(tree) == state['repo'], 'wrong checkout')
    admin = Path(git(tree, 'rev-parse', '--absolute-git-dir'))
    require(identity(admin) == state['admin'] and (admin / 'locked').read_text().strip() == str(slot)
            and (admin / 'gitdir').read_text().strip() == str(tree / '.git'), 'wrong registration')
    require((admin / 'HEAD').read_text().strip() == state['commit'] == git(tree, 'rev-parse', 'HEAD'),
            'attached or changed HEAD')
    for marker in ('index.lock', 'MERGE_HEAD', 'rebase-merge', 'rebase-apply', 'sequencer', 'CHERRY_PICK_HEAD'):
        require(not os.path.lexists(admin / marker), 'checkout in transition')
    require(not git(tree, 'status', '--porcelain', '--ignored', '-uall', '--ignore-submodules=none'), 'dirty checkout')
    require(not any(line[0] != 'H' for line in git(tree, 'ls-files', '-v').splitlines() if line), 'hidden changes')


def unpinned(root, slot):
    pins = root / 'clean/pins'
    if os.path.lexists(pins):
        require(stat.S_ISREG(pins.lstat().st_mode), 'invalid pins')
        for line in pins.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith('#'):
                # Both spellings matter when a pin names a symlink to an external resource.
                for target in (Path(os.path.abspath(root / line)), (root / line).resolve()):
                    require(target != slot and target not in slot.parents and slot not in target.parents, 'pinned')
    require(root in slot.parents, 'outside state')
    directory = slot if slot.is_dir() else slot.parent
    while True:
        for marker in ('.wa-pin', '.pin'):
            require(not os.path.lexists(directory / marker), 'pinned')
        if directory == root:
            break
        directory = directory.parent


def initialize(pool, a):
    require(0 < a.slots <= 256 and min(a.peak, a.floor) > 0 and min(a.cache_bytes, a.input_bytes) >= 0, 'invalid bounds')
    require(a.idle_seconds is None or a.idle_seconds > 0, 'invalid idle ttl')
    pool.parent.mkdir(exist_ok=True)
    identity(pool.parent)
    pool.mkdir(mode=0o700)  # exclusive; never adopt even an empty-looking old pool
    config = dict(peak=a.peak, floor=a.floor, cap=a.cache_bytes, idle_seconds=a.idle_seconds, slots={}, root=identity(pool))
    if a.input_bytes:
        (pool / 'inputs').mkdir()
        config.update(input_cap=a.input_bytes, inputs=identity(pool / 'inputs'), blobs={})
    for n in range(1, a.slots + 1):
        slot = pool / f'slot-{n}'
        slot.mkdir()
        config['slots'][slot.name] = {'slot': identity(slot)}
        for name in ('scratch', 'cache'):
            (slot / name).mkdir()
            config['slots'][slot.name][name] = identity(slot / name)
        save(slot / 'state.json', dict(phase='idle', owner=None, seal=cache_seal(slot)))
    save(pool / 'config.json', config)


def inspect_slot(root, slot, ids, state, row):
    unpinned(root, slot)
    require(state['phase'] != 'checkout', 'interrupted checkout')
    require(state['phase'] != 'evicting', 'interrupted cache eviction')
    require(state['phase'] in ('idle', 'running'), 'unknown lifecycle')
    require(all(entry.name in ('tree', 'scratch', 'cache', 'state.json') for entry in slot.iterdir()),
            'unrecognized slot contents')
    if state['phase'] == 'running':
        require(state['owner'] and 'tree' in state, 'missing ownership')
    else:
        require('pgid' not in state, 'inconsistent lease')
    for name in ('scratch', 'cache'):
        p = slot / name
        require(identity(p) == ids[name], 'foreign ' + name)
        digest = hashlib.sha256()
        row[name + '_bytes'] = measure(p, disposable=True, stamp=digest)
        if name == 'cache':
            row['seal'] = digest.hexdigest()
            require(state['phase'] == 'running' or state['seal'] == row['seal'], 'cache changed while idle')
    require(state['phase'] != 'idle' or not any((slot / 'scratch').iterdir()), 'unowned scratch')
    verify(slot, state)


def reclaim(root, slot, state, row, cfg, pressure, apply, out):
    for name in ('scratch', 'cache'):
        before = row[name + '_bytes']
        directory = slot / name
        if not any(directory.iterdir()):
            continue
        if name == 'cache':
            if before > cfg['cap']:
                reason = 'cap'
            elif pressure:
                reason = 'pressure'
            elif (state['phase'] == 'idle' and cfg.get('idle_seconds') and 'released' in state
                  and time.time() - state['released'] >= cfg['idle_seconds']):
                reason = 'idle'
            else:
                continue
            row['eviction'] = reason
        row.setdefault('candidates', []).append(name)
        if apply:
            unpinned(root, slot)
            if name == 'cache' and state['phase'] == 'running':
                # Idle caches already have a seal. Never resume an unsealed partial deletion.
                save(slot / 'state.json', dict(state, phase='evicting'))
            try:
                for child in directory.iterdir():
                    if stat.S_ISDIR(child.lstat().st_mode):
                        shutil.rmtree(child)
                    else:
                        child.unlink()
            finally:
                # A later unlink can fail after earlier blocks have been reclaimed.
                delta = before - measure(directory)
                row.setdefault('reclaimed', {})[name] = delta
                out['reclaimed_bytes'] += delta
            if name == 'cache':
                row['seal'] = cache_seal(slot)


def pressure(pool, cfg, out, count, request):
    free = shutil.disk_usage(pool).free
    reserve = cfg['peak'] * count
    deficit = max(0, cfg['floor'] + reserve + request - free)
    out.update(free_bytes=free, floor_bytes=cfg['floor'], reserved_bytes=reserve,
               request_bytes=request, shortfall_bytes=deficit)
    return deficit > 0


ERRORS = (OSError, ValueError, KeyError, TypeError, sp.SubprocessError)


def blob_stamp(path):
    s = path.lstat()
    require(stat.S_ISREG(s.st_mode) and s.st_uid == os.getuid() and s.st_nlink == 1 and
            stat.S_IMODE(s.st_mode) == 0o400, 'foreign input')
    return [s.st_dev, s.st_ino, s.st_size, s.st_ctime_ns]


def inputs(pool, cfg, a, out, apply, wanted, active):
    """Under the pool lock. FIFO by publication, never by timestamp or shared-store key."""
    directory = pool / 'inputs'
    blobs = cfg['blobs']
    cap = cfg['input_cap']
    require(identity(directory) == cfg['inputs'] and cap > 0, 'invalid input cache')
    require({p.name for p in directory.iterdir()} - {'.pin', '.wa-pin'} == set(blobs), 'unknown input')
    sizes = {}
    for key, stamp in blobs.items():
        require(re.fullmatch('[a-f0-9]{64}', key) and blob_stamp(directory / key) == stamp, 'changed input')
        sizes[key] = measure(directory / key)
    used = sum(sizes.values())
    stats = out['inputs'] = dict(cap_bytes=cap, retained_bytes=used, source_bytes=0, written_bytes=0,
                                 verified_bytes=0, candidates=[], protected={})
    if a.action == 'report':
        account(out, 'shared', 'inputs', used)

    def trim(need):
        nonlocal used
        remaining = max(used + need - cap, out['shortfall_bytes'])
        for key, size in sizes.items():
            if key not in blobs:
                continue
            if remaining <= 0:
                break
            path = directory / key
            if key in active or key == wanted:
                stats['protected'][key] = 'leased'
                continue
            try:
                unpinned(a.state, path)
            except ValueError as e:
                stats['protected'][key] = str(e)
                continue
            stats['candidates'].append(key)
            remaining -= size
            if apply:
                path.unlink()
                del blobs[key]
                out['reclaimed_bytes'] += size
                used -= size
                stats['retained_bytes'] = used
        if apply and stats['candidates']:
            save(pool / 'config.json', cfg)

    if not wanted or out['shortfall_bytes']:
        trim(0)
        if not wanted:
            return
        require(shutil.disk_usage(pool).free >= cfg['floor'] + out['reserved_bytes'] + out['request_bytes'],
                'disk_pressure')
        out['shortfall_bytes'] = 0
    target = directory / wanted
    stats['hit'] = wanted in blobs
    digest = hashlib.sha256()
    if wanted in blobs:
        with target.open('rb') as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b''):
                digest.update(chunk)
                stats['verified_bytes'] += len(chunk)
        require(digest.hexdigest() == wanted, 'input digest mismatch')
        return
    s = a.input.lstat()
    require(stat.S_ISREG(s.st_mode) and 0 < s.st_size <= min(cfg['peak'], cap), 'input outside budget')
    # Stage within this job's peak, then recheck admission with retained blocks charged.
    with tempfile.NamedTemporaryFile(dir=directory) as tmp, a.input.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            stats['source_bytes'] += len(chunk)
            require(stats['source_bytes'] <= s.st_size, 'input grew')
            digest.update(chunk)
            stats['written_bytes'] += tmp.write(chunk)
        require(digest.hexdigest() == wanted and stats['source_bytes'] == s.st_size, 'input digest mismatch')
        tmp.flush()
        os.fsync(tmp.fileno())
        size = measure(Path(tmp.name))
        require(0 < size <= cap, 'input outside budget')
        trim(size)
        require(used + size <= cap, 'input budget held')
        os.fchmod(tmp.fileno(), 0o400)
        os.link(tmp.name, target)
    blobs[wanted] = blob_stamp(target)
    save(pool / 'config.json', cfg)
    stats['retained_bytes'] += size


def scan(pool, a, out, stack, finished=None):
    """Under node lock: price every held lease, inspect idle slots only. No queue lease involved."""
    # st_dev alone misses same-device bind mounts. Never traverse a mount in a slot.
    with open('/proc/self/mountinfo') as mounts:
        for line in mounts:
            target = Path(re.sub(r'\\([0-7]{3})', lambda m: chr(int(m[1], 8)), line.split()[4]))
            require(pool not in target.parents, 'nested mount')
    cfg = load(pool / 'config.json')
    require(identity(pool) == cfg['root'] and min(cfg['peak'], cfg['floor']) > 0 and cfg['cap'] >= 0,
            'invalid pool')
    extra = ['inputs'] if 'inputs' in cfg else []
    require(set(p.name for p in pool.iterdir()) - {'.pin', '.wa-pin'} == {'config.json', *cfg['slots'], *extra}, 'ambiguous pool contents')
    require(cfg.get('idle_seconds') is None or cfg['idle_seconds'] > 0, 'invalid idle ttl')
    admit = a.action == 'run' and not finished
    apply = a.action == 'run' or a.apply
    rows = out['slots'] = []
    out.update(peak_bytes=cfg['peak'], cache_cap_bytes=cfg['cap'], idle_seconds=cfg.get('idle_seconds'))
    idle = []
    active_inputs = set()
    active = 0
    for name, ids in cfg['slots'].items():
        require(re.fullmatch(r'slot-[0-9]+', name), 'invalid slot')
        slot = pool / name
        require(identity(slot) == ids['slot'], 'slot replaced')
        row = dict(slot=name)
        rows.append(row)
        try:
            fd = stack.enter_context(lease(slot))
            if group_active(load(slot / 'state.json')):
                raise BlockingIOError('proof process group still active')
        except BlockingIOError:
            active += 1
            row.update(active=True, refused='leased')
            if finished == slot:
                raise ValueError('proof descendants still active')
            state = load(slot / 'state.json')
            active_inputs.add(state.get('input'))
            row.update(owner=state['owner'], phase=state['phase'])
            continue
        if finished and slot != finished:
            continue
        idle.append((slot, ids, fd, row))
    request = cfg['peak'] if admit else 0
    short = pressure(pool, cfg, out, active, request)
    out['initial_shortfall_bytes'] = out['shortfall_bytes']
    chosen = None
    for slot, ids, fd, row in idle:
        try:
            state = load(slot / 'state.json')
            row.update(owner=state['owner'], phase=state['phase'])
            inspect_slot(a.state, slot, ids, state, row)
            reclaim(a.state, slot, state, row, cfg, short, apply, out)
            seal = row.pop('seal')
            if apply and (state['phase'] == 'running' or seal != state.get('seal')):
                if state['phase'] == 'running':
                    state['released'] = time.time()
                    row['transition'] = 'released' if finished else 'recovered'
                state.update(phase='idle', seal=seal)
                state.pop('pgid', None)
                save(slot / 'state.json', state)
                row['phase'] = 'idle'
            if short and row.get('reclaimed'):
                short = pressure(pool, cfg, out, active, request)
            if admit and not chosen and state.get('repo', a.common) == a.common:
                chosen = (slot, fd, state)
        except ERRORS as err:
            row.pop('seal', None)
            row['refused'] = str(err)
            if finished:
                raise
    short = pressure(pool, cfg, out, active, request)
    if 'inputs' in cfg:
        inputs(pool, cfg, a, out, apply, a.input_sha256 if chosen else None, active_inputs)
        short = pressure(pool, cfg, out, active, request)
    if admit:
        require(not short, 'disk_pressure')
        require(chosen, 'no_slot')
        slot, _, state = chosen
        if a.input_sha256:
            require('inputs' in cfg, 'input cache unavailable')
            # Publish under the node lock before checkout: concurrent scans see the lease.
            state['input'] = a.input_sha256
            save(slot / 'state.json', state)
        elif state.pop('input', None):
            save(slot / 'state.json', state)
        return chosen


def run(pool, a, out):
    require(re.fullmatch('[a-f0-9]{40}', a.commit) and a.command[:1] == ['--'] and len(a.command) > 1,
            'need exact commit and command')
    require(a.owner.strip(), 'need owner')
    require((a.input is None and a.input_sha256 is None) or
            (a.input and re.fullmatch('[a-f0-9]{64}', a.input_sha256 or '')), 'need input and SHA-256')
    a.common = common(a.repo)
    if a.fleet_ref:
        require(a.fleet_ref.startswith('refs/spec/') and
                git(a.repo, 'show-ref', '--verify', '--hash', a.fleet_ref) == a.commit, 'wrong candidate')
    with ExitStack() as holds:
        with lease(pool, wait=True):
            admission = out['admission'] = dict(reclaimed_bytes=0)
            try:
                slot, fd, state = scan(pool, a, admission, holds)
            except ERRORS:
                out.update(admission)
                raise
            out['reclaimed_bytes'] += admission['reclaimed_bytes']
            out['slot'] = slot.name
            # Retain just this slot, including through checkout, exec and supervisor death.
            proof_fd = os.dup(fd)
            holds.close()
        holds.callback(os.close, proof_fd)
        tree = slot / 'tree'
        if 'tree' not in state or state['commit'] != a.commit:
            # Git can leave registration metadata even without a visible tree.
            save(slot / 'state.json', dict(state, phase='checkout', owner=a.owner,
                                           repo=a.common, target=a.commit))
        if 'tree' not in state:
            git(a.repo, 'worktree', 'add', '-q', '--lock', '--reason', str(slot), '--detach',
                str(tree), a.commit, fd=proof_fd)
            state.update(tree=identity(tree), admin=identity(Path(git(tree, 'rev-parse', '--absolute-git-dir'))),
                         repo=a.common)
        elif state['commit'] != a.commit:
            git(tree, 'checkout', '-q', '--detach', '--no-overwrite-ignore', a.commit, fd=proof_fd)
        state.update(phase='running', owner=a.owner, commit=a.commit)
        save(slot / 'state.json', state)
        verify(slot, state)
        env = dict(os.environ, CARGO_TARGET_DIR=str(slot / 'cache'), TMPDIR=str(slot / 'scratch'),
                   TEMP=str(slot / 'scratch'), TMP=str(slot / 'scratch'), WASM_AGENT_LUA_ROOT=str(tree))
        env.pop('WA_VERIFICATION_STATE', None)
        env.pop('WA_VERIFICATION_INPUT', None)
        if a.input_sha256:
            env['WA_VERIFICATION_INPUT'] = str(pool / 'inputs' / a.input_sha256)
        if a.fleet_ref:
            # Items and failed names live only under the lease. The board owns the durable result.
            items, failed = slot / 'scratch/items', slot / 'scratch/failed'
            items.write_text(sys.stdin.read())
            env.update(WA_FLEET_ITEMS=str(items), WA_FLEET_FAILED=str(failed))
        # Single-threaded supervisor. Publish the process group BEFORE the command can
        # close inherited descriptors, even if the supervisor is killed during exec.
        def register_group():
            state['pgid'] = os.getpid()
            save(slot / 'state.json', state)

        with sp.Popen(a.command[1:], cwd=tree, env=env, pass_fds=(proof_fd,),
                      stdout=sys.stderr if a.fleet_ref else None, start_new_session=True,
                      preexec_fn=register_group) as proof:
            def forward(sig, frame):
                try:
                    os.killpg(proof.pid, sig)
                except ProcessLookupError:
                    pass
            for sig in (signal.SIGTERM, signal.SIGINT):
                signal.signal(sig, forward)
            code = proof.wait()
            for sig in (signal.SIGTERM, signal.SIGINT):
                signal.signal(sig, signal.SIG_DFL)
        if a.fleet_ref:
            if os.path.lexists(failed):
                require(stat.S_ISREG(failed.lstat().st_mode), 'invalid failure file')
                out['failed'] = failed.read_text().splitlines()
            else:
                out['failed'] = []
        # Re-probe rather than assuming the last command's exit means all descendants exited.
        with lease(pool, wait=True):
            holds.close()
            scan(pool, a, out, holds, finished=slot)
    return code if code >= 0 else 128 - code


def account(out, owner, lifecycle, size):
    for totals, key in ((out['by_owner'], owner), (out['by_lifecycle'], lifecycle)):
        totals[key] = totals.get(key, 0) + size


def inventory(a, out):
    """Read-only ownership map. No discovered path can become a GC candidate."""
    out.update(backlog=[], evidence=[], by_owner={}, by_lifecycle={})
    seen = set()

    def add(bucket, path, owner, kind):
        size = measure(path, seen=seen)
        out[bucket].append(dict(owner=owner, lifecycle=kind, path=str(path), bytes=size))
        account(out, owner, kind, size)

    def children(p):
        if not os.path.lexists(p):
            return []
        require(p.resolve() == p and p.is_dir(), f'not a local inventory root: {p}')
        return sorted(p.iterdir())

    for bucket in ('evidence', 'backlog'):
        for path in getattr(a, bucket):
            add(bucket, path, path.name, bucket)
    if a.repo:
        gitdir = Path(common(a.repo))
        queue = gitdir / 'wa-landing-queue'
        if os.path.lexists(queue):
            add('evidence', queue, 'landing-queue', 'evidence')
        for path in children(gitdir / 'wa-factory'):
            if path.is_dir() and not path.is_symlink():
                add('backlog', path, 'factory:' + path.name, 'unclassified')
            else:
                add('evidence', path, 'factory', 'evidence')
    if not a.inventory:
        return
    # Match the one-build-root key, not a basename guess. This is attribution, not a claim of inactivity.
    islands = {}
    trees = sorted(a.state.glob('wa-worktree-*')) + children(a.state / 'worktrees')
    for tree in trees:
        owner = str(tree.relative_to(a.state))
        add('backlog', tree, owner, 'authoring')
        if not tree.is_symlink():
            key = hashlib.sha256(os.fsencode(tree)).hexdigest()[:12]
            name = re.sub('[^A-Za-z0-9_-]', '-', tree.name.replace('\n', ''))
            islands[f'{name}-{key}'] = owner
    for path in children(a.state / 'build/target'):
        add('backlog', path, islands.get(path.name, 'unmapped:' + path.name), 'build')
    for path in children(a.state / 'build'):
        if path.name != 'target':
            add('backlog', path, 'legacy:' + path.name, 'build')
    for name in ('tmp', 'build-cache', 'cache'):
        if os.path.lexists(a.state / name):
            add('backlog', a.state / name, 'node:' + name, 'unclassified')


def main(a, out):
    require(not any(k in os.environ for k in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR')),
            'ambient Git overrides')
    identity(a.state)
    pool = a.state / 'factory/verification-v1'
    if a.action == 'report':
        inventory(a, out)
        if not pool.exists():
            return 0
    if a.action == 'init':
        initialize(pool, a)
    identity(pool)
    if a.action == 'run':
        return run(pool, a, out)
    with lease(pool, wait=True), ExitStack() as holds:
        scan(pool, a, out, holds)
        if a.action == 'report':
            # Count even refused or leased resources. Active counts are snapshots, not authority to GC.
            for row in out['slots']:
                for kind in ('tree', 'scratch', 'cache'):
                    key = kind + '_bytes'
                    path = pool / row['slot'] / kind
                    try:
                        if key not in row:
                            row[key] = 0 if kind == 'tree' and not os.path.lexists(path) else measure(path)
                        account(out, row['slot'], kind, row[key])
                    except ERRORS as err:
                        row['incomplete'] = str(err)
    return 0


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state', required=True, type=Path, help='absolute node state directory')
    parser.set_defaults(apply=False)
    actions = parser.add_subparsers(dest='action', required=True)
    report = actions.add_parser('report')
    report.add_argument('--inventory', action='store_true', help='scan node worktree and build roots')
    report.add_argument('--repo', help='include common Git directory Factory and queue stores')
    for kind in ('evidence', 'backlog'):
        report.add_argument('--' + kind, type=Path, action='append', default=[])
    init = actions.add_parser('init')
    for option in ('slots', 'peak', 'floor', 'cache-bytes'):
        init.add_argument('--' + option, type=int, required=True)
    init.add_argument('--input-bytes', type=int, default=0, help='node-wide immutable input budget')
    init.add_argument('--idle-seconds', type=int, help='optional idle cache retention')
    reconcile = actions.add_parser('reconcile')
    reconcile.add_argument('--apply', action='store_true')
    reconcile.add_argument('--interval-seconds', type=int, help='repeat in foreground until stopped')
    job = actions.add_parser('run')
    for option in ('repo', 'commit', 'owner'):
        job.add_argument('--' + option, required=True)
    job.add_argument('--fleet-ref')
    job.add_argument('--input', type=Path, help='immutable source file (read on miss)')
    job.add_argument('--input-sha256')
    job.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    interval = getattr(args, 'interval_seconds', None)
    if interval is not None and interval < 1:
        parser.error('interval must be positive')
    while True:
        output = dict(reclaimed_bytes=0)
        try:
            code = main(args, output)
        except ERRORS as error:
            output['refused'] = str(error)
            code = 75
        print(json.dumps(output), file=sys.stdout if getattr(args, 'fleet_ref', None) else sys.stderr, flush=True)
        if not interval or code:
            break
        time.sleep(interval)  # all node and slot locks have been released
    sys.exit(code)
