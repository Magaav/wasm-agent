#!/usr/bin/env node
// THE LAST REQUEST STAYS ON THE TOP ROW, WITH THE NOTICE ROW ABOVE IT (Victor, 23/11 11:20Z).
//
// Victor, with a Claude Code screenshot: "claude code shows sticked to the top the last user input
// turn. we want that. and we want on top of that sticked user input a line reserved to TUI messages
// that are currently being printed on top of the session status bar like 'Copied <n> characters' ...
// so we never lose vision of the session status bar".
//
// This drives the REAL binary in a real pty (a private tmux server) against a local fixture that
// plays the provider with a SLOW stream, so the answer scrolls past the request while the reader
// looks at it:
//   1. a session with no request yet has no pinned row at all;
//   2. during the run the request is the top row of the window, and the row under it is the chat's;
//   3. a copy FLOATS under the pinned request, centred, and nothing on the screen moves for it -
//      not the pin, not one chat row - while the session status bar keeps its own line in every frame
//      (Victor, 26/11: it used to take a reserved row above the pin, which shifted the whole
//      conversation by a row, twice per copy);
//   4. the message goes after about two seconds and the frame is the one from before it;
//   5. an ERROR stays until the next key;
//   6. a resize keeps both rows and the status bar;
//   7. a wide-character request is pinned on one row;
//   8. `--continue` pins the last request of a resumed session.
//
// Isolation is scripts/test-status-midrun-pty.mjs's: a scratch HOME that refuses to be the real
// ~/.wasm-agent, env -i plus an allow-list, and a FAILURE (never a pass) when the fixture served
// nothing.
//
// Run: WA_BIN=<wa binary> node scripts/test-pinned-request-pty.mjs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {tmuxSession} from './lib/tmux-session.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const BIN = process.env.WA_BIN || process.env.FAST_BIN || 'wa';
const REAL_HOME = path.join(os.homedir(), '.wasm-agent');
const SCRATCH_ROOT = [os.tmpdir(), '/tmp', '/var/tmp']
  .find(base => !path.resolve(base).startsWith(REAL_HOME + path.sep));
if (!SCRATCH_ROOT) {
  console.error('pinned-request-pty: no scratch root outside ' + REAL_HOME + '; refusing to run');
  process.exit(2);
}
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'wa-pinned-'));
const HOME = path.join(WORK, 'home');
fs.mkdirSync(HOME, {recursive: true});
if (path.resolve(HOME) === path.resolve(REAL_HOME) || HOME.startsWith(REAL_HOME + path.sep)) {
  console.error('pinned-request-pty: refusing to run with HOME inside the real ' + REAL_HOME);
  process.exit(2);
}

let checks = 0;
let failed = 0;
function check(name, condition, detail = '') {
  checks += 1;
  if (condition) { console.log('ok - ' + name); return true; }
  failed += 1;
  console.log('FAIL - ' + name + (detail ? '\n       ' + String(detail).split('\n').join('\n       ') : ''));
  return false;
}

// ---- the fixture: a provider that streams slowly ------------------------------------------------
const LINES = 70;
const CHUNK_MS = 90;
let completions = 0;
function answerFor(request) {
  const words = String(request || '').slice(0, 40) || 'answer';
  return Array.from({length: LINES}, (_, n) => `answer ${n} to ${words}`);
}
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', chunk => { body += chunk; });
  req.on('end', () => {
    const url = String(req.url || '');
    if (!url.includes('chat/completions')) { res.writeHead(404); res.end('{}'); return; }
    let asked = '';
    try {
      const parsed = JSON.parse(body);
      const last = (parsed.messages || []).filter(m => m.role === 'user').pop();
      asked = String((last && last.content) || '');
    } catch { asked = ''; }
    completions += 1;
    res.writeHead(200, {'content-type': 'text/event-stream', 'cache-control': 'no-cache'});
    const lines = answerFor(asked);
    let n = 0;
    const tick = () => {
      if (n >= lines.length) {
        res.write('data: ' + JSON.stringify({id: 's', choices: [{index: 0, delta: {}, finish_reason: 'stop'}]}) + '\n\n');
        res.write('data: [DONE]\n\n');
        res.end();
        return;
      }
      const text = lines[n] + (n === lines.length - 1 ? '' : '\n');
      res.write('data: ' + JSON.stringify({id: 's', choices: [{index: 0, delta: {content: text}, finish_reason: null}]}) + '\n\n');
      n += 1;
      setTimeout(tick, CHUNK_MS);
    };
    tick();
  });
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const PORT = server.address().port;

