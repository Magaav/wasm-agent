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


def measure(p, disposable=False, stamp=None):
    """Allocated bytes, once per inode per resource, no symlink traversal."""
    dev = p.lstat().st_dev
    seen = set()
    pending = [p]
    total = 0
    while pending:
        entry = pending.pop()
        s = entry.lstat()
        require(s.st_dev == dev, f'foreign filesystem: {entry}')
        if disposable:
            require(s.st_uid == os.getuid(), f'foreign: {entry}')
            if stamp is not None:
                stamp.update(os.fsencode(entry))
                stamp.update(str((s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns)).encode())
            require(entry.name.lower() not in {'.git', '.pin', 'pins', 'evidence', 'proofs'} and
                    'receipt' not in entry.name.lower(), f'protected: {entry}')
        if s.st_ino in seen:
            continue
        seen.add(s.st_ino)
        total += s.st_blocks * 512
        if stat.S_ISDIR(s.st_mode):
            pending.extend(sorted(entry.iterdir()))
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
    require(not git(tree, 'status', '--porcelain', '--ignored', '-uall', '--ignore-submodules=none'), 'dirty checkout')
    require(not any(line[0] != 'H' for line in git(tree, 'ls-files', '-v').splitlines() if line), 'hidden changes')


def unpinned(root, slot):
    pins = root / 'clean/pins'
    if os.path.lexists(pins):
        for line in pins.read_text().splitlines():
            if line.strip():
                target = (root / line.strip()).resolve()
                require(target != slot and target not in slot.parents and slot not in target.parents, 'pinned')
    require(not os.path.lexists(slot / '.pin'), 'pinned')


def initialize(pool, a):
    require(0 < a.slots <= 256 and min(a.peak, a.floor) > 0 and a.cache_bytes >= 0, 'invalid bounds')
    pool.parent.mkdir(exist_ok=True)
    identity(pool.parent)
    pool.mkdir(mode=0o700)  # exclusive; never adopt even an empty-looking old pool
    config = dict(peak=a.peak, floor=a.floor, cap=a.cache_bytes, slots={}, root=identity(pool))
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
    require(state['phase'] in ('idle', 'running'), 'unknown lifecycle')
    if state['phase'] == 'running':
        require(state['owner'] and 'tree' in state, 'missing ownership')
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


def reclaim(root, slot, row, cap, pressure, apply, out):
    for name in ('scratch', 'cache'):
        before = row[name + '_bytes']
        if name == 'cache' and before <= cap and not pressure:
            continue
        directory = slot / name
        if not any(directory.iterdir()):
            continue
        row.setdefault('candidates', []).append(name)
        if apply:
            unpinned(root, slot)
            for child in directory.iterdir():
                if stat.S_ISDIR(child.lstat().st_mode):
                    shutil.rmtree(child)
                else:
                    child.unlink()
            out['reclaimed_bytes'] += before - measure(directory)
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
    admit = a.action == 'run' and not finished
    apply = a.action == 'run' or a.apply
    rows = out['slots'] = []
    out.update(peak_bytes=cfg['peak'], cache_cap_bytes=cfg['cap'])
    idle = []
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
            if a.action == 'report':
                state = load(slot / 'state.json')
                row.update(owner=state['owner'], phase=state['phase'])
                # A live byte count is observational; concurrent writers may race the walk.
                try:
                    for part in ('cache', 'scratch', 'tree'):
                        row[part + '_bytes'] = measure(slot / part)
                except ERRORS as err:
                    row['incomplete'] = str(err)
            continue
        if finished and slot != finished:
            continue
        idle.append((slot, ids, fd, row))
    request = cfg['peak'] if admit else 0
    short = pressure(pool, cfg, out, active, request)
    chosen = None
    for slot, ids, fd, row in idle:
        try:
            state = load(slot / 'state.json')
            row.update(owner=state['owner'], phase=state['phase'])
            if a.action == 'report':
                row['tree_bytes'] = measure(slot / 'tree') if 'tree' in state else 0
            inspect_slot(a.state, slot, ids, state, row)
            reclaim(a.state, slot, row, cfg['cap'], short, apply, out)
            seal = row.pop('seal')
            if apply and (state['phase'] == 'running' or seal != state.get('seal')):
                state.update(phase='idle', seal=seal)
                state.pop('pgid', None)
                save(slot / 'state.json', state)
            if admit and not chosen and state.get('repo', a.common) == a.common:
                chosen = (slot, fd, state)
        except ERRORS as err:
            row.pop('seal', None)
            row['refused'] = str(err)
            if finished:
                raise
    if admit:
        require(not pressure(pool, cfg, out, active, request), 'disk_pressure')
        require(chosen, 'no_slot')
        return chosen


def run(pool, a, out):
    require(re.fullmatch('[a-f0-9]{40}', a.commit) and a.command[:1] == ['--'] and len(a.command) > 1,
            'need exact commit and command')
    a.common = common(a.repo)
    if a.fleet_ref:
        require(a.fleet_ref.startswith('refs/spec/') and
                git(a.repo, 'show-ref', '--verify', '--hash', a.fleet_ref) == a.commit, 'wrong candidate')
    with ExitStack() as holds:
        with lease(pool, wait=True):
            slot, fd, state = scan(pool, a, out, holds)
            out['slot'] = slot.name
            # Retain just this slot, including through checkout, exec and supervisor death.
            proof_fd = os.dup(fd)
        holds.close()
        holds.callback(os.close, proof_fd)
        tree = slot / 'tree'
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


def main(a, out):
    require(not any(k in os.environ for k in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR')),
            'ambient Git overrides')
    identity(a.state)
    pool = a.state / 'factory/verification-v1'
    if a.action == 'report':
        for category in ('backlog', 'evidence'):
            out[category] = [dict(owner=p.name, path=str(p), bytes=measure(p)) for p in getattr(a, category)]
        if not pool.exists():
            return 0
    if a.action == 'init':
        initialize(pool, a)
    identity(pool)
    if a.action == 'run':
        return run(pool, a, out)
    with lease(pool, wait=True), ExitStack() as holds:
        scan(pool, a, out, holds)
    return 0


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state', required=True, type=Path, help='absolute node state directory')
    parser.set_defaults(apply=False)
    actions = parser.add_subparsers(dest='action', required=True)
    report = actions.add_parser('report')
    for kind in ('evidence', 'backlog'):
        report.add_argument('--' + kind, type=Path, action='append', default=[])
    init = actions.add_parser('init')
    for option in ('slots', 'peak', 'floor', 'cache-bytes'):
        init.add_argument('--' + option, type=int, required=True)
    actions.add_parser('reconcile').add_argument('--apply', action='store_true')
    job = actions.add_parser('run')
    for option in ('repo', 'commit', 'owner'):
        job.add_argument('--' + option, required=True)
    job.add_argument('--fleet-ref')
    job.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    output = dict(reclaimed_bytes=0)
    try:
        code = main(args, output)
    except ERRORS as error:
        output['refused'] = str(error)
        code = 75
    print(json.dumps(output), file=sys.stdout if getattr(args, 'fleet_ref', None) else sys.stderr)
    sys.exit(code)
