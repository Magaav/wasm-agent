#!/usr/bin/env node
// SWITCHING THREADS IN ONE PROCESS (sessions-is-a-balloon): opened from /sessions, proven on the wire.
//
// Before this, a thread was entered at start and left only by starting the CLI again - /session could
// print the id and nothing else. This drives the REAL binary in a real pty with two seeded sessions and
// a fixture provider, and measures:
//   1. /sessions draws a page with this session marked first;
//   2. Enter on the other session switches: the line says so, and that thread's own rows are drawn;
//   3. a turn typed after the switch lands in the NEW session's ledger, not the old one's (read by a
//      second process, so the check is not the UI's word for it);
//   4. /sessions now offers "<- back to <alpha>" first, and Enter there goes back;
//   5. the turn after going back lands in alpha again.
//
// Isolation is the same as scripts/test-status-midrun-pty.mjs: a scratch HOME outside the real
// ~/.wasm-agent, env -i with an allow-list, and a FAILURE (never a pass) when the fixture served nothing.
//
// Run: WA_BIN=<wa binary> node scripts/test-sessions-switch-pty.mjs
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
  console.error('sessions-switch-pty: no scratch root outside ' + REAL_HOME + '; refusing to run');
  process.exit(2);
}
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'wa-sessions-switch-'));
const HOME = path.join(WORK, 'home');
fs.mkdirSync(HOME, {recursive: true});
const DB = path.join(WORK, 'ledger.db');
if (path.resolve(HOME) === path.resolve(REAL_HOME) || HOME.startsWith(REAL_HOME + path.sep)) {
  console.error('sessions-switch-pty: refusing to run with HOME inside the real ' + REAL_HOME);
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

// ---- the fixture: every completion answers at once, and counts what it served --------------------
const KEY = 'sk-sessions-switch-fixture-key';
let completions = 0;
let release;
// One held completion (the third: two turns have already run above it): the turn that is still running
// while the reader switches away.
const HOLD_MS = 9000;
const server = http.createServer((req, res) => {
  req.on('data', () => {});
  req.on('end', () => {
    const index = completions;
    completions += 1;
    const headers = () => res.writeHead(200, {'content-type': 'text/event-stream', 'cache-control': 'no-cache'});
    const answer = () => {
      if (!res.headersSent) headers();
      res.write('data: ' + JSON.stringify({id: 's', choices: [{index: 0, delta: {role: 'assistant', content: 'answer ' + index}, finish_reason: null}]}) + '\n\n');
      res.write('data: ' + JSON.stringify({id: 's', choices: [{index: 0, delta: {}, finish_reason: 'stop'}]}) + '\n\n');
      res.write('data: [DONE]\n\n');
      res.end();
    };
    // The third answer is HELD: that is the turn a switch happens in the middle of.
    if (index === 2) setTimeout(answer, HOLD_MS);
    else if (index === 3) {
      // Keep delivering events (the interpreter handles switches between them).
      headers();
      const pulse = setInterval(() => res.write('data: ' + JSON.stringify({id:'s', choices:[{index:0,
        delta:{reasoning_content:' thinking'}, finish_reason:null}]}) + '\n\n'), 150);
      release = () => { clearInterval(pulse); release = null; answer(); };
    } else answer();
  });
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const PORT = server.address().port;

const ENV = {
  PATH: '/usr/bin:/bin',
  HOME,
  TERM: 'xterm-256color',
  LANG: 'C.UTF-8',
  WASM_AGENT_HOME: HOME,
  // THE TREE'S OWN LUA, not the copy embedded in whatever binary this is: a row on a worktree must
  // exercise the lua/ the branch carries, or it silently tests the last build instead.
  WASM_AGENT_LUA_ROOT: REPO, WA_LOADED_SOURCES_OUT: process.env.WA_LOADED_SOURCES_OUT || '',
  WASM_AGENT_PROVIDER: 'opencode-go',
  WASM_AGENT_LLM_BASE_URL: 'http://127.0.0.1:' + PORT,
  WASM_AGENT_LLM_API_KEY: KEY,
  WASM_AGENT_LLM_MODEL: 'deepseek-v4.1-flash',
  WASM_AGENT_PI_MODELS_STORE: path.join(WORK, 'no-models-store'),
  WASM_AGENT_RENDEZVOUS: '',
  WASM_AGENT_RELAY: '',
  WASM_AGENT_MANAGED: '0',
  WASM_AGENT_PROVIDER_RETRIES: '0',
  WA_SKIP_UPDATE_CHECK: '1',
  WASM_AGENT_CLI_OPENING: 'off',
  COLUMNS: '100',
  LINES: '44',
};
const ENVLIST = Object.entries(ENV).map(([key, value]) => key + '=' + value);

// ---- two seeded sessions, and a reader that can count a thread's messages from outside ----------
const SEED = path.join(WORK, 'seed.lua');
fs.writeFileSync(SEED, [
  "local json = dofile('lua/vendor/json.lua')",
  "local memory = dofile('lua/core/memory.lua')",
  'memory.setup()',
  "local a = memory.start_session('node-x', 'chat', { user_id = 'master', title = 'alpha' })",
  "local b = memory.start_session('node-x', 'chat', { user_id = 'master', title = 'beta' })",
  // A COMPLETE pair each: a lone user turn is an "unanswered question", and the CLI rightly spends the
  // first seconds recovering it - which would swallow the /sessions this test types.
  "memory.append_turn(a, { role = 'user', content = 'alpha one' })",
  "memory.append_turn(a, { role = 'assistant', content = 'alpha reply' })",
  "memory.append_turn(b, { role = 'user', content = 'beta one' })",
  "memory.append_turn(b, { role = 'assistant', content = 'beta reply' })",
  'print(json.encode({ a = a, b = b }))',
  '',
].join('\n'));
const READ = path.join(WORK, 'read.lua');
fs.writeFileSync(READ, [
  "local json = dofile('lua/vendor/json.lua')",
  "local memory = dofile('lua/core/memory.lua')",
  'memory.setup()',
  'local out = {}',
  'for _, id in ipairs(json.decode(host.getenv("IDS") or "{}")) do',
  '  local s = memory.session(id)',
  '  out[#out + 1] = { count = memory.message_count(id), title = s and s.title or "" }',
  'end',
  'print(json.encode(out))',
  '',
].join('\n'));

function lua(script, extraEnv = {}) {
  const run = spawnSync('env', ['-i', ...ENVLIST, ...Object.entries(extraEnv).map(([k, v]) => k + '=' + v),
    BIN, '--db', DB], {encoding: 'utf8', timeout: 120000});
  if (run.status !== 0) throw new Error('lua ' + script + ' failed: ' + (run.stderr || run.stdout));
  return String(run.stdout || '').trim().split('\n').pop();
}
const ids = JSON.parse(lua(SEED, {WA_SCRIPT: SEED}));
const counts = () => JSON.parse(lua(READ, {WA_SCRIPT: READ, IDS: JSON.stringify([ids.a, ids.b])}));

const HAVE_TMUX = spawnSync('tmux', ['-V'], {encoding: 'utf8'}).status === 0;
if (!HAVE_TMUX) {
  console.log('SKIP test-sessions-switch-pty: no tmux on PATH, and this test reads a real pty through it');
  server.close();
  fs.rmSync(WORK, {recursive: true, force: true});
  process.exit(0);
}

const {tmux} = tmuxSession('wa-sessions-switch');
const SESSION = 'sw';
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
// SGR mouse gestures, including the release (1-based column and row).
const click = (col, row) => `\x1b[<0;${col};${row}M\x1b[<0;${col};${row}m`;

const drag = (start, end, row) => `\x1b[<0;${start};${row}M\x1b[<32;${end};${row}M\x1b[<0;${end};${row}m`;
const screen = () => String(tmux(['capture-pane', '-p', '-t', SESSION]).stdout || '').replace(/\r/g, '');
async function waitFor(predicate, label, timeout = 90000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    let value = null;
    try { value = predicate(); } catch { value = null; }
    if (value) return value;
    if (Date.now() > deadline) throw new Error('timed out waiting for ' + label + '\n--- screen ---\n' + screen());
    await sleep(60);
  }
}

let started = false;
try {
  const command = ['env', '-i', ...ENVLIST, BIN, '--db', DB, 'chat', '--session', ids.a].join(' ');
  const launch = tmux(['new-session', '-d', '-s', SESSION, '-x', '100', '-y', '44', '-c', WORK, command]);
  if (launch.status !== 0) throw new Error('tmux could not start the session: ' + launch.stderr);
  started = true;
  // tmux records an OSC 52 copy in its own buffer only when it is told to - set before the first copy.
  tmux(['set-option', '-t', SESSION, 'set-clipboard', 'on']);
  await waitFor(() => screen().includes('Type a message'), 'the prompt');
  await waitFor(() => screen().includes('alpha one'), 'the resumed thread', 30000);
  check('the chat opens on alpha and draws its row', true);

  // ---- 1. the page, from /sessions ---------------------------------------------------------------
  tmux(['send-keys', '-t', SESSION, '/sessions', 'Enter']);
  await waitFor(() => screen().includes('beta'), 'the sessions page', 30000);
  check('the page lists the other session', true);

  // ---- 2. Enter on beta switches ----------------------------------------------------------------
  tmux(['send-keys', '-t', SESSION, 'Down']);
  await sleep(200);
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  await waitFor(() => screen().includes('switched to beta'), 'the switch line', 30000);
  check('the switch says where it went', true);
  await waitFor(() => screen().includes('beta one'), 'beta thread drawn', 30000);
  check('the thread that was switched to is drawn', true);

  // ---- 3. a turn typed now lands in BETA --------------------------------------------------------
  const before = counts();
  tmux(['send-keys', '-t', SESSION, 'after the switch', 'Enter']);
  await waitFor(() => completions >= 1, 'the model call after the switch', 60000);
  await waitFor(() => screen().includes('answer 0'), 'the answer after the switch', 60000);
  const after = counts();
  check('the turn after the switch landed in beta', after[1].count === before[1].count + 2, 'counts ' + JSON.stringify(before) + ' -> ' + JSON.stringify(after));
  check('and not in alpha', after[0].count === before[0].count, 'counts ' + JSON.stringify(before) + ' -> ' + JSON.stringify(after));

  // ---- 4. the way back --------------------------------------------------------------------------
  tmux(['send-keys', '-t', SESSION, '/sessions', 'Enter']);
  await waitFor(() => screen().includes('back to alpha'), 'the back row', 30000);
  check('the page offers the way back', true);
  // The panel needs its keys on the screen it drew: a key sent in the same instant the row appears is read
  // by the prompt behind it.
  await sleep(800);
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  await waitFor(() => screen().includes('switched to alpha'), 'the switch back', 30000);
  check('Enter on the back row returns', true);
  // ---- 5. and a turn now lands in ALPHA ---------------------------------------------------------
  const before2 = counts();
  tmux(['send-keys', '-t', SESSION, 'back again', 'Enter']);
  await waitFor(() => completions >= 2, 'the model call after going back', 60000);
  await waitFor(() => screen().includes('answer 1'), 'the answer after going back', 60000);
  const after2 = counts();
  check('the turn after going back landed in alpha', after2[0].count === before2[0].count + 2, 'counts ' + JSON.stringify(before2) + ' -> ' + JSON.stringify(after2));
  check('and not in beta', after2[1].count === before2[1].count, 'counts ' + JSON.stringify(before2) + ' -> ' + JSON.stringify(after2));

  // ---- 6. c copies the id of the row the cursor is on, and does not switch --------------------
  tmux(['send-keys', '-t', SESSION, '/sessions', 'Enter']);
  await waitFor(() => screen().includes('f filters'), 'the page with its keys', 30000);
  check('the page names its keys', true);
  await sleep(800);
  // The transcript above the page already says "switched to beta" from step 2, so the count is what
  // says whether THIS key moved the reader: a copy that picked a row would add one.
  const switches_before = (screen().match(/switched to/g) || []).length;
  // The confirmation is on the PAGE (Victor 29/11: a page's messages stay in the page), and it names what
  // it sent: an id is 36 characters.
  const copied_before = (screen().match(/Copied \(/g) || []).length;
  tmux(['send-keys', '-t', SESSION, 'c']);
  await waitFor(() => (screen().match(/Copied \(/g) || []).length > copied_before, 'the copy confirmation', 30000);
  check('c copies the id of this session and says so', screen().includes('Copied (36 characters)'));
  const switches_after = (screen().match(/switched to/g) || []).length;
  check('and a copy does not switch', switches_after === switches_before,
    'switch lines ' + switches_before + ' -> ' + switches_after);
  // ---- 6b. A CLICK ON A ROW COPIES ITS ID, ON THE PAGE (Victor 29/11, moved from bfad0cea1's "the mouse is the
  // terminal's"). The page keeps mouse reports on; a click goes over the wire (`menu_mouse`) and a row that
  // copies answers the page as `c` does: the id goes out as OSC 52 (tmux keeps it in its buffer, set-clipboard
  // on above), the page itself says so, and nothing switches or closes.
  const mouseFlags = () => String(tmux(['display-message', '-p', '-t', SESSION,
    '#{mouse_any_flag}#{mouse_button_flag}#{mouse_standard_flag}']).stdout || '').trim();
  check('while the page is open the mouse reports stay on', !/^0+$/.test(mouseFlags()), 'mouse flags ' + mouseFlags());
  const row_here = screen().split(String.fromCharCode(10)).findIndex(line => line.includes('* alpha'));
  check('the row of this session is on the screen', row_here > 0, 'row ' + row_here);
  const switches_click = (screen().match(/switched to/g) || []).length;
  tmux(['set-buffer', 'nothing copied yet']);
  const buffer = () => String(tmux(['show-buffer']).stdout || '');
  const label = screen().split('\n')[row_here].indexOf('alpha') + 1;
  tmux(['send-keys', '-t', SESSION, '-l', drag(label, label + 4, row_here + 1)]);
  await waitFor(() => buffer() === 'alpha', 'the dragged label, not the row id', 15000);
  check('dragging on a copy target copies only the displayed text', buffer() === 'alpha' && screen().includes('f filters'));
  tmux(['send-keys', '-t', SESSION, '-l', click(6, row_here + 1)]);
  try { await waitFor(() => (buffer() === ids.a ? true : null), 'the clicked id on the clipboard', 15000); } catch {}
  check('a click on a row copies that row\'s id (OSC 52)', buffer() === ids.a, 'buffer ' + JSON.stringify(buffer()) + ', wanted ' + ids.a);
  await waitFor(() => screen().includes('f filters'), 'the page back after the click', 15000);
  check('the page itself says what was copied', screen().includes('Copied (36 characters)'));
  check('a click on a row does not switch the session', (screen().match(/switched to/g) || []).length === switches_click);
  check('and does not close the page', screen().includes('f filters'));

  // The panel's cancel is a DOUBLE Esc (one is the first byte of a sequence): one would leave the page
  // drawn and swallow the next command. Pressed twice, and waited for, before the next step.
  tmux(['send-keys', '-t', SESSION, 'Escape', 'Escape']);
  await waitFor(() => !screen().includes('f filters'), 'the page to close', 15000);
  check('a double Esc closes the page', true);
  check('and the chat keeps its mouse reports', !/^0+$/.test(mouseFlags()), 'mouse flags ' + mouseFlags());

  // ---- 7. r renames the thread, and the ledger agrees ---------------------------------------
  tmux(['send-keys', '-t', SESSION, '/sessions', 'Enter']);
  await waitFor(() => screen().includes('f filters'), 'the page again', 30000);
  await sleep(800);
  tmux(['send-keys', '-t', SESSION, 'r']);
  await waitFor(() => screen().includes('Enter saves'), 'the rename field', 30000);
  check('r opens the name field', true);
  await sleep(400);
  tmux(['send-keys', '-t', SESSION, 'alpha renamed', 'Enter']);
  await waitFor(() => screen().includes('renamed to alpha renamed'), 'the rename confirmation', 30000);
  check('Enter in the field renames and says so', true);
  check('the ledger holds the new name', counts()[0].title === 'alpha renamed',
    'titles ' + JSON.stringify(counts().map(entry => entry.title)));
  // The list came back after the rename (that is the design: an action letter finishes the page and the
  // arm re-opens it), so the reader closes it before typing a message.
  tmux(['send-keys', '-t', SESSION, 'Escape', 'Escape']);
  await sleep(600);

  // ---- 8. the filter: a name from the key, and a name on the command line -------------------------
  tmux(['send-keys', '-t', SESSION, '/sessions', 'Enter']);
  await waitFor(() => screen().includes('f filters'), 'the page with its keys', 30000);
  await sleep(700);
  tmux(['send-keys', '-t', SESSION, 'f']);
  await waitFor(() => screen().includes('Filter sessions'), 'the filter field', 30000);
  check('f opens the filter field', true);
  await sleep(400);
  tmux(['send-keys', '-t', SESSION, 'beta']);
  await sleep(300);
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  await waitFor(() => screen().includes('filtered: beta'), 'the narrowed list', 30000);
  check('the list comes back narrowed, and says so', true);
  check('and the row the filter kept is beta', screen().includes('beta'), 'the narrowed page must show beta');
  tmux(['send-keys', '-t', SESSION, 'Escape', 'Escape']);
  await sleep(600);
  // The command line carries the same filter, which is the pipe's own spelling.
  tmux(['send-keys', '-t', SESSION, '/sessions alpha', 'Enter']);
  await waitFor(() => screen().includes('filtered: alpha'), 'the narrowed list from the line', 30000);
  check('/sessions <name> narrows it without a key', true);
  tmux(['send-keys', '-t', SESSION, 'Escape', 'Escape']);
  await sleep(600);

  // ---- 8. a RUNNING turn: pick another session mid-run - the VIEW moves now, the turn stays in its session ----
  // P0 turn-owns-its-session (Victor 29/11, "fundamental"). Until 30/11 a pick mid-run was QUEUED and made when the
  // turn ended (this step asserted "switches nothing yet"). Now the pick moves the screen at the turn's next event:
  // beta is drawn, alpha's turn keeps running with its drawing muted, every row it writes lands in alpha, and going
  // back to alpha draws the answer from the ledger.
  const before3 = counts();
  await waitFor(() => screen().includes('Type a message'), 'the prompt before the slow turn', 30000);
  await sleep(400);
  tmux(['send-keys', '-t', SESSION, 'a slow one']);
  await sleep(400);
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  await waitFor(() => completions >= 3, 'the held model call', 60000);
  // Left is a reader action, not a slash line queued behind the held request.
  tmux(['send-keys', '-t', SESSION, 'Left']);
  await waitFor(() => screen().includes('This session') && screen().includes('1 running'), 'Fleet during a run', 8000);
  const fleet = screen().trimEnd().split('\n');
  check('Fleet takes rows 1 through 44, without the chat or composer',
    fleet.length === 44 && fleet[0].startsWith('Fleet') && fleet[43].includes('Esc Back') &&
    !screen().includes('a slow one') && !screen().includes('Type a message'), screen());
  tmux(['send-keys', '-t', SESSION, 'Escape']);
  await waitFor(() => !screen().includes('This session') && screen().includes('a slow one'), 'one Esc restores alpha', 5000);
  check('Esc returned to the session, not a new run', completions === 3);
  // The turn is in flight now (its answer is held for HOLD_MS). The reader opens the list over it.
  tmux(['send-keys', '-t', SESSION, '/sessions', 'Enter']);
  await waitFor(() => (screen().includes('Sessions (') && screen().includes('Enter switches now') ? true : null), 'the list mid-run', 8000);
  check('it marks alpha, the session the turn runs in, as here', screen().includes('* alpha'), screen());
  check('the list opens while the turn runs and says a pick switches now', !screen().includes('answer 2'),
    'the held answer was already on screen: the list did not open mid-run');
  const listed = screen().split('\n');
  const betaRow = listed.findIndex(line => /^\s*[›>]?\s*beta\b/.test(line.replace(/^[│\s]*/, '')) || line.includes(' beta '));
  const hereRow = listed.findIndex(line => line.includes('* alpha'));
  tmux(['send-keys', '-t', SESSION, betaRow > hereRow ? 'Down' : 'Up']);
  await sleep(300);
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  await waitFor(() => (screen().includes('viewing beta') ? true : null), 'the view moving to beta mid-turn', HOLD_MS + 30000);
  check('a pick mid-run moves the view to beta while the turn runs', true);
  // Esc while beta is on screen is not a stop for alpha's turn (item 5).
  await sleep(300);
  tmux(['send-keys', '-t', SESSION, 'Escape']);
  await sleep(300);
  // (step 7 renamed alpha to "alpha renamed")
  await waitFor(() => (/the turn in alpha[^\n]* finished/.test(screen()) ? true : null), 'the turn in alpha finishing', 60000);
  check('the turn in alpha finishes and says where its answer is - an Esc in beta did not stop it', true);
  check('and none of its answer was drawn over beta', !screen().includes('answer 2'), screen());
  const after3 = counts();
  check('its turn landed in alpha, where it started', after3[0].count === before3[0].count + 2,
    'counts ' + JSON.stringify(before3) + ' -> ' + JSON.stringify(after3));
  check('not in the thread the reader was looking at', after3[1].count === before3[1].count,
    'counts ' + JSON.stringify(before3) + ' -> ' + JSON.stringify(after3));
  // Back to alpha: its answer is there, complete, drawn from the ledger.
  await waitFor(() => screen().includes('Type a message'), 'the prompt in beta', 30000);
  tmux(['send-keys', '-t', SESSION, '/sessions', 'Enter']);
  await waitFor(() => (screen().includes('Sessions (') ? true : null), 'the list in beta', 8000);
  const listed2 = screen().split('\n');
  const alphaRow = listed2.findIndex(line => / alpha\b/.test(line) && !line.includes('* '));
  const hereRow2 = listed2.findIndex(line => line.includes('* beta'));
  tmux(['send-keys', '-t', SESSION, alphaRow > hereRow2 ? 'Down' : 'Up']);
  await sleep(300);
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  await waitFor(() => (screen().includes('answer 2') ? true : null), 'alpha drawn again with its answer', 30000);
  check('back in alpha, the answer the turn gave while beta was on screen is there', true);

  // A second console's live run: the fleet picker must use the normal local
  // switch, not merely draw its name. The real steering and presence rows are
  // confined to this scratch ledger.
  const live = path.join(WORK, 'live.lua');
  fs.writeFileSync(live, [
    "local memory = dofile('lua/core/memory.lua')",
    'memory.setup()',
    "local id = host.getenv('TARGET')",
    'memory.presence_begin(id)',
    "dofile('lua/core/steering.lua').begin('master',id,'fixture-run')",
  ].join('\n'));
  lua(live, {WA_SCRIPT: live, TARGET: ids.b});
  tmux(['send-keys', '-t', SESSION, 'Left']);
  await waitFor(() => screen().includes('This session') && screen().includes('beta'), 'live beta in Fleet', 10000);
  tmux(['send-keys', '-t', SESSION, 'Down', 'Enter']);
  await waitFor(() => screen().includes('switched to beta') && !screen().includes('This session'), 'Fleet switch', 10000);
  tmux(['send-keys', '-t', SESSION, '/session', 'Enter']);
  await waitFor(() => screen().includes(ids.b), 'the actual session id after switching', 10000);
  check('Enter opens the selected live session without submitting a prompt', completions === 3);

  // Both sessions are running. Leave beta scrolled up: Fleet does not submit a
  // draft, so the regular Enter path's jump to the latest output cannot help.
  const send = (...keys) => tmux(['send-keys', '-t', SESSION, ...keys]);
  const runRow = () => screen().trimEnd().split('\n').at(-5) || '';
  const elapsed = () => Number(runRow().match(/·(\d+)s Δ↑/)?.[1]);
  send('/session ' + ids.a, 'Enter');
  await waitFor(() => screen().includes('switched to alpha renamed'), 'alpha for round trip', 10000);
  const beforeTrip = counts();
  send('keep working', 'Enter');
  await waitFor(() => release && elapsed() >= 1, 'the original run clock', 15000);
  const openFleet = async name => {
    send('Left');
    await waitFor(() => screen().includes('This session') && screen().includes(name) &&
      screen().includes('2 running'), 'Fleet: ' + name, 8000);
  };
  await openFleet('beta');
  send('Down', 'Enter');
  await waitFor(() => screen().includes('viewing beta') && runRow().includes('continued here'), 'live beta', 8000);
  check('beta history did not finish alpha or inherit its timer', !screen().split('viewing beta').pop().includes('Δ↑'));
  send('-l', '\x1b[<64;8;10M');
  await waitFor(() => screen().includes('more lines'), 'wheel scroll in beta', 5000);
  const scrolled = screen();
  await openFleet('alpha renamed');
  send('Escape');
  await waitFor(() => screen() === scrolled, 'cancel preserves scrollback', 5000);
  check('canceling Fleet keeps the scrolled position', true);
  await openFleet('alpha renamed');
  send('Down', 'Enter');
  await waitFor(() => screen().includes('its turn is still running') && runRow().includes('Δ↑'),
    'latest alpha output and live status, not a frozen beta viewport', 8000);
  const returned = elapsed();
  check('the same run timer returns above the composer', returned >= 1, runRow());
  await waitFor(() => elapsed() > returned, 'the returned timer keeps ticking', 5000);
  send('-l', '\x1b[<64;8;10M');
  await waitFor(() => screen().includes('more lines'), 'wheel scroll after return', 5000);
  const top = () => screen().split('\n').slice(1, 12).join('\n');
  const wheel = top();
  send('PageUp');
  await waitFor(() => top() !== wheel, 'Page Up after wheel scroll', 5000);
  check('wheel and Page Up work back in alpha', true);
  send('draft-check');
  await waitFor(() => screen().includes('draft-check'), 'typing after Fleet return', 5000);
  check('the draft remains interactive during the original run', completions === 4 && !!release);
  release();
  await waitFor(() => counts()[0].count === beforeTrip[0].count + 2, 'alpha stores the answer', 10000);
  check('the round trip left beta untouched', counts()[1].count === beforeTrip[1].count);
  check('the fixture served every model call', completions === 4, 'completions=' + completions);
  check('the provider key is in no file the session wrote', !spawnSync('grep', ['-rlF', KEY, WORK], {encoding: 'utf8'}).stdout);
} catch (error) {
  check('the run completed without an exception', false, error && error.message);
} finally {
  if (release) release();
  if (started) tmux(['kill-session', '-t', SESSION]);
  server.close();
  const kept = process.env.KEEP ? WORK : null;
  if (kept) { console.log('kept ' + kept); } else { fs.rmSync(WORK, {recursive: true, force: true}); }
}

console.log((failed === 0 ? 'sessions switch pty ok (' : 'sessions switch pty FAILED (') + checks + ' checks, ' + failed + ' failed)');
process.exit(failed === 0 ? 0 : 1);
