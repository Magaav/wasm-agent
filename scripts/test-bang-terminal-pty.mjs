#!/usr/bin/env node
// `!` MODE HANDS THE READER'S TERMINAL TO THE COMMAND (14/12, Victor: "after running `!<sudo_command>` in the
// TUI text area we got broken state").
//
// `!command` ran as a supervised operation: its own process group, but the chat's tty still its controlling
// terminal. sudo opens /dev/tty for the password; from a background group of that tty the read is stopped by
// SIGTTIN (state T, measured), and the chat waited on a command that could never go on - every line typed after
// it sat in the queue, never answered. Now the CLI hands the terminal over (`host.terminal_run`): the command is
// the foreground group, the prompt is answered on the alternate screen, and the chat comes back with the output
// in its transcript.
//
// This drives the REAL binary in a real pty (a private tmux server). The command does what sudo does - prompt on
// /dev/tty and read the answer from /dev/tty - so the row needs no password and no root:
//   1. the prompt reaches the screen and the typed answer reaches the command (`got=<answer>` in the transcript);
//   2. the chat is usable after it: a second `!` command runs and draws its output;
//   3. `!` never starts a model turn (zero provider requests).
// On the base check 1 times out: the command is stopped and the transcript never shows `got=`.
//
// Isolation is scripts/test-bash-changes-pty.mjs's: a scratch HOME outside the real ~/.wasm-agent, env -i plus an
// allow-list. Run: WA_BIN=<wa binary> node scripts/test-bang-terminal-pty.mjs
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
  console.error('bang-terminal-pty: no scratch root outside ' + REAL_HOME + '; refusing to run');
  process.exit(2);
}
if (process.platform === 'win32') {
  console.log('SKIP test-bang-terminal-pty: no POSIX terminal job control on Windows');
  process.exit(0);
}
const HAVE_TMUX = spawnSync('tmux', ['-V'], {encoding: 'utf8'}).status === 0;
if (!HAVE_TMUX) {
  console.log('SKIP test-bang-terminal-pty: no tmux on PATH, and this test reads a real pty through it');
  process.exit(0);
}
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'wa-bang-terminal-'));
const HOME = path.join(WORK, 'home');
fs.mkdirSync(HOME, {recursive: true});

let checks = 0;
let failed = 0;
function check(name, condition, detail = '') {
  checks += 1;
  if (condition) { console.log('ok - ' + name); return true; }
  failed += 1;
  console.log('FAIL - ' + name + (detail ? '\n       ' + String(detail).split('\n').join('\n       ') : ''));
  return false;
}

// A provider that only counts: `!` must never reach it.
let requests = 0;
const server = http.createServer((req, res) => { requests += 1; res.writeHead(500); res.end(); });
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const PORT = server.address().port;

// The command: sudo's shape. The prompt goes to /dev/tty and the answer is read from /dev/tty, never from stdin.
const SCRIPT = path.join(WORK, 'asks.sh');
fs.writeFileSync(SCRIPT, '#!/bin/sh\nprintf "[fake sudo] password: " >/dev/tty\nread answer </dev/tty\necho "got=$answer"\n');
fs.chmodSync(SCRIPT, 0o755);

const COLS = 110, ROWS = 40;
const ENV = {
  PATH: '/usr/bin:/bin',
  HOME,
  TERM: 'xterm-256color',
  LANG: 'C.UTF-8',
  WASM_AGENT_HOME: HOME,
  WASM_AGENT_LUA_ROOT: REPO, WA_LOADED_SOURCES_OUT: process.env.WA_LOADED_SOURCES_OUT || '',
  WASM_AGENT_ORCHESTRATION_DEFAULT: 'off',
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

const {tmux} = tmuxSession('wa-bang-terminal');
const SESSION = 'bang';
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const screen = () => String(tmux(['capture-pane', '-p', '-t', SESSION]).stdout || '').replace(/\r/g, '');
async function waitFor(predicate, label, timeout = 30000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    let value = null;
    try { value = predicate(); } catch { value = null; }
    if (value) return value;
    if (Date.now() > deadline) throw new Error('timed out waiting for ' + label + '\n--- screen ---\n' + screen());
    await sleep(60);
  }
}
const type = text => { tmux(['send-keys', '-t', SESSION, '-l', text]); tmux(['send-keys', '-t', SESSION, 'Enter']); };

