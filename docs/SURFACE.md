# Surface: local visual guidance

`await tools.surface({action:'inspect'})` reports compositor outputs by connector as
`[[originX,originY],[width,height]]` in logical pixels, the default output and supported modes.
This is the **node's desktop**, not a remote browser or the machine displaying a chat.
Ask for the user's permission before presenting. The tool is master-only, not a peer or worker
capability, and unavailable in an enforced workspace. Presentation shares the local client claim.

```js
const scene = await tools.surface({action:'draw', view:[1280,720], ms:6000, layers:[
  {kind:'spot', at:[936,206], radius:69, dim:0.34},
  {kind:'arrow', at:[799,374], to:[916,290], draw:700},
  {kind:'label', at:[805,423], text:'The outer moon', start:650},
  {kind:'ink', points:[[690,480],[720,463],[780,465],[840,459]], width:6, color:'#70f6d7', start:900, draw:450}
]})
return scene
```

- `draw`: `monitor` names one connector; otherwise the focused or sole output. Coordinates
  start at its top left, not at the global origin. Omit `view` for logical pixels. A supplied
  view stretches to fit, so match the aspect ratio. Also supported: `circle` (`at`, `radius`)
  and `box` (`at`, `to`, opposite corners). One `spot` dims **behind** the other layers.
  This is a visual cue, **not** a privacy mask or redaction. Labels are literal plain text.
  All layers accept `color`, `start` and `end` (ms from the local start). `draw` on an arrow
  or stroke is its reveal duration. Up to 64 layers, 512 points per stroke, 2048 points total.
- `await tools.surface({action:'circles',op:scene.op,layers:[{kind:'circle',at:[100,90],radius:20}]})`
  appends circles to your running draw in the same session and coordinate system. Each layer
  requires exactly kind, at and radius. This shares the original layer budget and expiry.
  Success is only `{op,queued:true}`; never infer paint or replay an uncertain update.
  Older supervisors explicitly rejecting the launch verb get static draw only.
  Static draws have no presenter polling timer: GLib waits for a datagram, output
  notification, next layer boundary or expiry. Only active reveals and mesh spins request intermediate
  frames. An append invalidates the canvas without restarting the clock. GTK may
  also request a repaint. This is not a promise of zero process wakeups.
- `halo`: follow the pointer across outputs. `targets`: also show estimated control hints
  with hover feedback. These are layout templates for the Omarchy 26px bar, Chromium toolbar
  and foot, **not** visual recognition, actual button state, or page contents. They can be wrong
  with another theme or layout. Avoid ambiguous windows (floating/fullscreen/special workspace).
  Cursor reads run locally every ~16 ms. The small pointer layer moves separately; a layout
  refresh (~240 ms) or hover change can invalidate a full map. No per-frame model calls.
- All presentations expire in `ms` (500–60000, default 8000). One at a time per desktop user.
  `surface_busy` means another presenter holds the overlay. This refusal has `effect: none`;
  it does not replace the previous scene or put `client:local` into an uncertain state. Wait for
  expiry or cancel **your own previous** `op` and check it settled before starting another scene.
  Keep the exact `op` string from the response. For a quick cue, use a short duration such as
  `ms: 1200`. Use `spot` only when dimming is explicitly requested.
  `painted` means the first draw callback ran, **not** a compositor scanout or user acknowledgement.
  `first_ms` counts from presenter startup, not model/tool latency. `starting` means keep the op,
  **do not start again**. `await tools.surface({action:'status',op:scene.op})` returns the latest
  report and settlement; `cancel` takes the same op in the same session. Surface remembers
  the last 128 launch IDs per session, including inspections. A shared task owner does not
  authorize access to a different tool's operation. `finished` reports local elapsed time,
  paints and aggregate counters, not a trace of pointer positions.

## Opt in to guidance inside one WA window

The default remains the local desktop. For a temporary overlay **inside the page** instead,
open the local WA web UI with `?surface=guidance`, select your own existing unbound conversation
(no enforced workspace), and approve the drawing prompt when sending a turn. Ask for `target:'active'`
explicitly. Declining, omitting the query option or using another window does not subscribe that window.
This choice does **not** redirect ordinary desktop calls. Remove the query option to stop the prompts.

