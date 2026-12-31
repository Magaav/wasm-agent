#!/usr/bin/env node
// EVERY BLOCK FOLLOWS THE WIDTH (mission every-block-follows-the-width, Victor 23/11).
//
// "The create fence does not resize like all other components in the TUI once the TUI gets more
// width" - and the fix has to be a RULE, so the next block added follows the window without anyone
// remembering this test. So this row does not name an ad-hoc list of blocks: it reads
// scripts/fixtures/block-kinds.json, which rust/wa-term/tests/block_registry.rs keeps EQUAL to the
// registry in rust/wa-term/src/blocks.rs (same kinds, same order) - a block kind added later is in
// this check by being added there, and a kind missing from the registry fails that test by name.
//
// It drives the REAL binary in a real pty (a private tmux server, `env -i`, a scratch HOME that
// refuses to be the real ~/.wasm-agent) against a local SSE fixture, puts one of every kind on
// screen, and resizes 80 -> 140 -> 60 -> 80. Two passes, because the rows of a transcript cannot all
// be in one frame: the CONTENT kinds (prose, rule, band, card, status) are measured while the chat
// follows its bottom, and the three rows the transcript RESERVES (the pinned request, the notice, the
// jump-to-bottom pill) while it is scrolled back, which is the only state that draws them.
//
// For each kind, at each width:
//   * nothing of it is drawn past the frame's last column (the scrollbar's column);
//   * a kind that does not fit is CUT on that last column, never left short of it at the old width;
//   * a rule is as wide as the frame; a status row shows more of itself the wider the window is; the
//     notice is right-aligned and the pill is centred, so their columns move with the width;
//   * it DRAWS DIFFERENTLY at 140 than at 80 - the check that catches a block left at the old width;
//   * and going back to 80 draws exactly what the first 80 did (re-cut, never remembered).
//
// Run: WA_BIN=<wa binary> node scripts/test-block-resize-pty.mjs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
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

const SCRATCH_ROOT = [os.tmpdir(), '/tmp', '/var/tmp']
  .find(base => !path.resolve(base).startsWith(REAL_HOME + path.sep));
if (!SCRATCH_ROOT) {
  console.error('block-resize: no scratch root outside ' + REAL_HOME + '; refusing to run');
  process.exit(2);
}
const WORK = fs.mkdtempSync(path.join(SCRATCH_ROOT, 'wa-block-resize-'));
const HOME = path.join(WORK, 'home');
fs.mkdirSync(HOME, {recursive: true});
if (path.resolve(HOME) === path.resolve(REAL_HOME) || HOME.startsWith(REAL_HOME + path.sep)) {
  console.error('block-resize: refusing to run with HOME inside the real ' + REAL_HOME);
  process.exit(2);
}
const TARGET = path.join(WORK, 'demo.py');

let checks = 0;
let failed = 0;
function check(name, condition, detail = '') {
  checks += 1;
  if (condition) { console.log('ok - ' + name); return true; }
  failed += 1;
  console.log('FAIL - ' + name + (detail ? '\n       ' + String(detail).split('\n').join('\n       ') : ''));
  return false;
}

// ---- the registry the fixture is built from ------------------------------------------------------
const KINDS = JSON.parse(fs.readFileSync(path.join(REPO, 'scripts/fixtures/block-kinds.json'), 'utf8')).kinds;
const PRODUCERS = new Set(['answer', 'run', 'write', 'bash', 'you', 'copy', 'scroll', null]);
const EDGES = new Set(['wraps', 'rule', 'cut', 'clips', 'aligned', 'centred', 'absent', 'table']);

