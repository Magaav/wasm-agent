// Fast path: run the actual browser adapter and shipped WASM with an in-memory
// viewport and clock. Real pixels, focus and typing belong to test-omni-surface.
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {mount, guidance} from '../ui/omni.js';
import {runInNewContext} from 'node:vm';
// Synthetic controls for scripts/tui-evidence.mjs and docs/TUI-ACCEPTANCE.md.
// Never read or generate a reviewer's device observations here.
import '../tests/tui-evidence.mjs';

const file = name => new URL('../' + name, import.meta.url);
const read = name => readFileSync(file(name), 'utf8');
// The factory's path selector also uses these concrete input paths.
const members = ['omni.js', 'terminal/display.wasm'];
for (const [web, native] of [
  ['ui/terminal/profile.json', 'assets/terminal/profile.json'],
  ['ui/terminal/WA-Mono-Regular.ttf', 'assets/terminal/WA-Mono-Regular.ttf'],
  ['ui/terminal/LICENSE.txt', 'assets/terminal/LICENSE.txt'],
]) {
  const name = web.slice('ui/'.length);
  const bytes = readFileSync(file(web));
  assert(bytes.length && bytes.equals(readFileSync(file(native))), `different web and native ${name}`);
  members.push(name);
}
const profile = JSON.parse(read('ui/terminal/profile.json'));
assert.equal(profile.family, 'WA Mono');
assert.equal(profile.ansi.length, 16);
const colors = ['background=' + profile.background, 'foreground=' + profile.foreground,
  'cursor=' + profile.cursor, ...profile.ansi.map((color, i) => `color${i}=${color}`)];
assert.deepEqual(read('assets/terminal/colors.properties').trim().split(/\r?\n/), colors);

// Make drift between explicit installer inventories visible without running
// an installer, PowerShell or the release toolchain on every factory host.
for (const [path, declaration] of [
  ['scripts/upgrade.sh', /^UI_VIEW_FILES="([^"]+)"/m],
  ['scripts/termux/release-lib.sh', /^RL_UI_VIEW='([^']+)'/m],
]) {
  const list = read(path).match(declaration)?.[1].split(/\s+/);
  assert.deepEqual(list?.sort(), [...members].sort(), `terminal inventory: ${path}`);
}
for (const path of ['scripts/package-windows.ps1', 'scripts/lib/release-package.ps1']) {
  const list = [...read(path).matchAll(/'ui\/(omni\.js|terminal\/[^']+)'/g)].map(m => m[1]);
  assert.deepEqual(list.sort(), [...members].sort(), `terminal inventory: ${path}`);
}

// This test runs in its own Node process. Only the two shipped data files
// are fetchable, never the network or a node. Do not mock guest entry points.
const wasm = readFileSync(file('ui/terminal/display.wasm'));
let now = 0, guestRequests = 0, tick;
globalThis.fetch = async url => {
  if (url === file('ui/terminal/profile.json').href) return {ok:true, json:async () => profile};
  assert.equal(url, file('ui/terminal/display.wasm').href);
  guestRequests++;
  return {ok:true, arrayBuffer:async () => wasm.buffer.slice(wasm.byteOffset, wasm.byteOffset + wasm.length)};
};
globalThis.FontFace = class {
  constructor(name, src) {
    assert.equal(name, profile.family);
    assert.equal(src, `url("${file('ui/terminal/' + profile.face).href}")`);
  }
  async load() { return this; }
};
globalThis.devicePixelRatio = 1;
globalThis.performance = {now:() => now};
globalThis.setTimeout = (resume, delay) => { now += delay; tick(); resume(); };

async function exercise(cols, rows, mode) {
  const input = {style:{}, value:''};
  const control = new AbortController();
  const geometry = [], palette = new Map();
  let frames = 0, ink = 0, visible = false;
  const start = now, before = guestRequests;
  const ctx = {
    setTransform() { geometry.push([canvas.width, canvas.height]); },
    clearRect() {},
    fillText(text) { if (text.trim()) ink++; },
  };
  const canvas = {style:{}, setAttribute() {}, getContext:() => ctx, remove() { visible = false; }};
  const region = {clientWidth:cols*9 + 28, clientHeight:rows*21 + 28, append(node) {
    assert.equal(node, canvas); visible = true;
  }};
  globalThis.document = Object.assign(new EventTarget(), {
    fonts:new Set(), getElementById:() => ({style:{setProperty:(k,v) => palette.set(k,v)}}),
    createElement:tag => { assert.equal(tag, 'canvas'); return canvas; },
  });
  globalThis.matchMedia = () => Object.assign(new EventTarget(), {matches:mode === 'reduced'});
  tick = () => {
    assert(visible && ++frames < 200, 'opening must finish');
    if (frames === 7 && mode === 'resize') region.clientWidth = 334;
    if (frames === 12 && mode === 'cancel') {
      input.value = 'first key'; control.abort();
    }
  };
  const chat = {style:{}, dataset:{}, input, region};
  await mount(chat, control);
  assert.equal(visible, false);
  assert.equal(chat.dataset.surface, 'terminal');
  assert.equal(palette.get('--bg'), profile.background);
  assert.equal(input.style.caretColor, profile.cursor);
  if (mode === 'reduced') {
    assert.equal(guestRequests, before); assert.equal(frames, 0); return;
  }
  assert.equal(guestRequests, before + 1);
  assert(ink > 0 && now > start, `${mode}: expected ink and a nonzero delay`);
  if (mode === 'cancel') {
    assert.equal(frames, 12); assert.equal(input.value, 'first key');
  } else assert(frames > 12, `${mode}: opening ended early`);
  if (mode === 'resize') assert.deepEqual(geometry.map(([width]) => width), [928, 334]);
}
await exercise(34, 14, 'phone');
await exercise(100, 32, 'resize');
await exercise(240, 40, 'wide');
await exercise(34, 14, 'cancel');
await exercise(100, 32, 'reduced');
console.log('omni-terminal ok: real reactor, phone, resize, 240 columns, input cancellation, reduced motion, profiles and inventories');

