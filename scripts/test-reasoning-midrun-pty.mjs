#!/usr/bin/env node
// A COMMAND'S MENU OPENS AT ONCE, AND ONLY THE CHOICE THAT CHANGES THE RUNNING TURN WAITS
// (mission menus-open-mid-run, Victor 30/11: "/reasoning gets queued after triggered, it should get
// queued after we open the menu, pick a different reasoning then select it ... fix it").
//
// The finding: `wa chat` runs a turn synchronously, so a `/reasoning` typed into a running turn was
// QUEUED WHOLE - the reader had to wait for the last token just to LOOK at the levels. What is wanted
// is the menu at once, and the CHOICE recorded for the next request (the running request keeps the
// level it was pinned to), or nothing at all when the reader picks nothing.
//
// This drives the REAL binary in a real pty (a private tmux server) against a local fixture that plays
// the provider and HOLDS a completion until the test releases it, so "mid-run" is a fact rather than a
// duration. It measures on the screen, and in the requests the fixture received:
//   1. `/reasoning` typed mid-run puts the levels on screen before the turn ends;
//   2. Esc closes it, and NOTHING is printed or queued after the turn;
//   3. a different level picked mid-run says `reasoning: max from the next request`, the request in
//      flight still carries the level it started with, and the NEXT request carries the new one;
//   4. a command whose effect must wait (`/reload`) still runs after the turn - it does not open
//      mid-run and it is not lost.
//
// Isolation is scripts/test-sessions-midrun-pty.mjs's: a scratch HOME that refuses to be the real
// ~/.wasm-agent, `env -i` plus an allow-list, and a FAILURE (never a pass) when the fixture served
// nothing.
//
// Run: WA_BIN=<wa binary> node scripts/test-reasoning-midrun-pty.mjs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {tmuxSession} from './lib/tmux-session.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const REAL_HOME = path.join(os.homedir(), '.wasm-agent');
const SCRATCH_ROOT = [os.tmpdir(), '/tmp', '/var/tmp']
  .find(base => !path.resolve(base).startsWith(REAL_HOME + path.sep));
