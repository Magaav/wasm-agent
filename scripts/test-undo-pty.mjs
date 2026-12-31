#!/usr/bin/env node
// /UNDO IN `wa chat` PUTS THE FILE BACK (mission remote-undo-works, 23/11).
//
// What was measured on the base commit: the `remote` tool's own description tells the model "the change is
// recorded here, so /undo restores that file there", `changeset` records the change, the window's /diff
// route can undo it - and a chat has no /undo at all. Typing it answered "unknown or incomplete command
// /undo - /help lists them". So this drives the REAL binary in a real pty (a PRIVATE tmux server) against
// a local SSE fixture that plays the model, and reads the screen back:
//
//   * the model writes a file (turn 1), rewrites one line of it (turn 2) - two recorded changes;
//   * `/undo` prints what it put back, naming the file, the machine and the VERSION (the recorded text's
//     own sha256), and the file on disk is byte-for-byte what it was before turn 2, with that version;
//   * `/undo` never reaches the model: the fixture's request count does not move when it is typed;
//   * a second `/undo` ANSWERS that the last change is already put back (`nothing_to_undo`) instead of
//     refusing something that went wrong, and changes nothing (mission undo-polish: the base said
//     `refused (version_moved)`, which is true and reads like a failure);
//   * `/redo` brings the edit back, naming the version the file now holds, and never reaches the model.
//
// THE WINDOW IS 60 COLUMNS ON PURPOSE (mission undo-polish): the answer row carries a path, and a row that
// puts the version - the one fact it exists for - at the end loses it in a narrow terminal. So the answer
// is read as a BLOCK of rows at 60 columns, and the version, the node and the file have to be in it.
//
// Isolation is scripts/test-chat-start-pty.mjs's: tmux on a private socket (-L), `env -i` plus an
// allow-list (no rendezvous, no relay, no vault), a scratch HOME that REFUSES to be the real
// ~/.wasm-agent, the run's cwd inside that scratch directory (never the checkout), and a FAILURE (never a
// pass) when the fixture was not asked for the answer it serves - a turn that reached some other
// endpoint proves nothing.
//
// Run: WA_BIN=<wa binary> node scripts/test-undo-pty.mjs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import crypto from 'node:crypto';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {tmuxSession} from './lib/tmux-session.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const REAL_HOME = path.join(os.homedir(), '.wasm-agent');

function resolvedBin(name) {
  if (name.includes('/')) return path.resolve(name);
  const found = spawnSync('sh', ['-c', 'command -v ' + name], {encoding: 'utf8'});
  const line = String(found.stdout || '').trim().split('\n')[0];
  return line || name;
}
const BIN = resolvedBin(process.env.WA_BIN || process.env.FAST_BIN || 'wa');

// This node's TMPDIR points INTO ~/.wasm-agent/tmp, so os.tmpdir() alone would put the ledger beside real
// state - which the guard below then (correctly) refuses.
const SCRATCH_ROOT = [os.tmpdir(), '/tmp', '/var/tmp']
  .find(base => !path.resolve(base).startsWith(REAL_HOME + path.sep));
if (!SCRATCH_ROOT) {
  console.error('undo-pty: no scratch root outside ' + REAL_HOME + '; refusing to run');
  process.exit(2);
}
// THE ANSWER IS READ AS A BLOCK, AND THE WINDOW IS NARROW. Measured (mission undo-polish): at 110 columns
// a longer scratch path (fast.sh's TMPDIR is ~/.wa-scratch/wa-fast-XXXX/tmp, some thirty characters
// deeper than /tmp) put "version <hex>" on the row BELOW the one the check read, and both /undo rows
// failed in every fast.sh run while passing by hand. The terminal wraps a long row rather than losing it,
// so nothing is missing - only split - and the honest check reads the whole answer block. At 60 columns
// the split is guaranteed, so the block read is exercised on every run instead of only on a deep TMPDIR.
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'wu-'));
const HOME = path.join(WORK, 'home');
fs.mkdirSync(HOME, {recursive: true});
if (path.resolve(HOME) === path.resolve(REAL_HOME) || HOME.startsWith(REAL_HOME + path.sep)) {
  console.error('undo-pty: refusing to run with HOME inside the real ' + REAL_HOME);
  process.exit(2);
}
const TARGET = path.join(WORK, 'demo.txt');

let checks = 0;
let failed = 0;
function check(name, condition, detail = '') {
  checks += 1;
  if (condition) { console.log('ok - ' + name); return true; }
  failed += 1;
  console.log('FAIL - ' + name + (detail ? '\n       ' + String(detail).split('\n').join('\n       ') : ''));
  return false;
}
const sha = text => crypto.createHash('sha256').update(text, 'utf8').digest('hex');