// ---- the content the fixture puts on screen --------------------------------------------------------
// NARROW and WIDE are the two widths the content has to be CUT at one and WHOLE at the other: the
// precondition is asserted below, never assumed.
const NARROW = 60;
const WIDE = 140;
// 115 cells: with the card's own lead (`\u2502  4 + `) and `    line = "..."` around it the changed row is
// 136 cells - cut at 60, whole at 140.
const LONG = 'value_' + 'x'.repeat(100) + '_end';
const COMMAND = "for f in $(ls -la . | head -40); do printf '%s\\n' \"$f\"; done | sort -u | wc -l";
const PROSE = 'Wrote the demo file, and the sentence it opens with is long enough to be wrapped at sixty columns.';
// The words a row of that paragraph carries at ANY width: a resize re-wraps it, so a matcher on the
// row's first words would fail at one width and pass at another for a reason that is not the block's.
const PROSE_ROWS = ['Wrote the demo', 'sentence it', 'opens with', 'wrapped at', 'sixty columns'];
const FILE = ['import sys', 'def main():', '    print("hello")', '    line = "' + LONG + '"', '    return line', 'main()'].join('\n') + '\n';
const REQUEST = 'how many files are in tmp, and write me a demo file with a long line in it please, and say what it does';
// A table whose cells are long enough to be wrapped inside their columns at 60 and to fit on one row
// at 140 - which is what makes "the box is laid out at draw time" observable.
const TABLE = ['| Setting | What it does | Default |', '| --- | --- | --- |',
  '| `retries` | how many times a failed call is tried again before the run stops | 2 |',
  '| `timeout` | the longest a single call may wait for its answer, in seconds | 30 |'].join('\n');
const ANSWER = [PROSE, '', TABLE, '', '---', '', 'All done.'].join('\n');
const PLAN = [
  {calls: [
    {code: `await tools.bash({command: ${JSON.stringify(COMMAND)}});`},
    // The copy icon takes the last cells of line one. Measure a full-width band on line two.
    {code: '// Two rows of output\nconst out = []; for (let i = 0; i < 2; i++) out.push("row-number-" + i + " " + "y".repeat(110)); return out.join("\\n");'},
    {code: `await tools.write({path: ${JSON.stringify(TARGET)}, content: raw.body});`, raw: {body: FILE}},
  ], final: ANSWER},
  {calls: [], final: 'Nothing else to do.'},
];
let requests = 0, turn = 0, step = 0;
function sse(res, id, delta) { res.write('data: ' + JSON.stringify({id, choices: [{index: 0, delta}]}) + '\n\n'); }
function answerCall(res, at, index) {
  const args = at.calls[index];
  // NO reasoning here: a thought block is a `prose` row like any other, and three of them at 60 columns
  // pushed the oldest kinds off a 56-row frame - measured, in the suite run that failed this row with
  // `status at 60 columns: is on screen`. The fixture draws one of every REGISTERED kind and no more.
  sse(res, 'c', {role: 'assistant', content: null});
  sse(res, 'c', {tool_calls: [{index: 0, id: 'call_' + turn + '_' + index, type: 'function', function: {name: 'run', arguments: ''}}]});
  sse(res, 'c', {tool_calls: [{index: 0, function: {arguments: JSON.stringify(args)}}]});
  sse(res, 'c', {});
  res.write('data: ' + JSON.stringify({id: 'c', choices: [{index: 0, delta: {}, finish_reason: 'tool_calls'}]}) + '\n\n');
}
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
    const at = PLAN[turn];
    // The plan is per TURN and per CALL: the turn's first request gets its first call, each tool result
    // gets the next call, and the last one gets the sentence - which is the only order that puts a
    // tool call, a run block and a card on the screen at all.
    if (!at) {
      sse(res, 'f', {role: 'assistant', content: 'nothing left'});
      res.write('data: ' + JSON.stringify({id: 'f', choices: [{index: 0, delta: {}, finish_reason: 'stop'}]}) + '\n\n');
    } else if (last !== 'tool') {
      step = 0;
      answerCall(res, at, 0);
    } else if (step + 1 < at.calls.length) {
      step += 1;
      answerCall(res, at, step);
    } else {
      sse(res, 'f', {role: 'assistant', content: at.final});
      res.write('data: ' + JSON.stringify({id: 'f', choices: [{index: 0, delta: {}, finish_reason: 'stop'}]}) + '\n\n');
      turn += 1;
      step = 0;
    }
    res.write('data: [DONE]\n\n');
    res.end();
  });
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const PORT = server.address().port;