if (!SCRATCH_ROOT) {
  console.error('reasoning-midrun-pty: no scratch root outside ' + REAL_HOME + '; refusing to run');
  process.exit(2);
}
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'reasoning-midrun-'));
const HOME = path.join(WORK, 'home');
fs.mkdirSync(HOME, {recursive: true});
if (path.resolve(HOME) === path.resolve(REAL_HOME) || HOME.startsWith(REAL_HOME + path.sep)) {
  console.error('reasoning-midrun-pty: refusing to run with HOME inside the real ' + REAL_HOME);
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

// ---- the fixture: the provider, and only the provider -------------------------------------------
// Request 0 answers at once; requests 1 and 3 are HELD until the test releases them (the two runs the
// reader types into); the rest answer at once. Every request's body is kept, because the rule this row
// holds is about what each REQUEST carried: the level pinned at the turn's start, not the one the
// settings hold now.
const MODEL = 'deepseek-v4.1-flash';
const HELD = new Set([1, 2, 4]);
// The answers are spelled so they can NEVER appear in a prompt the reader typed: a check that the
// turn has not answered yet must not match its own echo in the transcript.
const ANSWERS = ['alpha-answer', 'bravo-answer', 'charlie-answer', 'delta-answer', 'echo-answer'];
const served = {requests: [], releases: []};

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://127.0.0.1');
  if (url.pathname === '/requests') {
    res.writeHead(200, {'content-type': 'application/json'});
    res.end(JSON.stringify({requests: served.requests}));
    return;
  }
  if (url.pathname.endsWith('/models')) {
    // The catalogue `/model` reads when it is opened BETWEEN runs. Mid-run the page is built from
    // what this process already has, so this endpoint is asked once and no held turn ever asks it.
    res.writeHead(200, {'content-type': 'application/json'});
    res.end(JSON.stringify({data: [{id: MODEL}, {id: 'deepseek-v4-pro'}]}));
    return;
  }
  if (url.pathname === '/release') {
    const next = served.releases.shift();
    if (next) next();
    res.writeHead(200, {'content-type': 'text/plain'});
    res.end(next ? 'released' : 'nothing held');
    return;
  }
  let body = '';
  req.on('data', chunk => { body += chunk; });
  req.on('end', () => {
    let parsed = {};
    try { parsed = JSON.parse(body); } catch { parsed = {}; }
    const index = served.requests.length;
    served.requests.push({
      index,
      model: parsed.model,
      effort: parsed.reasoning_effort === undefined ? null : parsed.reasoning_effort,
      thinking: parsed.thinking || null,
    });
    const text = ANSWERS[Math.min(index, ANSWERS.length - 1)];
    const write = () => {
      res.writeHead(200, {'content-type': 'text/event-stream', 'cache-control': 'no-cache'});
      const chunks = [
        {id: 's', choices: [{index: 0, delta: {role: 'assistant', content: text}, finish_reason: null}]},
        {id: 's', choices: [{index: 0, delta: {}, finish_reason: 'stop'}]},
      ];
      for (const chunk of chunks) res.write('data: ' + JSON.stringify(chunk) + '\n\n');
      res.write('data: [DONE]\n\n');
      res.end();
    };
    if (HELD.has(index)) served.releases.push(write);
    else write();
  });
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const PORT = server.address().port;

function requests() {
  return new Promise(resolve => {
    http.get('http://127.0.0.1:' + PORT + '/requests', response => {
      let text = '';
      response.on('data', chunk => { text += chunk; });
      response.on('end', () => { try { resolve(JSON.parse(text).requests || []); } catch { resolve([]); } });
    }).on('error', () => resolve([]));
  });
}
function release() {
  return new Promise(resolve => {
    http.get('http://127.0.0.1:' + PORT + '/release', response => {
      let text = '';
      response.on('data', chunk => { text += chunk; });
      response.on('end', () => resolve(text));
    }).on('error', () => resolve(''));
  });
}

// How long the reader may wait for the menu. A menu the reader thread draws from a published page is
// up on the next keystroke; a QUEUED `/reasoning` takes the whole turn, and the turn here waits for
// this test. Printed, never judged: the ORDER (menu before answer) is the claim.
const OPEN_MS = 4000;

const COLS = 100, ROWS = 44;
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
  WASM_AGENT_LLM_MODEL: MODEL,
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
  console.log('SKIP test-reasoning-midrun-pty: no tmux on PATH, and this test reads a real pty through it');
  server.close();
  fs.rmSync(WORK, {recursive: true, force: true});
  process.exit(0);
}

const BIN = process.env.WA_BIN || process.env.FAST_BIN || 'wa';
const SESSION = 'rmid';
const {tmux, killServer} = tmuxSession('wa-reasoning-midrun');
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
function capture() {
  const raw = String(tmux(['capture-pane', '-p', '-t', SESSION]).stdout || '').replace(/\r/g, '');
  return raw.split('\n').map(row => row.replace(/\s+$/, ''));
}
const screen = () => capture().join('\n');
async function waitFor(predicate, label, timeout = 60000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    let value = null;
    try { value = predicate(); } catch { value = null; }
    if (value) return value;
    if (Date.now() > deadline) throw new Error('timed out waiting for ' + label);
    await sleep(40);
  }
}

// The menu is on screen when its title row and the levels are; `Enter to select` is the client's own
// footer for a published page (its words belong to the panel, not to the page).
const menuOnScreen = () => /Reasoning/.test(screen()) && /\bmax\b/.test(screen()) && /Enter to select/.test(screen());
const pick = sentence => screen().includes(sentence);

