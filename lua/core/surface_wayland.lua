-- Trusted GTK4 adapter, packaged in the Lua tree. Scene data is stdin, never source.
return [==[
# One process owns one overlay. Only the validated JSON document arrives on stdin.
import errno, json, math, os, socket, sys, time
from pathlib import Path

now = time.monotonic
boot = now()

def emit(**fields):
    print(json.dumps(fields), flush=True)

def fail(error,**fields):
    emit(error=f'surface_{error}',**fields)
    sys.exit(1)

def refuse(error,**fields):
    # Only before presenting a window: the desktop was never changed.
    fail(error,effect='none',**fields)

def reserve(action,address):
    if action=='inspect':
        return None
    lock=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM)
    try:
        lock.bind(address)
    except OSError as exc:
        lock.close()
        if exc.errno==errno.EADDRINUSE:
            refuse('busy',detail='One overlay is already active. Wait for expiry or cancel your own previous Surface op.')
        refuse('lock_unavailable')
    return lock

if not os.getenv('WAYLAND_DISPLAY'):
    refuse('no_wayland_display')
if __name__=='__main__':
    # Refuse overlap before importing GTK or querying the compositor. Keep the
    # socket through cleanup; process exit releases it even on cancellation.
    updates=None
    if 'WA_SURFACE_FD' in os.environ:
        updates=socket.socket(fileno=int(os.environ.pop('WA_SURFACE_FD')))
        updates.set_inheritable(False)
    request=json.load(sys.stdin)
    lock=reserve(request['action'],'\0wa-surface-'+str(os.getuid()))
try:
    import gi, cairo
    gi.require_foreign('cairo')
    gi.require_version('Gtk4LayerShell', '1.0')
    gi.require_version('Gtk', '4.0')
    from gi.repository import Gtk4LayerShell as L, Gtk, Gdk, GLib
except (ImportError, ValueError, OSError):
    refuse('needs_gtk4_layer_shell_gi_cairo')

signature = os.getenv('HYPRLAND_INSTANCE_SIGNATURE')

def ipc(key):
    if key not in ('monitors','clients','cursorpos','layers'):
        raise ValueError('read-only IPC')
    base = Path(os.environ['XDG_RUNTIME_DIR']) / 'hypr' / signature
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(.16)
        s.connect(str(base / '.socket.sock'))
        s.sendall(('j/' + key).encode())
        with s.makefile('rb') as stream:
            return json.loads(stream.read(4194304))

# Layout-specific estimates only, never accessibility or page data.
M = (0.22, 1, 0.82)
B = (0.35, 0.76, 1)
F = (1, 0.79, 0.28)
S = (0.64, 0.69, 0.78)
D = (0.028, 0.052, 0.1)

def regions(w, h, windows, bar):
    out = []
    calls = []

    def add(x, y, a, b, t, col=M):
        if 0 <= x <= w - a and 0 <= y <= h - b and (min(a, b) > 1):
            out.append((x, y, a, b, t, col))

    def point(x, y, u, v, t, c=M):
        if 48 <= x <= w - 48 and 18 <= y <= h - 18 and (0 <= u < w) and (0 <= v < h):
            calls.append((x, y, u, v, t, c))
    if bar and w >= 950:
        add(10, 2, 22, 22, 'Menu   /   right click: terminal')
        for i in range(5):
            add(36 + 21 * i, 3, 18, 20, 'Workspace   /   wheel to cycle')
        add(w / 2 - 77, 2, 153, 22, 'Calendar   /   right click: format')
        add(w / 2 + 82, 2, 19, 22, 'Status widget', S)
        add(w / 2 + 103, 2, 19, 22, 'Updates')
        add(w - 282, 2, 21, 22, 'Expand tray')
        add(w - 256, 2, 193, 22, 'System meters', S)
        add(w - 60, 2, 23, 22, 'Network')
        add(w - 33, 2, 23, 22, 'Battery')
        if not any((a[0] == 'chromium' and a[2] < 120 for a in windows)):
            for x, y, u, t in [(53, 76, 21, 'Menu'), (186, 68, 88, 'Workspaces'), (w / 2 - 62, 65, w / 2, 'Calendar'), (w / 2 + 119, 81, w / 2 + 113, 'Updates'), (w - 263, 66, w - 272, 'Tray'), (w - 155, 79, w - 49, 'Network'), (w - 52, 104, w - 21, 'Power')]:
                point(x, y, u, 28, t)
    for cls, x, y, a, b, active in windows:
        if cls == 'foot' and a > 260 and (b > 180):
            add(x + 4, y + 4, a - 8, b - 8, 'Active terminal   /   scroll' if active else 'Terminal   /   click to focus', B)
            add(x + a - 29, y + 16, 16, b - 110, 'Transcript scroll area', B)
            point(x + a - 100, y + min(202, b * 0.4), x + a - 31, y + min(162, b * 0.3), 'Scroll', B)
        if cls == 'chromium' and a >= 790 and (b >= 225):
            for X, Y, t in [(20, 20, 'Tab search'), (a - 170, 20, 'Close tab'), (a - 20, 20, 'Close window'), (23, 63, 'Back'), (59, 63, 'Forward'), (95, 63, 'Reload'), (138, 63, 'Site controls'), (a - 274, 63, 'Ask'), (a - 231, 63, 'Install'), (a - 199, 63, 'Bookmark'), (a - 149, 63, 'Extensions'), (a - 95, 63, 'Media'), (a - 59, 63, 'Profile'), (a - 23, 63, 'Browser menu')]:
                if Y == 20 and X == a - 170 and (a != 1176):
                    continue
                add(x + X - 14, y + Y - 14, 28, 28, t, S if t == 'Forward' else M)
            if a == 1176:
                add(x + 993, y + 7, 26, 26, 'New tab')
            add(x + 156, y + 46, a - 453, 33, 'Address and search   /   Ctrl + L', B)
            for X, Y, U, T in [(52, 133, 23, 'Back'), (102, 172, 95, 'Reload'), (212, 128, 138, 'Site controls'), (a * 0.39, 138, a * 0.39, 'Address / search'), (a - 284, 132, a - 199, 'Bookmark'), (a - 170, 176, a - 149, 'Extensions'), (a - 97, 127, a - 59, 'Profile'), (a - 52, 177, a - 23, 'Menu')]:
                point(x + X, y + Y, x + U, y + 82, T, B if T == 'Address / search' else M)
    return (out, calls)

def hit(items, x, y):
    return next((i for i, (l, t, w, h, *_) in reversed(list(enumerate(items))) if l <= x < l + w and t <= y < t + h), -1)

def rect(c, x, y, w, h, r):
    r = min(r, w / 2, h / 2)
    c.new_path()
    for a, b, k in [(x + w - r, y + r, -1), (x + w - r, y + h - r, 0), (x + r, y + h - r, 1), (x + r, y + r, 2)]:
        c.arc(a, b, r, math.pi * k / 2, math.pi * (k + 1) / 2)
    c.close_path()

def stroke(c, color, width):
    c.set_source_rgba(*D, 0.88)
    c.set_line_width(width + 2.3)
    c.stroke_preserve()
    c.set_source_rgb(*color)
    c.set_line_width(width)
    c.stroke()

def label(c, x, y, text, col, big=False):
    c.select_font_face('Liberation Sans', 0, 1)
    c.set_font_size(15 if big else 13)
    w = round(c.text_extents(text).x_advance) + 24
    rect(c, x - w / 2, y - 14, w, 28, 9)
    c.set_source_rgba(*D, 0.97)
    c.fill_preserve()
    c.set_line_width(1.5)
    c.set_source_rgb(*col)
    c.stroke()
    c.move_to(x - w / 2 + 12, y + 5)
    c.show_text(text)

def paint(c, v):
    items, calls = v['map']
    hot = v['hot']
    w, h = v['size']
    c.set_line_join(1)
    c.set_line_cap(1)
    for i, (x, y, a, b, title, col) in enumerate(items):
        rect(c, x, y, a, b, 7)
        if i == hot and b < 100:
            c.set_source_rgba(*F, 0.18)
            c.fill_preserve()
        stroke(c, F if i == hot else col, 2.5 if i == hot else 1.55)
    for x, y, u, z, t, col in calls:
        c.move_to(x, y)
        c.curve_to(x, (y + z) / 2, u, (y + z) / 2, u, z)
        c.move_to(u - 4, z + 6)
        c.line_to(u, z)
        c.line_to(u + 4, z + 6)
        stroke(c, col, 1.8)
        label(c, x, y, t, col)
    label(c, w / 2, h - 112, 'ESTIMATE   /   ' + items[hot][4] if hot >= 0 else 'ESTIMATE   /   Hover a control', F, True)
    for off, t, col in [(-125, 'Button', M), (-14, 'Input / scroll', B), (121, 'Status / idle', S)]:
        label(c, w / 2 + off, h - 76, t, col)

def snapshot():
    ms = ipc('monitors')
    clients = ipc('clients')
    layers = ipc('layers')
    result = {}
    for m in ms:
        if not m['dpmsStatus']:
            continue
        name = m['name']
        w, h = [round(m[k] / m['scale']) for k in ('width', 'height')]
        if m['transform'] % 2:
            w, h = (h, w)
        x, y = (m['x'], m['y'])
        workspace = m['activeWorkspace']['id']
        bar = any((l['namespace'] == 'omarchy-bar' and l['h'] == 26 for level in layers[name]['levels'].values() for l in level))
        wins = [v for v in clients if v['workspace']['id'] == workspace and v['mapped'] and (not v['hidden'])]
        if (m.get('specialWorkspace') or {}).get('id', 0):
            wins = []
        if any(v['fullscreen'] for v in wins):
            wins = []
            bar = False
        if any((v['floating'] for v in wins)):
            wins = []
        win = sorted(((v['class'], v['at'][0] - x, v['at'][1] - y, *v['size'], v['focusHistoryID'] == 0) for v in wins if v['class'] in ('foot', 'chromium')))
        result[name] = ((x, y), (w, h), workspace, win, bar)
    return result

def path(c, points, fraction, arrow):
    segments = [(a,b,math.dist(a,b)) for a,b in zip(points,points[1:]) if a!=b]
    budget = fraction * sum(n for _,_,n in segments)
    c.move_to(*points[0])
    for (x,y),(u,v),n in segments:
        f = min(1,budget/n)
        tip = (x+(u-x)*f,y+(v-y)*f)
        c.line_to(*tip)
        budget -= n
        if budget <= 0:
            break
    if arrow:
        angle = math.atan2(v-y,u-x)
        for theta in (angle-.54,angle+.54):
            c.move_to(*tip)
            c.rel_line_to(-16*math.cos(theta),-16*math.sin(theta))

# Scene, size and elapsed come from the active presenter, never the update.
# Accepted appends are eligible on the next paint until the original expiry.
def append_circles(a, size, elapsed, layers):
    duration = a.get('ms',8000)
    if a.get('action') != 'draw' or not 0 <= elapsed < duration:
        return False
    if type(layers) is not list or not 1 <= len(layers) <= 64-len(a['layers']):
        return False
    w,h = a.get('view',size)
    def number(n, low, high):
        return type(n) in (int,float) and low <= n <= high

    pending = []
    for layer in layers:
        if type(layer) is not dict or layer.keys() != {'kind','at','radius'}:
            return False
        at = layer['at']
        if layer['kind'] != 'circle' or type(at) is not list or len(at) != 2:
            return False
        if not number(at[0],0,min(w,16384)) or not number(at[1],0,min(h,16384)):
            return False
        if not number(layer['radius'],1,min(max(w,h),16384)):
            return False
        pending.append(dict(kind='circle', at=at.copy(), radius=layer['radius'], start=elapsed))
    a['layers'].extend(pending)
    return True

def scene(c, size, a, elapsed, mesh=None):
    w,h = a.get('view',size)
    c.scale(size[0]/w,size[1]/h)
    c.set_line_join(cairo.LINE_JOIN_ROUND)
    c.set_line_cap(cairo.LINE_CAP_ROUND)
    visible = False
    for layer in sorted(a['layers'],key=lambda l:l['kind']!='spot'):
        start = layer.get('start',0)
        if not start <= elapsed < layer.get('end',a.get('ms',8000)):
            continue
        if 'draw' in layer and elapsed == start:
            continue
        visible = True
        kind = layer['kind']
        x,y = layer.get('at',(0,0))
        rgb = bytes.fromhex(layer.get('color','#ffe197')[1:])
        color = tuple(n/255 for n in rgb)
        if kind=='mesh':
            tile = mesh.frame(elapsed-start)
            r = layer['radius']
            c.save()
            c.translate(x-r,y-r)
            c.scale(2*r/tile.get_width(),2*r/tile.get_height())
            c.set_source_surface(tile)
            c.paint()
            c.restore()
            continue
        if kind=='label':
            label(c,x,y,layer['text'],color,True)
            continue
        if kind=='spot':
            c.save()
            c.set_fill_rule(cairo.FILL_RULE_EVEN_ODD)
            c.rectangle(0,0,w,h)
            c.new_sub_path()
            c.arc(x,y,layer['radius'],0,math.tau)
            c.set_source_rgba(*D,layer.get('dim',.34))
            c.fill()
            c.restore()
        if kind in ('spot','circle'):
            c.arc(x,y,layer['radius'],0,math.tau)
        elif kind=='box':
            u,v=layer['to']
            rect(c,min(x,u),min(y,v),abs(u-x),abs(v-y),7)
        else:
            f=min(1,(elapsed-start)/layer['draw']) if 'draw' in layer else 1
            path(c,layer['points'] if kind=='ink' else (layer['at'],layer['to']),f,kind=='arrow')
        stroke(c,color,layer.get('width',3.5))
    return visible

def make(mon, size=None):
    win=Gtk.Window(decorated=False,focusable=False)
    L.init_for_window(win)
    L.set_namespace(win,'wa-surface-halo' if size else 'wa-surface')
    L.set_monitor(win,mon)
    L.set_layer(win,L.Layer.OVERLAY)
    L.set_exclusive_zone(win,-1)
    L.set_keyboard_mode(win,L.KeyboardMode.NONE)
    for edge in (L.Edge.LEFT,L.Edge.TOP) if size else (L.Edge.LEFT,L.Edge.TOP,L.Edge.BOTTOM,L.Edge.RIGHT):
        L.set_anchor(win,edge,True)
    if size:
        win.set_default_size(size,size)
    def empty(w):
        w.get_surface().set_input_region(cairo.Region())
    win.connect('realize',empty)
    win.connect('map',empty)
    area=Gtk.DrawingArea(can_target=False)
    win.set_child(area)
    return win,area

def rebuild(v,desc):
    origin,size,_,windows,bar=desc
    v.update(desc=desc,origin=origin,size=size,map=regions(*size,windows,bar),hot=-1)
    v['canvas'].queue_draw()

def placement(x,y,w,h):
    left=max(0,min(x-38,w-76))
    top=max(0,min(y-38,h-76))
    return left,top,x-left,y-top

def halo(c,v):
    x,y=v['point'][2:]
    c.arc(x,y,20,0,math.tau)
    stroke(c,F if v['hot']>=0 else M,3)
    for i in range(4):
        a=i*math.pi/2
        c.move_to(x+25*math.cos(a),y+25*math.sin(a))
        c.line_to(x+30*math.cos(a),y+30*math.sin(a))
        stroke(c,M,2)

def outputs(display):
    return {m.get_connector():m for m in display.get_monitors() if m.get_connector()}

def geometry(m):
    g=m.get_geometry()
    return ((g.x,g.y),(g.width,g.height))

def next_frame(a,t,mesh=None):
    # Expiry has its own timer. Only active reveals or spins need frames.
    duration=a.get('ms',8000)
    wake=duration
    for layer in a['layers']:
        start=layer.get('start',0)
        end=layer.get('end',duration)
        if t<start:
            wake=min(wake,start)
        elif t<end:
            wake=min(wake,end)
            if layer['kind']=='mesh':
                finish,step=start+mesh.spin,33
            else:
                finish,step=start+layer.get('draw',0),16
            if t<finish:
                wake=min(wake,t+step,finish)
    return wake-t if wake<duration else None

def watch_circles(updates,a,v,clock):
    def receive(fd, condition):
        if condition != GLib.IO_IN:
            return False
        layers=json.loads(updates.recv(8192))
        if append_circles(a,v['size'],clock(),layers):
            v['canvas'].queue_draw()
        return True
    updates.setblocking(False)
    return GLib.io_add_watch(updates.fileno(),GLib.PRIORITY_DEFAULT,GLib.IO_IN,receive)

def run(a):
    Gtk.init()
    display=Gdk.Display.get_default()
    if not display or not L.is_supported():
        refuse('layer_shell_unavailable')
    monitors=outputs(display)
    if not monitors:
        refuse('no_output')
    geom={n:geometry(m) for n,m in monitors.items()}
    focus=next(iter(monitors)) if len(monitors)==1 else None
    if signature:
        focus=next((m['name'] for m in ipc('monitors')
                    if m['focused'] and m['name'] in monitors),focus)
    action=a['action']
    if action=='inspect':
        emit(state='inspected',outputs=geom,default_monitor=focus,draw=True,halo=bool(signature),targets=bool(signature))
        return
    if action=='draw':
        name=a.get('monitor',focus)
        if name not in monitors:
            refuse('unknown_monitor' if name else 'monitor_required')
        monitors={name:monitors[name]}
        if 'view' not in a:
            w,h=geom[name][1]
            for item in a['layers']:
                pts=item.get('points',[])+[item[k] for k in ('at','to') if k in item]
                if any(x>w or y>h for x,y in pts):
                    refuse('outside_monitor')
    elif not signature:
        refuse('needs_hyprland')
    css=Gtk.CssProvider()
    css.load_from_data(b'window {background:transparent;border:none;box-shadow:none;}')
    Gtk.StyleContext.add_provider_for_display(display,css,800)
    loop=GLib.MainLoop()
    views={}
    stats=dict(paints=0,samples=0,moves=0,hovers=0,layouts=0,updates=0)
    duration=a.get('ms',8000)
    targets=action=='targets'
    data=snapshot() if targets else {}
    if targets and data.keys()!=monitors.keys():
        refuse('output_mismatch')

    mesh=None
    if action=='draw':
        layer=next((l for l in a['layers'] if l['kind']=='mesh'),None)
        if layer:
            settings=Gtk.Settings.get_default()
            mesh=Mesh(layer,settings and settings.get_property('gtk-enable-animations'))

    def count():
        return {n:len(v['map'][0]) for n,v in views.items()}

    def draw(area,c,w,h,v,small):
        if small:
            if not v['point']:
                return
            halo(c,v)
        elif targets:
            if not v['map'][0]:
                return
            paint(c,v)
        else:
            if not scene(c,(w,h),a,round((now()-start)*1000),mesh):
                return
            if mesh and mesh.device:
                stats['mesh_adapter']=mesh.device.adapter
        stats['paints']+=1
        if 'first_ms' not in stats:
            stats['first_ms']=round((now()-boot)*1000)
            emit(state='painted',first_ms=stats['first_ms'],action=action,monitors=list(views),ms=duration,
                 **({'mesh_adapter':stats['mesh_adapter']} if 'mesh_adapter' in stats else {}),
                 **({'regions':count(),'estimated':True} if targets else {}))

    for n,mon in monitors.items():
        v=views[n]=dict(origin=geom[n][0],size=geom[n][1],point=None,map=([],[]),hot=-1)
        if action!='halo':
            v['main'],v['canvas']=make(mon)
            v['canvas'].set_draw_func(draw,v,False)
            if targets:
                rebuild(v,data[n])
        if action!='draw':
            v['dot'],v['ring']=make(mon,76)
            v['ring'].set_draw_func(draw,v,True)
    if targets and not any(count().values()):
        refuse('no_known_targets')

    last=None
    def cursor():
        nonlocal last
        p=ipc('cursorpos')
        xy=p['x'],p['y']
        stats['samples']+=1
        if xy==last:
            return True
        stats['moves']+=int(last is not None)
        last=xy
        for v in views.values():
            x,y=xy[0]-v['origin'][0],xy[1]-v['origin'][1]
            w,h=v['size']
            dot=v['dot']
            inside=0<=x<w and 0<=y<h
            k=hit(v['map'][0],x,y) if inside else -1
            changed=k!=v['hot']
            if changed:
                v['hot']=k
                v['canvas'].queue_draw()
                stats['hovers']+=int(k>=0)
            if not inside or (targets and not v['map'][0]):
                dot.set_visible(False)
                v['point']=None
                continue
            old=v['point']
            v['point']=placement(x,y,w,h)
            L.set_margin(dot,L.Edge.LEFT,v['point'][0])
            L.set_margin(dot,L.Edge.TOP,v['point'][1])
            if not old or old[2:]!=v['point'][2:] or changed:
                v['ring'].queue_draw()
            if not dot.get_visible():
                dot.present()
        return True

    def output_changed(*_):
        stats['error']='surface_outputs_changed'
        loop.quit()
        return False

    def refresh(*_):
        nonlocal last
        if {n:geometry(m) for n,m in outputs(display).items()}!=geom:
            return output_changed()
        if targets:
            new=snapshot()
            stats['layouts']+=1
            if new.keys()!=views.keys():
                stats['error']='surface_outputs_changed'
                loop.quit()
                return False
            for n,v in views.items():
                if v['desc']!=new[n]:
                    rebuild(v,new[n])
                    stats['updates']+=1
                    last=None
        return True

    def animate():
        t=int((now()-start)*1000)
        if t<duration:
            views[name]['canvas'].queue_draw()
            delay=next_frame(a,t,mesh)
            if delay is not None:
                GLib.timeout_add(delay,animate)
        return False

    def callback_failed(*_):
        stats['error']='surface_callback_failed'
        loop.quit()
    sys.excepthook=callback_failed
    if action=='draw':
        # No polling when static. Watch every output, not just the draw target;
        # even a replacement with identical geometry invalidates the binding.
        model=display.get_monitors()
        model.connect('items-changed',output_changed)
        for mon in model:
            mon.connect('invalidate',output_changed)
            mon.connect('notify::connector',refresh)
            mon.connect('notify::geometry',refresh)
    start=now()
    try:
        for v in views.values():
            if 'main' in v:
                v['main'].present()
        if action=='draw':
            if updates is not None:
                watch_circles(updates,a,views[name],lambda:round((now()-start)*1000))
            animate()
        else:
            cursor()
            GLib.timeout_add(16,cursor)
            GLib.timeout_add(240,refresh)
        GLib.timeout_add(duration,loop.quit)
        if 'error' not in stats:
            loop.run()
    finally:
        if mesh:
            mesh.close()
        for v in views.values():
            for child in ('dot','main'):
                if child in v:
                    v[child].destroy()
        display.sync()
    if 'error' in stats:
        fail(stats['error'].removeprefix('surface_'))
    if not stats['paints']:
        fail('no_paint')
    stats['elapsed_ms']=round((now()-start)*1000)
    emit(state='finished',**stats)

if __name__=='__main__':
    try:
        run(request)
    except Exception:
        fail('desktop_unavailable')
]==]