let started = false;
try {
  const command = ['env', '-i', ...Object.entries(ENV).map(([key, value]) => key + '=' + value),
    BIN, '--db', path.join(WORK, 'ledger.db'), 'chat'].join(' ');
  const launch = tmux(['new-session', '-d', '-s', SESSION, '-x', String(COLS), '-y', String(ROWS), '-c', WORK, command]);
  if (launch.status !== 0) throw new Error('tmux could not start the session: ' + launch.stderr);
  started = true;
  await waitFor(() => screen().includes('Type a message'), 'the prompt', 90000);
  check('the chat is at its prompt', true);

  type('!' + SCRIPT);
  await waitFor(() => screen().includes('[fake sudo] password:'), 'the password prompt on the terminal');
  check('the command\'s /dev/tty prompt reaches the screen', true);
  type('hunter2');
  let answered = true;
  try { await waitFor(() => screen().includes('got=hunter2'), 'the answer in the transcript', 15000); }
  catch (error) { answered = false; check('the typed answer reached the command and its output is in the transcript', false, error.message); }
  if (answered) check('the typed answer reached the command and its output is in the transcript', true);
  await waitFor(() => screen().includes('Type a message'), 'the prompt again', 10000).catch(() => null);
  check('the chat\'s input box is back', screen().includes('Type a message'), screen());

  // A terminal paste and a prefix typed at Home both switch the draft itself,
  // before Enter. Neither should run until explicitly submitted.
  tmux(['send-keys', '-t', SESSION, '-l', '\x1b[200~!echo paste-$((21*2))\x1b[201~']);
  await waitFor(() => screen().includes('! echo paste-') && screen().includes('esc to exit'), 'pasted shell draft');
  check('pasting enters shell mode without running', !screen().includes('paste-42'), screen());
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  await waitFor(() => /^paste-42 *[│┃]?$/m.test(screen()) && screen().includes('Type a message'), 'the pasted command');
  check('the shell prompt replaces the chevron exactly once',
    screen().split('\n').filter(row => row.includes('echo paste-')).join('\n').trimEnd() === '! echo paste-$((21*2))', screen());
  tmux(['send-keys', '-t', SESSION, '-l', 'echo after-$((40+2))']);
  tmux(['send-keys', '-t', SESSION, 'Home', '!']);
  await waitFor(() => screen().includes('! echo after-') && screen().includes('esc to exit'), 'shell prefix at Home');
  check('typing ! at Home preserves the command', !screen().includes('after-42'), screen());
  tmux(['send-keys', '-t', SESSION, 'Enter']);

  let after = true;
  try { await waitFor(() => screen().includes('after-42'), 'a second command', 15000); }
  catch { after = false; }
  check('the chat is usable after it: a second ! command runs and draws its output', after, screen());
  // Reproduce the two !df rows: the accepted command is the only heading, and
  // the transcript must never draw the internal status marker as a literal 'c'.
  type('!wa-missing-command-for-test');
  await waitFor(() => screen().includes('exit 127') && screen().includes('Type a message'), 'failure status');
  check('failure has a clean diagnostic, no tool heading or timer',
    !/Bash\(|exit 127 ·|c\/bin\/bash/.test(screen()), screen());
  type("!printf 'Filesystem      Size  Used\\ndev              16G    0G\\n'");
  await waitFor(() => /^dev +16G/m.test(screen()) && screen().includes('Type a message'), 'column-aligned output');
  check('table aligned under one command without a tool footer',
    /^Filesystem      Size  Used/m.test(screen()) && /^dev              16G    0G/m.test(screen())
      && !/Bash\(|exit 0|cFilesystem/.test(screen()), screen());

  // A result longer than the old 200-line preview: exercise the actual native
  // click target and the keyboard, not just the printed count.
  type('!seq 1 245');
  const folded = () => screen().split('\n').findIndex(line => line.includes('+205 lines'));
  await waitFor(() => folded() >= 0 && screen().includes('Type a message'), 'clickable count');
  const at = folded() + 1;
  tmux(['send-keys', '-t', SESSION, '-l', `\x1b[<0;5;${at}M\x1b[<0;5;${at}m`]);
  const open = () => /^245\s*[│┃]?$/m.test(screen()) && folded() < 0;
  await waitFor(open, 'click expands to the last row');
  const tail = screen().split('\n').filter(line => /^24[0-5] /.test(line));
  check('expanded output has only the chat scrollbar at the right edge',
    tail.length === 6 && tail.every(line => /^\d+ +[│┃]$/.test(line) && line.length === COLS), screen());
  tmux(['send-keys', '-t', SESSION, 'C-o']);
  await waitFor(() => folded() >= 0, 'Ctrl+O closes');
  tmux(['send-keys', '-t', SESSION, 'C-o']);
  await waitFor(open, 'Ctrl+O reopens');
  check('click and Ctrl+O expose the entire result', true);

  type('!seq 1 4100; echo tail-$((7*6)) >&2; exit 9');
  await waitFor(() => /^exit 9 /m.test(screen()) && screen().includes('+3962 lines'), 'bounded result and visible failure');
  tmux(['send-keys', '-t', SESSION, 'C-o']);
  await waitFor(() => /^tail-42 /m.test(screen()), 'the error after large stdout');
  check('large output keeps the last stdout row and the final diagnostic', /^4100 /m.test(screen()), screen());
  check('! never starts a model turn', requests === 0, 'provider requests: ' + requests);
} catch (error) {
  failed += 1;
  console.error('bang-terminal-pty: FAILED - ' + error.message);
} finally {
  if (started) tmux(['kill-server']);
  server.close();
  if (failed === 0) fs.rmSync(WORK, {recursive: true, force: true});
  else console.error('bang-terminal-pty: scratch kept for diagnosis: ' + WORK);
}

console.log('bang terminal pty: ' + (checks - failed) + ' ok, ' + failed + ' failed, ' + requests + ' provider requests');
process.exitCode = failed === 0 ? 0 : 1;