const ENV = {
  PATH: '/usr/bin:/bin', HOME, TERM: 'xterm-256color', LANG: 'C.UTF-8',
  WASM_AGENT_HOME: HOME, WASM_AGENT_LUA_ROOT: REPO, WA_LOADED_SOURCES_OUT: process.env.WA_LOADED_SOURCES_OUT || '', WASM_AGENT_ORCHESTRATION_DEFAULT: 'off', WASM_AGENT_PROVIDER: 'opencode-go',
  WASM_AGENT_LLM_BASE_URL: 'http://127.0.0.1:' + PORT, WASM_AGENT_LLM_API_KEY: 'test-only',
  WASM_AGENT_LLM_MODEL: 'deepseek-v4.1-flash', WASM_AGENT_PI_MODELS_STORE: path.join(WORK, 'no-models-store'),
  WASM_AGENT_RENDEZVOUS: '', WASM_AGENT_RELAY: '', WASM_AGENT_MANAGED: '0', WASM_AGENT_PROVIDER_RETRIES: '0',
  WA_SKIP_UPDATE_CHECK: '1', WASM_AGENT_CLI_OPENING: 'off', COLUMNS: '80', LINES: '70',
};

const HAVE_TMUX = spawnSync('tmux', ['-V'], {encoding: 'utf8'}).status === 0;
if (!HAVE_TMUX) {
  console.log('SKIP test-block-resize-pty: no tmux on PATH, and this test reads a real pty through it');
  server.close();
  fs.rmSync(WORK, {recursive: true, force: true});
  process.exit(0);
}
const {tmux} = tmuxSession('wa-block-resize');
const SESSION = 'blocks';
// Room for the replayed turn even at 60 columns. The scroll passes still use 20 rows.
const ROWS = 70;
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
// A scroll back, as a wheel report on the chat's own columns: `scripts/test-jump-to-bottom-pty.mjs`
// scrolls the transcript the same way, because PageUp belongs to the editor while a draft is open.
// A press on a row of the chat: SGR press then release, which is what the transcript answers for the
// pinned request row (`jump_to_pinned`) - it scrolls to the turn and STOPS following, which is the
// state the pill exists in. Measured: neither the wheel nor PageUp moves the transcript while the
// draft holds the keyboard, and Ctrl+PageUp is the key for the surface the reader is not on yet.
function press(col, row) {
  tmux(['send-keys', '-t', SESSION, '-l', `\u001b[<0;${col};${row}M`]);
  tmux(['send-keys', '-t', SESSION, '-l', `\u001b[<0;${col};${row}m`]);
}

async function wheelUp(times) {
  for (let i = 0; i < times; i += 1) {
    tmux(['send-keys', '-t', SESSION, '-l', '\u001b[<64;10;10M']);
    await sleep(40);
  }
  await sleep(400);
}

const SCROLLBAR = new Set(['\u2502', '\u2503', '\u2505']);

function capture() {
  const raw = String(tmux(['capture-pane', '-p', '-t', SESSION]).stdout || '').replace(/\r/g, '');
  const rows = raw.split('\n').map(row => row.replace(/\s+$/, ''));
  // IS THE SCROLLBAR THERE? It is drawn in the LAST column of EVERY row of the region, and only while
  // the chat is taller than it - so a frame without it gives every block one more column. It cannot be
  // decided from a single row: a TABLE's own closing bar is the same glyph, and at 80 columns a box can
  // end exactly on that column. It is decided from the whole frame instead: a bar on most rows is the
  // bar, a bar on the two or three that are table rows is not.
  const bar = rows.filter(row => row !== '' && SCROLLBAR.has(row[row.length - 1])).length * 2 >= rows.length;
  const stripped = rows.map(row => {
    if (row === '') return '';
    return bar && SCROLLBAR.has(row[row.length - 1]) ? row.slice(0, -1).replace(/\s+$/, '') : row;
  });
  return {rows: stripped, bar};
}

async function waitFor(predicate, label, timeout = 90000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    let value = null;
    try { value = predicate(); } catch { value = null; }
    if (value) return value;
    if (Date.now() > deadline) throw new Error('timed out waiting for ' + label);
    await sleep(100);
  }
}
const width = text => [...text].length;
const available = columns => columns - 1;   // the scrollbar's column is the bar's, never the block's
const startColumn = row => row.length - row.replace(/^\s+/, '').length;
const lead = row => row.replace(/^\s+/, '');

