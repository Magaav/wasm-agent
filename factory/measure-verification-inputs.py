"""F7: one offline pool slot, mixed-size synthetic payloads, no live state argument."""
import hashlib
import json
from pathlib import Path
import runpy
import select
import subprocess as sp


MIB = 1 << 20


def measure(f):
    f.call('init', '--slots', '1', '--peak', str(32 * MIB), '--floor', '1',
           '--cache-bytes', '0', '--input-bytes', str(32 * MIB))
    store = f.pool / 'inputs'
    source = f.home / 'source'
    sizes = {}

    def job(key, prefix=''):
        check = f'echo "{key}  $WA_VERIFICATION_INPUT" | sha256sum -c --status'
        return ['run', '--input', source, '--input-sha256', key, *f.job(prefix + check)[1:]]

    def snapshot(keys):
        f.assertEqual({p.name for p in store.iterdir()}, set(keys))
        allocated = sum(p.stat().st_blocks * 512 for p in store.iterdir())
        return allocated

    def sample(phase, stats, keys, io, allocated=None):
        if allocated is None:
            allocated = snapshot(keys)
        f.assertEqual(stats['retained_bytes'], allocated)
        f.assertLessEqual(allocated, stats['cap_bytes'])
        counters = {k: stats[k] for k in ('source_bytes', 'written_bytes', 'verified_bytes')}
        f.assertEqual(tuple(counters.values()), io)
        print(json.dumps(dict(phase=phase, payload_bytes=sum(sizes[k] for k in keys),
                              allocated_bytes=allocated, **counters)))

    for n in (8 * MIB + 17, 3 * MIB + 91, 12 * MIB + 5):
        payload = hashlib.shake_256(str(n).encode()).digest(n)
        key = hashlib.sha256(payload).hexdigest()
        sizes[key] = n
        source.write_bytes(payload)
        stats = f.call(*job(key))['admission']['inputs']
        sample('cold', stats, sizes, (n, n, 0))
        source.unlink()

    pinned, idle, active = sizes
    (f.state / 'clean').mkdir()
    (f.state / 'clean/pins').write_text(str(store / pinned) + '\n')
    cfg = f.pool / 'config.json'

    def floor(value):
        # Change only the synthetic floor, preserving the pool's updated blob index.
        cfg.write_text(json.dumps(dict(json.loads(cfg.read_text()), floor=value)))

    # Hold the single worker until pressure GC finishes, then verify the leased bytes.
    with sp.Popen(f.cli + job(active, 'echo ready; read release; '), env=f.env,
                  stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.PIPE, text=True) as child:
        try:
            f.assertTrue(select.select([child.stdout], [], [], 10)[0], 'worker not ready')
            f.assertEqual(child.stdout.readline().strip(), 'ready')
            warm = snapshot(sizes)
            floor(10**18)
            gc = f.call('reconcile', '--apply')['inputs']
            f.assertEqual(gc['protected'], {pinned: 'pinned', active: 'leased'})
            f.assertEqual(gc['candidates'], [idle])
            held = snapshot([pinned, active])
        finally:
            _, err = child.communicate('release\n', timeout=10)
            f.assertEqual(child.returncode, 0, err)
    result = json.loads(err.splitlines()[-1])
    sample('warm', result['admission']['inputs'], sizes, (0, 0, sizes[active]), warm)
    sample('pressure', gc, [pinned, active], (0, 0, 0), held)
    sample('released', result['inputs'], [pinned], (0, 0, 0))
    floor(1)
    post = f.call(*job(pinned))['admission']['inputs']
    sample('post-GC', post, [pinned], (0, 0, sizes[pinned]))


if __name__ == '__main__':
    fixture = runpy.run_path(str(Path(__file__).with_name('test-verification-pool.py')))['Fixture']()
    try:
        fixture.setUp()
        measure(fixture)
    finally:
        fixture.doCleanups()
