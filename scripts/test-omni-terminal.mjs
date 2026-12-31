// Fast path: run the actual browser adapter and shipped WASM with an in-memory
// viewport and clock. Real pixels, focus and typing belong to test-omni-surface.
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {mount} from '../ui/omni.js';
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