// Where each kind's rows are on the screen: a name, a predicate over the rows, and how its right edge
// is expected to behave. The kinds come from the registry; the RULES are here, and a kind whose producer
// or edge rule this file does not know FAILS rather than being skipped.
const RULES = {
  prose: {find: rows => rows.filter(row => PROSE_ROWS.some(word => row.includes(word))
      && !/^[\u2502\u250c\u2514\u23fa\u23bf]/.test(row) && !/^\u2500{4,}$/.test(row)), edge: 'wraps'},
  // A rule INSIDE the transcript. The input box's own rules are the host's, drawn every frame at its
  // own width (they are not a transcript block and are measured by their own rows), so a rule that sits
  // below the composer row is not this kind's.
  // A table row: a rule of the box (`┬`/`┼`/`┴`) or a row with a bar per column.
  table: {find: rows => rows.filter(row => /[┬┼┴]/.test(row)
      || (/^│/.test(row) && (row.match(/│/g) || []).length >= 3)), edge: 'table'},
  rule: {find: rows => rows.filter(row => /^\u2500{8,}$/.test(row) && !row.includes('Jump to bottom')), edge: 'rule'},
  band: {find: rows => rows.filter(row => row.includes('const out = [];')), edge: 'cut'},
  card: {find: rows => rows.filter(row => /^\u2502\s+4 \+ /.test(row) || /^\u2502\u21aa/.test(row)), edge: 'cut'},
  status: {find: rows => rows.filter(row => lead(row).startsWith('\u23fa Bash(')), edge: 'clips'},
  preformatted: {find: () => [], edge: 'absent'},
  // The pin is clipped to the frame's own width by `clip_row` (transcript.rs), so its limit is the
  // window and not the column before the scrollbar.
  pinned_request: {find: rows => rows.slice(0, 3).filter(row => lead(row).startsWith('\u276f how many files')).slice(0, 1), edge: 'wraps', limit: columns => columns},
  // The notice is CENTRED on the region (width - 1: the row's last column belongs to the scrollbar), since
  // d200ac2ed (26/11): `(width - len) / 2` blank cells to its left (transcript.rs notice_line). This row was written
  // when it was right-aligned one column short of the edge; the property it holds is the same - its start column
  // follows the width.
  notice: {find: rows => rows.slice(0, 3).filter(row => row.includes('Draft kept')), edge: 'aligned', limit: columns => columns - 1},
  pill: {find: rows => rows.filter(row => row.includes('Jump to bottom') || /\u2193 \d+ more line/.test(row)).slice(-1), edge: 'centred'},
};

function classify(captured, columns) {
  const rows = region(captured, columns);
  const out = {};
  for (const kind of KINDS) {
    const rule = RULES[kind.name];
    out[kind.name] = rule ? rule.find(rows).map(row => row.replace(/\u29c9/g, '')) : null;
  }
  return out;
}

// The transcript region: everything above the composer, whose own rules are the host's (drawn every
// frame at ITS width) and not a block this row measures. The composer is the row between the two
// full-width rules at the bottom of the screen.
function region(captured, columns) {
  const rows = captured.rows;
  const full = '\u2500'.repeat(columns);
  const rules = rows.map((row, at) => (row === full ? at : -1)).filter(at => at >= 0);
  const cut = rules.length >= 2 ? rules[rules.length - 2] : rows.length;
  return rows.slice(0, cut);
}

async function atWidth(columns, label, opts = {}) {
  const frameRows = opts.rows || ROWS;
  tmux(['resize-window', '-t', SESSION, '-x', String(columns), '-y', String(frameRows)]);
  await sleep(1500);
  // The notice goes after about two seconds: it is renewed JUST BEFORE the capture, so the row is there
  // at each width rather than at the one the test was quick enough for. Ctrl+C with a draft and no run
  // is the one-keystroke note `Draft kept` (terminal_editor.rs).
  if (opts.notice) {
    tmux(['send-keys', '-t', SESSION, 'C-c']);
    await sleep(350);
  }
  const captured = capture();
  const seen = classify(captured, columns);
  const frame = columns - (captured.bar ? 1 : 0);
  fs.writeFileSync(path.join(WORK, 'capture-' + label + '-' + columns + '.txt'), captured.rows.join('\n'));
  return {columns, seen, rows: captured.rows, available: frame};
}

function perKind(shots, kind, pass) {
  const out = {};
  for (const columns of [80, WIDE, NARROW]) {
    const shot = shots[pass + '1#' + columns];
    out[columns] = shot ? (shot.seen[kind.name] || []) : [];
  }
  return out;
}

