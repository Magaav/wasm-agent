#!/usr/bin/env node
// THE COPY NOTICE, IN A REAL TERMINAL (copied-notice-floats, Victor today).
//
// "Copied N characters" is a BALLOON at the top of the TUI: a title, dividers, the words centred - drawn as
// an OVERLAY (item 5, 28/11): it covers the top rows while it shows, NO chat row moves for it, and when it
// goes the covered rows are drawn back exactly as they were. (It used to reserve its rows and push the
// whole chat down for its lifetime.) This row drives the real binary in a real pty (a PRIVATE tmux server), makes a copy
// happen the way a reader makes one (a press on a code fence's icon), and reads the screen.
//
// MEASURED first, because it shaped the fixture: a DRAFT copy (type, ctrl+a, ctrl+c) raises no notice at
// all. The notice comes from a copy in the TRANSCRIPT, so the row needs a fence - and a fence comes from
// the assistant's own text, the way scripts/test-fence-card-pty.mjs builds one.
//
// Run: WA_BIN=<wa> node scripts/test-copied-notice-pty.mjs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import {tmuxSession} from './lib/tmux-session.mjs';
import {fileURLToPath} from 'node:url';

const REPO = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
// THE BINARY UNDER TEST IS THIS TREE'S, NEVER 'WHATEVER IS INSTALLED'. Measured twice: run against
// the installed node (older than the change) this row found a notice with no frame and looked like a
// failure of the balloon; run with WA_BIN unset it silently tested somebody else's build. The default
// is this tree's release build, and when there is none the row REFUSES by name.
const WA = process.env.WA_BIN || [path.join(REPO, '.local-target', 'release', 'wa'),
  path.join(REPO, 'rust', 'target', 'release', 'wa')].find(candidate => fs.existsSync(candidate)) || '';
if (!WA) {
  console.error('refused(no_binary_under_test): build this tree first (cargo build --release --manifest-path rust/Cargo.toml), or set WA_BIN to the binary to test');
  process.exit(2);
}
const sleep = ms => new Promise(r => setTimeout(r, ms));
const TICK = '`';
const FENCE = TICK + TICK + TICK;
const ANSWER = [
  'A paragraph above the card, so the card is not the first thing in the block.',
  '',
  FENCE,
  'echo one',
  'echo two',
  FENCE,
].join('\n');

const FILLER = 90;
// THE SECOND RUN'S ANSWER: long enough that the chat is taller than the 30-row region, so the
// scrollbar is drawn in the last column and the reader's request pins on row 0 - the state Victor's
// screenshots of 03/12 were of. The first run keeps the short answer the fence press above needs.
const LONG_ANSWER = [ANSWER, '', ...Array.from({length: FILLER}, (_, n) => `filler ${n}`)].join('\n');

let round = 0;
const server = http.createServer((req, res) => {
  const chunks = [];
  req.on('data', piece => chunks.push(piece));
  req.on('end', () => {
    if (String(req.url || '').includes('completions') && req.method === 'POST') {
      res.writeHead(200, {'content-type': 'text/event-stream', 'cache-control': 'no-cache'});
      round += 1;
      const content = round === 1 ? ANSWER : LONG_ANSWER;
      res.write('data: ' + JSON.stringify({id: 'n', choices: [{index: 0, delta: {role: 'assistant', content}, finish_reason: null}]}) + '\n\n');
      res.write('data: ' + JSON.stringify({id: 'n', choices: [{index: 0, delta: {}, finish_reason: 'stop'}]}) + '\n\n');
      res.end();
      return;
    }
    res.writeHead(200, {'content-type': 'application/json'}).end('{"nodes":[]}');
  });
});
await new Promise(r => server.listen(0, '127.0.0.1', r));
const PORT = server.address().port;