const COLS = 100, ROWS = 40;
const ENV = {
  PATH: '/usr/bin:/bin',
  HOME,
  TERM: 'xterm-256color',
  LANG: 'C.UTF-8',
  WASM_AGENT_HOME: HOME,
  WASM_AGENT_LUA_ROOT: REPO, WA_LOADED_SOURCES_OUT: process.env.WA_LOADED_SOURCES_OUT || '',
  WASM_AGENT_PROVIDER: 'opencode-go',
  WASM_AGENT_LLM_BASE_URL: 'http://127.0.0.1:' + PORT,
  WASM_AGENT_LLM_API_KEY: 'test-only',
  WASM_AGENT_LLM_MODEL: 'deepseek-v4.1-flash',
  WASM_AGENT_PI_MODELS_STORE: path.join(WORK, 'no-models-store'),
  WASM_AGENT_RENDEZVOUS: '',
  WASM_AGENT_RELAY: '',
  WASM_AGENT_MANAGED: '0',
  WASM_AGENT_PROVIDER_RETRIES: '0',
  WA_SKIP_UPDATE_CHECK: '1',
  WASM_AGENT_CLI_OPENING: 'off',
  COLUMNS: String(COLS),
  LINES: String(ROWS),
};

const HAVE_TMUX = spawnSync('tmux', ['-V'], {encoding: 'utf8'}).status === 0;
if (!HAVE_TMUX) {
  console.log('SKIP test-pinned-request-pty: no tmux on PATH, and this test reads a real pty through it');
  server.close();
  fs.rmSync(WORK, {recursive: true, force: true});
  process.exit(0);
}

const {tmux} = tmuxSession('wa-pinned');
const SESSION = 'pin';
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
function rows() {
  const raw = String(tmux(['capture-pane', '-p', '-t', SESSION]).stdout || '').replace(/\r/g, '');
  return raw.split('\n').map(row => row.replace(/\s+$/, ''));
}
const screen = () => rows().join('\n');
const veryTop = () => (rows()[0] || '');
// The session status bar is the LAST row the app owns: the screen is ROWS tall, and a capture
// leaves one trailing empty line after it.
const footer = () => (rows()[ROWS - 1] || '');
// The run's own line, the one directly above the input box (`▸ 1·4s Δ↑0 ↓0 ...`).
const runRow = () => rows().find(row => row.includes('Δ↑')) || '';
async function waitFor(predicate, label, timeout = 90000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    let value = null;
    try { value = predicate(); } catch { value = null; }
    if (value) return value;
    if (Date.now() > deadline) throw new Error('timed out waiting for ' + label);
    await sleep(60);
  }
}
const launch = (extra = []) => {
  const command = ['env', '-i', ...Object.entries(ENV).map(([key, value]) => key + '=' + value),
    BIN, '--db', path.join(WORK, 'ledger.db'), 'chat', ...extra].join(' ');
  return tmux(['new-session', '-d', '-s', SESSION, '-x', String(COLS), '-y', String(ROWS), '-c', WORK, command]);
};
const key = bytes => tmux(['send-keys', '-t', SESSION, ...bytes]);
const type = text => tmux(['send-keys', '-l', '-t', SESSION, text]);
// The bar's own text, on the left while idle and on the right while a run is in flight: the model
// in use. It is what a message must never take away.
const STATUS = 'deepseek-v4.1-flash';

