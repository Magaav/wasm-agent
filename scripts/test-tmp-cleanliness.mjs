#!/usr/bin/env node
// A ROW MAY NOT LEAVE ITS SCRATCH IN THE OS TEMP DIRECTORY, AND THE CHECK IS A TEST.
//
// WHY. The runner gives every row a scratch home and a TMPDIR inside ONE parent directory
// (scripts/fast.sh, "THE RUN'S OWN SCRATCH ROOT") and removes that directory on exit, so a row that takes
// its scratch root from the environment it was given is already bounded. A row that roots its scratch at a
// literal /tmp is not: it writes where the runner cannot clean, and what it leaves is one more entry in the
// 16 G tmpfs that filled up three times in one day (23/11; scripts/lib/temp-floor.sh has the measurements).
//
// MEASURED on this node with the real binary, one row at a time, each in its own isolated environment and
// with /tmp diffed afterwards (23/11, avell):
//   scripts/test-changeset.lua            1 entry per run, EVERY run (70 on disk when the round started)
//   scripts/test-agent-control-e2e.cjs    1 entry per run, even when it passes (8 on disk)
//   scripts/test-mission-amend-resume.mjs 1 entry per FAILING run, kept forever (8 on disk)
//   scripts/test-mission-amend.mjs        1 entry per failing run
// Those are what half A's DEFERRED list and half B exist for; half A is what stops the next one.
//
// WHAT IT CHECKS:
//
//   A. STATIC, no binary needed. Every tracked scripts/test-* file that ROOTS a temp family at a literal
//      /tmp fails, unless the environment the runner sets (TMPDIR, GATE_ROOT, WA_TEST_ROOT, os.tmpdir(),
//      host.paths().temp) is asked FIRST on that line, or the file is listed in DEFERRED with a reason AND
//      still removes what it mints. The list is printed on every run and an entry that stops matching is
//      reported `resolved`, so it shrinks instead of rotting - the same shape
//      scripts/check-temp-retention.mjs uses.
//
//   B. DYNAMIC, the row itself. Each file in CLEANED is RUN with TMPDIR pointed at a fresh directory and its
//      own scratch HOME; afterwards that TMPDIR must be EMPTY. A row that keeps what it made has not cleaned
//      up, wherever else it also wrote. These are the rows this change fixed, so the half proves the fix
//      instead of restating it. A machine with no `wa` binary REFUSES (exit 2, named) rather than passing on
//      the half it could check - unknown is not yes.
//
//   C. THE FLOOR IS WIRED (item 4 of the round). main-health, preflight and the fast path must refuse a
//      machine with no room in /tmp BY NAME (`tmp_low`), before they start, instead of going red on a
//      product row. Each is run here with WA_TMP_MIN_FREE_MB set above any machine's free space, so the
//      refusal is the only possible answer, and with nothing else to build or check it costs a second.
//
// Run: node scripts/test-tmp-cleanliness.mjs
//      WA_BIN=<wa> node scripts/test-tmp-cleanliness.mjs     # half B runs the rows with this binary
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const checks = [];
const fail = (label, detail) => checks.push({ ok: false, label: label + (detail ? ': ' + detail : '') });
const pass = label => checks.push({ ok: true, label });