const home = fs.mkdtempSync(path.join(os.homedir(), '.wa-copied-notice-'));
const env = {
  PATH: '/usr/bin:/bin', HOME: home, TERM: 'xterm-256color', LANG: 'C.UTF-8',
  WASM_AGENT_HOME: home, WASM_AGENT_LUA_ROOT: REPO, WA_LOADED_SOURCES_OUT: process.env.WA_LOADED_SOURCES_OUT || '', WASM_AGENT_PROVIDER: 'opencode-go',
  WASM_AGENT_LLM_BASE_URL: 'http://127.0.0.1:' + PORT, WASM_AGENT_LLM_API_KEY: 'test-only',
  WASM_AGENT_LLM_MODEL: 'deepseek-v4.1-flash', WASM_AGENT_PI_MODELS_STORE: path.join(home, '..', 'none'),
  WASM_AGENT_RENDEZVOUS: 'http://127.0.0.1:' + PORT, WASM_AGENT_RELAY: '', WASM_AGENT_MANAGED: '0',
  WA_SKIP_UPDATE_CHECK: '1', WASM_AGENT_CLI_OPENING: 'off', COLUMNS: '100', LINES: '30',
  ...(process.env.WASM_AGENT_IN_TURN ? {WASM_AGENT_IN_TURN: process.env.WASM_AGENT_IN_TURN} : {}),
};
const {tmux, killServer} = tmuxSession('wa-copied-notice');
const SESSION = 'n';
const command = ['env', '-i', ...Object.entries(env).map(([k, v]) => k + '=' + v), WA, '--db', path.join(home, 'l.db'), 'chat'].join(' ');
tmux(['new-session', '-d', '-s', SESSION, '-x', '100', '-y', '30', command]);

const screen = () => String(tmux(['capture-pane', '-p', '-t', SESSION]).stdout || '').replace(/\r/g, '').split('\n');
const results = [];
function check(name, ok, detail) {
  results.push({name, ok: !!ok});
  console.log((ok ? '  ok   ' : '  FAIL ') + name + (detail ? '  ::  ' + detail : ''));
}
async function waitFor(predicate, label, timeout = 40000) {
  const started = Date.now();
  while (Date.now() - started < timeout) {
    if (predicate(screen())) return true;
    await sleep(120);
  }
  throw new Error('timed out waiting for ' + label + '\n' + screen().join('\n'));
}

// The frame the reader is looking at once it has stopped changing (a stream's last row can land
// while the row is still reading it; the box and the checks below are about a settled picture).
const settle = async () => {
  let frame = null;
  for (let attempt = 0; attempt < 80; attempt += 1) {
    const now = screen();
    if (frame && frame.join('\n') === now.join('\n')) return now;
    frame = now;
    await sleep(150);
  }
  return frame;
};

