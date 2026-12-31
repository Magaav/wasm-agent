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
  notification, next layer boundary or expiry. Only active reveals request intermediate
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

## Adapter and failure boundary

`lua/core/surface.lua` validates the data contract before launch. `surface_wayland.lua` carries
fixed Python source in the shipped Lua tree. The existing operation supervisor runs it as a
bounded child with isolated Python imports and JSON stdin, not a shell command. No service,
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
