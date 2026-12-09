#!/usr/bin/env node
// THE READER DOES NOT GET THE SAME ANSWER TWICE (mission body-timeout-never-ends-a-run, item 3a; amendment
// 13:35Z: "prove in the pty that the reader does not see that text twice ... and that the code boxes of earlier
// steps stay").
//
// The scenario is the one item 2 creates: a provider that ACCEPTS the request, streams part of the answer and
// then goes quiet. The transport's idle bound (WASM_AGENT_HTTP_READ_TIMEOUT, 2 s here instead of 180) ends that
// read, agent.lua asks the same question again, and the second attempt answers in full. A terminal cannot
// unprint what the reader has read, so what this row measures is the whole point of the view change: the cut
// text stays ONCE, one muted line says it was cut off, the real answer follows it, and the code block of the
// step that already ran is still there.
//
// It drives the REAL binary in a real pty (a PRIVATE tmux server, so it never touches the operator's own) with a
// local SSE fixture, and reads the screen back with capture-pane. It refuses to run when its scratch root is
// inside the real ~/.wasm-agent, and FAILS (never passes) when the fixture was never stalled and re-asked: a run
// against some other endpoint proves nothing.
//
// Run: WA_BIN=<wa binary> node scripts/test-body-stall-replay-pty.mjs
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
  console.error('body-stall-replay-pty: no scratch root outside ' + REAL_HOME + '; refusing to run');
  process.exit(2);
}
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'wa-body-stall-'));
const HOME = path.join(WORK, 'home');
fs.mkdirSync(HOME, {recursive: true});
if (path.resolve(HOME) === path.resolve(REAL_HOME) || HOME.startsWith(REAL_HOME + path.sep)) {
  console.error('body-stall-replay-pty: refusing to run with HOME inside the real ' + REAL_HOME);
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

// ---- the script the model writes, and the two answers ---------------------------------------
const SCRIPT = "const a = await tools.bash({ command: 'seq 1 3' });\nreturn { seq: a };";
const ARGS = JSON.stringify({code: SCRIPT});
const FRAGMENTS = [];
for (let at = 0; at < ARGS.length; at += 24) FRAGMENTS.push(ARGS.slice(at, at + 24));
const CUT = 'the answer that was cut';
const WHOLE = 'the answer that was whole';
const MARK = 'the text above was cut off';

let requests = 0;
let askedForScript = 0;
let finalAttempts = 0;
let stallsServed = 0;

function wantsScript(text) {
  let request = null;
  try { request = JSON.parse(text); } catch { return false; }
  if (!request || !Array.isArray(request.messages)) return false;
  const hasRun = Array.isArray(request.tools) && request.tools.some(t => t && t.function && t.function.name === 'run');
  const hasResult = request.messages.some(m => m && m.role === 'tool');
  return hasRun && !hasResult;
}

const server = http.createServer((req, res) => {
  const body = [];
  req.on('data', chunk => body.push(chunk));
  req.on('end', () => {
    requests += 1;
    const text = Buffer.concat(body).toString('utf8');
    const ask = wantsScript(text);
    res.writeHead(200, {'content-type': 'text/event-stream', 'cache-control': 'no-cache'});
    const write = chunk => res.write('data: ' + JSON.stringify(chunk) + '\n\n');
    if (ask) {
      askedForScript += 1;
      write({id: 'bs-1', choices: [{index: 0, delta: {role: 'assistant', content: ''}}]});
      write({id: 'bs-1', choices: [{index: 0, delta: {tool_calls: [{index: 0, id: 'call_stall_1',
        type: 'function', function: {name: 'run', arguments: ''}}]}}]});
      for (const fragment of FRAGMENTS) {
        write({id: 'bs-1', choices: [{index: 0, delta: {tool_calls: [{index: 0, function: {arguments: fragment}}]}}]});
      }
      write({id: 'bs-1', choices: [{index: 0, delta: {}, finish_reason: 'tool_calls'}]});
      res.write('data: [DONE]\n\n');
      res.end();
      return;
    }
    finalAttempts += 1;
    if (finalAttempts === 1) {
      // THE FIRST ATTEMPT: part of the answer, then silence. The socket stays open and nothing else is
      // written, which is exactly what a provider that stopped talking looks like.
      stallsServed += 1;
      write({id: 'bs-2', choices: [{index: 0, delta: {role: 'assistant', content: CUT + '\n'}}]});
      req.on('close', () => {});
      return;
    }
    // THE SECOND ATTEMPT: the same question, answered in full.
    write({id: 'bs-3', choices: [{index: 0, delta: {role: 'assistant', content: WHOLE + '\n'}}]});
    write({id: 'bs-3', choices: [{index: 0, delta: {}, finish_reason: 'stop'}]});
    res.write('data: [DONE]\n\n');
    res.end();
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
  WASM_AGENT_LUA_ROOT: REPO, WA_LOADED_SOURCES_OUT: process.env.WA_LOADED_SOURCES_OUT || '',
  WASM_AGENT_ORCHESTRATION_DEFAULT: 'off', WASM_AGENT_PROVIDER: 'opencode-go',
  WASM_AGENT_LLM_BASE_URL: 'http://127.0.0.1:' + PORT,
  WASM_AGENT_LLM_API_KEY: 'test-only',
  WASM_AGENT_LLM_MODEL: 'deepseek-v4.1-flash',
  WASM_AGENT_PI_MODELS_STORE: path.join(WORK, 'no-models-store'),
  WASM_AGENT_RENDEZVOUS: '',
  WASM_AGENT_RELAY: '',
  WASM_AGENT_MANAGED: '0',
  // THE IDLE BOUND, TWO SECONDS instead of the product's 180: this row must not take three minutes, and the
  // bound it makes small is the same one that ended the measured runs.
  WASM_AGENT_HTTP_READ_TIMEOUT: '2',
  WA_SKIP_UPDATE_CHECK: '1',
  WASM_AGENT_CLI_OPENING: 'off',
  COLUMNS: '100',
  LINES: '60',
};
const envArgs = ['env', '-i', ...Object.entries(ENV).map(([key, value]) => key + '=' + value)];
const DB = path.join(WORK, 'ledger.db');
const PROMPT = 'use code to run bash seq 1 3, then tell me';

const ANSI = /\u001b\[[0-9;?]*[A-Za-z]|\u001b\][^\u0007]*\u0007/g;
const plain = text => String(text).replace(ANSI, '').replace(/\r/g, '');
const count = (text, needle) => text.split(needle).length - 1;

const HAVE_TMUX = spawnSync('tmux', ['-V'], {encoding: 'utf8'}).status === 0;
if (!HAVE_TMUX) {
  console.log('SKIP test-body-stall-replay-pty: no tmux on PATH, and this row reads a real pty through it');
  server.close();
  console.log('body-stall-replay-pty: 0 ok, 0 failed (skipped)');
  process.exit(0);
}
const {tmux} = tmuxSession('wa-body-stall');
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const screen_rows = name => plain(String(tmux(['capture-pane', '-p', '-t', name]).stdout || ''));

let out = '';
try {
  tmux(['kill-server']);
  const once = [...envArgs, BIN, '--db', DB, 'chat', '--once', PROMPT].join(' ');
  const command = "bash -c '" + once + "; echo __ONCE_DONE__; sleep 300'";
  const started = tmux(['new-session', '-d', '-s', 'once', '-x', '100', '-y', '60', command]);
  if (started.status !== 0) throw new Error('tmux could not start the session: ' + started.stderr);
  const deadline = Date.now() + 180000;
  for (;;) {
    out = screen_rows('once');
    if (out.includes('__ONCE_DONE__') || Date.now() > deadline) break;
    await sleep(200);
  }
  await sleep(500);
  out = screen_rows('once');
  fs.writeFileSync(path.join(WORK, 'stall-replay.txt'), out);
  tmux(['kill-server']);
} catch (error) {
  failed += 1;
  console.error('body-stall-replay-pty: the pty half FAILED - ' + error.message);
  try { tmux(['kill-server']); } catch {}
}

// ---- what the reader saw ---------------------------------------------------------------------
check('the fixture answered a script request and a final answer (a run against any other endpoint proves nothing)',
  askedForScript >= 1 && finalAttempts >= 1,
  'script requests: ' + askedForScript + ', final attempts: ' + finalAttempts + ', requests: ' + requests + '\n' + out);
check('the first answer really was cut off mid-stream (the fixture stalled it)', stallsServed === 1,
  'stalls served: ' + stallsServed + '\n' + out);
check('the cut-off text is on the reader\'s screen exactly ONCE', count(out, CUT) === 1,
  'occurrences: ' + count(out, CUT) + '\n' + out);
check('the run says the text was cut off, once', count(out, MARK) === 1,
  'marks: ' + count(out, MARK) + '\n' + out);
// A sentence longer than the pane wraps, so these two are matched with the wraps taken out: the mark is ONE
// sentence a reader reads across two rows, and a check that cannot see that reads a correct screen as a failure.
const squashed = out.replace(/\s+/g, ' ');
check('and says the same question is being asked again',
  squashed.includes('the same question is being asked again'), squashed);
check('the replayed answer is on the reader\'s screen', out.includes(WHOLE), out);
const cutAt = out.indexOf(CUT);
const markAt = out.indexOf(MARK);
const wholeAt = out.indexOf(WHOLE);
check('in the order a reader reads them: the cut text, the mark, the answer that stands',
  cutAt >= 0 && markAt > cutAt && wholeAt > markAt,
  'cut at ' + cutAt + ', mark at ' + markAt + ', answer at ' + wholeAt + '\n' + out);
check('the code block of the step that already ran is still on screen', out.includes('seq 1 3'), out);
check('with the output it printed', /\n\s*1\s*\n\s*2\s*\n\s*3\s*\n/.test(out), out);
check('no operation envelope was drawn', !['operation_id', 'owner_boot', 'stdout_path', 'cleanup_budget_ms']
  .some(field => out.includes(field)), out);

server.close();
if (failed > 0) {
  console.log('body-stall-replay-pty: ' + checks + ' check(s), ' + failed + ' FAILED');
  process.exit(1);
}
console.log('body-stall-replay-pty ok (' + checks + ' checks)');
process.exit(0);
