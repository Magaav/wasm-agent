#!/usr/bin/env node
// A FOLLOWED NODE RUN'S ANSWER IS ON THE CONSOLE, LIVE AND ONCE (mission console-follow-answer, 14/12).
//
// When the NODE runs a turn for a session that has an open console (a self-wake, a `POST /chat` with that session as
// thread), the console follows the run journal (lua/core/run_follow.lua) and draws the run's events. Measured on the
// base (ed6aa125f): every delta reached `view:event` -> `delta_piece` -> `flow("say")`, which draws a line when its
// newline arrives - and the answer's LAST line, which has none, stayed in `say_buf`: the follower's end hook called
// `run_finished` alone, while a run of the console itself closes through `answered`, which writes what is held. The
// ledger tail never draws it either (the run's checkpoint made the row the run's own). A one-line answer was on no
// screen at all.
//
// The row drives the REAL binary: `wa serve` and `wa chat` on one scratch home and ledger, the console in a PRIVATE
// tmux server (never the operator's), a local SSE fixture (never a real provider), then `POST /chat` with the
// console's session as thread. It reads the pane back with capture-pane, history included:
//   1. the answer's first line is on screen BEFORE the fixture has sent its last delta (drawn live);
//   2. after the run, its last line (no newline) is on screen, exactly once, and so is its first;
//   3. after the console's idle catch_up has run, still exactly once each.
// On the base, 2 and 3 fail: the last line is never drawn. It FAILS (never passes) when the fixture was not reached
// or the console never followed the run: a run against some other endpoint proves nothing.
//
// Run: WA_BIN=<wa binary> node scripts/test-follow-answer-pty.mjs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import net from 'node:net';
import {spawn, spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {tmuxSession} from './lib/tmux-session.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const BIN = process.env.WA_BIN || process.env.FAST_BIN || 'wa';
const REAL_HOME = path.join(os.homedir(), '.wasm-agent');

const SCRATCH_ROOT = [os.tmpdir(), '/tmp', '/var/tmp']
  .find(base => !path.resolve(base).startsWith(REAL_HOME + path.sep));
if (!SCRATCH_ROOT) {
  console.error('follow-answer-pty: no scratch root outside ' + REAL_HOME + '; refusing to run');
  process.exit(2);
}
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'wa-follow-answer-'));
const HOME = path.join(WORK, 'home');
fs.mkdirSync(HOME, {recursive: true});
if (path.resolve(HOME) === path.resolve(REAL_HOME) || HOME.startsWith(REAL_HOME + path.sep)) {
  console.error('follow-answer-pty: refusing to run with HOME inside the real ' + REAL_HOME);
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

// ---- the answer: complete lines, then a last line with NO newline (as nearly every answer ends) ------------------
const FIRST = 'firstlinemark';
const LAST = 'lastlinemark';
const push = process.argv.includes('--push');
const sent = new Map(), visible = new Map();
const PIECES = [];
for (let line = 0; line < 6; line += 1) {
  for (let word = 0; word < 5; word += 1) {
    const mark = line === 0 && word === 0 ? FIRST : line === 5 && word === 4 ? LAST : 'w' + line + word;
    PIECES.push(mark + (word === 4 ? (line === 5 ? '' : '\n') : ' '));
  }
}
if (push) {
  PIECES.splice(0, PIECES.length, '**' + FIRST + '** ', 'incomplete paragraph\n',
    ...Array.from({length: 20}, (_, i) => '- **sample' + String(i).padStart(2, '0') + 'mark**\n'), LAST);
}
const GAP_MS = 120;
const PROMPT = 'please answer the followed question';

let requests = 0;
let lastDeltaAt = 0, newlineAt = 0;
const server = http.createServer((req, res) => {
  if (req.method !== 'POST') { res.writeHead(200); res.end('{}'); return; }
  req.on('data', () => {});
  req.on('end', async () => {
    requests += 1;
    res.writeHead(200, {'content-type': 'text/event-stream', 'cache-control': 'no-cache'});
    const write = chunk => res.write('data: ' + JSON.stringify(chunk) + '\n\n');
    for (const piece of PIECES) {
      if (!newlineAt && piece.includes('\n')) newlineAt = performance.now();
      const mark = piece.match(/firstlinemark|sample\d+mark/);
      if (mark) sent.set(mark[0], performance.now());
      write({id: 'fa-1', choices: [{index: 0, delta: {role: 'assistant', content: piece}}]});
      await new Promise(resolve => setTimeout(resolve, push && piece.includes(FIRST) ? 1500 : GAP_MS));
    }
    lastDeltaAt = Date.now();
    write({id: 'fa-1', choices: [{index: 0, delta: {}, finish_reason: 'stop'}]});
    res.write('data: [DONE]\n\n');
    res.end();
  });
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const STUB = server.address().port;

async function freePort() {
  const probe = net.createServer();
  await new Promise(resolve => probe.listen(0, '127.0.0.1', resolve));
  const port = probe.address().port;
  await new Promise(resolve => probe.close(resolve));
  return port;
}
const PORT = await freePort();
const CLIENT_PORT = await freePort();

const ENV = {
  PATH: '/usr/bin:/bin',
  WA_JOURNAL_PUSH: push ? '1' : '0',
  HOME,
  TERM: 'xterm-256color',
  LANG: 'C.UTF-8',
  TMPDIR: SCRATCH_ROOT,
  WASM_AGENT_HOME: HOME,
  WASM_AGENT_LUA_ROOT: REPO, WA_LOADED_SOURCES_OUT: process.env.WA_LOADED_SOURCES_OUT || '',
  WASM_AGENT_ORCHESTRATION_DEFAULT: 'off', WASM_AGENT_PROVIDER: 'opencode-go',
  WASM_AGENT_LLM_BASE_URL: 'http://127.0.0.1:' + STUB,
  WASM_AGENT_LLM_API_KEY: 'test-only',
  WASM_AGENT_LLM_MODEL: 'deepseek-v4.1-flash',
  WASM_AGENT_PI_MODELS_STORE: path.join(WORK, 'no-models-store'),
  WASM_AGENT_RENDEZVOUS: '',
  WASM_AGENT_RELAY: '',
  WASM_AGENT_MANAGED: '0',
  WASM_AGENT_PROVIDER_RETRIES: '0',
  WA_SKIP_UPDATE_CHECK: '1',
  WASM_AGENT_CLI_OPENING: 'off',
  NO_PROXY: '127.0.0.1,localhost',
};
const envArgs = ['env', '-i', ...Object.entries(ENV).map(([key, value]) => key + '=' + value)];
const DB = path.join(WORK, 'ledger.db');

const ANSI = /\u001b\[[0-9;?]*[A-Za-z]|\u001b\][^\u0007]*\u0007/g;
const plain = text => String(text).replace(ANSI, '').replace(/\r/g, '');
const count = (text, needle) => text.split(needle).length - 1;
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

const HAVE_TMUX = spawnSync('tmux', ['-V'], {encoding: 'utf8'}).status === 0;
if (!HAVE_TMUX) {
  console.log('SKIP test-follow-answer-pty: no tmux on PATH, and this row reads a real pty through it');
  server.close();
  console.log('follow-answer-pty: 0 ok, 0 failed (skipped)');
  process.exit(0);
}
const {tmux} = tmuxSession('wa-follow-answer');
// The whole pane, history included: "exactly once" is about everything the reader can scroll to.
const pane = () => plain(String(tmux(['capture-pane', '-p', '-J', '-S', '-', '-t', 'console']).stdout || ''));

let serve = null, idleProbe = null;
let live = '';
let ended = '';
let later = '';
let session = '';
let liveSeenBeforeLastDelta = false;
try {
  serve = spawn(BIN, ['--db', DB, 'serve', '--port', String(PORT), '--client-port', String(CLIENT_PORT),
    '--ui', path.join(REPO, 'ui')], {env: ENV, stdio: ['ignore', fs.openSync(path.join(WORK, 'serve.log'), 'w'),
    fs.openSync(path.join(WORK, 'serve.err'), 'w')]});
  let up = false;
  for (let i = 0; i < 240 && !up; i += 1) {
    up = await new Promise(resolve => {
      const probe = http.get('http://127.0.0.1:' + PORT + '/health', r => { r.resume(); resolve(r.statusCode === 200); });
      probe.on('error', () => resolve(false));
      probe.setTimeout(2000, () => { probe.destroy(); resolve(false); });
    });
    if (!up) await sleep(500);
  }
  if (!up) throw new Error('wa serve did not answer /health: ' + fs.readFileSync(path.join(WORK, 'serve.log'), 'utf8').slice(-600));

  tmux(['kill-server']);
  let idleCount;
  if (push) {
    idleProbe = spawn('python3', [path.join(REPO, 'scripts/lib/journal-idle-opens.py'), DB + '.run-journal.sqlite'], {stdio:['ignore','pipe','inherit']});
    const lines = (await import('node:readline')).createInterface({input:idleProbe.stdout})[Symbol.asyncIterator]();
    if ((await lines.next()).value !== 'armed') throw new Error('journal observer did not arm');
    idleCount = lines.next();
  }
  const command = [...envArgs, BIN, '--db', DB, 'chat'].join(' ');
  const started = tmux(['new-session', '-d', '-s', 'console', '-x', '120', '-y', '40', command]);
  if (started.status !== 0) throw new Error('tmux could not start the console: ' + started.stderr);
  tmux(['set-option', '-t', 'console', 'history-limit', '20000']);
  for (let deadline = Date.now() + 60000; Date.now() < deadline && !session;) {
    const m = pane().match(/session: ([0-9a-f-]{36})/);
    if (m) session = m[1]; else await sleep(200);
  }
  if (!session) throw new Error('no session id on the console:\n' + pane());

  if (push) {
    const opens = (await idleCount).value;
    check('idle journal opens over 5s: ' + opens, opens === '0');
  }
  // The node runs the turn for the console's session.
  const body = JSON.stringify({text: PROMPT, thread: session});
  const reply = new Promise(resolve => {
    const post = http.request({host: '127.0.0.1', port: PORT, path: '/chat', method: 'POST',
      headers: {'content-type': 'application/json', accept: 'text/event-stream', 'content-length': Buffer.byteLength(body)}},
    r => { r.resume(); r.on('end', resolve); r.on('error', resolve); });
    post.on('error', resolve);
    post.setTimeout(120000, () => { post.destroy(); resolve(); });
    post.end(body);
  });

  // 1. Live: the first line, before the fixture's last delta.
  for (let deadline = Date.now() + 60000; Date.now() < deadline;) {
    const text = pane();
    if (push) {
      const now = performance.now();
      for (const mark of sent.keys()) if (!visible.has(mark) && text.includes(mark)) visible.set(mark, now);
    }
    if (!live && text.includes(FIRST)) {
      live = text; liveSeenBeforeLastDelta = lastDeltaAt === 0;
      if (!push) break;
    }
    if (lastDeltaAt) { live ||= text; break; }
    await sleep(push ? 10 : 50);
  }
  await reply;
  if (push) {
    const ms = [...visible].filter(([k]) => k !== FIRST).map(([k,t]) => t - sent.get(k)).sort((a,b) => a-b);
    const percentile = p => Math.round(ms[Math.ceil(ms.length * p) - 1]);
    const first = Math.round(visible.get(FIRST) - sent.get(FIRST));
    console.log('SSE write -> pane ms n=' + ms.length + ' p50=' + percentile(.50) + ' p95=' + percentile(.95) + ' first Markdown=' + first);
    check('first Markdown fragment visible before first newline', visible.get(FIRST) < newlineAt);
    check('all 20 Markdown lines visible during streaming', ms.length === 20);
    check('push writer created the private signal', fs.existsSync(DB + '.run-journal.signal'));
  }
  // 2. The run's end: the follower ends it, then draws the finished line.
  for (let deadline = Date.now() + 30000; Date.now() < deadline;) {
    ended = pane();
    if (ended.includes('\u2713') && ended.lastIndexOf(PROMPT) >= 0 && ended.includes(LAST)) break;
    await sleep(200);
  }
  await sleep(1000);
  ended = pane();
  // 3. Later: the idle loop's catch_up (every cli_restart.CHECK_SECONDS) has run at least twice.
  await sleep(6000);
  later = pane();
  fs.writeFileSync(path.join(WORK, 'pane-live.txt'), live);
  fs.writeFileSync(path.join(WORK, 'pane-ended.txt'), ended);
  fs.writeFileSync(path.join(WORK, 'pane-later.txt'), later);
} catch (error) {
  failed += 1;
  console.error('follow-answer-pty: the pty half FAILED - ' + error.message);
} finally {
  try { tmux(['kill-server']); } catch {}
  if (idleProbe) idleProbe.kill();
  if (serve) { serve.kill('SIGTERM'); await sleep(500); try { serve.kill('SIGKILL'); } catch {} }
}

const journal = DB + '.run-journal.sqlite';
const runs = spawnSync('sqlite3', [journal, "select count(*) from events where payload like '%\"type\":\"delta\"%'"],
  {encoding: 'utf8'});
check('the fixture was asked (a run against any other endpoint proves nothing)', requests >= 1, 'requests: ' + requests);
check('the node ran the turn and journaled its deltas', runs.status === 0 && Number(runs.stdout.trim()) === PIECES.length,
  'journal: ' + (runs.stdout || runs.stderr));
check('the console followed the node\'s run (its user line is drawn)', count(later, PROMPT) >= 1, later);
check('the answer\'s first line is on screen BEFORE the last delta was sent (drawn live)', liveSeenBeforeLastDelta, live);
check('after the run its LAST line (no newline) is on screen', ended.includes(LAST), ended);
check('the last line is on screen exactly once', count(ended, LAST) === 1, 'occurrences: ' + count(ended, LAST) + '\n' + ended);
check('the first line is on screen exactly once', count(ended, FIRST) === 1, 'occurrences: ' + count(ended, FIRST) + '\n' + ended);
check('after a later catch_up, the last line is still there exactly once', count(later, LAST) === 1,
  'occurrences: ' + count(later, LAST) + '\n' + later);
check('and the first line too', count(later, FIRST) === 1, 'occurrences: ' + count(later, FIRST) + '\n' + later);
check('the answer is drawn after the run\'s user line', later.indexOf(PROMPT) >= 0 && later.indexOf(FIRST) > later.indexOf(PROMPT)
  && later.indexOf(LAST) > later.indexOf(FIRST), later);

server.close();
if (failed > 0) {
  console.log('follow-answer-pty: ' + checks + ' check(s), ' + failed + ' FAILED (scratch: ' + WORK + ')');
  process.exit(1);
}
fs.rmSync(WORK, {recursive: true, force: true});
console.log('follow-answer-pty ok (' + checks + ' checks)');
process.exit(0);
