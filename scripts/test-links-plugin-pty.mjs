#!/usr/bin/env node
// THE LINKS PLUGIN, IN A REAL TERMINAL (Victor 29/11: "lets prove it works first"). Drives the real binary in a
// tmux pane over a resumed thread whose answer carries a web link and a path, and measures:
//   1. /plugins lists the links plugin, off; Enter turns it on and the page says so;
//   2. on, the link and the path are drawn neon (00e5ff) and underlined;
//   3. the pointer over the link glows it (the dark band) and the notice row says where it goes;
//   4. a click on the link hands the URL to the desktop opener, and one on the path hands it the FILE,
//      resolved against the working directory - the opener here is a stub on PATH that writes down what
//      it was given, so no browser opens;
//   5. turned off again from /plugins, a click on the link copies it as before and opens nothing.
//
// Isolation as scripts/test-sessions-switch-pty.mjs: a scratch HOME outside the real ~/.wasm-agent, env -i
// with an allow-list, and the tree's own lua/.
//
// Run: WA_BIN=<wa binary> node scripts/test-links-plugin-pty.mjs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {tmuxSession} from './lib/tmux-session.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const BIN = process.env.WA_BIN || process.env.FAST_BIN || 'wa';
const REAL_HOME = path.join(os.homedir(), '.wasm-agent');
const SCRATCH_ROOT = [os.tmpdir(), '/tmp', '/var/tmp'].find(base => !path.resolve(base).startsWith(REAL_HOME + path.sep));
if (!SCRATCH_ROOT) { console.error('links-plugin-pty: no scratch root outside ' + REAL_HOME); process.exit(2); }
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'wa-links-plugin-'));
const HOME = path.join(WORK, 'home');
const STUBS = path.join(WORK, 'stubs');
const OPENED = path.join(WORK, 'opened.txt');
fs.mkdirSync(HOME, {recursive: true});
fs.mkdirSync(STUBS, {recursive: true});
const DB = path.join(WORK, 'ledger.db');
fs.writeFileSync(path.join(WORK, 'notes.md'), '# notes\n');
// The desktop opener, stubbed: what a click would have opened, one line per click.
for (const name of ['xdg-open', 'open']) {
  fs.writeFileSync(path.join(STUBS, name), '#!/bin/sh\nprintf "%s\\n" "$1" >> ' + JSON.stringify(OPENED) + '\n', {mode: 0o755});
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

const LINK = 'https://example.invalid/docs/a';
const PATHTEXT = './notes.md';
// The pane is wide enough for the hover notice of the absolute path the test asserts on: a row run under a long
// scratch root (fast.sh's TMPDIR under .git/wa-factory/.wa-scratch) cut the notice at 100 columns, so the check
// read red on every main since 01/12 while the product drew exactly what it should (repro: TMPDIR=<long> alone).
const COLS = Math.max(100, path.join(WORK, PATHTEXT).length + 40);
const ENV = {
  PATH: STUBS + ':/usr/bin:/bin',
  HOME,
  TERM: 'xterm-256color',
  LANG: 'C.UTF-8',
  WASM_AGENT_HOME: HOME,
  WASM_AGENT_LUA_ROOT: REPO, WA_LOADED_SOURCES_OUT: process.env.WA_LOADED_SOURCES_OUT || '',
  WASM_AGENT_RENDEZVOUS: '',
  WASM_AGENT_RELAY: '',
  WASM_AGENT_MANAGED: '0',
  WA_SKIP_UPDATE_CHECK: '1',
  WASM_AGENT_CLI_OPENING: 'off',
  COLUMNS: '100',
  LINES: '40',
};
const ENVLIST = Object.entries(ENV).map(([key, value]) => key + '=' + value);
const SEED = path.join(WORK, 'seed.lua');
fs.writeFileSync(SEED, [
  "local memory = dofile('lua/core/memory.lua')",
  'memory.setup()',
  "local a = memory.start_session('node-x', 'chat', { user_id = 'master', title = 'links' })",
  "memory.append_turn(a, { role = 'user', content = 'where are the docs?' })",
  "memory.append_turn(a, { role = 'assistant', content = 'Read " + LINK + " first, then edit " + PATHTEXT + " here.' })",
  'print(a)',
  '',
].join('\n'));
const seeded = spawnSync('env', ['-i', ...ENVLIST, 'WA_SCRIPT=' + SEED, BIN, '--db', DB], {encoding: 'utf8', timeout: 120000, cwd: REPO});
if (seeded.status !== 0) { console.error('links-plugin-pty: the seed failed: ' + (seeded.stderr || seeded.stdout)); process.exit(1); }
const SID = String(seeded.stdout).trim().split('\n').pop();

if (spawnSync('tmux', ['-V'], {encoding: 'utf8'}).status !== 0) {
  console.log('SKIP test-links-plugin-pty: no tmux on PATH, and this test reads a real pty through it');
  fs.rmSync(WORK, {recursive: true, force: true});
  process.exit(0);
}

const {tmux} = tmuxSession('wa-links-plugin');
const SESSION = 'lp';
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const press = (col, row) => '\x1b[<0;' + col + ';' + row + 'M';
const release = (col, row) => '\x1b[<0;' + col + ';' + row + 'm';
const motion = (col, row) => '\x1b[<35;' + col + ';' + row + 'M';
const send = bytes => tmux(['send-keys', '-t', SESSION, '-l', bytes]);
const key = name => tmux(['send-keys', '-t', SESSION, name]);
const screen = () => String(tmux(['capture-pane', '-p', '-t', SESSION]).stdout || '').replace(/\r/g, '');
const painted = () => String(tmux(['capture-pane', '-p', '-e', '-t', SESSION]).stdout || '').replace(/\r/g, '');
const opened = () => fs.existsSync(OPENED) ? fs.readFileSync(OPENED, 'utf8').trim().split('\n').filter(Boolean) : [];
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
const soft = (predicate, label, timeout) => waitFor(predicate, label, timeout).catch(() => null);
// The 1-based (column, row) of a cell inside needle on the screen.
function where(needle) {
  const rows = screen().split('\n');
  const row = rows.findIndex(line => line.includes(needle));
  if (row < 0) throw new Error('not on screen: ' + needle + '\n' + screen());
  return {col: [...rows[row].slice(0, rows[row].indexOf(needle))].length + 2, row: row + 1};
}
// The painted row holding needle, with the escapes that drew it.
// The CHAT's row: the one that also says "Read" (the notice row names the link too, once it is hovered).
const paintedRow = needle => painted().split('\n').find(line => {
  const plain = line.replace(/\x1b\[[0-9;]*m/g, '');
  return plain.includes(needle) && /Read |edit /.test(plain);
}) || '';
const NEON = '38;2;0;229;255';
async function toggle(expect) {
  send('/plugins'); key('Enter');
  await waitFor(() => screen().includes('Enter turns the plugin'), 'the plugins page');
  const page = screen();
  key('Enter');
  await waitFor(() => screen().includes('links is ' + expect), 'the page saying links is ' + expect);
  const after = screen();
  key('Escape');
  await waitFor(() => !screen().includes('Enter turns the plugin'), 'the page closing');
  return {page, after};
}

let started = false;
try {
  const command = ['env', '-i', ...ENVLIST, BIN, '--db', DB, 'chat', '--session', SID].join(' ');
  const launch = tmux(['new-session', '-d', '-s', SESSION, '-x', String(COLS), '-y', '40', '-c', WORK, command]);
  if (launch.status !== 0) throw new Error('tmux could not start the session: ' + launch.stderr);
  started = true;
  tmux(['set-option', '-t', SESSION, 'set-clipboard', 'on']);
  await waitFor(() => screen().includes('Type a message'), 'the prompt');
  await waitFor(() => screen().includes(LINK), 'the resumed answer');
  check('the resumed answer shows the link and the path', screen().includes(PATHTEXT), screen());
  check('off: the link is not neon', !paintedRow(LINK).includes(NEON), JSON.stringify(paintedRow(LINK)));

  // ---- 1. /plugins turns it on ----------------------------------------------------------------------
  const on = await toggle('on');
  check('/plugins lists links, off, with what it does', /links\s+off/.test(on.page) && on.page.includes('neon blue'), on.page);
  check('Enter turns it on and the page says so', /links\s+on/.test(on.after), on.after);
  check('the switch is written where the host reads it',
    JSON.parse(fs.readFileSync(path.join(HOME, '.wasm-agent', 'ux-plugins.json'), 'utf8')).links === true);

  // ---- 2. neon: the answer is drawn again at a new width ---------------------------------------------
  tmux(['resize-window', '-t', SESSION, '-x', String(COLS - 1)]);
  await sleep(400);
  tmux(['resize-window', '-t', SESSION, '-x', String(COLS)]);
  await soft(() => paintedRow(LINK).includes(NEON), 'the link drawn neon', 15000);
  check('on: the link is drawn neon blue', paintedRow(LINK).includes(NEON), JSON.stringify(paintedRow(LINK)));
  check('on: the path is neon too', paintedRow(PATHTEXT).split(PATHTEXT)[0].lastIndexOf(NEON) > paintedRow(PATHTEXT).split(PATHTEXT)[0].lastIndexOf('edit'),
    JSON.stringify(paintedRow(PATHTEXT)));

  // ---- 3. hover -------------------------------------------------------------------------------------
  const link = where(LINK);
  send(motion(link.col, link.row));
  await soft(() => screen().includes('↗ ' + LINK), 'the hover notice', 10000);
  check('the pointer over the link says where it goes', screen().includes('↗ ' + LINK), screen());
  check('and glows it (the dark band under the neon)', paintedRow(LINK).includes('48;2;0;43;66'), JSON.stringify(paintedRow(LINK)));

  // ---- 4. clicks open -------------------------------------------------------------------------------
  send(press(link.col, link.row)); send(release(link.col, link.row));
  await soft(() => opened().length >= 1, 'the opener called for the link', 10000);
  check('a click on the link hands the URL to the desktop opener', opened()[0] === LINK, opened().join(' | '));
  const file = where(PATHTEXT);
  const resolved = path.join(WORK, PATHTEXT);
  send(motion(file.col, file.row));
  await soft(() => screen().includes('↗ ' + resolved), 'the path hover', 10000);
  check('the pointer over the path names the file it resolves to', screen().includes('↗ ' + resolved), screen());
  send(press(file.col, file.row)); send(release(file.col, file.row));
  await soft(() => opened().length >= 2, 'the opener called for the path', 10000);
  check('a click on the path opens the file, resolved against the working directory', opened()[1] === resolved, opened().join(' | '));

  // ---- 5. off again: a click copies -----------------------------------------------------------------
  await toggle('off');
  const again = where(LINK);
  send(press(again.col, again.row)); send(release(again.col, again.row));
  await soft(() => screen().includes('Copied link'), 'the copy notice', 10000);
  check('off: a click on the link copies it', screen().includes('Copied link'), screen());
  check('and opens nothing', opened().length === 2, opened().join(' | '));
} catch (error) {
  check('the row ran to its end', false, error && error.stack || String(error));
} finally {
  if (started) tmux(['kill-session', '-t', SESSION]);
  fs.rmSync(WORK, {recursive: true, force: true});
}
console.log('links-plugin-pty: ' + (checks - failed) + '/' + checks + ' checks passed');
process.exit(failed === 0 ? 0 : 1);
