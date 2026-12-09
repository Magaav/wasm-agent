#!/usr/bin/env node
// CLICK-AND-DRAG SELECTS TEXT IN THE INPUT BOX (drag-selects-in-the-input; Victor 30/11: "we cannot click
// and drag and select text inside the text-area. we can with shift and the keyboard but we cannot with
// mouse").
//
// The editor HAS had the arithmetic since 18/11 (rust/wa-term/src/terminal_editor.rs: index_at, click,
// select, and the unit test a_mouse_drag_over_the_box_selects_between_the_two_cells). What that test
// cannot see is the WIRING between the terminal's mouse reports and the editor: which region of the
// screen a report belongs to, and whether the gesture it lands on is the draft's. So this row drives the
// REAL binary in a REAL pty (a private tmux server) with the SGR reports a terminal sends - press,
// button-motion, release - over the box, and reads the screen back:
//
//   A. idle, one line of draft: the crossed cells are highlighted, and Ctrl+C says "Copied N characters"
//      with N the count of the text that was crossed;
//   B. a multi-line draft: the same across two draft rows;
//   C. wide characters: a drag over CJK highlights them whole (one index per cell of one character);
//   D. after a resize: the same, at the new geometry;
//   E. mid-run: the same while an answer is streaming;
//   F. the keyboard's own rules: typing replaces the selection, a click clears it;
//   G. a drag that leaves the box: the PRESS decides the region - a press in the box keeps the selection
//      in the box (clamped to the draft's start or end, as every editor does), and a press in the chat
//      keeps it in the chat (clamped to the chat's last row). Nothing selects across the boundary.
//
// MEASURED ON THE BASE (a9720555, before the fix): A-G all failed - a press over the box did nothing at
// all, not even moving the cursor, while the same press+drag over the chat selected (so the reports
// arrived and the chat's own selection worked). See REPORT.md for the bisect.
//
// Same isolation as scripts/test-wheel-lines-pty.mjs: the real binary in a PRIVATE tmux server, a local
// SSE fixture that must have served the run, env -i with an allow-list, and a scratch HOME that refuses
// to be the real one. Run: WA_BIN=<wa binary> node scripts/test-drag-selects-pty.mjs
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
  console.error('drag-selects: no scratch root outside ' + REAL_HOME + '; refusing to run');
  process.exit(2);
}
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'wa-drag-selects-'));
const HOME = path.join(WORK, 'home');
fs.mkdirSync(HOME, {recursive: true});
if (path.resolve(HOME) === path.resolve(REAL_HOME) || HOME.startsWith(REAL_HOME + path.sep)) {
  console.error('drag-selects: refusing to run with HOME inside the real ' + REAL_HOME);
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

// ---- the fixture: one answer, and a HELD one for the mid-run case --------------------------------
// A prompt that contains "SLOW" gets no answer until the row lets the stream go: the model call is in
// flight and the box is drawn and typed into, which is the state Victor's own terminal is in most of
// the time (the same shape as scripts/test-status-midrun-pty.mjs's held completion).
const SLOW = /SLOW/;
const ANSWER = 'A short answer, so the chat has rows above the box.';
let served = 0;
const held = [];
const server = http.createServer((req, res) => {
  const pieces = [];
  req.on('data', piece => pieces.push(piece));
  req.on('end', () => {
    if (!String(req.url || '').includes('completions')) {
      res.writeHead(200, {'content-type': 'application/json'}).end('{"nodes":[]}');
      return;
    }
    served += 1;
    const slow = SLOW.test(Buffer.concat(pieces).toString('utf8'));
    const write = () => {
      res.writeHead(200, {'content-type': 'text/event-stream', 'cache-control': 'no-cache'});
      const chunk = (delta, finish) => 'data: ' + JSON.stringify({id: 'drag-' + served,
        choices: [{index: 0, delta, finish_reason: finish || null}]}) + '\n\n';
      res.write(chunk({role: 'assistant', content: ANSWER}));
      res.write(chunk({}, 'stop'));
      res.write('data: [DONE]\n\n');
      res.end();
    };
    if (slow) { held.push(write); return; }
    write();
  });
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const PORT = server.address().port;

const ENV = {
  PATH: '/usr/bin:/bin', HOME, TERM: 'xterm-256color', LANG: 'C.UTF-8',
  WASM_AGENT_HOME: HOME, WASM_AGENT_LUA_ROOT: REPO, WA_LOADED_SOURCES_OUT: process.env.WA_LOADED_SOURCES_OUT || '',
  WASM_AGENT_PROVIDER: 'opencode-go',
  WASM_AGENT_LLM_BASE_URL: 'http://127.0.0.1:' + PORT,
  WASM_AGENT_LLM_API_KEY: 'test-only',
  WASM_AGENT_LLM_MODEL: 'deepseek-v4.1-flash',
  WASM_AGENT_PI_MODELS_STORE: path.join(WORK, 'no-models-store'),
  WASM_AGENT_RENDEZVOUS: '', WASM_AGENT_RELAY: '', WASM_AGENT_MANAGED: '0',
  WASM_AGENT_PROVIDER_RETRIES: '0', WA_SKIP_UPDATE_CHECK: '1',
  // A test build has no codemode assets embedded, and a turn then raises a STICKY error notice ("code
  // mode unavailable") that owns the notice row and hides the copy notice this row reads. Code mode is
  // not what this row is about, so it is off (docs/CODEMODE.md).
  WASM_AGENT_CLI_OPENING: 'off', WASM_AGENT_CODEMODE: 'off',
  COLUMNS: '80', LINES: '40',
};

if (spawnSync('tmux', ['-V'], {encoding: 'utf8'}).status !== 0) {
  console.log('SKIP test-drag-selects-pty: no tmux on PATH, and this test reads a real pty through it');
  server.close();
  fs.rmSync(WORK, {recursive: true, force: true});
  process.exit(0);
}

const {tmux} = tmuxSession('wa-drag-selects');
const SESSION = 'drag';
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const plain = () => String(tmux(['capture-pane', '-p', '-t', SESSION]).stdout || '').replace(/\r/g, '').split('\n');
const painted = () => String(tmux(['capture-pane', '-p', '-e', '-t', SESSION]).stdout || '').replace(/\r/g, '').split('\n');
const send = bytes => tmux(['send-keys', '-t', SESSION, '-l', bytes]);
const key = name => tmux(['send-keys', '-t', SESSION, name]);
const press = (col, row) => '\x1b[<0;' + col + ';' + row + 'M';
const release = (col, row) => '\x1b[<0;' + col + ';' + row + 'm';
// Button 1 down and the pointer moved: SGR button 32 (the terminal's "motion with a button down").
const drag = (col, row) => '\x1b[<32;' + col + ';' + row + 'M';
async function waitFor(predicate, label, timeout = 60000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    let value = null;
    try { value = predicate(); } catch { value = null; }
    if (value) return value;
    if (Date.now() > deadline) throw new Error('timed out waiting for ' + label + '\n' + plain().join('\n'));
    await sleep(100);
  }
}
const soft = (predicate, label, timeout = 15000) => waitFor(predicate, label, timeout).catch(() => null);

// ---- reading the screen ---------------------------------------------------------------------------
const RULE = /^─{20,}$/;
// The input box: the rows between its two full-width rules (the last two on screen).
function box(rows = plain()) {
  const rules = rows.map((row, index) => (RULE.test(row.trimEnd()) ? index : -1)).filter(index => index >= 0);
  if (rules.length < 2) return null;
  const [top, bottom] = rules.slice(-2);
  return {top, bottom, body: rows.slice(top + 1, bottom)};
}
// Every character of a painted row, one entry per CELL: its character, its width in cells, the 1-based
// column of its first cell, and whether it is drawn in reverse video (what a selection is).
function cells(paintedRow) {
  const out = [];
  let col = 1;
  let reverse = false;
  let i = 0;
  while (i < paintedRow.length) {
    const ch = paintedRow[i];
    if (ch === '\x1b') {
      const next = paintedRow[i + 1];
      if (next === '[') {
        let j = i + 2;
        while (j < paintedRow.length && !/[@-~]/.test(paintedRow[j])) j += 1;
        const body = paintedRow.slice(i + 2, j);
        const final = paintedRow[j];
        if (final === 'm') {
          for (const param of body.split(';').map(n => Number(n || 0))) {
            if (param === 0) reverse = false;
            else if (param === 7) reverse = true;
            else if (param === 27) reverse = false;
          }
        }
        i = j + 1;
        continue;
      }
      if (next === ']') { // OSC: to BEL, or to ST
        let j = i + 2;
        while (j < paintedRow.length && paintedRow[j] !== '\x07' && paintedRow[j] !== '\x1b') j += 1;
        i = paintedRow[j] === '\x1b' ? j + 2 : j + 1;
        continue;
      }
      i += 2;
      continue;
    }
    out.push({ch, width: cellWidth(ch), col, reverse});
    col += cellWidth(ch);
    i += 1;
  }
  return out;
}
// The terminal cells a character takes: rust/wa-text's cell_width, the one measure the editor uses.
function cellWidth(ch) {
  const cp = ch.codePointAt(0);
  if ((cp >= 0x300 && cp <= 0x36f) || (cp >= 0x1ab0 && cp <= 0x1aff) || (cp >= 0xfe00 && cp <= 0xfe0e) || (cp >= 0x200b && cp <= 0x200d)) return 0;
  if ((cp >= 0x1100 && cp <= 0x115f) || (cp >= 0x2e80 && cp <= 0xa4cf) || (cp >= 0xac00 && cp <= 0xd7a3)
    || (cp >= 0xf900 && cp <= 0xfaff) || (cp >= 0xfe10 && cp <= 0xfe6f) || (cp >= 0xff01 && cp <= 0xff60)) return 2;
  return 1;
}
const textOf = row => cells(row).map(c => c.ch).join('');
// What is drawn in reverse video in the CHAT (the rows above the input box): the chat's selection.
const reversedInChat = top => painted().slice(0, top).map(row => reversedOf(row)).join('');
// What is drawn in reverse video on a painted row: the selection, and nothing else.
const reversedOf = row => cells(row || '').filter(c => c.reverse).map(c => c.ch).join('');
// The 1-based cell column of character index of a painted row.
function columnOf(row, index) {
  let col = 1;
  for (let i = 0; i < index; i += 1) col += cellWidth(row[i]);
  return col;
}
// The box body rows (1-based screen rows) and cell columns of the two needles, as a drag needs them.
// Both needles are in the DRAFT the test typed, so a miss is the screen's, not the test's.
async function place(from, to) {
  const shape = await waitFor(() => {
    const seen = box();
    if (!seen) return null;
    return seen.body.some(row => row.includes(from)) && seen.body.some(row => row.includes(to)) ? seen : null;
  }, 'the draft to show ' + JSON.stringify(from) + ' and ' + JSON.stringify(to));
  const fromRow = shape.body.findIndex(row => row.includes(from));
  const toRow = shape.body.findIndex(row => row.includes(to));
  const fromText = shape.body[fromRow];
  const toText = shape.body[toRow];
  const fromIndex = fromText.indexOf(from);
  const toIndex = toText.indexOf(to) + to.length - 1;
  return {
    fromRow: shape.top + 1 + fromRow + 1, fromCol: columnOf(fromText, fromIndex),
    toRow: shape.top + 1 + toRow + 1, toCol: columnOf(toText, toIndex) + cellWidth(toText[toIndex]) - 1,
  };
}
// One drag: the press, the motion a terminal sends while the button is down, and the release.
async function dragAcross(from, to) {
  const at = await place(from, to);
  send(press(at.fromCol, at.fromRow));
  await sleep(120);
  const steps = 4;
  for (let step = 1; step <= steps; step += 1) {
    const row = Math.round(at.fromRow + (at.toRow - at.fromRow) * step / steps);
    const col = Math.round(at.fromCol + (at.toCol - at.fromCol) * step / steps);
    send(drag(col, row));
    await sleep(60);
  }
  await sleep(120);
  send(release(at.toCol, at.toRow));
  await sleep(400);
  return at;
}
// The "Copied N characters" notice, as the reader sees it (a balloon over the top rows).
const copied = () => {
  const found = plain().join('\n').match(/Copied (\d+) character/);
  return found ? Number(found[1]) : null;
};
async function saysCopied(count, label) {
  const got = await soft(() => (copied() === count ? count : null), label, 8000);
  check(label, got === count, 'the notice says ' + JSON.stringify(copied()) + ', expected ' + count + '\n' + plain().join('\n'));
}
// Every case starts from the text it typed and nothing else: Ctrl+A selects the whole draft (all of it,
// multi-line included - Ctrl+U is a line kill) and Backspace deletes it.
const clear = async () => { send('\x01'); await sleep(80); send('\x7f'); await sleep(350); };

try {
  const command = ['env', '-i', ...Object.entries(ENV).map(([k, v]) => k + '=' + v),
    BIN, '--db', path.join(WORK, 'ledger.db'), 'chat'].join(' ');
  tmux(['kill-server']);
  const started = tmux(['new-session', '-d', '-s', SESSION, '-x', '80', '-y', '40', command]);
  if (started.status !== 0) throw new Error('tmux could not start the session: ' + started.stderr);
  await waitFor(() => box(plain()), 'the input box to be drawn');
  // ONE turn first: the chat then has rows of its own above the box, which the drags below are read
  // against (and the cross-region case needs a chat row to press).
  send('hello'); await sleep(500);
  send('\r');
  await waitFor(() => plain().some(row => row.includes(ANSWER)), 'the first answer to be drawn');
  await sleep(400);

  // ---- A. idle, one line ---------------------------------------------------------------------------
  const line = 'select this word';
  send(line); await sleep(500);
  let at = await dragAcross('this', 'word');
  let highlighted = reversedOf(painted()[at.fromRow - 1]);
  check('a drag across two words in the box highlights what it crossed', highlighted === 'this word',
    'highlighted: ' + JSON.stringify(highlighted) + ' on row ' + at.fromRow);
  send('\x03');
  await saysCopied('this word'.length, 'and Ctrl+C copies it: "Copied 9 characters"');

  // ---- F1. typing replaces the selection -----------------------------------------------------------
  await clear();
  send(line); await sleep(400);
  at = await dragAcross('this', 'word');
  send('X'); await sleep(500);
  // The whole row, not a substring: a press that only MOVED the cursor would leave "select Xthis word"
  // and still contain "select X", which once passed this check on a build where the drag did nothing.
  check('typing replaces the selection, as the keyboard\'s selection does',
    textOf(painted()[at.fromRow - 1]).trimEnd() === '❯ select X' && reversedOf(painted()[at.fromRow - 1]) === '',
    'the box row: ' + JSON.stringify(textOf(painted()[at.fromRow - 1])));

  // ---- F2. a click clears the selection ------------------------------------------------------------
  await clear();
  send(line); await sleep(400);
  at = await dragAcross('this', 'word');
  const before = reversedOf(painted()[at.fromRow - 1]);
  send(press(at.toCol + 1, at.fromRow)); await sleep(100);
  send(release(at.toCol + 1, at.fromRow)); await sleep(500);
  const after = reversedOf(painted()[at.fromRow - 1]);
  check('a click clears the selection', before === 'this word' && after === '',
    'before the click: ' + JSON.stringify(before) + ', after it: ' + JSON.stringify(after));

  // ---- B. a multi-line draft ------------------------------------------------------------------------
  await clear();
  send('first line'); send('\n'); send('second line'); await sleep(600);
  const two = await place('line', 'second');
  send(press(two.fromCol, two.fromRow)); await sleep(120);
  send(drag(two.fromCol + 2, two.fromRow));
  send(drag(two.fromCol + 1, two.fromRow + 1)); await sleep(120);
  send(release(two.toCol, two.toRow)); await sleep(450);
  const firstRowReversed = reversedOf(painted()[two.fromRow - 1]);
  const secondRowReversed = reversedOf(painted()[two.toRow - 1]);
  check('a drag across two draft rows highlights from the press to the pointer, both rows',
    firstRowReversed === 'line' && secondRowReversed === 'second',
    'row ' + two.fromRow + ': ' + JSON.stringify(firstRowReversed) + ', row ' + two.toRow + ': ' + JSON.stringify(secondRowReversed));
  send('\x03');
  await saysCopied('line\nsecond'.length, 'and the copy spans the line break: "Copied 11 characters"');

  // ---- C. wide characters ---------------------------------------------------------------------------
  await clear();
  const wide = '日本語 select this';
  send(wide); await sleep(500);
  at = await dragAcross('日本語', '日本語');
  highlighted = reversedOf(painted()[at.fromRow - 1]);
  check('a drag over wide characters highlights them whole', highlighted === '日本語',
    'highlighted: ' + JSON.stringify(highlighted));
  send('\x03');
  await saysCopied(3, 'and they copy as three characters');

  // ---- D. after a resize ----------------------------------------------------------------------------
  await clear();
  tmux(['resize-window', '-t', SESSION, '-x', '60', '-y', '30']);
  await sleep(900);
  send(line); await sleep(600);
  at = await dragAcross('this', 'word');
  highlighted = reversedOf(painted()[at.fromRow - 1]);
  check('after a resize the drag still lands where the pointer is (60x30)', highlighted === 'this word',
    'highlighted: ' + JSON.stringify(highlighted));
  send('\x03');
  await saysCopied('this word'.length, 'and it still copies');
  tmux(['resize-window', '-t', SESSION, '-x', '80', '-y', '40']);
  await sleep(900);

  // ---- G. a drag that leaves the box ------------------------------------------------------------------
  await clear();
  send(line); await sleep(500);
  const shape = box();
  const bodyRow = shape.body.findIndex(row => row.includes('word'));
  const wordCol = columnOf(shape.body[bodyRow], shape.body[bodyRow].indexOf('word'));
  const pressRow = shape.top + 1 + bodyRow + 1;
  // Press on "word" and drag UP into the chat: the press decides, so the draft's selection runs to its
  // start and the chat gets none of it.
  const chatBefore = reversedInChat(shape.top);
  send(press(wordCol, pressRow)); await sleep(120);
  send(drag(wordCol, Math.max(1, shape.top - 3))); await sleep(120);
  send(drag(wordCol, Math.max(1, shape.top - 6))); await sleep(150);
  send(release(wordCol, Math.max(1, shape.top - 6))); await sleep(500);
  const boxReversed = reversedOf(painted()[pressRow - 1]);
  const chatAfter = reversedInChat(box(plain()).top);
  check('dragging out of the box keeps the selection in the box, clamped to the draft\'s start',
    boxReversed === 'select this w', 'the box row: ' + JSON.stringify(boxReversed));
  check('and the chat above it gains no selection from that drag', chatAfter === chatBefore,
    'before: ' + JSON.stringify(chatBefore.slice(-80)) + ', after: ' + JSON.stringify(chatAfter.slice(-80)));
  send('\x03');
  await saysCopied('select this w'.length, 'Ctrl+C copies the part that was crossed');
  send('\x03');

  // The other way round: a press in the chat and a drag down into the box stays the chat's.
  await clear();
  const welcome = plain().findIndex(row => row.includes(ANSWER));
  if (welcome >= 0) {
    send(press(3, welcome + 1)); await sleep(120);
    send(drag(10, welcome + 1)); await sleep(120);
    send(drag(10, box(plain()).top + 3)); await sleep(150);
    send(release(10, box(plain()).bottom + 1)); await sleep(500);
    const chatPart = painted().slice(0, box(plain()).top).map(row => reversedOf(row)).join('');
    const boxPart = (box(painted()) || {body: []}).body.map(row => reversedOf(row)).join('');
    check('a press in the chat and a drag down into the box stays the chat\'s selection',
      chatPart !== '' && boxPart === '',
      'chat reversed: ' + JSON.stringify(chatPart.slice(0, 60)) + ', box reversed: ' + JSON.stringify(boxPart));
    send('\x1b'); await sleep(300);
  }

  // ---- E. mid-run ------------------------------------------------------------------------------------
  await clear();
  send('SLOW please'); send('\r');
  await waitFor(() => held.length >= 1, 'the run to be in flight (the fixture holds its answer)');
  await waitFor(() => !box(plain()).body.some(row => row.includes('SLOW')), 'the prompt to be submitted');
  await sleep(900);
  send(line); await sleep(700);
  at = await dragAcross('this', 'word');
  highlighted = reversedOf(painted()[at.fromRow - 1]);
  check('mid-run, a drag in the box highlights what it crossed', highlighted === 'this word',
    'highlighted: ' + JSON.stringify(highlighted));
  send('\x03');
  await saysCopied('this word'.length, 'and Ctrl+C copies while the run streams on');

  check('the fixture served every run this row asked for', served >= 2, 'requests served: ' + served);
} catch (error) {
  failed += 1;
  console.error('drag-selects: FAILED - ' + error.message);
} finally {
  for (const finish of held) { try { finish(); } catch {} }
  tmux(['kill-server']);
  server.close();
  if (failed === 0) fs.rmSync(WORK, {recursive: true, force: true});
  else console.error('drag-selects: scratch kept for diagnosis: ' + WORK);
}

console.log('drag-selects pty: ' + (checks - failed) + ' ok, ' + failed + ' failed');
process.exitCode = failed === 0 ? 0 : 1;
