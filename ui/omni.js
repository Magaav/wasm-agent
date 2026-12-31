// Opt-in web adapter for wit/term-view. The chat shell still owns every input,
// message, selection and permission. Only the transient opening is a canvas.
const api = 'wa:term-view/display@0.1.0#';
const font = 'WA Mono';
const asset = name => new URL('./terminal/' + name, import.meta.url);
async function get(name) {
  const response = await fetch(asset(name).href, {signal: AbortSignal.timeout(5000)});
  if (!response.ok) throw Error(`${name}: ${response.status}`);
  return response;
}

// The same wit-bindgen cdylib built as a core WASI reactor for browsers.
// No inherited descriptors, environment, filesystem, sockets or shell.
async function display() {
  let wasm;
  const view = () => new DataView(wasm.memory.buffer);
  const wasi = {
    environ_sizes_get(a, b) {
      view().setUint32(a, 0, true); view().setUint32(b, 0, true); return 0;
    },
    environ_get: () => 0,
    fd_write: () => 8, // BADF
    proc_exit() { throw Error('renderer exited'); },
    random_get(p, n) { crypto.getRandomValues(new Uint8Array(wasm.memory.buffer, p, n)); return 0; },
    clock_time_get(id, precision, p) {
      view().setBigUint64(p, BigInt(Math.floor((id ? performance.now() : Date.now()) * 1e6)), true);
      return 0;
    }
  };
  const bytes = await (await get('display.wasm')).arrayBuffer();
  wasm = (await WebAssembly.instantiate(bytes, {wasi_snapshot_preview1: wasi})).instance.exports;
  wasm._initialize();
  const utf8 = new TextDecoder('utf-8', {fatal:true});
  const uint = p => view().getUint32(p, true);
  // Canonical ABI: begin takes ownership of list<string>. Reacquire views
  // after each allocation because memory.grow can invalidate the old buffer.
  const alloc = (n, align) => wasm.cabi_realloc(0, 0, align, n);
  return {
    begin(columns, rows) {
      // Each header line is limited to 512 UTF-8 bytes. At three bytes per
      // rule cell, 160 leaves room for both SGR sequences. Keep the full viewport.
      const ruleColumns = Math.min(columns, 160);
      const header = ['\x1b[38;2;136;136;136m' + '─'.repeat(ruleColumns) + '\x1b[0m',
        '\x1b[1;38;2;0;175;0m✻\x1b[0m Welcome to \x1b[1mwasm-agent\x1b[0m!'];
      const list = alloc(8 * header.length, 4);
      header.forEach((line, i) => {
        const data = new TextEncoder().encode(line);
        const p = alloc(data.length, 1);
        new Uint8Array(wasm.memory.buffer, p, data.length).set(data);
        view().setUint32(list + 8*i, p, true);
        view().setUint32(list + 8*i + 4, data.length, true);
      });
      const seed = crypto.getRandomValues(new BigUint64Array(1))[0];
      const result = wasm[api+'begin'](columns, rows, seed, list, header.length);
      if (view().getUint8(result)) throw Error('opening refused');
      return uint(result + 4);
    },
    step(columns, rows) {
      const p = wasm[api+'step'](columns, rows);
      try {
        // result<option<frame>, refusal>: tag, option tag, string, u32.
        if (view().getUint8(p)) throw Error('frame refused');
        if (!view().getUint8(p + 4)) return null;
        const vt = utf8.decode(new Uint8Array(wasm.memory.buffer, uint(p+8), uint(p+12)));
        return {vt, hold: uint(p+16)};
      } finally { wasm['cabi_post_'+api+'step'](p); }
    },
    cancel() { wasm[api+'cancel'](); }
  };
}