// The environment the runner hands a row. A root taken from one of these is a root the runner deletes.
const ENV_SOURCE = /TMPDIR|GATE_ROOT|WA_TEST_ROOT|WA_FABRIC_BENCH_TMP|os\.tmpdir\(\)|host\.paths\(\)\.temp/;
// THE LITERAL /tmp, not the tail of another path: .wasm-agent/tmp and $work/tmp are the node's own state
// directory, and a detector that counted them would report the rows that assert about it (measured on the
// first run of this file: scripts/test-scratch-home.sh was named for a string in an assertion).
const TMP_LITERAL = /(?<![\w.])\/tmp(?![\w-])/;
// "THIS LINE ROOTS A TEMP FAMILY AT A LITERAL /tmp", as the five shapes that were actually measured in this
// tree. Each needs the literal to be the ROOT of the path, not a segment of a path built from something else
// (`state .. '/tmp/x'` and `$work/tmp/x` are the node's own state directory and are not this).
const ROOTS_AT_TMP = [
  { id: 'mktemp', re: /\bmktemp\s+(?:-[A-Za-z]+\s+)*["']?\/tmp\// },
  { id: 'mkdtemp', re: /\bmkdtemp(?:Sync)?\([^)]{0,160}?["']\/tmp["']/ },
  { id: 'family-literal', re: /["']\/tmp\/[A-Za-z0-9][\w.-]{2,}["']/ },
  { id: 'root-then-family', re: /\(\s*(?:[^()]{0,80}\bor\b\s*)?["']\/tmp["']\s*\)\s*\.\./ },
  { id: 'join-literal', re: /path\.join\(\s*(?:process\.env\.[\w]+\s*\|\|\s*)?["']\/tmp["']\s*,/ },
  // A bare '/tmp' that is then joined onto a family: (os.getenv(...) or "/tmp") .. "/wa-x-" and
  // '/tmp' + '/wa-x-'. The first detector missed exactly this one, which is the leak this round started
  // from - measured on the base commit: half A passed there while the row was minting in /tmp every run.
  { id: 'bare-tmp-root', re: /["']\/tmp["']\s*\)?\s*(?:\.\.|\+)\s*["']\/[A-Za-z0-9]/ },
];
// A path under /tmp named as a VALUE is not a mint: a fixture the row refuses, a path in an assertion, an
// argument to a function under test. Only the line that CREATES it counts.
const CREATES = /\b(mktemp|mkdtemp|mkdir|write_file|writeFileSync|append_file|io\.open|:open\(\s*|cp\s|touch\s|open\()/;

// Files that already root a temp family at /tmp and clean up after themselves. Each is named with the
// removal that bounds it: a file that stops removing is a leak, so the removal is checked, not assumed.
// Each of these mints ONE directory (or database) directly under /tmp and removes it on exit (the removal
// is checked below, not assumed), so it leaks nothing - what it does not do is live under the single parent
// scratch dir the runner owns, which is the other half of this round and a change to nine gate rows this
// delivery did not run. They are named here so the next file that does it fails review instead of adding a
// tenth.
const DEFERRED_WHY = 'TMPDIR-ising it is the remaining fix: today it mints under the literal /tmp and removes it on exit';
const DEFERRED = [
  'scripts/test-append-race.sh',
  'scripts/test-behavior.sh',
  'scripts/test-foreground-cancel.sh',
  'scripts/test-health-build-label.sh',
  'scripts/test-run-isolation.sh',
  'scripts/test-serve-concurrency.sh',
  'scripts/test-update.sh',
  'scripts/test-upgrade-idle.sh',
  'scripts/test-upgrade-ui-fonts.sh',
];

function trackedTests() {
  const out = execFileSync('git', ['ls-files', '-z', 'scripts'], { cwd: root, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  return out.split('\0').filter(f => /^scripts\/(?:lib\/)?test-[^/]*\.(?:lua|mjs|cjs|sh|ps1)$/.test(f));
}

const REMOVES = [
  /\brm\s+-[rRf]/, /fs\.rmSync\s*\(/, /fs\.rm\s*\(/, /rmdirSync\s*\(/, /shutil\.rmtree/,
  /Remove-Item/, /trap\s+[^\n]*\brm\b/, /host\.exec\s*\(\s*["'][^"']*rm -rf/,
];

function staticScan() {
  const allowed = new Map(DEFERRED.map(file => [file, true]));
  const seen = new Set();
  let offenders = 0;
  const files = trackedTests();
  for (const file of files) {
    const full = path.join(root, file);
    if (!fs.existsSync(full)) continue;
    const text = fs.readFileSync(full, 'utf8');
    const lines = text.split('\n');
    let hit = null;
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (/^\s*(#|\/\/|--)/.test(line)) continue;              // a comment is prose, not a mint
      const shape = ROOTS_AT_TMP.find(s => s.re.test(line));
      const envAt = line.search(ENV_SOURCE);
      const tmpAt = line.search(TMP_LITERAL);
      // RULE B, and it is the shape the leaf cause takes: a literal '/tmp' PREFERRED over the environment
      // the runner sets (fs.existsSync('/tmp') ? '/tmp' : os.tmpdir()). It reads like a fallback and is a
      // preference - measured on the base commit in three rows, one of which wrote there even when green.
      const prefersLiteral = tmpAt >= 0 && envAt > tmpAt;
      if (!shape && !prefersLiteral) continue;
      if (shape && !CREATES.test(line)) continue;               // named, not made: a fixture or an assertion
      if (envAt >= 0 && envAt < tmpAt) continue;                // the runner's environment is asked FIRST
      // A literal that follows a concatenation is a SUFFIX of a path built from something else
      // (root .. "/tmp/x" is the node's own state directory), never the root of a temp family.
      if (!prefersLiteral && /\.\.\s*$|\+\s*$/.test(line.slice(0, tmpAt))) continue;
      hit = { line: i + 1, shape: shape ? shape.id : 'literal-before-environment', text: line.trim().slice(0, 150) };
      break;
    }
    if (!hit) continue;
    if (allowed.has(file)) {
      seen.add(file);
      if (!REMOVES.some(re => re.test(text))) {
        offenders++;
        fail(`${file}:${hit.line} is listed as cleaning up after itself but no removal is in the file`,
          'a DEFERRED entry without its removal is a leak with a note attached');
      }
      continue;
    }
    offenders++;
    fail(`${file}:${hit.line} roots its scratch at a literal /tmp (${hit.shape})`,
      `${hit.text}\n           take the root from TMPDIR/GATE_ROOT (the runner sets both), remove what you made, or add the\n           file to DEFERRED with the reason`);
  }
  if (!offenders) pass(`no scripts/test-* file roots a temp family at a literal /tmp without the runner's environment (${files.length} files scanned)`);
  for (const file of DEFERRED) if (!seen.has(file)) console.log(`  resolved  ${file} no longer roots a temp family at /tmp - delete its DEFERRED entry`);
}

// The rows half B runs: the ones this change fixed, so a regression fails here.
const CLEANED = ['scripts/test-changeset.lua', 'scripts/test-environment-notes.lua'];

function dynamicScan() {
  const bin = process.env.WA_BIN || process.env.WA_FAST_BIN || '';
  if (!bin || !fs.existsSync(bin)) {
    fail('the rows could not be run, so their cleanup was not judged', 'no wa binary: pass WA_BIN=<wa>');
    return 1;
  }
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-tmp-cleanliness-'));
  try {
    for (const row of CLEANED) {
      const tmp = path.join(work, 'tmp-' + path.basename(row));
      const home = path.join(work, 'home-' + path.basename(row));
      fs.mkdirSync(tmp, { recursive: true });
      fs.mkdirSync(home, { recursive: true });
      const env = {
        PATH: process.env.PATH,
        HOME: home,
        WASM_AGENT_HOME: home,
        WASM_AGENT_LUA_ROOT: root,
        WASM_AGENT_MANAGED: '0',
        WA_SCRIPT: row,
        TMPDIR: tmp,
        GATE_ROOT: work,
        WA_FAST_BIN: bin,
      };
      const r = spawnSync(bin, ['--db', path.join(home, 't.db')], { cwd: root, env, encoding: 'utf8', timeout: 180000 });
      if (r.status !== 0) {
        fail(`${row} did not pass, so its cleanup could not be judged`,
          `exit ${r.status}: ${(r.stderr || r.stdout || '').trim().split('\n').slice(-2).join(' | ').slice(0, 200)}`);
        continue;
      }
      const left = fs.readdirSync(tmp);
      if (left.length) {
        fail(`${row} left ${left.length} entr${left.length === 1 ? 'y' : 'ies'} in the TMPDIR it was given`,
          `${left.slice(0, 5).join(', ')} - a row removes its scratch on exit, pass or fail`);
        continue;
      }
      pass(`${row} removed the scratch it made under the TMPDIR it was given`);
    }
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
  return 0;
}

// The three entry points that must refuse a full machine by name, before they start anything.
//
// EACH ONE IS ALSO GIVEN A SECOND, BROKEN PREREQUISITE, and the assertion is that the floor is what refuses.
// Two reasons, both measured-shaped: it proves the floor comes FIRST (once it refuses, nothing else runs -
// which is the whole claim), and it keeps this test cheap on a tree that has no floor check, because the
// only thing such a tree can do with these commands is refuse the other prerequisite in a second. Without
// it, half C would run a whole health run or a whole gate in the very gate that is running this file.
const FLOOR_WIRED = [
  { name: 'main-health', cmd: ['bash', 'scripts/main-health.sh'], expect: /main-health: refused\(tmp_low\)/,
    broken: { WA_MAIN_HEALTH_REPO: '/nonexistent-repo-for-the-floor-check' },
    because: 'the repo does not exist, so without a floor check this refuses no_repo' },
  { name: 'preflight', cmd: ['bash', 'scripts/preflight.sh', 'demo'], expect: /preflight: refused\(tmp_low\)/,
    broken: { WA_PYTHON: '/nonexistent-python-for-the-floor-check' }, mission: true,
    because: 'the interpreter does not exist, so without a floor check this refuses python_missing' },
  { name: 'fast', cmd: ['bash', 'scripts/fast.sh'], expect: /fast: refused\(tmp_low\)/,
    broken: {}, home: true,
    because: 'the build record below names a key no build reads, so without a floor check this refuses in a second' },
];

function floorScan() {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-tmp-floor-'));
  try {
    fs.mkdirSync(path.join(work, 'missions', 'demo'), { recursive: true });
    for (const entry of FLOOR_WIRED) {
      const env = Object.assign({}, process.env, { WA_TMP_MIN_FREE_MB: '999999999' }, entry.broken);
      if (entry.mission) env.WA_MISSIONS_ROOT = path.join(work, 'missions');
      if (entry.home) {
        // A scratch home whose build record names a key no build reads: the fast path refuses that in a
        // second (measured on the base commit), which is what keeps this half cheap on a tree without a
        // floor check. On a tree WITH one, the floor is asked first and this is never reached.
        env.WASM_AGENT_HOME = path.join(work, 'fast-home');
        fs.mkdirSync(path.join(env.WASM_AGENT_HOME, '.wasm-agent'), { recursive: true });
        fs.writeFileSync(path.join(env.WASM_AGENT_HOME, '.wasm-agent', 'build.env'), 'WA_BUILD_NOT_A_KEY=1\n');
      }
      const r = spawnSync(entry.cmd[0], entry.cmd.slice(1), { cwd: root, env, encoding: 'utf8', timeout: 120000 });
      const out = (r.stdout || '') + (r.stderr || '');
      if (r.status !== 2 || !entry.expect.test(out)) {
        fail(`${entry.name} did not refuse a machine with no room in /tmp by name`,
          `exit ${r.status}, expected 2 and ${entry.expect}: ${out.trim().split('\n').slice(-2).join(' | ').slice(0, 240)}`);
        continue;
      }
      pass(`${entry.name} refuses a machine with no room in /tmp by name (tmp_low), before it starts`);
    }
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
}

// ---------------------------------------------------------------------------------------------------
// D. A SERVER AND A SLEEP DIE WITH THE PROCESS THAT STARTED THEM.
//
// Two leaks measured on this node on 23/11, both from rows that had already passed:
//
//   * `tmux -L wa-run-live-1304985` was alive 41 HOURS after its parent died, holding a session called
//     'live' and a running `wa --db .../wa-run-live-PNgegf/ledger.db`. The parent was killed outright, so
//     the row's `finally` never ran - and there were also 1,340 `wa-*` socket FILES with no server behind
//     them, one per killed row since whenever. D1 keeps every pty row on the one helper that handles both
//     (`scripts/lib/tmux-session.mjs`) and D2 kills one the way the machine did and requires it to be gone;
//   * 108 orphaned `sleep 21600` processes, parent systemd --user, in batches of six - one batch per mission
//     launch. `lua/core/mission.lua` started its timeout watchdog as `( sleep 21600; kill ... ) &`, and
//     `kill $watchdog` kills the subshell, never the sleep inside it, so every launch that ended normally
//     left one behind. D3 RUNS that block out of the shipped file the way the runner does.

// D1: every pty row that starts a tmux server goes through the helper, because the helper is the thing that
// carries the exit handlers and the reclaim. A row that starts its own server is the 41-hour leak again.
function ptyRowsScan() {
  const files = trackedTests().filter(f => /^scripts\/test-.*-pty\.mjs$/.test(f));
  const off = files.filter(file => {
    const text = fs.readFileSync(path.join(root, file), 'utf8');
    if (!/new-session/.test(text)) return false;
    return !/from '\.\/lib\/tmux-session\.mjs'/.test(text);
  });
  for (const file of off) fail(`${file} starts a tmux server without scripts/lib/tmux-session.mjs`,
    'the helper kills the server on every exit path and reclaims one left by a SIGKILLed sibling');
  if (!off.length) pass(`every pty row that starts a tmux server does it through the helper (${files.length} files scanned)`);
}

// D2: the SIGKILL path. A child starts a server through the helper and is killed with SIGKILL - nothing in it
// can run, which is exactly what happened - and the next process that asks for a session must reclaim it.
function tmuxKillProbe() {
  const helper = path.join(root, 'scripts', 'lib', 'tmux-session.mjs');
  if (!fs.existsSync(helper)) { fail('scripts/lib/tmux-session.mjs is absent, so no server is reclaimed', 'unknown is not yes'); return; }
  if (spawnSync('tmux', ['-V'], { encoding: 'utf8' }).status !== 0) {
    pass('tmux is not installed here, so no tmux server can leak on this machine');
    return;
  }
  // THE CHILD NAMES ITS SOCKET IN A FILE, not on stdout: this process waits synchronously (the leak it is
  // measuring is worth a 20 s bound), and a synchronous loop never turns the event loop that would deliver a
  // stdout chunk - measured on the first run of this probe: 'the probe child never named its tmux socket'.
  const named = path.join(os.tmpdir(), 'wa-sigkill-probe-' + process.pid + '.name');
  try { fs.rmSync(named, { force: true }); } catch {}
  const childCode = [
    "import(" + JSON.stringify(helper) + ").then(({tmuxSession}) => {",
    "  const {SOCKET, tmux} = tmuxSession('wa-sigkill-probe');",
    "  tmux(['new-session', '-d', '-s', 'probe', 'sleep 60']);",
    "  require('node:fs').writeFileSync(" + JSON.stringify(named) + ", SOCKET);",
    '  setInterval(() => {}, 1000);',
    '});',
  ].join('\n');
  const child = spawn(process.execPath, ['-e', childCode], { stdio: 'ignore' });
  const deadline = Date.now() + 20000;
  let socket = '';
  while (Date.now() < deadline) {
    try { socket = fs.readFileSync(named, 'utf8').trim(); } catch {}
    if (socket) break;
    spawnSync('sleep', ['0.1']);
  }
  const name = socket;
  if (!name) {
    child.kill('SIGKILL');
    fail('the probe child never named its tmux socket, so the kill path was not measured', 'no socket name on stdout');
    return;
  }
  child.kill('SIGKILL');
  spawnSync('sleep', ['0.5']);
  const dir = path.join(process.env.TMUX_TMPDIR || '/tmp', 'tmux-' + String(os.userInfo().uid));
  const left = fs.existsSync(path.join(dir, name));
  if (!left) {
    fail(`the SIGKILLed child left no socket (${name}), so the reclaim was not measured`,
      'the probe proves nothing if the leak it kills cannot be made');
    return;
  }
  // THE SHIPPED RECLAIM, run in a child process: this file waits synchronously, and the rule being judged is
  // scripts/lib/tmux-session.mjs's, not a copy of it.
  const count = path.join(os.tmpdir(), 'wa-sigkill-probe-' + process.pid + '.count');
  try { fs.rmSync(count, { force: true }); } catch {}
  spawnSync(process.execPath, ['-e', [
    "import(" + JSON.stringify(helper) + ").then(m => {",
    "  require('node:fs').writeFileSync(" + JSON.stringify(count) + ", String(m.reclaimStaleServers().length));",
    '});',
  ].join('\n')], { encoding: 'utf8', timeout: 60000 });
  let reclaimed = 0;
  try { reclaimed = Number(fs.readFileSync(count, 'utf8')); } catch {}
  if (fs.existsSync(path.join(dir, name))) {
    fail(`${name} survived a SIGKILLed owner and the reclaim did not remove it`,
      'this is the 41-hour server: tmux-session.mjs reclaimStaleServers() must kill it');
    return;
  }
  pass(`a tmux server whose owner was SIGKILLed (${name}) is reclaimed by the next session (${reclaimed} socket(s) removed)`);
}

// D3: the mission runner's timeout watchdog, run out of the shipped file. The runner kills the watchdog on its
// normal path; what must not survive that kill is a sleep the length of the deadline.
function watchdogProbe() {
  const source = fs.readFileSync(path.join(root, 'lua', 'core', 'mission.lua'), 'utf8');
  const at = source.indexOf('TIMEOUT: signals the CLI pid');
  const endMark = '>/dev/null 2>&1 &';
  const end = source.indexOf(endMark, at);
  // THE BLOCK STARTS AT THE LINE THAT OPENS IT, not at the first '(' after the comment: the comment above it
  // quotes `$(bash run.sh)`, so a search for '(' found that one - measured: the probe then ran a fragment of
  // prose and reported a pass it had not earned, on the base tree where the leak is certain.
  const opened = Math.max(source.lastIndexOf('\n( ', end), source.lastIndexOf('\n  ( ', end));
  if (at < 0 || end < 0 || opened < 0) {
    fail('the timeout watchdog could not be found in lua/core/mission.lua', 'the shape this check knows is gone');
    return;
  }
  const block = source.slice(opened + 1, end + endMark.length);
  // THE LEAK IS JUDGED INSIDE THE PROBE'S OWN PROCESS GROUP (26/11, main-health on e64ab009).
  //
  // MEASURED on this node, reproducing exactly the red main-health reported: the probe compared a MACHINE-WIDE set
  // of long sleeps before and after its seven-second window, so any stranger that started a `sleep 1800` inside that
  // window was reported as "the mission runner's watchdog left 1 long sleep(s) behind" - which is what happened here
  // (pid 4167578, a `setsid sleep 1800` started three seconds into the window, in another session).
  // `lua/core/mission.lua` has counted its deadline in 5-second steps since 4098c6ca, which is in origin/main before
  // e64ab009, so the code was already right and the MEASUREMENT was not: a busy node fails a correct row.
  //
  // A detached `bash` is its own process-group leader and every process the probe starts inherits that group, so a
  // sleep the watchdog really left behind is in `probe.pid`'s group and a stranger's is not. The threshold is
  // unchanged (ten minutes or more), and the witness below keeps the detector able to fail.
  const script = [
    'cli=$$',
    'wa_deadline=${MISSION_TIMEOUT_SECONDS:-21600}',
    block,
    'watchdog=$!',
    'sleep 1',
    'kill "$watchdog" 2>/dev/null',   // what the runner does when the CLI exits normally
    // SIX SECONDS, not two: the watchdog's own step is five seconds, so a check that killed it one second
    // early and then looked immediately would report the step as its own leftover - measured on this file's
    // first run, where the node refused the call for leaving a background descendant.
    'sleep 6',
  ].join('\n');
  const probe = spawnSync('bash', ['-c', script], { encoding: 'utf8', timeout: 60000, detached: true });
  const leaked = [...longSleepsInGroup(probe.pid || 0)];
  if (leaked.length) {
    fail(`the mission runner's watchdog left ${leaked.length} long sleep(s) behind on its normal exit`,
      'pids ' + leaked.join(', ') + ' - kill $watchdog ends the subshell, never the sleep inside it: count the deadline in short steps (lua/core/mission.lua)');
    for (const pid of leaked) { try { process.kill(pid, 'SIGKILL'); } catch {} }
    return;
  }
  pass('the mission runner leaves no long sleep behind when its watchdog is killed the way the runner kills it');
}

// Every sleep of TEN MINUTES OR MORE in ONE PROCESS GROUP, by pid: a deadline that outlives its process would be a
// sleep this long, a fixture's own short sleep is not a leak, and a sleep started by some other program on this
// machine is not this row's business (26/11: the machine-wide version of this function reported a stranger's
// `setsid sleep 1800` as the mission runner's leftover).
function longSleepsInGroup(pgid) {
  const pids = new Set();
  if (!pgid) return pids;
  const ps = spawnSync('ps', ['-eo', 'pid=,pgid=,args='], { encoding: 'utf8' });
  for (const line of String(ps.stdout || '').split('\n')) {
    const match = /^\s*(\d+)\s+(\d+)\s+sleep\s+(\d+)\s*$/.exec(line);
    if (!match) continue;
    if (Number(match[2]) !== Number(pgid)) continue;
    if (Number(match[3]) >= 600) pids.add(Number(match[1]));
  }
  return pids;
}

// THE DETECTOR CAN STILL FAIL (rule: a check that cannot fail catches nothing). A group of our own that really
// does hold a long sleep must be reported by the same function the watchdog probe uses, or the green above would
// only mean the probe stopped looking.
function longSleepWitness() {
  const witness = spawnSync('bash', ['-c', '( sleep 1800 ) & sleep 0.3'], { encoding: 'utf8', timeout: 20000, detached: true });
  const found = longSleepsInGroup(witness.pid || 0);
  for (const pid of found) { try { process.kill(pid, 'SIGKILL'); } catch {} }
  if (found.size === 0) {
    fail('the long-sleep detector found nothing in a group it had just started a 30-minute sleep in',
      'without this, "the watchdog leaves no long sleep" would pass for a probe that stopped looking');
    return;
  }
  pass(`the leak detector still finds a long sleep in its own process group (${found.size} found, killed)`);
}

// A ROW MAY NOT DELETE THE SCRATCH ROOT THE RUNNER GAVE IT (measured 02/12, mission three-flakies-at-the-source).
//
// THE SHAPE, in eight rows of this tree:
//   SCRATCH="${WA_TEST_ROOT:-$(dirname "$ROOT")/.wa-test-x-$$}"
//   rm -rf "$SCRATCH"
// The value IS the root when the runner sets one (scripts/fast.sh exports WA_TEST_ROOT=<run>/rows for every row of
// the run), so that removal took every sibling row's scratch with it - and it never shows in the victim's own line.
// Three rows were "flaky, not charged" in proof after proof for it alone: nodes-probe-real answered
// "lua/core/memory.lua:440: disk I/O error" from a ledger whose directory was gone, nodes-probe-not-attached lost
// its stub between cp and node, mission-amend answered ENOENT from mkdtemp on the root itself. The runner now hands
// every row a root of its own (scripts/fast.sh check_now, scripts/lib/fast-row-exec.sh lua_run), and this half keeps
// a NEW row from being the next offender: a row takes a directory of its own under the root
// (scripts/lib/scratch-home.sh, wa_test_workdir) and deletes only that.
// THE VARIABLE A ROW TAKES THE SCRATCH ROOT ITSELF FROM, in each language a row of this tree is written in, or null
// when the row builds a directory UNDER the root (a subpath is its own and safe to remove). The planner's condition
// (amendment 2026-12-02T14:55:12Z) is "ANY row that rm -rf's a variable defaulting to WA_TEST_ROOT (or GATE_ROOT/
// TMPDIR/FAST_WORK)", so all three shapes are read:
//   shell  SCRATCH="${WA_TEST_ROOT:-$(dirname "$ROOT")/.wa-test-x-$$}"    SCRATCH="$WA_TEST_ROOT"
//   node   const SCRATCH = process.env.WA_TEST_ROOT || path.join(root, '.wa-test-x');
//   lua    local scratch = os.getenv('WA_TEST_ROOT') or (root .. '/.wa-test-x')
const ROOT_VARS = /^(WA_TEST_ROOT|GATE_ROOT|TMPDIR|FAST_WORK)$/;
const LANGS = ['sh', 'mjs', 'cjs', 'lua'];

function assignedFromRoot(line) {
  // shell: NAME="${VAR...}" or NAME="$VAR", and nothing after the expansion but the closing quote.
  const m = /^\s*([A-Za-z_][A-Za-z0-9_]*)=["']?(.*)$/.exec(line);
  if (m) {
    const name = m[1];
    const rhs = m[2];
    if (rhs[0] === '$') {
      let varName;
      let used;
      if (rhs[1] === '{') {
        let depth = 0;
        let j = 1;
        for (; j < rhs.length; j += 1) {
          if (rhs[j] === '{' && rhs[j - 1] === '$') depth += 1;
          else if (rhs[j] === '}') { depth -= 1; if (depth === 0) break; }
        }
        if (depth !== 0) return null;
        varName = (/^\$\{([A-Za-z_][A-Za-z0-9_]*)/.exec(rhs) || [])[1];
        used = j + 1;
      } else {
        varName = (/^\$([A-Za-z_][A-Za-z0-9_]*)/.exec(rhs) || [])[1];
        if (!varName) return null;
        used = 1 + varName.length;
      }
      if (!ROOT_VARS.test(varName || '')) return null;
      if (!/^["']?\s*(?:#.*)?$/.test(rhs.slice(used))) return null;
      return { name, from: varName, lang: 'sh' };
    }
  }
  // node: const NAME = process.env.VAR ... , unless a path is built on it (process.env.VAR + '/sub').
  const js = /^\s*(?:const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*process\.env\.([A-Za-z_][A-Za-z0-9_]*)/.exec(line);
  if (js && ROOT_VARS.test(js[2])) {
    const rest = line.slice(js.index + js[0].length);
    if (/^\s*(?:\+|\.\.)/.test(rest)) return null;
    return { name: js[1], from: js[2], lang: 'mjs' };
  }
  // lua: local NAME = os.getenv('VAR') ... , same rule about a path built on it.
  const lua = /^\s*local\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*os\.getenv\(\s*["']([A-Za-z_][A-Za-z0-9_]*)["']\s*\)/.exec(line);
  if (lua && ROOT_VARS.test(lua[2])) {
    const rest = line.slice(lua.index + lua[0].length);
    if (/^\s*(?:\+|\.\.)/.test(rest)) return null;
    return { name: lua[1], from: lua[2], lang: 'lua' };
  }
  return null;
}

// WHAT A LINE REMOVES, as the variable it names: `rm -rf "$X"` / `rm -rf "${X}"` / `rm -rf $X` / `fs.rmSync(X, ...)`
// / `os.execute("rm -rf " .. X)` / `exec('rm -rf ' + X)` / `` `rm -rf ${X}` `` -> 'X'. Anything that is not one whole
// variable - `rm -rf "$X/sub"`, `rm -f "$X/pid"`, `rm -rf "$X"/sub` - answers null: those are a row's own directory
// or file, and this half is about the root. Parsed rather than pattern-matched per name, so the rule reads the same
// for every language and there is one place to check.
function removalTarget(line) {
  if (!/\brm\b|rmSync|rmdirSync|unlinkSync/.test(line)) return null;
  const node = /\b(?:rmSync|rmdirSync|unlinkSync)\s*\(\s*([A-Za-z_$][A-Za-z0-9_$]*)\s*[,)]/.exec(line);
  if (node) return node[1];
  const call = /\brm\s+(?:-[A-Za-z]+\s+)+(.+)$/.exec(line);
  if (!call) return null;
  let arg = call[1].trim();
  arg = arg.split(/;|\s(?:2>|>|\|)/)[0].trim();
  // the call's own closing bracket and quote: os.execute("rm -rf " .. scratch)  /  exec('rm -rf ' + x')
  arg = arg.replace(/[)\]}"']+$/, '').replace(/`+$/, '').trim();
  // a command string with the variable built on it: 'rm -rf ' .. X   'rm -rf ' + X   `rm -rf ${X}`
  const built = /^["'`].*?(?:\+|\+\+|\.\.)\s*([A-Za-z_$][A-Za-z0-9_$]*)\s*$/.exec(arg);
  if (built) return built[1];
  const template = /^`.*\$\{([A-Za-z_$][A-Za-z0-9_$]*)\}.*`\s*$/.exec(arg);
  if (template) return template[1];
  // one shell word naming the variable itself
  arg = arg.replace(/^["']/, '').replace(/["']$/, '');
  arg = arg.replace(/^\$\{?/, '').replace(/\}?$/, '');
  return /^[A-Za-z_$][A-Za-z0-9_$]*$/.test(arg) ? arg : null;
}

// The offenders in one list of files: [{file, line, name, from, at, text}]. A function rather than a loop inside the
// scan, so the witness below runs the SAME rule over rows it plants.
function rootDeletionOffenders(files, base) {
  const found = [];
  for (const file of files) {
    const full = path.join(base, file);
    if (!fs.existsSync(full)) continue;
    const lines = fs.readFileSync(full, 'utf8').split('\n');
    const roots = new Map();
    lines.forEach((line, index) => {
      if (/^\s*(#|\/\/|--)/.test(line)) return;
      const hit = assignedFromRoot(line);
      if (hit) { roots.set(hit.name, { line: index + 1, from: hit.from, lang: hit.lang }); return; }
      const target = removalTarget(line);
      if (!target || !roots.has(target)) return;
      const where = roots.get(target);
      found.push({ file, line: index + 1, name: target, from: where.from, at: where.line, lang: where.lang, text: line.trim() });
    });
  }
  return found;
}

function rootDeletionScan() {
  const files = trackedTests();
  const offenders = rootDeletionOffenders(files, root);
  for (const o of offenders) {
    fail(`${o.file}:${o.line} deletes ${o.name}, which is the scratch root the runner gave it (${o.from}, line ${o.at})`,
      `${o.text.slice(0, 140)}\n           that root is ONE directory shared by every row of the run (scripts/fast.sh exports WA_TEST_ROOT=<run>/rows),\n           so removing it removes every sibling row's scratch: take a directory of your own under it -\n           SCRATCH="$(wa_test_workdir "$WA_TEST_ROOT" <name>)" (scripts/lib/scratch-home.sh)`);
  }
  if (!offenders.length) {
    const by = {};
    for (const f of files) { const ext = (f.match(/\.([A-Za-z0-9]+)$/) || [])[1] || '?'; by[ext] = (by[ext] || 0) + 1; }
    const unseen = LANGS.filter(ext => !by[ext]);
    if (unseen.length) {
      fail(`the scan read no ${unseen.join('/')} row, so the rule was not asked about it`,
        `scripts/test-* of ${Object.keys(by).sort().join(', ')} were read: a language missing here is a hole, not a pass`);
      return;
    }
    const counted = Object.keys(by).sort().map(ext => `${by[ext]} .${ext}`).join(', ');
    pass(`no scripts/test-* file deletes the scratch root the runner gave it (${files.length} files: ${counted})`);
  }
}

// THE RULE CAN STILL FAIL, AND IT IS NOT A BLANKET BAN. Planner amendment 2026-12-02T14:55:12Z: "add one fixture: a
// NEW row file not among the eight, with that pattern, is red". Four rows are planted that exist nowhere in this
// tree - one per language, plus a control that takes a directory of its own under the root - and each answer is
// required: the three shapes must be named at their line, and the control must pass. Without that, the half above
// would only mean the scan stopped looking.
function rootDeletionWitness() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-rootdeletion-witness-'));
  fs.mkdirSync(path.join(dir, 'scripts'), { recursive: true });
  const planted = [
    ['scripts/test-planted-sh.sh', [
      '#!/usr/bin/env bash',
      'SCRATCH="${WA_TEST_ROOT:-$(dirname "$ROOT")/.wa-test-planted-$$}"',
      'rm -rf "$SCRATCH"',
      'mkdir -p "$SCRATCH/home"',
    ]],
    ['scripts/test-planted-node.mjs', [
      'const SCRATCH = process.env.WA_TEST_ROOT || path.join(os.tmpdir(), "wa-planted");',
      'fs.rmSync(SCRATCH, { recursive: true, force: true });',
    ]],
    ['scripts/test-planted-lua.lua', [
      'local scratch = os.getenv("WA_TEST_ROOT") or (root .. "/wa-planted")',
      'os.execute("rm -rf " .. scratch)',
    ]],
    ['scripts/test-planted-control.sh', [
      '#!/usr/bin/env bash',
      'SCRATCH="${WA_TEST_ROOT:-$(dirname "$ROOT")}/.wa-test-planted-$$"',
      'rm -rf "$SCRATCH"',
    ]],
  ];
  try {
    for (const [file, body] of planted) fs.writeFileSync(path.join(dir, file), body.join('\n') + '\n');
    const found = rootDeletionOffenders(planted.map(([file]) => file), dir);
    const named = new Set(found.map(o => o.file));
    const must = ['scripts/test-planted-sh.sh', 'scripts/test-planted-node.mjs', 'scripts/test-planted-lua.lua'];
    const missing = must.filter(f => !named.has(f));
    if (missing.length) {
      fail('the root-deletion rule does not catch a row it was just handed',
        `${missing.join(', ')} were planted with the shape and not named - a rule that cannot fail catches nothing`);
      return;
    }
    if (named.has('scripts/test-planted-control.sh')) {
      fail('the root-deletion rule flags a row that takes a directory of its own under the root',
        'the control row removes ${WA_TEST_ROOT}/.wa-test-planted-$$, which is its own directory: the rule is about the root, not about rm -rf');
      return;
    }
    pass(`the root-deletion rule names a planted row in each language (${found.map(o => o.file.replace(/^scripts\//, '') + ':' + o.line).join(', ')}) and leaves a row that takes its own directory under the root alone`);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

console.log('test-tmp-cleanliness: a row cleans up after itself, never mints under a literal /tmp, and the suite refuses a full machine');
staticScan();
rootDeletionScan();
rootDeletionWitness();
dynamicScan();
floorScan();
ptyRowsScan();
tmuxKillProbe();
watchdogProbe();
longSleepWitness();
for (const c of checks) console.log(`  ${c.ok ? 'ok  ' : 'FAIL'} - ${c.label}`);
const failedRows = checks.filter(c => !c.ok).length;
console.log(`test-tmp-cleanliness: ${failedRows ? 'FAIL' : 'PASS'} (${checks.length} checks${failedRows ? ', ' + failedRows + ' failed' : ''})`);
process.exitCode = failedRows ? 1 : 0;