```js
return await tools.surface({action:'draw', target:'active', view:[800,600], ms:2500,
  layers:[{kind:'circle',at:[400,300],radius:50,color:'#70f6d7'}]})
```

- Static circle, box, arrow and ink layers only. A complete scene replaces the previous one;
  no timing fields on layers, text, markup, mesh, desktop connector, executable content or input.
  `view` is required and scaled to the page. Canvas support is required, not Wayland.
- Interactive loopback `/chat` SSE only, with matching local HTTP Origin and Host (not a trusted proxy name). The credential resolves under normal WA local account
  rules (including trusted local default). Master role, node, current session ownership, tool
  gates and client claim still apply. No relay, peer, guest, child, background or resume delivery.
  `X-WA-Surface` is a fresh per-request nonce, not authority or a routable address.
- Frames are private SSE comments written to the admitted run's socket, never chat events,
  journal entries, history updates or broadcasts. Only that fetch reads them. Normal model
  requests, **tool call arguments and code remain auditable as usual**; don't put secrets in them.
  Never interpret model output, a partial call, or a saved transcript as a drawing command.
- At most 8192 UTF-8 bytes per envelope, 64 scenes per turn, 100 ms between write attempts.
  One socket write with a 50 ms timeout, no queue. `surface_backpressure` means nothing sent.
  A partial write closes the stream; never retry uncertain delivery. `{sent:true,seq}` is not
  paint confirmation. There is no fallback or reconnect replay. The page rejects duplicate,
  wrong-session, malformed, expired or delayed (2 s or more) frames, and clears on blur, hidden
  page, thread switch, abort, stream end or expiry. A very short turn can end before paint.

Checks: `scripts/test-surface.lua` (served Lua path, simulated socket and OS identities),
`cargo test --offline --manifest-path rust/Cargo.toml -p wa-capabilities --lib surface_stream`
(single-write and sink guards) and `node scripts/test-omni-terminal.mjs` (real SSE reader and canvas
adapter with synthetic chunks, focus and drawing context). Not native browser or device proof.

## Opt-in 3D layer

```js
const scene = await tools.surface({action:'draw', view:[800,600], ms:3200, layers:[
  {kind:'mesh', at:[400,270], radius:160, camera:3, light:-40, color:'#70f6d7', spin:2400},
  {kind:'label', at:[400,460], text:'Faceted crystal'}
]})
```

One `mesh` per draw: a fixed, original 24-triangle crystal. `at` centers the square tile;
`radius` is its half-width in view units. Optional `camera` is perspective distance
(2.5–7, default 3), `light` is directional azimuth in degrees (−180 to 180, default −40),
and `color` tints the facets (default mint). Motion is off unless `spin` specifies one
turn in ms (600 through `end - start`). The presenter samples GTK's animation preference
at launch; disabled animations give a static mesh. The spin uses the existing scene clock
and requests frames about every 33 ms only during the turn. The final tile is cached.
Use a textual explanation too; a click-through overlay is not a screen-reader channel.
No model, texture, path, shader, device selector or executable payload is accepted.

Rotation and diffuse lighting are shared. The optional Linux EGL/OpenGL compatibility
adapter projects and depth-tests triangles on a private 192×192 pbuffer. It reads back
**only that tile**, never the desktop. On missing libraries, unsupported context or
reported draw failure, a CPU scanline adapter uses per-pixel reciprocal depth for the
remaining frames. Both composite in the normal Cairo layer order. `mesh_adapter` in
paint/finish reports after rendering is `gl`, `gl-software` (known software renderer)
or `cpu`. `gl` alone does not prove hardware acceleration. A hung or crashed native
driver remains subject to the usual supervised deadline/failure, not a relaunch.