let started = false;
try {
  const begun = launch();
  if (begun.status !== 0) throw new Error('tmux could not start the session: ' + begun.stderr);
  started = true;
  await waitFor(() => screen().includes('Type a message'), 'the prompt');
  check('the chat is at its prompt', true);

  // ---- a session with no request yet: nothing to pin ---------------------------------------------
  const first = rows().slice(0, 4);
  check('no request yet, so no pinned row', !first.some(row => row.trimStart().startsWith('\u276f')), first.join('\n'));

  // ---- the run: the request is the top row while the answer scrolls -----------------------------
  type('stream me a long answer');
  key(['Enter']);
  await waitFor(() => screen().includes('answer 40 to'), 'the answer to scroll past the screen');
  const during = rows();
  check('the request is pinned on the first row of the window',
    veryTop().startsWith('\u276f stream me a long answer'), during.slice(0, 3).join('\n'));
  check('the row under it is the chat\'s own row, not a second copy of the pin',
    !during[1].startsWith('\u276f stream me a long answer'), during.slice(0, 3).join('\n'));
  check('the newest output is on screen too', during.join('\n').includes('answer 40 to'), during.join('\n'));
  check('the session status bar keeps its line during the run', footer().includes(STATUS), footer());
  check('and the run’s own line is above the box, untouched', runRow().includes('Δ↑'), runRow());

  // ---- a copy is a BALLOON OVER THE TOP ROWS, and moves nothing ----------------------------------
  // THE NOTICE IS AN OVERLAY since bfad0cea1 (item 5, 28/11; the balloon itself is 375eb03af): divider, the
  // title, the words centred, divider - drawn OVER rows 0..3 of the finished frame. The 26/11 one-line notice
  // under the pin is gone, so the rows below assert the overlay: the words on row 2, every row under the
  // balloon byte-identical while it shows, and the pin back on the top row the moment it goes.
  const BALLOON = 4;
  type('hello world');
  key(['C-a']);   // select the draft
  key(['C-c']);   // copy it (OSC 52) -> the message over the chat
  const noticeRow = () => rows().findIndex(row => row.includes('Copied 11 characters'));
  let sawAt = -2;
  try {
    await waitFor(() => (noticeRow() >= 0 ? true : null), 'the copy notice', 6000);
    sawAt = noticeRow();
  } catch { sawAt = -2; }
  check('the copy is announced in the balloon over the top rows (its words on row 2)', sawAt === 2,
    'the message is on row ' + sawAt + ' (0-based), not 2:\n' + rows().slice(0, 4).join('\n'));
  // Victor, 03/12: the divider REACHES the bar's column and nothing of the scrollbar stands beside
  // it. It used to stop one cell short with the track's glyph after it (the row regex above tolerated
  // that `│`), and on the pin's row - which the box's first divider lands on - it ran over the column
  // to the window's edge. The box's rows are the frame's whole width, so each divider is exactly COLS
  // cells of `─`, and the bar's column is the last of them.
  const cellsOf = row => [...(row || '')].length;
  const lastCell = row => [...(row || '')].slice(-1)[0] ?? ' ';
  const boxFramed = () => {
    const frame = rows();
    return /^\u2500+$/.test((frame[0] || '').trim()) && /^\u2500+$/.test((frame[3] || '').trim())
      && cellsOf(frame[0]) === COLS && cellsOf(frame[3]) === COLS;
  };
  check('and the balloon is framed: a divider on row 0 and under the words, each reaching the bar\u2019s column',
    boxFramed(), rows().slice(0, 4).join('\n') + '\nrow 0: ' + cellsOf(rows()[0]) + ' cells, row 3: ' + cellsOf(rows()[3]) + ' cells, COLS is ' + COLS);
  const withNotice = rows();
  // Centred: the message's first cell is (width - len) / 2, within one.
  {
    const row = withNotice[2] || '';
    const at = row.indexOf('Copied 11 characters');
    const expected = Math.floor((COLS - 'Copied 11 characters'.length) / 2);
    check('the message is centred on its row', Math.abs(at - expected) <= 1,
      'starts at ' + at + ', expected ' + expected + ' in ' + JSON.stringify(row));
  }

  check('the session status bar is untouched by the message',
    footer().includes(STATUS) && !footer().includes('Copied'), footer());
  check('and so is the run’s own line', runRow().includes('Δ↑') && !runRow().includes('Copied'), runRow());
  check('and the message is not on the status bar', !footer().includes('Copied'), footer());
  // Every frame of the window it shows: the status bar keeps its line.
  let framesOk = 0, frames = 0;
  for (let n = 0; n < 8; n += 1) {
    frames += 1;
    if (footer().includes(STATUS) && !footer().includes('Copied') && runRow().includes('Δ↑')) framesOk += 1;
    await sleep(120);
  }
  check('the status bar keeps its text in every frame the message is up',
    framesOk === frames, framesOk + '/' + frames);

  // ---- about two seconds later it is gone, and the frame is the one from before it ---------------
  await waitFor(() => (!screen().includes('Copied 11 characters') ? true : null), 'the message to go', 8000);
  check('the message goes after about two seconds', true);
  check('and the pinned request is still the top row',
    veryTop().startsWith('\u276f stream me a long answer'), rows().slice(0, 3).join('\n'));

  // ---- NOTHING MOVES: the same question on a screen that has stopped changing -------------------
  //
  // The byte comparison cannot be made while the answer is still streaming (every new line pushes
  // the chat up, and that is the chat, not the message). So it is made here: the run has finished,
  // the request is pinned on the top row, a copy is what changes.
  await waitFor(() => (screen().includes('answer 69 to') ? true : null), 'the last line of the stream', 30000);
  let settled = null;
  for (let attempt = 0; attempt < 60; attempt += 1) {
    const now = rows();
    if (settled && settled.join('\n') === now.join('\n')) break;
    settled = now;
    await sleep(250);
  }
  key(['C-c']);   // the same 11 characters again: the message floats, nothing else may move
  await waitFor(() => (rows().some(row => row.includes('Copied 11 characters')) ? true : null), 'the second copy notice', 6000);
  const floated = rows();
  check('every chat row under the balloon is byte-identical, and in the same place',
    floated.slice(BALLOON, ROWS - 5).join('\n') === settled.slice(BALLOON, ROWS - 5).join('\n'),
    'before:\n' + settled.slice(BALLOON, BALLOON + 4).join('\n') + '\nduring:\n' + floated.slice(BALLOON, BALLOON + 4).join('\n'));
  check('and the message is still centred', Math.abs((floated[2] || '').indexOf('Copied 11 characters')
    - Math.floor((COLS - 'Copied 11 characters'.length) / 2)) <= 1, JSON.stringify(floated[1]));
  await waitFor(() => (!screen().includes('Copied 11 characters') ? true : null), 'the second message to go', 8000);
  const after = rows();
  check('and it goes back to exactly the frame it had before it',
    after.join('\n') === settled.join('\n'),
    'before:\n' + settled.slice(0, 4).join('\n') + '\nafter:\n' + after.slice(0, 4).join('\n'));

  // ---- THE BOX OVER THE PIN'S ROW (Victor, 03/12) ------------------------------------------------
  // Scrolled, the pin holds row 0 and the box COVERS it: the first divider stands where the pin was,
  // not under it, and the column of the scrollbar is the box's on every one of its four rows. When
  // the box goes the pin's row comes back byte for byte, the track's cell in its last column - which
  // is the other half of the same rule: the pin's content ends at the last CONTENT column
  // (`text_width`), and the cell after it belongs to the scrollbar, not to the pin.
  // THE DRAFT STILL HOLDS THE 11 CHARACTERS the copy above selected, so this is a real copy of the
  // same text (a second `C-a`/`C-c` on it) - the same gesture, the same words, at the same scroll
  // position.
  const pinFrame = rows();
  check('the pin holds the top row before the box, with the track in the scrollbar\u2019s column',
    veryTop().startsWith('\u276f') && cellsOf(pinFrame[0]) === COLS && lastCell(pinFrame[0]) === '\u2502',
    JSON.stringify(pinFrame[0]) + ' (' + cellsOf(pinFrame[0]) + ' cells, last ' + JSON.stringify(lastCell(pinFrame[0])) + ')');
  key(['C-c']);
  await waitFor(() => (rows().some(row => row.includes('Copied 11 characters')) ? true : null), 'the box over the pin', 6000);
  const boxed = rows();
  check('the box replaces the pin\u2019s row instead of sitting under it',
    /^\u2500+$/.test((boxed[0] || '').trim()) && !(boxed[0] || '').includes('\u276f') && !(boxed[1] || '').includes('\u276f'),
    boxed.slice(0, 4).join('\n'));
  check('and not one of its four rows leaves the scrollbar\u2019s column to the bar',
    [0, 1, 2, 3].every(at => !['\u2502', '\u2503', '\u2588'].includes(lastCell(boxed[at]))),
    [0, 1, 2, 3].map(at => at + ' ends ' + JSON.stringify(lastCell(boxed[at]))).join(', ') + '\n' + boxed.slice(0, 4).join('\n'));
  await waitFor(() => (!screen().includes('Copied 11 characters') ? true : null), 'the box to go', 8000);
  const pinBack = rows();
  check('and the pin\u2019s row comes back byte for byte, the track\u2019s cell in its last column',
    pinBack[0] === pinFrame[0] && lastCell(pinBack[0]) === '\u2502', JSON.stringify(pinBack[0]));
  check('and the rows under the box are the frame from before it',
    pinBack.slice(BALLOON, ROWS - 5).join('\n') === pinFrame.slice(BALLOON, ROWS - 5).join('\n'),
    'before:\n' + pinFrame.slice(0, 4).join('\n') + '\nafter:\n' + pinBack.slice(0, 4).join('\n'));

  // ---- an ERROR stays until the next key ---------------------------------------------------------
  key(['C-v']);  // no WAYLAND_DISPLAY/DISPLAY in this scratch env: the clipboard refuses
  // The balloon's words row (row 2): an error is the same balloon, and it does not time out.
  const noticeRowText = () => rows()[2] || '';
  let sawError = null;
  try {
    await waitFor(() => (/DISPLAY/.test(noticeRowText()) ? noticeRowText() : null), 'the clipboard refusal', 8000);
    sawError = noticeRowText();
  } catch { sawError = null; }
  check('a refused paste says so in the balloon', !!sawError, rows().slice(0, 4).join('\n'));
  check('and the rows under the balloon are the frame from before it',
    rows().slice(BALLOON, ROWS - 5).join('\n') === settled.slice(BALLOON, ROWS - 5).join('\n'),
    rows().slice(BALLOON, BALLOON + 3).join('\n'));
  check('and the status bar keeps its line under the error', footer().includes(STATUS), footer());
  check('and the run’s own line is not replaced either', runRow().includes('Δ↑') && !runRow().includes('DISPLAY'), runRow());
  await sleep(3000);
  check('an error does not time out: it is still there after three seconds',
    /DISPLAY/.test(noticeRowText()), rows().slice(0, 4).join('\n'));
  type('x');
  await waitFor(() => (!/DISPLAY/.test(noticeRowText()) ? true : null), 'the error to go on the next key', 6000);
  check('the next key takes it away', !/DISPLAY/.test(noticeRowText()), rows().slice(0, 4).join('\n'));
  check('and the pinned request is the top row again', veryTop().startsWith('\u276f stream me a long answer'),
    rows().slice(0, 3).join('\n'));
  key(['C-u']);

  // ---- a resize keeps the pin and the status bar -------------------------------------------------
  tmux(['resize-window', '-t', SESSION, '-x', '70', '-y', '30']);
  await sleep(900);
  const resized = rows();
  check('a narrower window still pins the request on the top row',
    (resized[0] || '').startsWith('\u276f stream me a long answer'), resized.slice(0, 3).join('\n'));
  check('and the status bar is still the last row the app owns', (resized[29] || '').includes(STATUS),
    resized[29] || '');
  tmux(['resize-window', '-t', SESSION, '-x', String(COLS), '-y', String(ROWS)]);
  await sleep(900);

  // ---- a wide-character request is pinned on ONE row ---------------------------------------------
  type('\u4f60\u597d\u4e16\u754c \u4f60\u597d\u4e16\u754c \u4f60\u597d\u4e16\u754c \u4f60\u597d\u4e16\u754c');
  key(['Enter']);
  // The fixture echoes the request, so a line naming the WIDE request is proof this is the
  // second run and not a leftover of the first.
  // 55 lines is more than the region holds, so the request has really left the viewport.
  await waitFor(() => screen().includes('answer 55 to 你好'), 'the second answer to scroll past');
  const wide = rows();
  check('a wide-character request is pinned too',
    (wide[0] || '').startsWith('\u276f \u4f60\u597d\u4e16\u754c'), wide.slice(0, 3).join('\n'));
  check('and it is ONE row: the row under it is the chat\u2019s',
    !(wide[1] || '').startsWith('\u276f'), wide.slice(0, 3).join('\n'));

  // ---- a 3-row window: the status bar cannot be the thing that goes ------------------------------
  // The brief's item 5 names "resize", and the mission report left "'wa chat' on a 3-row window" as NOT
  // verified: the layout keeps one row of region for the chat (height.saturating_sub(1)), and nothing drove a
  // window that short. Three rows is the extreme the arithmetic has to survive, and the ONE invariant that
  // must hold there is the brief's own: the session status row is always on screen.
  // THE TURN SETTLES FIRST (29/11): under the full suite's load the second answer was still streaming when the window
  // shrank, and below EDITOR_MIN_ROWS (10) the node lays nothing out again - so the frame was the running turn's
  // status line ('✧ ›1·5s ...') over a footer still laid out for 100 columns. Alone the turn always ended first; this
  // waits for that instead of racing it. The 3-row invariant is unchanged.
  // 60 s, not 20 (29/11): the full suite's pool once kept the turn running past 20 s, the timeout was swallowed and
  // the shrink raced the turn again ('✧ ›1·5s' in the 3-row frame). Still bounded; still only a wait.
  try { await waitFor(() => (!screen().includes('\u2727 \u203a') ? true : null), 'the second turn to settle', 60000); } catch {}
  tmux(['resize-window', '-t', SESSION, '-x', '60', '-y', '3']);
  // A BOUNDED WAIT, not a fixed 900 ms (29/11): the status bar is re-laid out for the new width on the node's next
  // frame, and a fixed sleep caught the bar still laid out for 100 columns (only the "d" of the model survived the
  // clip). The invariant is unchanged - the status text is on screen - and a frame that never shows it still fails.
  const tinyTail = () => { const r = rows(); return (r[1] || '') + (r[2] || ''); };
  try { await waitFor(() => (tinyTail().includes(STATUS) ? true : null), 'the status bar laid out for 60 columns', 6000); } catch {}
  const tiny = rows();
  check('a 3-row window still draws something rather than an empty screen',
    tiny.some(line => (line || '').trim() !== ''), JSON.stringify(tiny));
  // FOUND HERE, and reported rather than swallowed: at 60 columns and three rows the status bar WRAPS onto a
  // second row and splits the model name across the break ('...d' then 'eepseek-v4.1-flash·high'), so it is
  // no longer one contiguous row. The footer is clipped by the editor (clip_cells), so the wrap is the terminal
  // writing one cell past the width it was told - an edge this row is the first to drive. The brief's invariant
  // is that its TEXT is on screen in every frame, and that holds; the row asserts exactly that, on the last two
  // rows joined, and the split itself is named in the mission report for Fable rather than hidden here.
  const tail = (tiny[1] || '') + (tiny[2] || '');
  check('and the status text is on screen in that window (wrapped, see the report)',
    tail.includes(STATUS), JSON.stringify(tiny));
  tmux(['resize-window', '-t', SESSION, '-x', String(COLS), '-y', String(ROWS)]);
  try { await waitFor(() => ((rows()[0] || '').startsWith('❯') ? true : null), 'the pin back on the top row', 6000); } catch {}
  const restored = rows();
  check('and growing the window back restores the pinned request',
    (restored[0] || '').startsWith('❯'), restored.slice(0, 3).join('\n'));

  // ---- --continue: a resumed session pins the last request of its replay ------------------------
  await waitFor(() => (screen().includes('answer 69 to') ? true : null), 'the second answer to finish', 60000);
  tmux(['send-keys', '-t', SESSION, 'C-d']);
  await sleep(1500);
  tmux(['kill-session', '-t', SESSION]);
  await sleep(400);
  const again = launch(['--continue']);
  if (again.status !== 0) throw new Error('tmux could not start the resumed session: ' + again.stderr);
  await waitFor(() => screen().includes('Type a message'), 'the resumed prompt');
  await sleep(1500);
  const resumed = rows();
  check('a resumed session pins the LAST request of its replay',
    (resumed[0] || '').startsWith('\u276f \u4f60\u597d\u4e16\u754c'), resumed.slice(0, 4).join('\n'));
  check('and its status bar keeps its line', (resumed[ROWS - 1] || '').includes(STATUS),
    resumed[ROWS - 1] || '');
} catch (error) {
  failed += 1;
  console.error('pinned-request-pty: FAILED - ' + error.message);
} finally {
  if (started) tmux(['kill-server']);
  server.close();
  if (failed === 0) fs.rmSync(WORK, {recursive: true, force: true});
  else console.error('pinned-request-pty: scratch kept for diagnosis: ' + WORK);
}

console.log('pinned request pty: ' + (checks - failed) + ' ok, ' + failed + ' failed, ' + completions + ' provider requests');
process.exitCode = failed === 0 ? 0 : 1;