// Only the three operations emitted by Opening::render: CUP, SGR and clear.
// Not a terminal emulator. No transcript or user-supplied VT enters here.
function draw(ctx, vt, profile, width, height, size) {
  let x = 0, y = 0, bold = false, color = profile.foreground;
  const cw = size * 0.6, ch = Math.ceil(size * 1.35);
  const token = /\x1b\[([0-9;]*)([HmJ])|[^\x00-\x1f]+/uy;
  let pos = 0;
  while (pos < vt.length) {
    const match = token.exec(vt);
    if (!match) throw Error('unexpected opening control');
    pos = token.lastIndex;
    const [run, args, op] = match;
    if (op === 'H') {
      const [row, col] = args.split(';').map(Number);
      x = (col - 1) * cw; y = (row - 1) * ch;
    } else if (op === 'J' && args === '2') {
      ctx.clearRect(0, 0, width, height);
    } else if (op === 'm') {
      const values = args.split(';').map(Number);
      for (let i = 0; i < values.length; i++) {
        if (values[i] === 0) { bold = false; color = profile.foreground; }
        else if (values[i] === 1) bold = true;
        else if (values[i] === 38 && values[i+1] === 2) {
          color = `rgb(${values.slice(i+2,i+5).join(',')})`; i += 4;
        }
      }
    } else if (!op) {
      ctx.font = `${bold ? 'bold ' : ''}${size}px "${font}"`;
      ctx.fillStyle = color;
      for (const glyph of run) {
        ctx.clearRect(x, y, cw, ch);
        if (glyph !== ' ') ctx.fillText(glyph, x, y + size);
        x += cw;
      }
    } else throw Error('unexpected erase');
  }
}

export async function mount(chat, interaction) {
  const {signal} = interaction;
  const motion = matchMedia('(prefers-reduced-motion: reduce)');
  const [profile, face] = await Promise.all([
    get('profile.json').then(r => r.json()),
    new FontFace(font, `url("${asset('WA-Mono-Regular.ttf')}")`).load()
  ]);
  if (profile.schema !== 'wa-terminal/1' || profile.family !== font) throw Error('wrong terminal profile');
  document.fonts.add(face);
  const style = document.getElementById('panel').style;
  const vars = {font:`"${font}", monospace`, bg:profile.background, panel:profile.background,
    'panel-2':profile.selectionBackground, text:profile.foreground, accent:profile.ansi[4],
    ok:profile.ansi[2], warn:profile.ansi[3], user:profile.selectionBackground, assistant:profile.background};
  for (const [name, value] of Object.entries(vars)) style.setProperty('--'+name, value);
  chat.style.fontFamily = 'var(--font)';
  chat.style.color = 'var(--text)';
  chat.style.background = 'var(--bg)';
  chat.input.style.caretColor = profile.cursor;
  chat.dataset.surface = 'terminal';
  if (motion.matches || signal.aborted || chat.input.value || document.hidden) return;
  const region = chat.region;
  const canvas = document.createElement('canvas');
  canvas.setAttribute('aria-hidden','true');
  canvas.style.cssText = `position:absolute;inset:0;pointer-events:none;background:${profile.background};width:100%;height:100%`;
  const ctx = canvas.getContext('2d');
  if (!ctx) return;
  const guest = await display();
  if (motion.matches || signal.aborted || chat.input.value || document.hidden) return;
  const finish = () => interaction.abort();
  motion.addEventListener('change', finish, {signal});
  document.addEventListener('visibilitychange', finish, {signal});
  region.append(canvas);
  try {
    const size = 15, pad = profile.paddingPx;
    let previous = '', deadline, next;
    while (!signal.aborted) {
      const w = region.clientWidth, h = region.clientHeight, scale = Math.min(3, devicePixelRatio || 1);
      const cols = Math.min(240, Math.floor((w-2*pad)/(size*0.6)));
      const rows = Math.min(100, Math.floor((h-2*pad)/Math.ceil(size*1.35)));
      if (cols < 34 || rows < 14) break;
      const geometry = `${cols}:${rows}:${scale}`;
      if (geometry !== previous) {
        canvas.width = Math.round(w*scale); canvas.height = Math.round(h*scale);
        ctx.setTransform(scale, 0, 0, scale, pad*scale, pad*scale);
        previous = geometry;
      }
      if (!deadline) {
        next = performance.now();
        deadline = next + guest.begin(cols, rows);
      }
      if (performance.now() > deadline + 100) break;
      const frame = guest.step(cols, rows);
      if (!frame) break;
      draw(ctx, frame.vt, profile, w, h, size);
      next += frame.hold;
      await new Promise(resolve => setTimeout(resolve, Math.max(0, next - performance.now())));
    }
  } finally {
    canvas.remove(); guest.cancel();
  }
}