let status = 0;
try {
  await waitFor(rows => rows.some(r => r.includes('Type a message')), 'the prompt');
  tmux(['send-keys', '-t', SESSION, '-l', 'show me a fence']);
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  // The copy icon arrives with the opening fence, before the answer has stopped moving.
  // Take the reference frame only once the closing edge has arrived and the chat is stable.
  await waitFor(rows => rows.some(r => r.includes('\u29c9')) && rows.some(r => r.includes('└─')),
    'the complete fence and its copy icon');
  const before = await settle();
  const iconRow = before.findIndex(r => r.includes('\u29c9'));
  const iconCol = before[iconRow].indexOf('\u29c9');

  // A REAL MOUSE PRESS on the icon: SGR 1006, left button, 1-based row and column.
  tmux(['send-keys', '-t', SESSION, '-l', `\x1b[<0;${iconCol + 1};${iconRow + 1}M`]);
  // THE NOTICE IS THE SIGNAL, not a stopwatch (27/11 health red): a fixed 500 ms is what made
  // this row go red on a loaded machine - the press landed, the balloon had not drawn yet. The
  // wait is on the words the balloon itself writes, so a slow machine waits and a broken one fails.
  await waitFor(rows => rows.some(r => /Copied \d+ characters?/.test(r)), 'the copy notice after the press');
  const during = screen();
  const words = during.findIndex(r => /Copied \d+ characters?/.test(r));
  const title = during.findIndex(r => r.includes('Copied') && !/\d+ characters?/.test(r));
  check('a press on a fence\'s copy icon opens the notice balloon', words >= 0 && title >= 0 && title < words,
    words >= 0 ? `title at ${title}, words at ${words}` : 'no notice on screen');
  // THE BALLOON'S OWN FRAME: a divider above the title and one under the words, the panel's shape.
  const divider = row => typeof row === 'string' && row.trim().length > 10 && /^[\u2500\s]+$/.test(row);
  check('and its frame is drawn: a divider above the title and one under the words',
    title > 0 && divider(during[title - 1]) && /^[\u2500\s]+$/.test(during[words + 1] || ''),
    `above: ${JSON.stringify(during[title - 1])}, below: ${JSON.stringify(during[words + 1])}`);
  // THE OVERLAY: every chat row below the balloon's four is the same row it was - nothing moved down.
  const chatRows = [];
  for (let at = 4; at <= Math.min(iconRow + 2, before.length - 1); at++) chatRows.push(at);
  const movedRows = chatRows.filter(at => during[at] !== before[at]);
  check('and no chat row under it moved: the balloon is an overlay', chatRows.length > 2 && movedRows.length === 0,
    movedRows.length ? 'moved: ' + movedRows.map(at => at + ' ' + JSON.stringify(before[at]) + ' -> ' + JSON.stringify(during[at])).join('; ') : chatRows.length + ' rows unchanged');

  // ITS OWN EXPIRY IS THE SIGNAL: the notice holds for a fixed time by design, and this row used to
  // sleep past it. It now waits for the words to be GONE, so the check is about the behaviour and
  // not about a stopwatch that a busy machine can outrun.
  await waitFor(rows => !rows.some(r => /Copied \d+ characters?/.test(r)), 'the notice to expire');
  const after = screen();
  check('and the space comes back when it expires', !after.some(r => /Copied \d+ characters?/.test(r)),
    'the notice is gone');
  const covered = [0, 1, 2, 3].filter(at => after[at] !== before[at]);
  check('and the rows it covered are drawn back exactly as they were', covered.length === 0,
    covered.map(at => at + ' ' + JSON.stringify(before[at]) + ' -> ' + JSON.stringify(after[at])).join('; '));
  // ---- THE PIN STOPS AT THE SCROLLBAR, AND THE BOX COVERS IT (Victor, 03/12) --------------------
  //
  // Two rules, on a real terminal:
  //   1. the pinned request is chat content: its last CONTENT cell is the last content column and the
  //      cell after it is the scrollbar's (the track), so nothing of the pin is drawn on the bar;
  //   2. the box covers EVERYTHING on its rows - the scrollbar's column included - on every one of
  //      its lines and at every scroll position: the bottom the reader starts at, a middle page, and
  //      the very top. and when it goes the frame under it is the bytes it was.
  //
  // A second run, long in the request and in the answer, puts the chat in the state the screenshots
  // were of: taller than the region, so the bar is drawn, with the request's turn above the viewport.
  const COLS = 100;
  const LAST = COLS - 1;
  // The chat's region ends where the input box begins (the box and the footer are the copy's own -
  // the draft is selected for it - so a comparison of "the chat" stops here; the pinned row above
  // uses the same ROWS - 5).
  const REGION_END = 30 - 5;
  const BAR = ['\u2502', '\u2503', '\u2588'];   // the track, the thumb, the thumb under the pointer
  const RULE = '\u2500';
  const cell = (row, col) => [...(row || '')][col] ?? ' ';
  const isBar = (row, col) => BAR.includes(cell(row, col));
  const wordsRow = frame => frame.findIndex(r => /Copied 11 characters/.test(r));
  const page = bytes => tmux(['send-keys', '-t', SESSION, '-l', bytes]);
  // The box over the frame, the four rules of the box's own rows, and the frame back afterwards.
  const boxOver = async (label, before) => {
    // A copy from the DRAFT: the same 11 characters every time, and the one way to raise the box at
    // any scroll position (a transcript copy needs the fence's icon on screen, which it is not at the
    // bottom of a long chat).
    tmux(['send-keys', '-t', SESSION, 'C-a']);
    tmux(['send-keys', '-t', SESSION, 'C-c']);
    await waitFor(rows => rows.some(r => /Copied 11 characters/.test(r)), label + ': the box');
    const during = screen();
    const at = wordsRow(during);
    check(label + ": the box takes the region's first four rows", at === 2,
      'its words are on row ' + at + ': ' + JSON.stringify(during.slice(0, 4)));
    check(label + ": not one of its four rows leaves the scrollbar's column to the bar",
      [0, 1, 2, 3].every(row => !isBar(during[row], LAST)),
      [0, 1, 2, 3].map(row => row + ' ends ' + JSON.stringify(cell(during[row], LAST))).join(', '));
    check(label + ": its dividers run through the column, to the frame's last cell",
      cell(during[0], LAST) === RULE && cell(during[3], LAST) === RULE,
      JSON.stringify((during[0] || '').slice(-3)) + ' / ' + JSON.stringify((during[3] || '').slice(-3)));
    check(label + ': and the row under it still ends in the track', isBar(during[4], LAST),
      'it ends ' + JSON.stringify(cell(during[4], LAST)) + ': ' + JSON.stringify(during[4]));
    // Nothing of the chat moved for it (the input box and the footer below the region are the copy's
    // own - the draft is selected - so they are not part of this comparison).
    check(label + ': and no chat row under the box moved',
      during.slice(4, REGION_END).join('\n') === before.slice(4, REGION_END).join('\n'),
      'before:\n' + before.slice(4, 8).join('\n') + '\nduring:\n' + during.slice(4, 8).join('\n'));
    await waitFor(rows => !rows.some(r => /Copied 11 characters/.test(r)), label + ': the box to go');
    const after = await settle();
    check(label + ': and the frame comes back byte for byte',
      after.slice(0, REGION_END).join('\n') === before.slice(0, REGION_END).join('\n'),
      'before:\n' + before.slice(0, 4).join('\n') + '\nafter:\n' + after.slice(0, 4).join('\n'));
  };

  const LONG_REQUEST = 'tell me a long story about ' + 'the scrollbar and the box '.repeat(5);
  tmux(['send-keys', '-t', SESSION, '-l', LONG_REQUEST]);
  tmux(['send-keys', '-t', SESSION, 'Enter']);
  await waitFor(rows => rows.some(r => r.includes('filler ' + (FILLER - 1))), 'the long answer');
  tmux(['send-keys', '-t', SESSION, '-l', 'hello world']);   // the draft the copies copy
  const longChat = await settle();
  check('a chat taller than the region draws the scrollbar in the last column',
    isBar(longChat[6], LAST) && isBar(longChat[10], LAST),
    'row 6 ends ' + JSON.stringify(cell(longChat[6], LAST)) + ', row 10 ' + JSON.stringify(cell(longChat[10], LAST)));
  check("and the reader's last request is pinned on the top row",
    (longChat[0] || '').trimStart().startsWith('\u276f'), JSON.stringify(longChat[0]));
  // RULE 1: the pin's own content stops at the last content column, and the column after it is the
  // track. The request is longer than the frame, so the pin is cut and ends in the three literal
  // dots (`PIN_MARK`): they are its last content cells, and the bar's glyph is the cell after them.
  check("the pin's last content cell is the last content column, and the bar's column on its row is the track",
    [...(longChat[0] || '')].length === COLS && cell(longChat[0], LAST - 1) === '.' && cell(longChat[0], LAST) === '\u2502',
    JSON.stringify(longChat[0]) + ' (' + [...(longChat[0] || '')].length + ' cells, ' + JSON.stringify(cell(longChat[0], LAST - 2))
      + JSON.stringify(cell(longChat[0], LAST - 1)) + JSON.stringify(cell(longChat[0], LAST)) + ')');

  // THE BOTTOM: following the newest line, the position the reader is at after a run.
  await boxOver('the bottom of the chat', longChat);

  // A MIDDLE PAGE (one page is a third of the region): frozen, with output below it and the request
  // still above the viewport, so the pin is up as well.
  for (let n = 0; n < 3; n += 1) { page('\x1b[5~'); await sleep(150); }
  const middle = await settle();
  check('a middle page still pins the request on the top row',
    (middle[0] || '').trimStart().startsWith('\u276f'), JSON.stringify(middle[0]));
  await boxOver('the middle of the chat', middle);

  // THE VERY TOP: page back until the frame cannot move any further - the view clamps at the chat's
  // first row - which is also the one position with nothing above the viewport, so nothing is pinned.
  let previous = null;
  let stopped = false;
  for (let n = 0; n < 40 && !stopped; n += 1) {
    const now = await settle();
    stopped = !!previous && previous.join('\n') === now.join('\n');
    previous = now;
    if (!stopped) { page('\x1b[5~'); await sleep(150); }
  }
  const top = await settle();
  check('the very top of a long chat is reached', stopped, JSON.stringify(top.slice(0, 3)));
  check('and nothing is pinned there: the last request is not on the top row',
    !(top[0] || '').includes('tell me a long story'), JSON.stringify(top[0]));
  await boxOver('the very top of the chat', top);
  // Back to the newest output for whoever reads the screen next.
  page('\x1b[6;5~');

} catch (error) {
  console.error('\nFAIL test-copied-notice-pty: ' + (error && error.message ? error.message : error));
  status = 1;
} finally {
  const failed = results.filter(r => !r.ok).length;
  if (results.length && !failed && !status) console.log(`\nPASS test-copied-notice-pty (${results.length} checks)`);
  else if (results.length) { console.log(`\nFAIL test-copied-notice-pty (${failed} of ${results.length})`); status = 1; }
  try { killServer(); } catch {}
  server.close();
  process.exit(status);
}