The offscreen test below prints the actual GL renderer or a GL skip. It checks changed
pixels for light, turn and camera; two intersecting triangles in both orders; CPU parity;
simulated missing EGL; and reduced-motion idle/expiry. On GLVND Linux with Mesa installed,
force software for comparison with `__EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/50_mesa.json LIBGL_ALWAYS_SOFTWARE=1`
if that manifest exists. Non-Linux checks simulate platform refusals, not native presentation.

## Adapter and failure boundary

`lua/core/surface.lua` validates the data contract before launch. `surface_wayland.lua` carries
fixed Python source in the shipped Lua tree. Mesh draws alone prepend the fixed
`surface_mesh.lua` renderer; the supervisor checks the exact combined source.
The existing operation supervisor runs it as a bounded child with isolated Python imports and JSON stdin, not a shell command. No service,
installation, downloads, screenshots, keyboard grabs, clicks or microphone. Windows have empty
input regions; the compositor removes the layers when the client exits. The supervisor deadline
also covers a stuck presenter. Output changes terminate the overlay rather than retarget it.

First adapter: Linux Wayland with `/usr/bin/python3`, PyGObject, Pycairo and GI Cairo bindings,
GTK4 and gtk4-layer-shell (`libgtk4-layer-shell.so.0` and typelib). Live modes require Hyprland's
local IPC. Window metadata is used locally for templates; no window titles are returned. Missing
platform, desktop, known targets or dependencies are refusals, not a fallback to controlling the UI.
The portable contract does not install an adapter on other operating systems.

`scripts/test-surface.lua` checks the schema, validation, role gates and supervised lifecycle
without opening a desktop. On an adapter host, `python3 scripts/test-surface-wayland.py` also
checks actual Cairo pixels, hover geometry and timing offscreen. To check live, inspect first,
show a brief `halo` and `targets`,
check focus and layer removal on cancellation and timeout. Test click-through only on a private
headless compositor with a synthetic window; compare baseline, during and after pixels.

### Offscreen command-to-paint benchmark

On a Linux adapter host run `/usr/bin/python3 -I -B scripts/test-surface-wayland.py --benchmark`.
It prints sample counts, medians and ranges in milliseconds using the system monotonic clock:

- Cold (10): just before launching a fresh isolated Python fixture with a pre-encoded
  one-circle `draw` on stdin. Includes process startup, loading the shipped presenter,
  GI/Cairo imports and fixture setup. Fresh process, not cold filesystem caches.
- Warm (50): just before sending a pre-encoded one-circle datagram over a private Unix
  socket pair. Five successive appends per process, each after verifying the preceding
  paint. Includes the shipped GLib receiver, validation, append and redraw dispatch.
- Both stop after the real draw callback returns and a new 640×360 Cairo image is
  flushed. Pixel checks (outside timing) require all expected rings and no future ones.
  The ordinary test runs one such sequence, checks sleep and expiry, and separately
  simulates output geometry changing. No speed threshold.

Example on Avell (Linux x86-64): cold median 86.366 ms (83.085–94.123 ms,
n=10); warm median 0.316 ms (0.245–0.755 ms, n=50). Not a latency guarantee.

This measures the presenter fixture, **not** tool round-trip, supervisor admission,
GTK frame pacing, compositor presentation or scanout. The display and window are doubles;
GLib idle dispatch stands in for GTK frame delivery. No user desktop is opened.

### Internal Linux presenter channel (not a tool)

Only draw uses host.operation('surface_start', json.encode(request)) with the
fixed shipped argv and initial scene on stdin. From the trusted Surface Lua
handler, after checking the session receipt, use its existing helper:

    call('surface_circles', {id=op, layers={{kind='circle',at={10,20},radius=5}}}, session)

This stamps session and owner='surface:'..session. The supervisor checks owned()
and the live session; node scope is not accepted. A reply with queued=true and
operation_id means one datagram queued, **not** paint. Never replay an uncertain
send. The shared 64-layer limit includes the initial scene; each packet is at
most 8192 bytes. Delivery stops at cancellation or the earlier of the operation
deadline and scene duration measured conservatively from admission. The renderer
also validates actual bounds and expiry on its original clock. Restart loses the
channel. Ship the matching presenter and supervisor together: argv is pinned.
