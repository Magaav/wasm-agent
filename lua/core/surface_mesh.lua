-- Shared offscreen renderer. Fixed prefix of the pinned presenter for mesh draws only.
return [==[
import math, sys

TILE = 192
FOCAL = 2.15


def crystal(turn):
    # Two staggered rings, offset crown and keel. All vertices stay inside
    # the unit sphere: at the closest camera the entire mesh is in-frustum.
    cosine, sine = math.cos(turn), math.sin(turn)

    def rotate(x, y, z):
        x, z = cosine*x + sine*z, cosine*z - sine*x
        return x, .96*y - .28*z, .28*y + .96*z

    def ring(i, y, radius):
        a = math.tau * i / 6
        return rotate(radius * math.cos(a), y, radius * math.sin(a))

    top, bottom = rotate(.12, .96, 0), rotate(-.18, -.91, .1)
    for i in range(6):
        a, b = (ring(j, .3, .58) for j in (i, i+1))
        c, d = (ring(j, -.18, .78) for j in (i+.5, i+1.5))
        yield top, b, a
        yield a, b, c
        yield b, d, c
        yield c, d, bottom


def facets(layer, turn):
    tint = bytes.fromhex(layer.get('color', '#70f6d7')[1:])
    angle = math.radians(layer.get('light', -40))
    light = (.8 * math.sin(angle), .6, .8 * math.cos(angle))
    for a, b, c in crystal(turn):
        x, y, z = (p-q for p, q in zip(b, a))
        u, v, w = (p-q for p, q in zip(c, a))
        normal = (y*w-z*v, z*u-x*w, x*v-y*u)
        diffuse = sum(n*l for n, l in zip(normal, light)) / math.hypot(*normal)
        shade = .22 + .78 * max(0, diffuse)
        yield (a, b, c), bytes(round(channel*shade) for channel in tint)


class CpuTile:
    # Same perspective and flat-lit triangles as GL. Interpolate reciprocal
    # eye distance in screen space, not average face depth or submission order.
    adapter = 'cpu'

    def render(self, faces, camera):
        pixels = bytearray(TILE*TILE*4)
        depth = [0.] * (TILE*TILE)

        def project(x, y, z):
            q = 1 / (camera-z)
            return (1+FOCAL*x*q)*TILE/2, (1-FOCAL*y*q)*TILE/2, q

        def bound(value):
            return max(0, min(TILE, math.ceil(value-.5)))

        for triangle, rgb in faces:
            points = [project(*p) for p in triangle]
            edges = list(zip(points, points[1:]+points[:1]))
            ys = [p[1] for p in points]
            rgba = rgb + b'\xff'
            for row in range(bound(min(ys)), bound(max(ys))):
                y = row+.5
                spans = []
                for (x0,y0,q0), (x1,y1,q1) in edges:
                    if min(y0,y1) <= y < max(y0,y1):
                        t = (y-y0)/(y1-y0)
                        spans.append((x0+t*(x1-x0), q0+t*(q1-q0)))
                (left, q_left), (right, q_right) = sorted(spans)
                if right <= left:
                    continue
                slope = (q_right-q_left)/(right-left)
                for col in range(bound(left), bound(right)):
                    i = row*TILE+col
                    q = q_left + (col+.5-left)*slope
                    if q > depth[i]:
                        depth[i] = q
                        pixels[i*4:i*4+4] = rgba
        return pixels

    def close(self):
        pass


class GLTile:
    # Surfaceless EGL, a private RGBA8/depth pbuffer and the OpenGL
    # compatibility pipeline. No default display, external shaders or assets.
    # Typed ABI even for pointers: no implicit ctypes int truncation.
    display = context = surface = None

    def __init__(self):
        import ctypes as ct
        ptr, integer, uint = ct.c_void_p, ct.c_int, ct.c_uint
        self.egl = egl = ct.CDLL('libEGL.so.1')
        self.gl = gl = ct.CDLL('libGL.so.1')

        def bind(lib, name, result, *args):
            fn = getattr(lib, name)
            fn.restype, fn.argtypes = result, args

        bind(egl, 'eglGetCurrentContext', ptr)
        bind(egl, 'eglQueryAPI', uint)
        bind(egl, 'eglBindAPI', uint, uint)
        bind(egl, 'eglGetPlatformDisplay', ptr, uint, ptr, ptr)
        bind(egl, 'eglInitialize', uint, ptr, ptr, ptr)
        bind(egl, 'eglChooseConfig', uint, ptr, ptr, ptr, integer, ptr)
        bind(egl, 'eglCreatePbufferSurface', ptr, ptr, ptr, ptr)
        bind(egl, 'eglCreateContext', ptr, ptr, ptr, ptr, ptr)
        bind(egl, 'eglMakeCurrent', uint, ptr, ptr, ptr, ptr)
        bind(egl, 'eglDestroyContext', uint, ptr, ptr)
        bind(egl, 'eglDestroySurface', uint, ptr, ptr)
        bind(egl, 'eglTerminate', uint, ptr)
        bind(gl, 'glGetString', ct.c_char_p, uint)
        bind(gl, 'glGetError', uint)
        bind(gl, 'glEnable', None, uint)
        bind(gl, 'glClear', None, uint)
        bind(gl, 'glMatrixMode', None, uint)
        bind(gl, 'glFrustum', None, *([ct.c_double]*6))
        bind(gl, 'glBegin', None, uint)
        bind(gl, 'glColor3ub', None, *([ct.c_ubyte]*3))
        bind(gl, 'glVertex3f', None, *([ct.c_float]*3))
        bind(gl, 'glEnd', None)
        bind(gl, 'glReadPixels', None, integer, integer, integer, integer, uint, uint, ptr)
        self.pixels = (ct.c_ubyte * (TILE*TILE*4))()
        config, count = ptr(), integer()

        def attrs(*args):
            return (integer * (len(args)+1))(*args, 0x3038)  # EGL_NONE

        if egl.eglGetCurrentContext():
            raise RuntimeError('context in use')
        api = egl.eglQueryAPI()
        try:
            display = egl.eglGetPlatformDisplay(0x31DD, None, None)  # SURFACELESS_MESA
            if not display or not egl.eglInitialize(display, None, None):
                raise RuntimeError('display')
            self.display = display
            # PBUFFER_BIT, OPENGL_BIT, red/green/blue/alpha, depth, no MSAA.
            spec = attrs(0x3033, 1, 0x3040, 8, 0x3024, 8, 0x3023, 8, 0x3022, 8,
                         0x3021, 8, 0x3025, 16, 0x3032, 0)
            if not egl.eglBindAPI(0x30A2) or not egl.eglChooseConfig(
                    display, spec, ct.byref(config), 1, ct.byref(count)) or not count.value:
                raise RuntimeError('config')
            size = attrs(0x3057, TILE, 0x3056, TILE)
            self.surface = egl.eglCreatePbufferSurface(display, config, size)
            self.context = egl.eglCreateContext(display, config, None, None)
            if not self.surface or not self.context:
                raise RuntimeError('pbuffer')
            self.bind()
            try:
                self.renderer = (gl.glGetString(0x1F01) or b'').decode(errors='replace')
                software = ('llvmpipe', 'softpipe', 'swrast', 'swiftshader', 'software')
                # An unknown driver is not evidence of hardware acceleration.
                self.adapter = 'gl-software' if any(s in self.renderer.lower() for s in software) else 'gl'
                gl.glEnable(0x0B71)  # DEPTH_TEST, default LESS and clear depth 1
                gl.glMatrixMode(0x1701)  # PROJECTION
                r = 1 / FOCAL
                gl.glFrustum(-r, r, -r, r, 1, 10)
                if gl.glGetError():
                    raise RuntimeError('projection')
            finally:
                self.unbind()
        except Exception:
            self.close()
            raise
        finally:
            egl.eglBindAPI(api)

    def bind(self):
        if self.egl.eglGetCurrentContext() or not self.egl.eglMakeCurrent(
                self.display, self.surface, self.surface, self.context):
            raise RuntimeError('context')

    def unbind(self):
        if not self.egl.eglMakeCurrent(self.display, None, None, None):
            raise RuntimeError('release')

    def render(self, faces, camera):
        gl = self.gl
        self.bind()
        try:
            gl.glClear(0x4000 | 0x0100)  # COLOR_BUFFER_BIT | DEPTH_BUFFER_BIT
            gl.glBegin(4)  # TRIANGLES
            for triangle, rgb in faces:
                gl.glColor3ub(*rgb)
                for x, y, z in triangle:
                    gl.glVertex3f(x, -y, z-camera)  # readback starts at bottom
            gl.glEnd()
            gl.glReadPixels(0, 0, TILE, TILE, 0x1908, 0x1401, self.pixels)  # RGBA8
            if gl.glGetError():
                raise RuntimeError('draw')
            return bytearray(self.pixels)
        finally:
            self.unbind()

    def close(self):
        if self.display:
            if self.context:
                self.egl.eglDestroyContext(self.display, self.context)
            if self.surface:
                self.egl.eglDestroySurface(self.display, self.surface)
            self.egl.eglTerminate(self.display)
            self.display = None


class Mesh:
    def __init__(self, layer, motion):
        self.layer = layer
        self.spin = layer.get('spin', 0) if motion else 0
        self.step = None
        self.device = None

    def frame(self, age):
        step = min(age, self.spin) if self.spin else 0
        if step != self.step:
            turn = math.tau * step / self.spin if step < self.spin else 0
            faces = list(facets(self.layer, turn))
            camera = self.layer.get('camera', 3)
            try:
                if not self.device:
                    self.device = GLTile()
                rgba = self.device.render(faces, camera)
            except (OSError, ImportError, AttributeError, RuntimeError):
                self.close()
                self.device = CpuTile()
                rgba = self.device.render(faces, camera)
            # Native ARGB32; all samples are opaque or transparent black.
            if sys.byteorder == 'little':
                rgba[0::4], rgba[2::4] = rgba[2::4], rgba[0::4]
            else:
                rgba[0::4], rgba[1::4], rgba[2::4], rgba[3::4] = (
                    rgba[3::4], rgba[0::4], rgba[1::4], rgba[2::4])
            self.image = cairo.ImageSurface.create_for_data(rgba, cairo.FORMAT_ARGB32, TILE, TILE)
            self.step = step
        return self.image

    def close(self):
        if self.device:
            self.device.close()
            self.device = None

]==]