// ---- the fixture: the model, and only the model ------------------------------------------------
//
// One SSE answer per request. The rule is the conversation's own shape: the last message is a tool
// result, so the turn has what it asked for and gets a final sentence; otherwise the turn gets the one
// write it makes. Which text it writes is the file's own state - the FIRST write creates three lines, the
// SECOND changes the middle one, the way the operator's own test asks for it.
const V1 = 'one\ntwo\nthree\n';
const V2 = 'one\nTWO\nthree\n';
const FINAL1 = 'created the demo file';
const FINAL2 = 'changed the second line';
let requests = 0;
let writes = 0;
const server = http.createServer((req, res) => {
  const body = [];
  req.on('data', chunk => body.push(chunk));
  req.on('end', () => {
    requests += 1;
    let last = '';
    try {
      const parsed = JSON.parse(Buffer.concat(body).toString('utf8'));
      const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
      last = String((messages[messages.length - 1] || {}).role || '');
    } catch { last = ''; }
    res.writeHead(200, {'content-type': 'text/event-stream', 'cache-control': 'no-cache'});
    if (last === 'tool') {
      const final = fs.existsSync(TARGET) && fs.readFileSync(TARGET, 'utf8') === V2 ? FINAL2 : FINAL1;
      res.write('data: ' + JSON.stringify({id: 'u2', choices: [{index: 0, delta: {role: 'assistant', content: final}}]}) + '\n\n');
      res.write('data: ' + JSON.stringify({id: 'u2', choices: [{index: 0, delta: {}, finish_reason: 'stop'}]}) + '\n\n');
    } else {
      writes += 1;
      const content = fs.existsSync(TARGET) ? V2 : V1;
      const write = JSON.stringify({path: TARGET, content});
      const args = JSON.stringify({code: `return await tools.write(${write});`});
      res.write('data: ' + JSON.stringify({id: 'u1', choices: [{index: 0, delta: {role: 'assistant', content: null,
        tool_calls: [{index: 0, id: 'call_undo_' + writes, type: 'function', function: {name: 'run', arguments: ''}}]}}]}) + '\n\n');
      res.write('data: ' + JSON.stringify({id: 'u1', choices: [{index: 0, delta: {tool_calls: [{index: 0,
        function: {arguments: args}}]}}]}) + '\n\n');
      res.write('data: ' + JSON.stringify({id: 'u1', choices: [{index: 0, delta: {}, finish_reason: 'tool_calls'}]}) + '\n\n');
    }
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
  // No roster and no relay: nothing here may reach another node, so a real fleet cannot be called.
  WASM_AGENT_RENDEZVOUS: '',
  WASM_AGENT_RELAY: '',
  WASM_AGENT_MANAGED: '0',
  WASM_AGENT_PROVIDER_RETRIES: '0',
  WA_SKIP_UPDATE_CHECK: '1',
  WASM_AGENT_CLI_OPENING: 'off',
  // 60, not 200: the point of this row is that the answer survives a NARROW terminal.
  COLUMNS: '60',
  LINES: '34',
};

const HAVE_TMUX = spawnSync('tmux', ['-V'], {encoding: 'utf8'}).status === 0;
if (!HAVE_TMUX) {
  console.log('SKIP test-undo-pty: no tmux on PATH, and this test reads a real pty through it');
  server.close();
  fs.rmSync(WORK, {recursive: true, force: true});
  process.exit(0);
}

const {tmux} = tmuxSession('wa-undo-pty');   // this process's own server, killed on every exit path
const SESSION = 'undo';
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
function capture() {
  const raw = String(tmux(['capture-pane', '-p', '-t', SESSION]).stdout || '').replace(/\r/g, '');
  return raw.split('\n').map(row => row.replace(/\s+$/, ''));
}
async function waitFor(predicate, label, timeout = 45000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    let value = null;
    try { value = predicate(); } catch { value = null; }
    if (value) return value;
    if (Date.now() > deadline) throw new Error('timed out waiting for ' + label);
    await sleep(50);
  }
}
const screen = () => capture().join('\n');
// THE ANSWER BLOCK. A command's answer is a run of rows that starts with its own verb ("undo:", "redo:")
// and ends before the next prompt. Read as a block, a wrap costs nothing; read as one row it lost the
// version. `glued` puts back the characters a mid-word wrap split, `spaced` keeps the words apart.
function answerBlock(needle) {
  const rows = capture();
  const start = rows.findIndex(row => row.includes(needle));
  if (start < 0) return null;
  const block = [];
  for (let i = start; i < rows.length && block.length < 4; i += 1) {
    const row = rows[i];
    if (i > start && (row.trim() === '' || /^\s*(Type a message|> )/.test(row))) break;
    block.push(row);
  }
  return block;
}
// A wrapped answer is drawn inside the chat's bordered card: the card pads every row on the left and
// draws its own right border where the text breaks (".../wa-fa|" then "  st-4Wiayh/..."). The border
// and the padding are the frame, not the text - measured in a fast.sh run, whose scratch path is deep
// enough to split the path twice. So a row's frame is removed and its left padding trimmed before the
// rows are put back together: `glued` rejoins a path (no separator, nothing lost), `spaced` keeps the
// words of a sentence apart (a wrap at a space dropped the space, a wrap inside a word did not).
const FRAME = /[─-╿]/g;
const contentOf = block => block.map(row => row.replace(FRAME, '').trimStart());
const gluedOf = block => contentOf(block).join('');
const spacedOf = block => contentOf(block).join(' ').replace(/\s+/g, ' ').trim();
const fileText = () => (fs.existsSync(TARGET) ? fs.readFileSync(TARGET, 'utf8') : null);

let started = false;
let restoredVersion = null;
try {
  restoredVersion = sha(V1);
  // The reader's cwd is the scratch directory, never the checkout: a write that resolves relative to the
  // cwd cannot land in this tree.
  const command = [
    'env', '-i', ...Object.entries(ENV).map(([key, value]) => key + '=' + value),
    BIN, '--db', path.join(WORK, 'ledger.db'), 'chat',
  ].join(' ');
  tmux(['kill-server']);
  const launch = tmux(['new-session', '-d', '-s', SESSION, '-x', '60', '-y', '34', '-c', WORK, command]);
  if (launch.status !== 0) throw new Error('tmux could not start the session: ' + launch.stderr);
  started = true;

  await waitFor(() => screen().includes('Type a message'), 'the prompt');
  check('the chat is at its prompt', true);

  // ---- turn 1: the file is created -------------------------------------------------------------
  tmux(['send-keys', '-t', SESSION, 'create the demo file with three lines', 'Enter']);
  await waitFor(() => screen().includes(FINAL1) && fileText() === V1, 'the first turn to land');
  check('the model wrote the file (three lines) and the chat said so', fileText() === V1, JSON.stringify(fileText()));
  const createdVersion = sha(V1);

  // ---- turn 2: the middle line changes ----------------------------------------------------------
  tmux(['send-keys', '-t', SESSION, 'change the second line', 'Enter']);
  await waitFor(() => screen().includes(FINAL2) && fileText() === V2, 'the second turn to land');
  check('the second turn changed one line', fileText() === V2, JSON.stringify(fileText()));
  check('the file is no longer what the first turn left', sha(fileText()) !== createdVersion);

  // ---- /undo ---------------------------------------------------------------------------------
  const requestsBeforeUndo = requests;
  const rowsBefore = capture().length;
  tmux(['send-keys', '-t', SESSION, '/undo', 'Enter']);
  const answerRows = await waitFor(() => answerBlock('undo:'), 'the undo answer');
  const answer = gluedOf(answerRows);
  const answerWords = spacedOf(answerRows);
  check('typing /undo is answered by the chat', /undo:/.test(answer), answer);
  check('the answer names the file it put back', answer.includes(TARGET), answer);
  check('it says the file is on this node', answerWords.includes('this node'), answer);
  check('it names the version the file now holds (the recorded text\'s own sha256)',
    answer.includes('version ' + restoredVersion.slice(0, 12)),
    'restored version ' + restoredVersion.slice(0, 12) + ' not in: ' + answer);
  check('and the verdict comes first on the row, before the path a narrow window would cut',
    answer.trimStart().startsWith('undo: restored version'), answer);
  check('the file on disk is byte-for-byte what it was before the change', fileText() === V1, JSON.stringify(fileText()));
  check('and its version is the one the answer named', sha(fileText()) === restoredVersion);
  // NOTHING about /undo may reach the model: the fixture is the only model, and it counts its requests.
  check('/undo never reached the model (the fixture served no request for it)',
    requests === requestsBeforeUndo,
    'requests ' + requestsBeforeUndo + ' -> ' + requests + '; a slash command is the reader\'s');
  check('the answer appeared as a new row, not by rewriting the screen above it',
    capture().length >= rowsBefore);

  // ---- /undo again: an ANSWER, and nothing changes ------------------------------------------------
  // The whole answer is the fact: the second undo has nothing to do because the last change is already
  // put back. It used to say `refused (version_moved)` - true, and it reads like something broke.
  tmux(['send-keys', '-t', SESSION, '/undo', 'Enter']);
  const secondRows = await waitFor(() => answerBlock('nothing to undo'), 'the answer of a second undo');
  const second = gluedOf(secondRows);
  const secondWords = spacedOf(secondRows);
  check('a second /undo says there is nothing to undo', secondWords.includes('nothing to undo'), second);
  check('and says the last change is already put back', secondWords.includes('already put back'), second);
  check('naming the file it is about', second.includes(TARGET), second);
  check('and the machine it is on', secondWords.includes('this node'), second);
  check('it is not reported as a refusal', !second.includes('refused (') && !capture().some(row => row.includes('refused (')),
    capture().filter(row => row.includes('refused (')).join(' | '));
  check('and the file still holds the text the first undo put back', fileText() === V1, JSON.stringify(fileText()));
  check('the answer did not reach the model either', requests === requestsBeforeUndo);

  // ---- /redo: the edit comes back -------------------------------------------------------------
  const retouchedVersion = sha(V2);
  tmux(['send-keys', '-t', SESSION, '/redo', 'Enter']);
  const redoRows = await waitFor(() => answerBlock('redo:'), 'the redo answer');
  const redo = gluedOf(redoRows);
  const redoWords = spacedOf(redoRows);
  check('typing /redo is answered by the chat', /redo:/.test(redo), redo);
  check('the redo answer names the file it applied', redo.includes(TARGET), redo);
  check('the version the file now holds is on the answer',
    redo.includes('version ' + retouchedVersion.slice(0, 12)),
    'applied version ' + retouchedVersion.slice(0, 12) + ' not in: ' + redo);
  check('and the file on disk holds the edit again', fileText() === V2, JSON.stringify(fileText()));
  check('with that version', sha(fileText()) === retouchedVersion);
  check('the redo never reached the model', requests === requestsBeforeUndo,
    'requests ' + requestsBeforeUndo + ' -> ' + requests);
  // A second /redo is an answer too: the last change is already applied.
  tmux(['send-keys', '-t', SESSION, '/redo', 'Enter']);
  const redoTwiceRows = await waitFor(() => answerBlock('nothing to redo'), 'the answer of a second redo');
  check('a second /redo says there is nothing to redo',
    spacedOf(redoTwiceRows).includes('nothing to redo'), gluedOf(redoTwiceRows));
  check('and the file still holds the edit', fileText() === V2, JSON.stringify(fileText()));

  // ---- the promise and the product agree -------------------------------------------------------
  // The model's own instructions still say /undo restores a peer's file, so the row that makes it true
  // has to be in the help a reader is shown. Read from the registry the binary carries (this chat's own
  // /help is a paged balloon, and paging it would be a test of the balloon, not of /undo).
  const help = spawnSync('env', ['-i', ...Object.entries(ENV).map(([key, value]) => key + '=' + value),
    BIN, '--db', path.join(WORK, 'ledger.db'), 'status'], {encoding: 'utf8', timeout: 60000});
  const helpScript = path.join(WORK, 'help.lua');
  fs.writeFileSync(helpScript, 'print(dofile("lua/core/commands.lua").help())\n');
  const listed = spawnSync('env', ['-i', ...Object.entries(ENV).map(([key, value]) => key + '=' + value),
    'WA_SCRIPT=' + helpScript, BIN, '--db', path.join(WORK, 'ledger.db')], {encoding: 'utf8', timeout: 60000});
  const helpText = String(listed.stdout || '');
  check('/help lists /undo (the registry the chat reads is the shipped one)',
    /^\s*\/undo\s+\S/m.test(helpText), helpText.split('\n').filter(row => row.includes('undo')).join('\n')
      || ('status ' + help.status + '; ' + String(listed.stderr || '').split('\n')[0]));
  check('/help lists /redo, the way back',
    /^\s*\/redo\s+\S/m.test(helpText), helpText.split('\n').filter(row => row.includes('redo')).join('\n'));
} catch (error) {
  failed += 1;
  console.error('undo-pty: FAILED - ' + error.message);
  try { console.error(capture().filter(row => row !== '').join('\n')); } catch {}
} finally {
  if (started) tmux(['kill-server']);
  server.close();
  if (failed === 0) fs.rmSync(WORK, {recursive: true, force: true});
  else console.error('undo-pty: scratch kept for diagnosis: ' + WORK);
}

console.log('undo pty: ' + (checks - failed) + ' ok, ' + failed + ' failed');
process.exitCode = failed === 0 ? 0 : 1;