try {
  // The fixture's own precondition: a line that is cut at one width and whole at the other is the only
  // thing that makes "it was not re-cut" observable, so a fixture that cannot say that is refused.
  if (!check('the fixture lines are longer than ' + NARROW + ' and fit in ' + available(WIDE) + ' columns',
    LONG.length + 21 > NARROW && LONG.length + 21 <= available(WIDE) && PROSE.length > NARROW,
    'card row ' + (LONG.length + 21) + ', prose ' + PROSE.length)) {
    throw new Error('the fixture cannot measure what this test claims');
  }
  for (const kind of KINDS) {
    check('the registry kind "' + kind.name + '" has a producer and an edge rule this row knows',
      PRODUCERS.has(kind.producer) && RULES[kind.name] !== undefined && EDGES.has(RULES[kind.name].edge),
      JSON.stringify(kind));
    check('and the one kind nothing produces says so',
      (kind.producer === null) === (kind.name === 'preformatted'), JSON.stringify(kind));
  }

  // The Status producer still draws tool headings on replay. New model calls must use run,
  // whose compact inner verdict intentionally does not repeat the command. Open a completed
  // Bash turn through the real ledger, then drive the live CodeAct turn below it.
  const db = path.join(WORK, 'ledger.db');
  const seed = path.join(WORK, 'seed.lua');
  fs.writeFileSync(seed, `
local memory = dofile('lua/core/memory.lua')
local json = dofile('lua/vendor/json.lua')
memory.setup()
local sid = memory.start_session('node-x', 'chat', {user_id='master',title='resize'})
local call = {id='prior-bash',type='function',['function']={name='bash',arguments=json.encode({command=host.getenv('PRIOR_COMMAND')})}}
memory.append_turn(sid, {role='user',content='Count the entries.'})
memory.append_turn(sid, {role='assistant',tool_calls={call}})
memory.append_turn(sid, {role='tool',tool_name='bash',tool_call_id=call.id,content=json.encode({code=0,stdout='3'})})
memory.append_turn(sid, {role='assistant',content='Three.'})
print(sid)
`);
  const seeded = spawnSync(BIN, ['--db', db], {cwd: REPO, encoding: 'utf8', timeout: 60000,
    env: {...ENV, WA_SCRIPT: seed, PRIOR_COMMAND: COMMAND}});
  const sid = String(seeded.stdout).trim().split('\n').pop();
  if (seeded.status !== 0 || !/^[0-9a-f-]+$/.test(sid)) throw new Error('seed: ' + seeded.stderr);
  const command = [
    'env', '-i', ...Object.entries(ENV).map(([key, value]) => key + '=' + value),
    BIN, '--db', db, 'chat', '--session', sid,
  ].join(' ');
  tmux(['kill-server']);
  const started = tmux(['new-session', '-d', '-s', SESSION, '-x', '80', '-y', String(ROWS), '-c', WORK, command]);
  if (started.status !== 0) throw new Error('tmux could not start the session: ' + started.stderr);

  // The reader's own turn is TYPED, so its block exists and the pinned row can stand for it once it
  // has scrolled away (a message passed on the command line leaves no request block to pin).
  await waitFor(() => capture().rows.some(row => row.includes('Type a message')), 'the prompt');
  tmux(['resize-window', '-t', SESSION, '-x', String(WIDE), '-y', String(ROWS)]);
  await sleep(600);
  // Longer than 80 columns and shorter than 140: the pinned row is CLIPPED at the narrow widths, which
  // is what makes "its right edge follows the window" observable on a row that is one row by contract.
  tmux(['send-keys', '-l', '-t', SESSION, REQUEST]);
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  await waitFor(() => capture().rows.some(row => row.includes('All done.')), 'the answer');
  await sleep(2500);
  check('the fixture served the run (a run that reached any other endpoint proves nothing)', requests >= 1,
    'requests served: ' + requests);

  // PASS A: the content kinds, with the chat following its bottom.
  const shots = {};
  for (const [round, columns] of [[1, 80], [1, WIDE], [1, NARROW], [2, 80]]) {
    shots['A' + round + '#' + columns] = await atWidth(columns, 'A' + round);
  }

  // PASS B: the rows the transcript reserves. Scrolling back is the only state that draws the pill, and
  // it is what puts the reader's turn above the viewport where the pinned row stands for it; a draft
  // left in the box and Esc'd is the notice row's own one-keystroke message.
  // A SCROLL BACK AT THE PROMPT is the transcript's own key, which the pill names on its other side
  // (`Ctrl+PageDown` goes to the bottom): Ctrl+PageUp is ESC [ 5 ; 5 ~. The bare PageUp and the wheel
  // belong to the EDITOR while it holds the draft, which is why neither moved the transcript here.
  tmux(['resize-window', '-t', SESSION, '-x', '80', '-y', '20']);
  await sleep(900);
  // The pin is the region's first row (there is no notice row in this pass).
  press(30, 1);
  await sleep(900);
  for (const [round, columns] of [[1, 80], [1, WIDE], [1, NARROW]]) {
    shots['B' + round + '#' + columns] = await atWidth(columns, 'B' + round, {rows: 20});
  }

  // PASS C: the pinned request row. It stands for the reader's turn only while that turn is ABOVE the
  // viewport, so the frame is made SHORT here - the chat overflows at every width and the pin is there
  // to be measured at each one.
  for (const columns of [80, WIDE, NARROW]) {
    shots['C1#' + columns] = await atWidth(columns, 'C1', {rows: 20});
  }
  tmux(['resize-window', '-t', SESSION, '-x', String(WIDE), '-y', String(ROWS)]);

  // PASS D: the notice row. Its own key (Ctrl+C on a draft) brings the view back to the bottom, so it
  // cannot share a frame with the pill: the notice is captured at its own three widths.
  tmux(['send-keys', '-l', '-t', SESSION, 'a draft']);
  for (const [round, columns] of [[1, 80], [1, WIDE], [1, NARROW]]) {
    shots['D' + round + '#' + columns] = await atWidth(columns, 'D' + round, {notice: true, rows: 20});
  }
  // ---- one check per kind ------------------------------------------------------------------
  for (const kind of KINDS) {
    const rule = RULES[kind.name];
    // The pinned row exists only while the chat FOLLOWS its bottom (scrolled back, the reader's turn is
    // on screen and there is nothing to pin); the pill exists only while it does NOT, and the notice row
    // is renewed where the draft is.
    const pass = kind.name === 'pinned_request' ? 'C' : kind.name === 'notice' ? 'D' : kind.name === 'pill' ? 'B' : 'A';
    for (const columns of [80, WIDE, NARROW]) {
      const shot = shots[pass + '1#' + columns];
      const rows = shot.seen[kind.name] || [];
      const label = kind.name + ' at ' + columns + ' columns';
      const show = 'the screen: ' + shot.rows.filter(row => row !== '').join('\n');
      if (kind.name === 'preformatted') {
        check(label + ': nothing emits it (the one kind that does not reflow)', rows.length === 0, JSON.stringify(rows));
        continue;
      }
      if (kind.name === 'pinned_request' && rows.length === 0) {
        check(label + ": no pin is needed while the request is on screen",
          shot.rows.some(row => lead(row).startsWith('\u276f how many files')), show);
        continue;
      }
      if (!check(label + ': is on screen', rows.length > 0, show)) continue;
      if (rule.edge !== 'centred') {
        const limit = rule.limit ? rule.limit(columns) : shot.available;
        check(label + ': nothing of it is drawn past the last column',
          rows.every(row => width(row) <= limit), JSON.stringify(rows.map(row => [width(row), limit, row])));
      }
      if (rule.edge === 'rule') {
        check(label + ': the rule is as wide as the frame', rows.every(row => width(row) === shot.available),
          JSON.stringify(rows.map(row => width(row))));
      }
      if (rule.edge === 'table') {
        // A table is a box: every one of its rows is the same width, it fits the frame, and the box is
        // narrower than the frame only when its own columns are - never because the window moved.
        const widths = new Set(rows.map(row => width(row)));
        check(label + ': the box is a rectangle (every row the same width)', widths.size === 1,
          JSON.stringify(rows.map(row => [width(row), row])));
      }
      if (rule.edge === 'cut' && columns === NARROW) {
        check(label + ': the row that does not fit is cut on the last column, never left short',
          rows.some(row => width(row) === shot.available),
          JSON.stringify(rows.map(row => [width(row), shot.available, row])));
      }
      if (rule.edge === 'aligned') {
        check(label + ': the notice is centred on its row, so its start column follows the width',
          rows.every(row => startColumn(row) === Math.floor(((rule.limit ? rule.limit(columns) : shot.available) - width(lead(row))) / 2)),
          JSON.stringify(rows.map(row => [startColumn(row), width(lead(row)), shot.available])));
      }
    }
    if (kind.name === 'preformatted') continue;
    const seen = perKind(shots, kind, pass);
    const present = columns => seen[columns].length > 0;
    if (present(80) && present(WIDE)) {
      check(kind.name + ': is drawn differently at ' + WIDE + ' than at 80 (nothing is left at the old width)',
        JSON.stringify(seen[80]) !== JSON.stringify(seen[WIDE]),
        '80: ' + JSON.stringify(seen[80]) + '\n' + WIDE + ': ' + JSON.stringify(seen[WIDE]));
    }
    if (present(80) && present(NARROW)) {
      check(kind.name + ': and differently at ' + NARROW + ' than at 80',
        JSON.stringify(seen[80]) !== JSON.stringify(seen[NARROW]),
        '80: ' + JSON.stringify(seen[80]) + '\n' + NARROW + ': ' + JSON.stringify(seen[NARROW]));
    }
    if (rule.edge === 'clips') {
      const narrow = (seen[NARROW][0] || '');
      const wide = (seen[WIDE][0] || '');
      check('status: a wider window shows more of the same row (' + width(narrow) + ' -> ' + width(wide) + ' cells)',
        width(wide) > width(narrow) && lead(wide).slice(0, 8) === lead(narrow).slice(0, 8),
        'narrow: ' + JSON.stringify(narrow) + '\nwide: ' + JSON.stringify(wide));
    }
    if (rule.edge === 'centred') {
      const row = seen[WIDE][0] || '';
      const narrow = seen[NARROW][0] || '';
      const pillStart = row => {
        const two = [...row].map((ch, at) => (ch === '\u2193' ? at : -1)).filter(at => at >= 0);
        if (two.length >= 2) return two[0];
        const jump = row.indexOf('Jump to bottom');
        return jump >= 0 ? jump : (two[0] || 0);
      };
      const centred = (row, shot) => {
        if (!row) return false;
        const at = pillStart(row);
        const pillWidth = width(row) - at;
        return Math.abs(at - (shot.available - pillWidth) / 2) <= 2;
      };
      check('pill: it is centred on the frame at 140 and at 60, so its columns follow the width',
        centred(row, shots[pass + '1#' + WIDE]) && centred(narrow, shots[pass + '1#' + NARROW]),
        'wide: ' + JSON.stringify([pillStart(row), width(row), WIDE]) + '\nnarrow: ' + JSON.stringify([pillStart(narrow), width(narrow), NARROW]));
    }
  }
  // Going back to a width draws what the first visit drew: re-cut, never remembered.
  for (const kind of KINDS) {
    if (kind.name === 'preformatted') continue;
    check(kind.name + ': going back to 80 columns draws what the first 80 did',
      JSON.stringify(shots['A1#80'].seen[kind.name]) === JSON.stringify(shots['A2#80'].seen[kind.name]),
      JSON.stringify(shots['A1#80'].seen[kind.name]) + ' vs ' + JSON.stringify(shots['A2#80'].seen[kind.name]));
  }
  console.log('\n---- the screen at ' + NARROW + ' columns (content) ----\n'
    + shots['A1#' + NARROW].rows.filter(row => row !== '').join('\n'));
  console.log('\n---- the screen at ' + NARROW + ' columns (reserved rows) ----\n'
    + shots['D1#' + NARROW].rows.filter(row => row !== '').slice(0, 6).join('\n'));
} catch (error) {
  failed += 1;
  console.error('block-resize: FAILED - ' + error.message);
} finally {
  tmux(['kill-server']);
  server.close();
  if (failed === 0) fs.rmSync(WORK, {recursive: true, force: true});
  else console.error('block-resize: scratch kept for diagnosis: ' + WORK);
}

console.log('block-resize pty: ' + (checks - failed) + ' ok, ' + failed + ' failed');
process.exitCode = failed === 0 ? 0 : 1;
