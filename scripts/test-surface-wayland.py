"""Offscreen checks for the shipped GTK adapter (with its normal GI dependencies)."""
import contextlib, io, json, os, socket, subprocess, sys, time
from pathlib import Path
from types import SimpleNamespace

# Load the same fixed presenter, not a copy. No compositor or IPC, even in a live login.
for key in ('WAYLAND_SOCKET', 'DISPLAY', 'HYPRLAND_INSTANCE_SIGNATURE'):
    os.environ.pop(key, None)
os.environ.update(GDK_BACKEND='wayland', WAYLAND_DISPLAY='wayland-nonexistent', XDG_RUNTIME_DIR='/nonexistent')
source = (Path(__file__).resolve().parents[1] / 'lua/core/surface_wayland.lua').read_text()
player = {'__name__': 'offscreen'}
exec(source.split('return [==[\n', 1)[1].rsplit(']==]', 1)[0], player)
cairo = player['cairo']


def image(size):
    return cairo.ImageSurface(cairo.FORMAT_ARGB32, *size)


def pixel(canvas, x, y):
    canvas.flush()
    offset = canvas.get_stride() * y + x * 4
    return any(canvas.get_data()[offset:offset+4])


def circle_at(i):
    return dict(kind='circle', at=[50 + i*100, 180], radius=20)


def drive(command, changed=False):
    # Substitute only the desktop/window and frame scheduler. Run the shipped
    # GLib loop, receiver, draw callback, scene clock and expiry on real pixels.
    glib = player['GLib']
    timers, reports, paints = [], [], []
    signals = {}
    size = (640, 360)
    geometry = SimpleNamespace(x=0, y=0, width=640, height=360)
    monitor = SimpleNamespace(get_geometry=lambda: geometry, get_connector=lambda: 'test',
                              connect=signals.__setitem__)

    class Monitors(list):
        def connect(self, name, callback):
            signals[name] = callback

    class Window:
        destroyed = False

        def set_draw_func(self, draw, *args):
            self.draw, self.args = draw, args

        def queue_draw(self):
            glib.idle_add(self.paint)

        def paint(self):
            canvas = image(size)
            self.draw(self, cairo.Context(canvas), *size, *self.args)
            canvas.flush()
            end = time.monotonic_ns()
            i = len(paints)
            # A new image every time: both retained and newly appended layers
            # must be drawn. Don't count queue_draw or an empty callback.
            assert [pixel(canvas, 70 + j*100, 180) for j in range(6)] == [j <= i for j in range(6)]
            paints.append(end - self.sent)
            if changed:
                geometry.width -= 1
                signals['notify::geometry'](monitor, None)
            elif i < 5:
                packet = json.dumps([circle_at(i+1)]).encode()
                self.sent = time.monotonic_ns()
                tx.send(packet)

        def present(self):
            pass

        def destroy(self):
            self.destroyed = True

    def timeout(delay, callback):
        timers.append(delay)
        return glib.timeout_add(delay, callback)

    window = Window()
    window.sent = 0  # Return the first absolute timestamp to the spawning process.
    display = SimpleNamespace(get_monitors=lambda: Monitors([monitor]), sync=lambda: None)
    gtk = SimpleNamespace(init=lambda: None, CssProvider=lambda: SimpleNamespace(load_from_data=lambda _: None),
                          StyleContext=SimpleNamespace(add_provider_for_display=lambda *_: None))
    tx, rx = socket.socketpair(type=socket.SOCK_DGRAM)
    with tx, rx:
        player.update(Gtk=gtk, L=SimpleNamespace(is_supported=lambda: True),
                      Gdk=SimpleNamespace(Display=SimpleNamespace(get_default=lambda: display)),
                      make=lambda _: (window, window), updates=rx, emit=lambda **row: reports.append(row),
                      GLib=SimpleNamespace(MainLoop=glib.MainLoop, timeout_add=timeout,
                                           io_add_watch=glib.io_add_watch, IO_IN=glib.IO_IN,
                                           PRIORITY_DEFAULT=glib.PRIORITY_DEFAULT))
        hook = sys.excepthook
        try:
            player['run'](command)
        except SystemExit:
            if not changed or reports[-1].get('error') != 'surface_outputs_changed':
                raise AssertionError(reports)
        finally:
            sys.excepthook = hook
    assert window.destroyed and timers == [500]  # expiry only, not even a geometry poll
    assert reports[0]['state'] == 'painted'
    if changed:
        assert reports[-1]['error'] == 'surface_outputs_changed'
    else:
        assert reports[-1]['state'] == 'finished' and reports[-1]['paints'] == len(paints) == 6
        assert reports[-1]['elapsed_ms'] >= 499
    return paints


fixture = dict(action='draw', ms=500, layers=[circle_at(0)])
if sys.argv[1:] == ['--sample']:
    command = json.load(sys.stdin)
    if command != fixture:
        sys.exit('expected fixed offscreen fixture')
    print(json.dumps(drive(command)))
    sys.exit()


def benchmark(n):
    from statistics import median
    command = json.dumps(fixture).encode()
    cold, warm = [], []
    argv = [sys.executable, '-I', '-B', __file__, '--sample']
    for _ in range(n):
        start = time.monotonic_ns()
        result = subprocess.run(argv, input=command, stdout=subprocess.PIPE, check=True, timeout=5)
        first, *updates = json.loads(result.stdout)
        cold.append(first - start)
        warm.extend(updates)
    for label, samples in [('cold spawn', cold), ('warm send', warm)]:
        print(f'{label} to Cairo flush: n={len(samples)} median={median(samples)/1e6:.3f} ms '
              f'range={min(samples)/1e6:.3f}..{max(samples)/1e6:.3f} ms')


if sys.argv[1:] == ['--benchmark']:
    benchmark(10)
    sys.exit()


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
next_frame = player['next_frame']
timed = dict(ms=900, layers=[dict(ink, start=100, draw=21, end=550)])
assert [next_frame(timed, t) for t in (0, 100, 116, 121, 550)] == [100, 16, 5, 429, None]
assert next_frame(active, 899) is None

# Drive the actual receiver without opening a display.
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

benchmark(1)
drive(fixture, changed=True)
print('surface Wayland ok: delayed paint, mask, ink length, edge halo, hover remap, updates, idle, expiry, output change')