// The shipping chat reader over synthetic byte chunks, including partial EOF.
const app = read('ui/app.js');
const loop = app.slice(app.indexOf('const reader = response.body.getReader();'), app.indexOf('    }\n  } catch (error)', app.indexOf('const reader = response.body.getReader();')));
const chat = [];
async function stream(channel, ...chunks) {
  const response = new Response(new ReadableStream({start(c) {
    for (const chunk of chunks) c.enqueue(new TextEncoder().encode(chunk));
    c.close();
  }}));
  await runInNewContext(`(async () => { ${loop} })()`, {response, guidance: channel, TextDecoder,
    stillViewingRun: () => true, handleEvent: event => chat.push(event.type), clearStreamNotice() {}});
}
let active = true, allow = false, strokes = 0, visible = 0, expire;
globalThis.window = Object.assign(new EventTarget(), {innerWidth:390, innerHeight:840, confirm:() => allow});
globalThis.document = Object.assign(new EventTarget(), {
  hasFocus:() => true, body:{append(c) { visible++; assert.equal(c.width, window.innerWidth); }},
  createElement:tag => {
    assert.equal(tag, 'canvas');
    const ctx = {scale(){}, beginPath(){}, arc(){}, rect(){}, lineTo(){}, moveTo(){}, stroke(){strokes++;}};
    return {style:{}, setAttribute(){}, getContext:() => ctx, remove(){visible--;}};
  },
});
globalThis.setTimeout = fn => { expire = fn; };
const open = control => guidance('A', () => active, control.signal);
const control = new AbortController();
assert.equal(open(control), null);
allow = true;
const first = open(control), other = open(new AbortController());
assert.notEqual(first.client, other.client);
const layers = [{kind:'circle', at:[1,2], radius:3}, {kind:'box',at:[0,1],to:[5,9]},
  {kind:'ink',points:[[1,1],[3,4]]}, {kind:'arrow',at:[1,2],to:[9,2]}];
const scene = {view:[400,800], layers, ms:1500};
const frame = overrides => ':wa-surface ' + JSON.stringify({client:first.client,thread:'A',seq:1,sent:Date.now(),scene,...overrides});
const part = frame();
await stream(first, part); // even syntactically complete JSON needs the SSE delimiter
await stream(other, part+'\n\n');
for (const bad of [{thread:'B'}, {sent:1}, {seq:0}, {scene:{...scene,layers:[]}},
  {scene:{...scene,layers:[...layers,{kind:'circle',at:[1,2]}]}}, {scene:{...scene,layers:Array(65).fill(layers[0])}},
  {scene:{...scene,layers:[{...layers[0],script:'bad'}]}}, {scene:{...scene,view:[-1,80]}}]) first.receive(frame(bad));
first.receive(part+' '.repeat(8192));
first.receive(part.slice(0,-1));
assert.equal(strokes, 0);
await stream(first, part.slice(0,19), part.slice(19)+'\n', '\ndata: {"type":"delta"}\n\n');
assert.deepEqual(chat, ['delta']);
assert.equal(visible, 1); assert.equal(strokes, 4);
first.receive(part); assert.equal(strokes, 4);
first.receive(frame({seq:2})); assert.equal(visible, 1); assert.equal(strokes, 8);
control.abort(); first.receive(frame({seq:3})); assert.equal(visible, 0);
window.innerWidth = 1280;
const fresh = frame({client:other.client});
other.receive(part); assert.equal(visible, 0);
other.receive(fresh); assert.equal(visible, 1);
expire(); assert.equal(visible, 0);
active = false; other.receive(frame({client:other.client,seq:2}));
active = true; other.receive(frame({client:other.client,seq:3}));
assert.equal(visible, 0); assert.equal(strokes, 12);
const blurred = open(new AbortController());
blurred.receive(frame({client:blurred.client})); assert.equal(visible, 1);
window.dispatchEvent(new Event('blur')); assert.equal(visible, 0);
blurred.receive(frame({client:blurred.client,seq:2})); assert.equal(visible, 0);
console.log('surface stream ok: consent, split SSE, no chat event, target, validation, replacement, abort, expiry, navigation');
