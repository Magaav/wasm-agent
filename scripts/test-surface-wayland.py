"""Offscreen checks for the shipped GTK adapter (with its normal GI dependencies)."""
import contextlib, io, json, os, socket
from pathlib import Path

# Load the same fixed presenter, not a copy. No compositor or IPC, even in a live login.
os.environ.update(GDK_BACKEND='wayland', WAYLAND_DISPLAY='wayland-nonexistent', XDG_RUNTIME_DIR='/nonexistent')
source = (Path(__file__).resolve().parents[1] / 'lua/core/surface_wayland.lua').read_text()
player = {'__name__': 'offscreen'}
exec(source.split('return [==[\n', 1)[1].rsplit(']==]', 1)[0], player)
cairo = player['cairo']

# Use a private abstract socket. Never contend for the user's real overlay.
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as held:
    held.bind('')
    addr = held.getsockname()
    assert player['reserve']('inspect', addr) is None
    with contextlib.redirect_stdout(io.StringIO()) as reply:
        try:
            player['reserve']('draw', addr)
        except SystemExit as stopped:
            assert stopped.code == 1
        else:
            raise AssertionError('overlapping draws must not be admitted')
    denied = json.loads(reply.getvalue())
    assert denied['error'] == 'surface_busy' and denied['effect'] == 'none'
with player['reserve']('draw', addr):
    pass
with contextlib.redirect_stdout(io.StringIO()) as reply:
    try:
        player['fail']('callback_failed')
    except SystemExit:
        pass
assert 'effect' not in json.loads(reply.getvalue())


def image(size):
    return cairo.ImageSurface(cairo.FORMAT_ARGB32, *size)


def pixel(canvas, x, y):
    canvas.flush()
    offset = canvas.get_stride() * y + x * 4
    return any(canvas.get_data()[offset:offset+4])


def frame(layers, ms):
    canvas = image((400, 300))
    visible = player['scene'](cairo.Context(canvas), (400, 300), {'view': [800, 600], 'layers': layers}, ms)
    return visible, canvas


spot = dict(kind='spot', at=[300, 250], radius=50, start=120, end=600)
assert not frame([spot], 119)[0] and not frame([spot], 600)[0]
visible, mask = frame([spot], 120)
assert visible and pixel(mask, 15, 15) and not pixel(mask, 150, 125)
ink = dict(kind='ink', points=[[100, 300], [110, 300], [700, 300]], draw=500)
assert not frame([ink], 0)[0]
_, stroke = frame([ink], 250)
assert pixel(stroke, 175, 150) and not pixel(stroke, 250, 150)
assert pixel(frame([ink], 500)[1], 250, 150)
# Same scene, original clock. Check atomic rejection and cumulative capacity.
append = player['append_circles']
size = (400, 300)
active = dict(action='draw', view=[800,600], ms=900, layers=[ink])
circle = dict(kind='circle', at=[600,400], radius=40)
for bad in [None, [], [circle]*64, [circle, None], [dict(circle, kind='spot')],
            [dict(circle, ms=9000)], [dict(circle, command='no')],
            [dict(circle, at=[801,0])], [dict(circle, at=[False,1])],
            [dict(circle, radius=float('nan'))], [dict(circle, radius=801)]]:
    assert not append(active, size, 600, bad)
    assert active['layers'] == [ink]
assert not append(dict(active, action='halo'), size, 600, [circle])
assert not append(dict(action='draw', layers=[ink]), size, 600, [circle])
assert not append(active, size, 900, [circle])
assert append(active, size, 600, [circle])
circle['at'][0] = 0
for t in (599, 600, 899, 900):
    canvas = image(size)
    player['scene'](cairo.Context(canvas), size, active, t)
    assert pixel(canvas, 250, 150) == (t < 900)
    assert pixel(canvas, 320, 200) == (600 <= t < 900)
assert append(active, size, 899, [circle]*62)
assert not append(active, size, 899, [circle])
assert len(active['layers']) == 64

for x, y in [(0, 0), (1599, 899), (400, 230)]:
    left, top, u, v = player['placement'](x, y, 1600, 900)
    assert left + u == x and top + v == y and 0 <= left <= 1524 and 0 <= top <= 824
ring = image((76, 76))
player['halo'](cairo.Context(ring), dict(point=(0, 0, 38, 38), hot=-1))
assert pixel(ring, 58, 38) and not pixel(ring, 38, 38)
for left in [12, 200]:
    items, calls = player['regions'](1600, 900, [('chromium', left, 38, 1176, 625, True)], True)
    index = player['hit'](items, left+95, 101)
    assert index >= 0 and items[index][4] == 'Reload'
    if left == 200:
        assert player['hit'](items, 107, 101) == -1
    player['paint'](cairo.Context(image((1600, 900))), dict(map=(items, calls), hot=index, size=(1600, 900)))
assert not player['regions'](1600, 900, [], False)[0]
print('surface Wayland ok: delayed paint, mask, ink length, edge halo, hover remap')

# Drive the actual receiver without opening a display.
from types import SimpleNamespace
tx,rx=socket.socketpair(type=socket.SOCK_DGRAM)
with tx,rx:
    scene=dict(action='draw',layers=[])
    redraw=[]
    v=dict(size=(80,80),canvas=SimpleNamespace(queue_draw=lambda:redraw.append(True)))
    watch=player['watch_circles'](rx,scene,v,lambda:123)
    circle=dict(kind='circle',at=[10,20],radius=3)
    tx.send(json.dumps([circle]).encode())
    player['GLib'].MainContext.default().iteration(False)
    assert redraw==[True] and scene['layers']==[dict(circle,start=123)]
    player['GLib'].source_remove(watch)