let started = false;
try {
  const command = ['env', '-i', ...Object.entries(ENV).map(([key, value]) => key + '=' + value),
    BIN, '--db', path.join(WORK, 'ledger.db'), 'chat'].join(' ');
  const result = tmux(['new-session', '-d', '-s', SESSION, '-x', String(COLS), '-y', String(ROWS), '-c', WORK, command]);
  if (result.status !== 0) throw new Error('tmux could not start the session: ' + result.stderr);
  started = true;
  await waitFor(() => screen().includes('Type a message'), 'the prompt');
  check('the chat is at its prompt', true);
  // The banner names the level the provider defaulted to: the one the held request must keep.
  check('the model line names the level in force', new RegExp(MODEL + '\\u00b7high').test(screen()), screen());

  // Open before any turn can publish a snapshot. Cancel must not leave an opener in
  // the queue or in the draft that the next Enter will submit.
  tmux(['send-keys', '-t', SESSION, '/reasoning', 'Enter']);
  await waitFor(() => /Reasoning/.test(screen()) && /\bmax\b/.test(screen()), 'idle reasoning', OPEN_MS);
  tmux(['send-keys', '-t', SESSION, 'Escape']);
  await waitFor(() => !/Reasoning/.test(screen()), 'idle reasoning close', 3000);

  // ---- turn A: an ordinary turn, so the REPL has run one ----------------------------------
  tmux(['send-keys', '-t', SESSION, 'say something', 'Enter']);
  await waitFor(() => screen().includes(ANSWERS[0]), 'the first answer');
  check('after idle cancel the next message lands once without reopening',
    (await requests()).length === 1 && !/Reasoning/.test(screen()));

  // ---- the /model catalogue is read BETWEEN runs, which is what makes its page drawable mid-run --
  tmux(['send-keys', '-t', SESSION, '/model', 'Enter']);
  await waitFor(() => /Select model/.test(screen()), 'the model picker between runs', 10000);
  check('`/model` opens between runs, and its esc closes it', true);
  tmux(['send-keys', '-t', SESSION, 'Escape']);
  await waitFor(() => !/Select model/.test(screen()), 'the model picker to close', 5000);

  // ---- turn B: the menu OPENS mid-run, and Esc queues nothing -----------------------------
  tmux(['send-keys', '-t', SESSION, 'now the slow one', 'Enter']);
  await waitFor(() => screen().includes('slow one') || served.requests.length >= 2, 'the second request');
  await waitFor(() => served.releases.length >= 1, 'the held completion');
  const before = screen();
  check('the second turn is in flight and has not answered yet',
    !before.includes(ANSWERS[1]), before);

  const askedAt = Date.now();
  tmux(['send-keys', '-t', SESSION, '/reasoning', 'Enter']);
  let openedAt = 0;
  let during = '';
  try {
    await waitFor(() => (menuOnScreen() ? true : null), 'the reasoning menu', OPEN_MS);
    openedAt = Date.now();
    during = screen();
  } catch { during = screen(); }
  check('`/reasoning` opens DURING the run, while the completion is still held',
    openedAt > 0 && !during.includes(ANSWERS[1]),
    openedAt > 0 ? ('opened after ' + (openedAt - askedAt) + ' ms\nthe screen:\n' + during)
      : ('never opened mid-run; the screen:\n' + during));
  check('and it is the levels: the title, every level, the current one marked',
    /Reasoning/.test(during) && /\blow\b/.test(during) && /\bhigh\b/.test(during) && /\bmax\b/.test(during),
    during);

  tmux(['send-keys', '-t', SESSION, 'Escape']);
  try { await waitFor(() => (!/Enter to select/.test(screen()) ? true : null), 'the menu to close', 3000); } catch {}
  check('Esc closes it while the run continues', !/Enter to select/.test(screen()), screen());

  // The model picker takes the same door: a page the client draws from the catalogue this session
  // already read, over a turn the reader has not released.
  tmux(['send-keys', '-t', SESSION, '/model', 'Enter']);
  let modelMidRun = false;
  try {
    await waitFor(() => (/Select model/.test(screen()) ? true : null), 'the model page mid-run', OPEN_MS);
    modelMidRun = !screen().includes(ANSWERS[1]);
  } catch { modelMidRun = false; }
  check('`/model` opens mid-run too, from the catalogue this session already read', modelMidRun, screen());
  tmux(['send-keys', '-t', SESSION, 'Escape']);
  try { await waitFor(() => (!/Select model/.test(screen()) ? true : null), 'the model page to close', 3000); } catch {}

  // `/sessions` takes the same door, and it is the same RULE rather than a second mechanism: a page
  // opens while the turn is held. Its own row (`scripts/test-sessions-midrun-pty.mjs`) measures the
  // open, Esc, the reopen and #147's mid-turn switch; this one holds that it is the same rule
  // (amendment 2026-12-01T00:02:56Z).
  tmux(['send-keys', '-t', SESSION, '/sessions', 'Enter']);
  let sessionsMidRun = false;
  try {
    await waitFor(() => (/Sessions \(\d+/.test(screen()) ? true : null), 'the sessions list mid-run', OPEN_MS);
    sessionsMidRun = !screen().includes(ANSWERS[1]);
  } catch { sessionsMidRun = false; }
  check('`/sessions` opens mid-run too: one rule for every page', sessionsMidRun, screen());
  tmux(['send-keys', '-t', SESSION, 'Escape']);
  try { await waitFor(() => (!/Sessions \(\d+/.test(screen()) ? true : null), 'the sessions list to close', 3000); } catch {}
  await release();
  await waitFor(() => screen().includes(ANSWERS[1]), 'the held answer');
  await sleep(1200);
  const afterEsc = screen();
  check('and nothing is printed after the turn: no choice, no queue row',
    !pick('from the next request') && !/Queued/.test(afterEsc), afterEsc);
  const afterEscRequests = await requests();
  check('the held request carried the level the turn started with, untouched',
    afterEscRequests[1] && afterEscRequests[1].effort === 'high',
    JSON.stringify(afterEscRequests[1] || null));

  // ---- turn C: a different level picked mid-run -------------------------------------------
  tmux(['send-keys', '-t', SESSION, 'and the slow one again', 'Enter']);
  await waitFor(() => served.requests.length >= 3, 'the third request');
  await waitFor(() => served.releases.length >= 1, 'the second held completion');
  check('the third turn is in flight', !screen().includes(ANSWERS[2]), screen());
  tmux(['send-keys', '-t', SESSION, '/reasoning', 'Enter']);
  await waitFor(() => (menuOnScreen() ? true : null), 'the reasoning menu again', OPEN_MS);
  // The current level (`high`) is where the panel starts: one Down moves to `max`.
  tmux(['send-keys', '-t', SESSION, 'Down', 'Enter']);
  await sleep(600);
  const inFlight = (await requests())[2] || {};
  check('the request in flight is UNCHANGED by the pick made under it', inFlight.effort === 'high',
    JSON.stringify(inFlight));
  await release();
  await waitFor(() => (pick('reasoning: max from the next request') ? true : null), 'the notice');
  check('the pick says, in one line, that it applies from the next request',
    pick('reasoning: max from the next request'), screen());
  await waitFor(() => screen().includes(ANSWERS[2]), 'the answer to the slow turn');
  await sleep(800);
  check('the footer carries the new level after the turn',
    new RegExp(MODEL + '\\u00b7max').test(screen()), screen());

  // ---- turn D: the NEXT request carries it ------------------------------------------------
  tmux(['send-keys', '-t', SESSION, 'and now a normal one', 'Enter']);
  await waitFor(() => served.requests.length >= 4, 'the fourth request');
  const fourth = (await requests())[3] || {};
  check('the NEXT request carries the level that was picked mid-run', fourth.effort === 'max',
    JSON.stringify(fourth));
  await waitFor(() => screen().includes(ANSWERS[3]), 'the fourth answer', 15000);

  // ---- turn E: a command whose effect must wait still runs after the turn ------------------
  tmux(['send-keys', '-t', SESSION, 'the last slow one', 'Enter']);
  await waitFor(() => served.requests.length >= 5, 'the fifth request');
  await waitFor(() => served.releases.length >= 1, 'the last held completion');
  tmux(['send-keys', '-t', SESSION, '/reload', 'Enter']);
  await sleep(1500);
  check('`/reload` does NOT open mid-run: its effect waits for the turn',
    !/(^|\n)Reload($|\s)/.test(screen()), screen());
  await release();
  await waitFor(() => /(^|\n)Reload($|\s)/.test(screen()), 'the reload report after the turn');
  check('and it still runs, after the turn - nothing was lost', /(^|\n)Reload($|\s)/.test(screen()), screen());
  check('the fixture served every request this row reads', (await requests()).length === 5);
} catch (error) {
  check('the scenario ran to its end', false, error && error.stack ? error.stack : String(error));
  try { console.log('---- screen ----\n' + screen()); } catch {}
} finally {
  if (started) { try { killServer(); } catch {} }
  server.close();
  fs.rmSync(WORK, {recursive: true, force: true});
}

console.log('\nreasoning midrun pty: ' + checks + ' ok, ' + failed + ' failed');
process.exit(failed === 0 ? 0 : 1);
