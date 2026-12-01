#!/usr/bin/env node
// The landing queue's own evidence (scripts/landing-queue.mjs). Five behaviours, each measured on a
// real repository with a real bare remote and real processes - no mocks of the thing under test:
//
//   1. two concurrent landers serialize on one canonical checkout, and the waiting one is told its
//      position and the holder;
//   2. a holder that is killed is reclaimed with a logged reason (never silently, never by a timeout);
//   3. an upstream move is classified: a docs-only move skips the branch's retest, a Lua/Rust move
//      forces it, and the proof that decides is keyed by the tree's test inputs;
//   4. a dirty canonical checkout with no lease is refused, naming the files;
//   5. the owner is a harness session id, proven against the node's ledger, never a directory name.
//
// Plus the two drift guards: the compiled-inputs classifier agrees with scripts/lib/node-binaries.sh
// (the authority), and CHECK_INPUTS covers every document the fast path's checks actually read.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import {spawn, spawnSync} from 'node:child_process';
import {DatabaseSync} from 'node:sqlite';
import {fileURLToPath} from 'node:url';
import {compiledInput, treeDigest, CHECK_INPUTS, testRelevant} from './lib/landing-queue.mjs';
import {DEPLOY_WORKSPACES} from './lib/deploy-gate.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const CLI = path.join(REPO, 'scripts', 'landing-queue.mjs');

// THE ROW JUDGES THE LANE FROM OUTSIDE A SESSION (Fable 26/11): `land` refuses a process that runs under a `wa` CLI -
// that is the guard - and this row's parent IS one when it is started from a chat (a person's run, an agent's run, the
// runner when the orchestrator drives it). The gate starts it from plain bash and never reaches this branch. From a
// session the row detaches ONCE with `setsid`, so the same file judges the same thing in both places instead of
// skipping its own subject; both halves say which shape ran.
function underWaCli() {
  let pid = process.pid;
  for (let hops = 0; hops < 40 && pid > 1; hops++) {
    let status;
    try { status = fs.readFileSync(`/proc/${pid}/stat`, 'utf8'); } catch { return null; }
    const ppid = Number(status.slice(status.lastIndexOf(')') + 2).split(' ')[1]);
    if (!Number.isFinite(ppid) || ppid <= 1) return null;
    let cmdline = '';
    try { cmdline = fs.readFileSync(`/proc/${ppid}/cmdline`, 'utf8').split('\0').filter(Boolean).join(' '); } catch { return null; }
    const argv = cmdline.split(' ').filter(Boolean);
    const base = path.basename(argv[0] || '');
    if (base === 'wa' || base === 'wa.exe') {
      const subcommand = argv.slice(1).find(arg => !arg.startsWith('-')) || '';
      return subcommand === 'serve' ? null : `wa ${subcommand}`.trim();
    }
    pid = ppid;
  }
  return null;
}
if (!process.env.WA_LANE_TEST_DETACHED) {
  const ancestor = underWaCli();
  if (ancestor) {
    console.log(`landing queue: this run is under ${ancestor}, and a land refuses that; detaching once so the lane cases judge a real lane`);
    const detached = spawnSync('setsid', ['--fork', process.execPath, fileURLToPath(import.meta.url), ...process.argv.slice(2)],
      {stdio: 'inherit', env: {...process.env, WA_LANE_TEST_DETACHED: '1'}});
    process.exit(detached.status === null ? 1 : detached.status);
  }
}
const SESSION = '11111111-2222-3333-4444-555555555555';
const OTHER = '22222222-3333-4444-5555-666666666666';
const WORK = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-landing-queue-'));
const ORIGIN = path.join(WORK, 'origin.git');
const CANONICAL = path.join(WORK, 'canonical');
const SIDE = path.join(WORK, 'side');
const LEDGER = path.join(WORK, 'ledger.db');
// WA_LANDING_FIXTURE: these fixtures name their own stub check command on `land`, which a real ship may not
// (scripts/landing-queue.mjs, ship_checks_fixed).
// The bound is judged strictly in the fixture (a loaded test machine must not stretch it) unless a case says otherwise.
const ENV = {...process.env, WA_LANDING_QUEUE_LEDGER: LEDGER, WA_LANDING_FIXTURE: '1', WA_LANDING_OVERRUN_LOAD: '100000'};
delete ENV.WASM_AGENT_SESSION_ID;
delete ENV.WA_SESSION_ID;
delete ENV.WA_LANDING_QUEUE_DIR;

// THE FIXTURE IS THE LANE (Fable 26/11): `land` now needs the lane token, so this row's home holds one - what a real
// lane's home holds - instead of the runner's own ~/.wasm-agent. The worker cases below take it away or override it,
// which is the whole point: the same binary, the same fixture, and only the caller changes.
const HOME_DIR = path.join(WORK, 'home');
const LANE_TOKEN = path.join(HOME_DIR, '.wasm-agent', 'lane', 'land.token');
ENV.WASM_AGENT_HOME = HOME_DIR;
fs.mkdirSync(path.dirname(LANE_TOKEN), {recursive: true});
fs.writeFileSync(LANE_TOKEN, crypto.randomBytes(32).toString('base64'));
fs.chmodSync(LANE_TOKEN, 0o600);

let passed = 0;
const started = Date.now();
function check(name, condition, detail = '') {
  if (!condition) {
    console.error(`FAIL ${name}${detail ? `: ${detail}` : ''}`);
    process.exitCode = 1;
    throw new Error(`check failed: ${name}`);
  }
  passed += 1;
  console.log(`ok - ${name}`);
}
const git = (cwd, ...args) => {
  const result = spawnSync('git', ['-C', cwd, ...args], {encoding: 'utf8'});
  if (result.status !== 0) throw new Error(`git ${args.join(' ')} in ${cwd}: ${result.stderr || result.stdout}`);
  return String(result.stdout || '');
};
const q = (args, options = {}) => spawnSync(process.execPath, [CLI, ...args, '--repo', CANONICAL], {
  encoding: 'utf8', env: {...ENV, ...(options.env || {})}, timeout: 120000,
});
const qJson = args => {
  const result = q([...args, '--json']);
  if (result.status !== 0) throw new Error(`landing-queue ${args.join(' ')} failed: ${result.stderr}`);
  return JSON.parse(result.stdout);
};
const rowIdOf = text => {
  const match = /#(\d+)/.exec(text || '');
  if (!match) throw new Error(`no row id in: ${text}`);
  return Number(match[1]);
};

// A lander in another PROCESS, which is the only way to test a lease: it must outlive this script's
// own call. Output is captured line by line so a test can wait for a specific claim.
function lander(args, extraEnv = {}) {
  const child = spawn(process.execPath, [CLI, ...args, '--repo', CANONICAL], {env: {...ENV, ...extraEnv}});
  child.out = '';
  child.stdout.on('data', chunk => { child.out += String(chunk); });
  child.stderr.on('data', chunk => { child.out += String(chunk); });
  child.ended = new Promise(resolve => child.on('close', code => { child.code = code; resolve(code); }));
  return child;
}
async function waitFor(child, pattern, label, timeout = 30000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (pattern.test(child.out)) return child.out;
    if (child.exitCode !== null && child.exitCode !== undefined) break;
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  if (pattern.test(child.out)) return child.out;
  throw new Error(`timed out waiting for ${label}; output was:\n${child.out}`);
}
const release = id => {
  const result = q(['release', '--id', String(id), '--owner', SESSION, '--evidence', 'fixture released its claim']);
  if (result.status !== 0) throw new Error(`release #${id} failed: ${result.stderr}`);
  return result;
};

// ---- the fixture --------------------------------------------------------------------------------
function fixture() {
  fs.mkdirSync(WORK, {recursive: true});
  spawnSync('git', ['init', '-q', '--bare', ORIGIN]);
  fs.mkdirSync(CANONICAL, {recursive: true});
  git(CANONICAL, 'init', '-q', '-b', 'main');
  git(CANONICAL, 'config', 'user.name', 'Magaav');
  git(CANONICAL, 'config', 'user.email', '73175452+Magaav@users.noreply.github.com');
  git(CANONICAL, 'config', 'core.autocrlf', 'false');
  for (const dir of ['lua/core', 'docs', 'scripts', 'rust/wa-host/src']) fs.mkdirSync(path.join(CANONICAL, dir), {recursive: true});
  fs.writeFileSync(path.join(CANONICAL, 'lua/core/x.lua'), 'return 1\n');
  fs.writeFileSync(path.join(CANONICAL, 'docs/a.md'), '# a\n');
  fs.writeFileSync(path.join(CANONICAL, 'scripts/foo.sh'), 'echo hi\n');
  fs.writeFileSync(path.join(CANONICAL, 'rust/wa-host/src/lib.rs'), 'pub fn nothing() {}\n');
  // The release step a landing runs (docs/COMPONENTS.md "How a landed commit gets its binary"): a stub,
  // so this test measures THAT the landing calls the publisher with the right arguments and records its
  // answer, without a compiler or a network. WA_TEST_PUBLISH_FAIL makes it fail on purpose.
  fs.writeFileSync(path.join(CANONICAL, 'scripts/publish-node-binaries.sh'), [
    '#!/usr/bin/env bash',
    `printf '%s\\n' "$*" >> "${WORK}/publisher-args"`,
    // Where it ran, and whether the queue was already free (the publish runs beside the train, 30/11).
    `printf '%s\\n' "$PWD" >> "${WORK}/publisher-cwd"`,
    'if [ "${WA_TEST_PUBLISH_FAIL:-}" = 1 ]; then echo "publish-node-binaries: publish_tool_missing: gh is not on PATH" >&2; exit 2; fi',
    // Answer for exactly the targets it was given, the way the real publisher's --ensure does, so a queue
    // that names one target and a queue that names both are told apart by this fixture.
    'targets=""; commit=""',
    'while [ "$#" -gt 0 ]; do case "$1" in --target) targets="$targets $2"; shift 2 ;; --commit) commit="$2"; shift 2 ;; *) shift ;; esac; done',
    'echo "publish-node-binaries: covered: node-fixture covers the compiled inputs of $commit for ${targets# } (source_commit fixture); nothing to build or publish"',
    'echo "publish-node-binaries ok: node-fixture"',
    '',
  ].join('\n'));
  // The component-pin gate a landing runs before it merges (added 27/11): the queue executes it FROM THE FIXTURE
  // TREE, and the fixture predates it, so the call exited 127 and EVERY landing of a Lua move was refused
  // component_not_reproducible (measured 28/11) - a green row turned red by a product rule it never heard of.
  // This row judges the lane (locking, retest, deploy gate), not component pins, so the fixture answers the way a
  // tree with nothing pinned would: no pinned component moved.
  fs.writeFileSync(path.join(CANONICAL, "scripts/landing-component-gate.sh"),
    "#!/usr/bin/env bash\necho \"landing-component-gate: no pinned component alive in this fixture\"\nexit 0\n");
  fs.chmodSync(path.join(CANONICAL, "scripts/landing-component-gate.sh"), 0o755);
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', 'base');
  git(CANONICAL, 'remote', 'add', 'origin', ORIGIN);
  git(CANONICAL, 'push', '-q', 'origin', 'main');
  git(ORIGIN, 'symbolic-ref', 'HEAD', 'refs/heads/main');
  spawnSync('git', ['clone', '-q', ORIGIN, SIDE]);
  git(SIDE, 'config', 'user.name', 'Magaav');
  git(SIDE, 'config', 'user.email', '73175452+Magaav@users.noreply.github.com');
  // The ledger is the node's own database shape: resolveOwner reads `sessions`, nothing else.
  const db = new DatabaseSync(LEDGER);
  db.exec('CREATE TABLE sessions(id TEXT PRIMARY KEY, started_at REAL, ended_at REAL, updated_at REAL);');
  const now = Math.floor(Date.now() / 1000);
  db.prepare('INSERT INTO sessions VALUES(?,?,?,?)').run(SESSION, now - 60, null, now);
  db.close();
}
// A branch of the canonical repository: committed, then back to a clean main.
function branch(name, file, content) {
  git(CANONICAL, 'checkout', '-q', '-b', name, 'main');
  fs.mkdirSync(path.dirname(path.join(CANONICAL, file)), {recursive: true});
  fs.writeFileSync(path.join(CANONICAL, file), content);
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', `${name}: ${file}`);
  git(CANONICAL, 'checkout', '-q', 'main');
}
// Another lander's move of main, from a different checkout: the case the queue exists for.
function upstreamMove(file, content, message) {
  fs.mkdirSync(path.dirname(path.join(SIDE, file)), {recursive: true});
  fs.writeFileSync(path.join(SIDE, file), content);
  git(SIDE, 'add', '-A');
  git(SIDE, 'commit', '-q', '-m', message);
  git(SIDE, 'push', '-q', 'origin', 'main');
  git(CANONICAL, 'fetch', '-q', 'origin');
}

// ---- 1. two concurrent landers serialize; the waiter is told its position ------------------------
async function serialization() {
  const first = lander(['acquire', '--branch', 'change/serial-one', '--owner', SESSION, '--wait-seconds', '60']);
  const firstOut = await waitFor(first, /GRANTED/, 'the first lander to be granted');
  const firstId = rowIdOf(firstOut);
  check('a lander is granted the canonical checkout', /GRANTED/.test(firstOut), firstOut);

  const second = lander(['acquire', '--branch', 'change/serial-two', '--owner', SESSION, '--wait-timeout', '60']);
  const position = await waitFor(second, /waiting: position 1 of 2/, 'the second lander to report its position');
  check('the second lander reports its position and the holder',
    /position 1 of 2/.test(position) && /holder #\d+/.test(position), position);
  check('the second lander names the current holder\'s branch', /change\/serial-one/.test(position), position);

  const state = qJson(['status']);
  check('status names the holder', state.holder && state.holder.branch === 'change/serial-one', JSON.stringify(state.holder));
  check('status reports the waiting lander at position 1',
    state.waiting.length === 1 && state.waiting[0].position === 1 && state.waiting[0].branch === 'change/serial-two',
    JSON.stringify(state.waiting));
  check('the second lander has not been granted while the first holds', !/GRANTED/.test(second.out), second.out);

  release(firstId);
  const granted = await waitFor(second, /GRANTED/, 'the lease to be handed over in order');
  check('the lease is handed to the waiting lander in order', /change\/serial-two/.test(granted), granted);
  check('the handover names the wait', /after waiting \d+s/.test(granted), granted);
  const secondId = rowIdOf(granted);
  release(secondId);
  await second.ended;
  await first.ended;
  check('both landers ended cleanly', first.code === 0 && second.code === 0, `first=${first.code} second=${second.code}`);
}

// ---- 2. a dead holder is reclaimed, with a logged reason ----------------------------------------
async function deadHolder() {
  const doomed = lander(['acquire', '--branch', 'change/doomed', '--owner', SESSION, '--wait-seconds', '120']);
  const out = await waitFor(doomed, /GRANTED/, 'the doomed holder to be granted');
  const id = rowIdOf(out);
  doomed.kill('SIGKILL');
  await doomed.ended;
  const state = qJson(['status']);
  const reclaimed = state.reclaimed.find(entry => entry.id === id);
  check('a killed holder is reclaimed rather than blocking the queue', Boolean(reclaimed), JSON.stringify(state.reclaimed));
  check('the reclaim names the pid, the dead process and the free lease',
    /reclaimed after \d+s/.test(reclaimed.reason) && /pid \d+ is gone/.test(reclaimed.reason) && /lease .* not held/.test(reclaimed.reason),
    reclaimed.reason);
  const history = q(['history', '--limit', '20']);
  check('the reclaim is in the durable log, not only in the answer',
    /#\d+ reclaimed: reclaimed after \d+s: holder pid \d+ is gone, lease .* not held/.test(history.stdout), history.stdout);
  const holder = qJson(['status']).holder;
  check('the queue is free again after the reclaim', holder === null, JSON.stringify(holder));
}

// ---- 3. the upstream delta decides what is retested ---------------------------------------------
async function deltaClassification() {
  branch('change/proven', 'lua/core/z.lua', 'return 7\n');
  const record = q(['record', '--tree', 'change/proven', '--owner', SESSION, '--command', 'fixture focused checks']);
  check('a producer can record what its checks proved, keyed by the tree', record.status === 0, record.stderr);
  const proof = JSON.parse(q(['record', '--tree', 'change/proven', '--owner', SESSION, '--json']).stdout);
  check('the proof is a digest over the tree\'s test inputs', /^[0-9a-f]{64}$/.test(proof.digest) && proof.inputs > 0, JSON.stringify(proof));

  // Hold the lease so the branch has to WAIT while main moves: the measured situation.
  const holder = lander(['acquire', '--branch', 'change/holder', '--owner', SESSION, '--wait-seconds', '60']);
  const holderId = rowIdOf(await waitFor(holder, /GRANTED/, 'the fixture holder'));
  const landerProcess = lander(['land', '--branch', 'change/proven', '--owner', SESSION, '--dry-run']);
  await waitFor(landerProcess, /waiting: position 1 of 2/, 'the branch to queue behind the holder');

  upstreamMove('docs/extra.md', '# extra\n', 'docs: an extra page');
  release(holderId);
  const skipped = await waitFor(landerProcess, /(retest skipped|RETEST REQUIRED)/, 'the delta to be classified');
  check('a docs-only upstream move is classified as docs-only', /docs-only: \d+ path\(s\) moved, none of them read by a check/.test(skipped), skipped);
  check('a docs-only upstream move skips the branch suite', /retest skipped/.test(skipped) && !/RETEST REQUIRED/.test(skipped), skipped);
  check('the skip is by digest identity, and it says so',
    /already proven by 11111111-2222-3333-4444-555555555555/.test(skipped), skipped);
  await landerProcess.ended;
  check('the lander exits 0 for a skipped retest (dry run)', landerProcess.code === 0, String(landerProcess.code));

  // The same queue, the same branch, a Lua move instead: the lander is queued first, so the delta it
  // meets is the one that names the changed input.
  const forcedHolder = lander(['acquire', '--branch', 'change/holder-two', '--owner', SESSION, '--wait-seconds', '60']);
  const forcedHolderId = rowIdOf(await waitFor(forcedHolder, /GRANTED/, 'the second fixture holder'));
  // Since the ship rule (five-lanes step 1, 30/11) a landing always has its check command - the ship check - so
  // a required retest RUNS instead of being refused retest_required. The dry run shows the decision and the
  // input that forced it without running anything.
  const forcedLander = lander(['land', '--branch', 'change/proven', '--owner', SESSION, '--dry-run']);
  await waitFor(forcedLander, /waiting: position 1 of 2/, 'the branch to queue behind the second holder');
  upstreamMove('lua/core/w.lua', 'return 4\n', 'lua: add w');
  release(forcedHolderId);
  const forced = await waitFor(forcedLander, /would merge .* after a retest/, 'the Lua move to force a retest');
  await forcedLander.ended;
  check('a Lua move of upstream forces a retest', /after a retest/.test(forced), forced);
  check('and the decision lists the changed input', /lua\/core\/w\.lua/.test(forced), forced);
  check('the forced retest says which class moved', /can change a check result \(lua\)/.test(forced), forced);

  // With the checks supplied the same landing runs them on the merged tree and publishes.
  const landed = q(['land', '--branch', 'change/proven', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a forced retest lands once its checks pass', landed.status === 0, landed.stdout + landed.stderr);
  check('the forced retest ran the checks on the merged tree', /checks passed/.test(landed.stdout) && /fixture-checks-ran/.test(landed.stdout), landed.stdout);
  const originMain = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const canonicalHead = git(CANONICAL, 'rev-parse', 'HEAD').trim();
  check('the landing is on origin/main and read back', originMain === canonicalHead && /readback origin refs\/heads\/main/.test(landed.stdout), landed.stdout);
  // A SHIP PUBLISHES NOTHING (moved by "a ship publishes nothing", Fable 30/11): the per-landing publish this row
  // used to assert - both targets in one run, from a pinned worktree, beside the train - left the ship path, because
  // the ship environment runs branch code and must hold no signing access. The release lane's
  // scripts/factory-artifact.sh builds the newest health-green commit instead (scripts/test-factory-artifact.sh).
  check('a ship never calls the publisher', !fs.existsSync(path.join(WORK, 'publisher-args')), 'publisher-args exists');
  check('and its output names no release', !/release (covered|failed|published)/.test(landed.stdout), landed.stdout);
  const landedRow = qJson(['history', '--limit', '50']).find(row => row.action === 'landed' && /change\/proven/.test(row.detail || ''));
  check('the landing row is finished with no release in it', Boolean(landedRow), JSON.stringify(landedRow));
  const phasesRow = qJson(['history', '--limit', '50']).find(row => row.action === 'phases');
  check('every outcome logs where its seconds went (a phases row)', phasesRow && /"checks":\d+/.test(phasesRow.detail), JSON.stringify(phasesRow));

  const after = q(['classify', '--from', 'HEAD~1', '--to', 'HEAD', '--json']);
  const delta = JSON.parse(after.stdout);
  check('classify reports the moved paths with their classes',
    delta.paths.length > 0 && delta.paths.every(entry => typeof entry.class === 'string'), JSON.stringify(delta.paths));
  check('classify says a code move is test-relevant', delta.retest.required === true, JSON.stringify(delta.retest));

  // A publisher that would fail cannot touch a ship any more: it is never called (moved by "a ship publishes
  // nothing", 30/11). The landing lands, says nothing about a release, and prints no previous release verdict.
  fs.rmSync(path.join(WORK, 'publisher-args'), {force: true});
  branch('change/no-release', 'docs/no-release.md', '# no release\n');
  const unreleased = q(['land', '--branch', 'change/no-release', '--owner', SESSION, '--checks', 'echo fixture-checks-ran'],
    {env: {WA_TEST_PUBLISH_FAIL: '1'}});
  check('a landing whose release could not be published still lands', unreleased.status === 0, unreleased.stdout + unreleased.stderr);
  check('and the publisher is still never called', !fs.existsSync(path.join(WORK, 'publisher-args')), 'publisher-args exists');
  check('a land prints no release verdict, its own or the previous landing\'s', !/release (for|failed|covered)/.test(unreleased.stdout), unreleased.stdout);
  check('main is the same commit the landing pushed',
    git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === git(CANONICAL, 'rev-parse', 'HEAD').trim());
}

// ---- 6. a dead lander's unpushed merge is finished or rolled back, recorded ----------------------
function deadMergeRecovery() {
  const made = (name) => {
    git(CANONICAL, 'checkout', '-q', '-b', name, 'main');
    fs.writeFileSync(path.join(CANONICAL, 'docs', `${name.replace(/\//g, '-')}.md`), '# dead lander\n');
    git(CANONICAL, 'add', '-A');
    git(CANONICAL, 'commit', '-q', '-m', `${name}: a change`);
    git(CANONICAL, 'checkout', '-q', 'main');
    git(CANONICAL, 'merge', '-q', '--no-ff', '-m', `merge(${name}): a merge the lander never pushed`, name);
    return git(CANONICAL, 'rev-parse', 'HEAD').trim();
  };
  const before = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  // ONLY A DECIDED MERGE IS FINISHED (Fable 01/12; this case moved by that rule - until then a merge with no row at
  // all was pushed here). A holder that recorded push-decided for exactly its merge and then died: its row is held
  // by an acquire that has exited (reclaimed at the next pass), and the decision row is written as commandLand does.
  const decidedGrant = q(['acquire', '--branch', 'change/dead-lander', '--owner', SESSION, '--no-wait']);
  const decidedId = Number((/#(\d+)/.exec(decidedGrant.stdout) || [])[1]);
  const merged = made('change/dead-lander');
  {
    const qdb = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'));
    qdb.prepare("INSERT INTO log(at,queue_id,action,detail) VALUES(?,?,'push-decided',?)").run(Math.floor(Date.now() / 1000), decidedId, merged);
    // What reclaimPass writes for a holder whose lease is gone (the fixture's row never held one: --no-wait).
    qdb.prepare("UPDATE queue SET state='reclaimed', reason='fixture: holder pid gone after its push decision' WHERE id=?").run(decidedId);
    qdb.close();
  }
  check('the fixture has a decided, unpushed landing merge and no live holder', Boolean(decidedId) && merged !== before && qJson(['status']).holder === null,
    decidedGrant.stdout + decidedGrant.stderr);
  const reported = qJson(['status']);
  check('status reports the unpushed merge without touching it',
    reported.recovery && reported.recovery.action === 'would_push' && reported.recovery.branch === 'change/dead-lander',
    JSON.stringify(reported.recovery));
  check('status did not push anything', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === before);
  const next = q(['acquire', '--branch', 'change/after-dead', '--owner', SESSION, '--no-wait']);
  check('the next acquire finishes the dead holder\'s push', /NOT granted/.test(next.stdout), next.stdout + next.stderr);
  check('the push is the dead holder\'s merge, read back', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === merged);
  const history = q(['history', '--limit', '20']);
  check('the recovery is recorded with the reason and the commit',
    /recovered: finished the push of a dead holder's landing merge: change\/dead-lander at [0-9a-f]{12}/.test(history.stdout), history.stdout);

  // A merge no landing row names was decided by nobody: rolled back and kept, never pushed (Fable 01/12).
  const nobodyBefore = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const orphan = made('change/nobody-decided');
  const orphanAcq = q(['acquire', '--branch', 'change/after-nobody', '--owner', SESSION, '--no-wait']);
  check('a merge nobody decided is rolled back, not pushed', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === nobodyBefore
    && /rolled back a dead holder's unpushed landing merge change\/nobody-decided/.test(orphanAcq.stdout), orphanAcq.stdout + orphanAcq.stderr);
  check('...and kept on its rescue ref', git(CANONICAL, 'rev-parse', `refs/wa/recovered/${orphan.slice(0, 12)}`).trim() === orphan);
  git(CANONICAL, 'checkout', '-q', 'main');

  // The same residue, a push that cannot be made: roll back and keep the commit reachable.
  const rolled = made('change/dead-unpushed');
  const remote = git(CANONICAL, 'remote', 'get-url', 'origin').trim();
  git(CANONICAL, 'remote', 'set-url', 'origin', path.join(WORK, 'missing-origin.git'));
  const after = q(['acquire', '--branch', 'change/after-rollback', '--owner', SESSION, '--no-wait']);
  git(CANONICAL, 'remote', 'set-url', 'origin', remote);
  check('an unpushable merge is rolled back rather than left blocking the tree',
    /rolled back a dead holder's unpushed landing merge/.test(after.stdout), after.stdout + after.stderr);
  check('the rollback puts the tree back on origin/main',
    git(CANONICAL, 'rev-parse', 'HEAD').trim() === git(ORIGIN, 'rev-parse', 'refs/heads/main').trim());
  check('the rolled-back merge is kept on a rescue ref, never destroyed',
    git(CANONICAL, 'rev-parse', `refs/wa/recovered/${rolled.slice(0, 12)}`).trim() === rolled);
  check('the rollback is in the durable log',
    /recovered: rolled back a dead holder's unpushed landing merge/.test(q(['history', '--limit', '10']).stdout));
  git(CANONICAL, 'checkout', '-q', 'main');

  // 30/11 (#176 -> #177): a merge whose OWN landing ended abandoned is not a dead holder's decision to push. The
  // next acquire rolls it back and keeps it on a ref; origin/main does not move.
  const grant = q(['acquire', '--branch', 'change/gave-up', '--owner', SESSION, '--no-wait']);
  const grantedId = (/#(\d+)/.exec(grant.stdout) || [])[1];
  check('the fixture holds a row for the branch', Boolean(grantedId), grant.stdout + grant.stderr);
  q(['release', '--id', grantedId, '--result', 'abandoned', '--evidence', 'its checks never ran']);
  const originBefore = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const gaveUp = made('change/gave-up');
  const told = qJson(['status']);
  check('status says the merge of an abandoned landing would be rolled back, not pushed',
    told.recovery && told.recovery.action === 'would_roll_back', JSON.stringify(told.recovery));
  q(['acquire', '--branch', 'change/after-gave-up', '--owner', SESSION, '--no-wait']);
  check('origin/main did not move: an abandoned landing is never pushed by recovery',
    git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === originBefore);
  check('the canonical tree is back on origin/main',
    git(CANONICAL, 'rev-parse', 'HEAD').trim() === originBefore);
  check('and the merge is kept reachable',
    git(CANONICAL, 'rev-parse', `refs/wa/recovered/${gaveUp.slice(0, 12)}`).trim() === gaveUp);
  git(CANONICAL, 'checkout', '-q', 'main');
}

// ---- 7. a deploy pins the commit it builds; a landing can move on afterwards --------------------
async function deployPin() {
  // A lander in progress first: the pin must wait for it, not resolve under it.
  const holder = lander(['acquire', '--branch', 'change/pin-holder', '--owner', SESSION, '--wait-seconds', '60']);
  const holderId = rowIdOf(await waitFor(holder, /GRANTED/, 'the pin fixture holder'));
  const pinner = lander(['pin', '--commit', 'HEAD', '--owner', SESSION, '--pin-dir', path.join(WORK, 'pins')]);
  const waiting = await waitFor(pinner, /waiting: position 1 of 2/, 'the deploy pin to queue behind the landing');
  check('a deploy pin names the landing it waits for', /holder #\d+ .*change\/pin-holder/.test(waiting), waiting);
  check('the pin has not resolved while the landing holds', !/pinned/.test(pinner.out), pinner.out);
  release(holderId);
  const granted = await waitFor(pinner, /pinned [0-9a-f]{12} at/, 'the pin to be granted after the landing');
  check('the pin ends its own lease and says the canonical tree is free again',
    /the lease is released and a landing may proceed/.test(granted), granted);
  await pinner.ended;
  check('the pin exits 0', pinner.code === 0, String(pinner.code));

  const pinned = JSON.parse((q(['pin', '--commit', 'HEAD', '--owner', SESSION, '--pin-dir', path.join(WORK, 'pins'), '--json']).stdout));
  check('a second pin reports its path and commit', /^[0-9a-f]{40,64}$/.test(pinned.commit) && fs.existsSync(pinned.pin), JSON.stringify(pinned));
  check('the pinned tree is detached at exactly the commit',
    git(pinned.pin, 'rev-parse', 'HEAD').trim() === pinned.commit,
    git(pinned.pin, 'rev-parse', 'HEAD').trim());
  // A landing after the pin moves main. The pin must not move with it: that is the whole point.
  fs.writeFileSync(path.join(CANONICAL, 'docs', 'after-pin.md'), '# after pin\n');
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', 'docs: a landing after the pin');
  git(CANONICAL, 'push', '-q', 'origin', 'main');
  check('a landing moved main after the pin', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() !== pinned.commit);
  check('the pinned build tree still holds the commit it was pinned at',
    git(pinned.pin, 'rev-parse', 'HEAD').trim() === pinned.commit);
  check('the pin is recorded as a deploy row, not a landing',
    /deploy-pin branch deploy\/[0-9a-f]{12}/.test(q(['history', '--limit', '20']).stdout), q(['history', '--limit', '20']).stdout);
  // The sentinel runs a deploy with NO harness session in the environment: the pin is the machine's
  // claim, not a person's landing. Requiring a session there refused every build deploy with
  // `deploy_pin_failed: owner_required` (measured 2026-11-11 02:07 on wasm_the_first).
  const machine = q(['pin', '--commit', 'HEAD', '--pin-dir', path.join(WORK, 'pins'), '--json']);
  check('a pin with no harness session succeeds (the sentinel deploy case)', machine.status === 0, machine.stdout + machine.stderr);
  const machineDb = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'), {readOnly: true});
  const machineRow = machineDb.prepare('SELECT owner,owner_source,state FROM queue WHERE id=?').get(Number(JSON.parse(machine.stdout || '{}').id));
  machineDb.close();
  check('the machine pin is owned by deploy@, not by a session',
    machineRow && /^deploy@/.test(machineRow.owner) && machineRow.owner_source === 'deploy' && machineRow.state === 'pinned', JSON.stringify(machineRow));
}

// ---- 4. a dirty canonical checkout with no lease is refused, naming the files --------------------
function dirtyCanonical() {
  fs.writeFileSync(path.join(CANONICAL, 'docs', 'stray-edit.md'), '# edited in the wrong tree\n');
  const refused = q(['acquire', '--branch', 'change/anyone', '--owner', SESSION, '--no-wait']);
  check('an unleased dirty canonical checkout is refused', refused.status === 75, refused.stdout + refused.stderr);
  check('the refusal is named dirty_canonical and names the file',
    /dirty_canonical/.test(refused.stderr) && /docs\/stray-edit\.md/.test(refused.stderr), refused.stderr);
  const state = qJson(['status']);
  check('status flags the tree as dirty and lists the files',
    state.canonical_dirt.dirty === true && state.canonical_dirt.files.includes('docs/stray-edit.md'),
    JSON.stringify(state.canonical_dirt));
  // A ship carries no release (moved by "a ship publishes nothing", 30/11), so `status` has no release verdict and no
  // release_uncovered warning for one: a ship can no longer be STUCK on a publish. The release lane reports its own.
  check('status names the previous landing with no release in it',
    !state.previous_release || state.previous_release.release === null, JSON.stringify(state.previous_release));
  check('and raises no release_uncovered warning for a ship', (state.release_warnings || []).length === 0, JSON.stringify(state.release_warnings));
  fs.rmSync(path.join(CANONICAL, 'docs', 'stray-edit.md'));
  const clean = q(['acquire', '--branch', 'change/anyone', '--owner', SESSION, '--no-wait']);
  check('the same queue accepts the tree once it is clean', clean.status === 0 || /NOT granted/.test(clean.stdout), clean.stdout + clean.stderr);
}

// ---- 5. the owner is a harness session, proven against the ledger -------------------------------
function ownerIdentity() {
  const directory = q(['acquire', '--branch', 'change/x', '--owner', 'wt-queue', '--no-wait']);
  check('a directory name is refused as an owner', directory.status === 75 && /owner_not_a_session_id/.test(directory.stderr), directory.stderr);
  const guess = q(['acquire', '--branch', 'change/x', '--owner', 'deadbeef', '--no-wait']);
  check('a scratch-directory-shaped id is refused', guess.status === 75 && /owner_not_a_session_id/.test(guess.stderr), guess.stderr);
  const unknown = q(['acquire', '--branch', 'change/x', '--owner', OTHER, '--no-wait']);
  check('a uuid the harness does not know is refused', unknown.status === 75 && /owner_unknown_to_harness/.test(unknown.stderr), unknown.stderr);
  const known = q(['acquire', '--branch', 'change/known-owner', '--owner', SESSION, '--no-wait']);
  check('a live session id from the ledger is accepted, with its provenance',
    /ledger-live-session/.test(known.stdout) && /NOT granted/.test(known.stdout), known.stdout + known.stderr);
  const fromEnv = q(['acquire', '--branch', 'change/env-owner', '--no-wait'], {env: {WASM_AGENT_SESSION_ID: SESSION}});
  check('the harness marker wins when it is in the environment', /\(harness-env\)/.test(fromEnv.stdout), fromEnv.stdout);
  const mismatch = q(['acquire', '--branch', 'change/env-owner', '--owner', OTHER, '--no-wait'], {env: {WASM_AGENT_SESSION_ID: SESSION}});
  check('an owner that contradicts the harness marker is refused', /owner_mismatch/.test(mismatch.stderr), mismatch.stderr);
}

// ---- drift guards: the classifier and the checked-document list ---------------------------------
function classifierParity() {
  const paths = [
    'lua/core/agent.lua', 'lua/vendor/json.lua', 'docs/MEMORY.md', 'docs/ENVELOPE.md', 'tests/foo.rs',
    'ui/app.js', 'modules/x.wasm', 'skills/git-orchestrator/SKILL.md', 'skills/clean-disk/scripts/report.sh',
    'jobs/one.lua', 'benchmarks/x.mjs', 'review/notes.md', 'review-evidence/x.json', 'fixtures/data.json',
    'vault/keys.json', 'scripts/foo.sh', 'scripts/codemode-bundle.mjs', 'scripts/build-window.sh',
    'scripts/provision-codemode.sh', 'rust/wa-host/src/lib.rs', 'rust/Cargo.toml', 'wit/host.wit',
    'AGENTS.md', 'README.md', 'LICENSE', 'lane-policy.json', 'DESIGN.md', 'config/node.json',
  ];
  const script = `source "${path.join(REPO, 'scripts/lib/node-binaries.sh')}"; while read -r p; do if wa_compiled_input "$p"; then echo "$p 1"; else echo "$p 0"; fi; done`;
  const shell = spawnSync('bash', ['-c', script], {input: paths.join('\n') + '\n', encoding: 'utf8'});
  check('the shell authority answered', shell.status === 0 && shell.stdout.trim().split('\n').length === paths.length, shell.stderr);
  const disagreements = [];
  for (const line of shell.stdout.trim().split('\n')) {
    const [file, answer] = line.split(' ');
    if (compiledInput(file) !== (answer === '1')) disagreements.push(`${file}: shell=${answer} js=${compiledInput(file) ? 1 : 0}`);
  }
  check('the compiled-inputs classifier agrees with scripts/lib/node-binaries.sh', disagreements.length === 0, disagreements.join(', '));

  const promptDocs = fs.readFileSync(path.join(REPO, 'scripts/sync-prompt-docs.lua'), 'utf8');
  const instructions = fs.readFileSync(path.join(REPO, 'scripts/check-instructions.mjs'), 'utf8');
  const named = new Set();
  for (const match of promptDocs.matchAll(/"([A-Za-z0-9_./-]+\.md)"/g)) named.add(match[1]);
  for (const match of instructions.matchAll(/'([A-Za-z0-9_./-]+\.md)'/g)) named.add(match[1]);
  const unchecked = [...named].filter(file => !CHECK_INPUTS.has(file) && !/^(node_modules|docs\/reviews)/.test(file));
  check('every document a check reads is classified as able to change a check result',
    unchecked.length === 0, `missing from CHECK_INPUTS: ${unchecked.join(', ')}`);
  check('the checked-document list is itself test-relevant', [...CHECK_INPUTS].every(file => testRelevant(file)), '');

  const docsOnly = {before: treeDigest(REPO, 'HEAD~5'), after: treeDigest(REPO, 'HEAD')};
  check('the digest is a fact about the tree, not about the diff (stable across re-reads)',
    treeDigest(REPO, 'HEAD').retest === treeDigest(REPO, 'HEAD').retest, '');
  check('the digest resolves to a tree', /^[0-9a-f]{40,64}$/.test(docsOnly.after.tree), docsOnly.after.tree);
}

// ---- 8. the deploy gate: a tree no deploy can install is refused before the push ----------------
//
// The failure this covers, measured 2026-11-11: `rust/wa-sentinel` is its own cargo workspace with its
// own lock, a crate it builds gained an edge, the sentinel's lock was not updated in the landing, and
// `scripts/deploy.sh`'s `cargo build --release --offline --locked --manifest-path
// wa-sentinel/Cargo.toml` then refused every deploy of main. The fix was a second landing. This fixture
// is that tree: a coherent base, then one branch that adds the edge without the lock, then the same
// branch with the lock updated.
const cargoAvailable = spawnSync('cargo', ['--version'], {encoding: 'utf8'}).status === 0;
function rustWorkspace(staleSentinelLock) {
  const write = (file, text) => {
    fs.mkdirSync(path.dirname(path.join(CANONICAL, file)), {recursive: true});
    fs.writeFileSync(path.join(CANONICAL, file), text);
  };
  write('rust/Cargo.toml', '[workspace]\nmembers = ["wa-host", "nothing"]\nresolver = "2"\n');
  write('rust/wa-host/Cargo.toml', '[package]\nname = "wa-host"\nversion = "0.1.0"\nedition = "2021"\n');
  write('rust/wa-host/src/lib.rs', 'pub fn nothing() {}\n');
  write('rust/nothing/Cargo.toml', '[package]\nname = "nothing"\nversion = "0.1.0"\nedition = "2021"\n');
  write('rust/nothing/src/lib.rs', '');
  // The sentinel's own workspace: the deploy builds it with --locked exactly like this.
  write('rust/wa-sentinel/Cargo.toml', '[package]\nname = "wa-sentinel"\nversion = "0.1.0"\nedition = "2021"\n\n'
    + `[workspace]\n\n[dependencies]\n${staleSentinelLock ? '' : 'nothing = { path = "../nothing" }\n'}`);
  write('rust/wa-sentinel/src/main.rs', 'fn main() {}\n');
  write('components.lock', 'graph = 1\nhooks = 1\n');
  for (const dir of ['rust', 'rust/wa-sentinel']) {
    const lock = spawnSync('cargo', ['generate-lockfile', '--offline'], {cwd: path.join(CANONICAL, dir), encoding: 'utf8'});
    if (lock.status !== 0) return false;
  }
  if (staleSentinelLock) {
    // The incident: the edge arrives, the sentinel's lock stays as it was.
    write('rust/wa-sentinel/Cargo.toml', '[package]\nname = "wa-sentinel"\nversion = "0.1.0"\nedition = "2021"\n\n'
      + '[workspace]\n\n[dependencies]\nnothing = { path = "../nothing" }\n');
  }
  return true;
}
function branchWith(name, prepare) {
  git(CANONICAL, 'checkout', '-q', '-b', name, 'main');
  const ok = prepare();
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', `${name}: a change`);
  git(CANONICAL, 'checkout', '-q', 'main');
  return ok;
}
function deployGateRefusals() {
  // Components first: no cargo, no clock, and it is one of the deploy's own refusals
  // (`component_lock_incomplete` - every host.graph_* call runs the pinned component).
  branchWith('change/no-graph', () => {
    fs.writeFileSync(path.join(CANONICAL, 'components.lock'), 'hooks = 1\n');
  });
  const before = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const refused = q(['land', '--branch', 'change/no-graph', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a landing whose components.lock drops graph is refused', refused.status === 75, refused.stdout + refused.stderr);


  check('the refusal is named undeployable and quotes the deploy rule it breaks',
    /undeployable/.test(refused.stderr) && /component_lock_incomplete/.test(refused.stderr), refused.stderr);
  check('the deploy gate names what it refused, check by check',
    /deploy gate REFUSED \(.*components=refused/.test(refused.stdout), refused.stdout);
  check('an undeployable merge is rolled back and nothing is pushed',
    git(CANONICAL, 'rev-parse', 'HEAD').trim() === before && git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === before,
    `${git(CANONICAL, 'rev-parse', 'HEAD').trim()} vs ${before}`);
  check('the deploy-gate refusal is in the durable log',
    /undeployable: .*component_lock_incomplete/.test(q(['history', '--limit', '20']).stdout), q(['history', '--limit', '20']).stdout);

  if (!cargoAvailable) {
    console.log('SKIP deploy gate: no cargo on this machine, so the lock the deploy builds --locked cannot be checked here');
    return;
  }
  // The sentinel's lock: the measured 2026-11-11 failure.
  const made = branchWith('change/stale-sentinel-lock', () => rustWorkspace(true));  if (!made) {
    console.log('SKIP deploy gate: cargo could not generate a fixture lock offline here');
    return;
  }
  const stale = q(['land', '--branch', 'change/stale-sentinel-lock', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a landing that leaves the sentinel lock stale is refused before the push', stale.status === 75, stale.stdout + stale.stderr);
  check('the refusal names the workspace whose --locked build would fail',
    /undeployable/.test(stale.stderr) && /rust\/wa-sentinel\/Cargo\.toml/.test(stale.stderr), stale.stderr);
  check('it says why a deploy of this tree cannot work, in the deploy\'s own words',
    /--locked/.test(stale.stderr) && /lock/.test(stale.stderr), stale.stderr);
  check('the lock refusal is rolled back too, and main did not move',
    git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === before);

  // The same branch with the lock updated lands, and the gate's own line is in the log.
  branchWith('change/fresh-sentinel-lock', () => rustWorkspace(false));
  const landed = q(['land', '--branch', 'change/fresh-sentinel-lock', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('the same tree lands once the lock is coherent', landed.status === 0, landed.stdout + landed.stderr);
  check('a landing reports the deploy gate per check',
    /deploy gate ok \(.*lockfile rust\/wa-sentinel\/Cargo\.toml=ok.*pin=ok/.test(landed.stdout), landed.stdout);
  check('the gate result is recorded, not only printed',
    /#\d+ deploy-gate: deploy gate ok/.test(q(['history', '--limit', '20']).stdout), q(['history', '--limit', '20']).stdout);
  check('the pinned worktree the pin check made is gone again', !fs.existsSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'pin-check'))
    || fs.readdirSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'pin-check')).length === 0);

  // The compiled-inputs classification: the deploy's shell function decides what a release's
  // `compiled_inputs=` digest covers, so a tree whose two classifiers disagree is refused by name
  // (a release could otherwise cover a commit that is not its build).
  branchWith('change/classifier-drift', () => {
    fs.mkdirSync(path.join(CANONICAL, 'scripts', 'lib'), {recursive: true});
    fs.writeFileSync(path.join(CANONICAL, 'scripts', 'lib', 'node-binaries.sh'),
      'wa_compiled_input() { case "$1" in docs/*) return 1 ;; *) return 0 ;; esac; }\n'
      + 'wa_compiled_inputs_digest() { printf "fixture-digest\\n"; }\n');
  });
  const drift = q(['land', '--branch', 'change/classifier-drift', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a tree whose compiled-input classifiers disagree is refused', drift.status === 75, drift.stdout + drift.stderr);
  check('and the refusal names the paths they disagree about',
    /undeployable/.test(drift.stderr) && /deploy-only lua\/core\/x\.lua|queue-only/.test(drift.stderr), drift.stderr);
}

// ---- 9. the preflight lane: a branch's checks, proved without the landing lease -----------------
function preflightLane() {
  const worktree = path.join(WORK, 'preflight-wt');
  git(CANONICAL, 'worktree', 'add', '-q', '-b', 'change/preflight', worktree, 'main');
  fs.writeFileSync(path.join(worktree, 'lua/core/preflight.lua'), 'return 2\n');
  git(worktree, 'add', '-A');
  git(worktree, 'commit', '-q', '-m', 'change/preflight: a change');
  const tip = git(worktree, 'rev-parse', 'HEAD').trim();
  const queueBefore = qJson(['status']);
  const run = q(['preflight', '--branch', 'change/preflight', '--owner', SESSION, '--checks', 'echo fixture-preflight-ran', '--lane', 'none', '--json']);
  check('a preflight runs the branch\'s checks on the branch\'s own tree', run.status === 0, run.stdout + run.stderr);
  const receipt = JSON.parse(run.stdout);
  check('the preflight names the tree it proved and the digest it recorded',
    receipt.tree === tip && /^[0-9a-f]{64}$/.test(receipt.digest) && receipt.recorded === true, JSON.stringify(receipt));
  check('it holds no landing lease while it runs or after it',
    queueBefore.holder === null && qJson(['status']).holder === null, JSON.stringify(qJson(['status']).holder));
  const db = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'), {readOnly: true});
  const proof = db.prepare('SELECT * FROM proofs WHERE tree=?').get(tip);
  const granted = db.prepare("SELECT COUNT(*) AS n FROM queue WHERE state='granted'").get();
  db.close();
  check('the proof is recorded for the tree the preflight ran on', proof && proof.verified_by === SESSION, JSON.stringify(proof));
  check('no landing row was made or held by a preflight', granted.n === 0, JSON.stringify(granted));
  // And the landing it was for now pays no rerun.
  const land = q(['land', '--branch', 'change/preflight', '--owner', SESSION, '--dry-run']);
  check('a landing of that branch reuses the preflight proof instead of rerunning the suite',
    land.status === 0 && /candidate tree [0-9a-f]{12} already proven .* by 11111111-2222-3333-4444-555555555555/.test(land.stdout)
      && /with no retest/.test(land.stdout), land.stdout + land.stderr);
  // A red preflight is the check's own result: exit 1, nothing recorded, and the landing pays for its own run.
  fs.writeFileSync(path.join(worktree, 'lua/core/preflight.lua'), 'return 3\n');
  git(worktree, 'add', '-A');
  git(worktree, 'commit', '-q', '-m', 'change/preflight: a second change');
  const red = q(['preflight', '--branch', 'change/preflight', '--owner', SESSION, '--lane', 'none',
    '--checks', 'echo "FAIL lua scripts/test-x.lua (exit 1): a real failure"; exit 1']);
  check('a preflight whose checks fail exits 1 (the check\'s result, not a refusal)', red.status === 1, `${red.status} ${red.stdout}${red.stderr}`);
  check('and records no proof for a tree it could not verify',
    /nothing was recorded/.test(red.stdout), red.stdout);
  const db2 = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'), {readOnly: true});
  const failed = db2.prepare('SELECT * FROM proofs WHERE tree=?').get(git(worktree, 'rev-parse', 'HEAD').trim());
  db2.close();
  check('a failed preflight left no proof behind', failed === undefined, JSON.stringify(failed));
  // A branch nobody has checked out: refusal, named, with the command that would make a worktree.
  const homeless = q(['preflight', '--branch', 'change/proven', '--owner', SESSION, '--lane', 'none']);
  check('a branch with no worktree is refused by name, not silently checked elsewhere',
    homeless.status === 75 && /preflight_worktree_required/.test(homeless.stderr), homeless.stderr);
  check('the refusal says how to make the worktree',
    /git -C .* worktree add/.test(homeless.stderr), homeless.stderr);
  git(CANONICAL, 'worktree', 'remove', '--force', worktree);
}

// ---- drift guard: every --locked workspace a deploy builds is in the deploy gate --------------
function deployWorkspaceGuard() {
  const deploy = fs.readFileSync(path.join(REPO, 'scripts/deploy.sh'), 'utf8');
  const built = new Set();
  for (const match of deploy.matchAll(/cargo build[^\n]*--locked[^\n]*--manifest-path[=\s]+([^\s)"']+)/g)) {
    built.add(match[1]);
  }
  // deploy.sh builds the sentinel from `rust/` (`cd rust && cargo build ... --manifest-path
  // wa-sentinel/Cargo.toml`), so a manifest it names is relative to that directory: try both spellings
  // before saying the gate does not cover it.
  const covered = manifest => DEPLOY_WORKSPACES.includes(manifest)
    || DEPLOY_WORKSPACES.includes(manifest.replace(/^\.\//, ''))
    || DEPLOY_WORKSPACES.includes(`rust/${manifest.replace(/^\.\//, '')}`);
  check('the guard found the deploy\'s --locked builds to compare against', built.size > 0,
    'no `cargo build ... --locked ... --manifest-path` in scripts/deploy.sh: the guard would pass vacuously');
  const missing = [...built].filter(manifest => !covered(manifest));
  check('the deploy gate covers every workspace scripts/deploy.sh builds --locked',
    missing.length === 0, `not in DEPLOY_WORKSPACES: ${missing.join(', ')} (built: ${[...built].join(', ')})`);
}

// ---- run ---------------------------------------------------------------------------------------
try {
  fixture();
  await serialization();
  await deadHolder();
  await deltaClassification();
  dirtyCanonical();
  deadMergeRecovery();
  await deployPin();
  deployGateRefusals();
  preflightLane();
  deployWorkspaceGuard();
  ownerIdentity();
  classifierParity();
  laneOnly();

  // ---- 10. a landing is the orchestrator's (Fable 26/11) ------------------------------------------
  // MEASURED 26/11 21:46Z: a worker ran `land --branch change/codemode-seam-leaves-the-host` from its own worktree; the
  // merge went into the canonical checkout and the unpushed merge 5ed64ea4 blocked the install. The four cases below
  // are the brief's three plus the two shapes that are not a caller's identity but a caller's TREE.
  function laneOnly() {
    const headBefore = git(CANONICAL, 'rev-parse', 'HEAD').trim();
    const reflogBefore = git(CANONICAL, 'reflog', '--format=%H %gs', '-n', '40');
    const reflogAfter = () => git(CANONICAL, 'reflog', '--format=%H %gs', '-n', '40');

    // 10a. A WORKER SESSION IS REFUSED BY NAME, and nothing in the canonical checkout moves.
    const worker = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION, '--checks', 'echo never'],
      {env: {WA_SESSION: '0f0f0f0f-1111-2222-3333-444444444444'}});
    check('a worker session cannot land', worker.status === 75 && /landing is the orchestrator's/.test(worker.stderr), worker.stderr);
    check('the refusal names the marker that made it a worker', /WA_SESSION is set/.test(worker.stderr), worker.stderr);
    check('and it names the way forward: READY <sha> in the ready file', /write READY <sha> in your ready file/.test(worker.stderr), worker.stderr);
    check('a refused land leaves the canonical HEAD where it was', git(CANONICAL, 'rev-parse', 'HEAD').trim() === headBefore);
    check('and leaves the canonical reflog untouched', reflogAfter() === reflogBefore);

    // 10b. THE OTHER MARKERS, so no spelling of \"this is a turn\" is missed.
    for (const marker of ['WASM_AGENT_SESSION_ID', 'WA_SESSION_ID', 'WA_MISSION']) {
      const attempt = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION], {env: {[marker]: 'x'}});
      check(`${marker} is a worker too`, attempt.status === 75 && attempt.stderr.includes(marker), attempt.stderr);
    }
    const inTurn = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION], {env: {WASM_AGENT_IN_TURN: '1'}});
    check('WASM_AGENT_IN_TURN=1 is a worker too', inTurn.status === 75 && /WASM_AGENT_IN_TURN=1/.test(inTurn.stderr), inTurn.stderr);

    // 10c. NO TOKEN, NO LAND - and the refusal says how the lane makes one.
    const tokenless = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION],
      {env: {WASM_AGENT_HOME: path.join(WORK, 'home-without-a-lane')}});
    check('a land without the lane token is refused', tokenless.status === 75 && /lane token/.test(tokenless.stderr), tokenless.stderr);
    check('and the refusal prints the one command that creates it', /head -c 32 \/dev\/urandom/.test(tokenless.stderr), tokenless.stderr);

    // 10d. A TOKEN ANY READER CAN TAKE IS NOT A TOKEN.
    const looseHome = path.join(WORK, 'home-loose-token');
    const looseToken = path.join(looseHome, '.wasm-agent', 'lane', 'land.token');
    fs.mkdirSync(path.dirname(looseToken), {recursive: true});
    fs.writeFileSync(looseToken, 'x'.repeat(40));
    fs.chmodSync(looseToken, 0o644);
    const loose = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION], {env: {WASM_AGENT_HOME: looseHome}});
    check('a world-readable token is refused', loose.status === 75 && /0600 or stricter/.test(loose.stderr), loose.stderr);

    // 10e. THE 21:46Z SHAPE: the queue asked to run FROM A LINKED WORKTREE of the canonical checkout.
    const workerTree = path.join(WORK, 'wt-worker');
    git(CANONICAL, 'branch', '-f', 'change/lane-probe', headBefore);
    git(CANONICAL, 'worktree', 'add', '--force', workerTree, 'change/lane-probe');
    const fromWorktree = spawnSync(process.execPath, [CLI, 'land', '--branch', 'change/lane-probe', '--owner', SESSION,
      '--repo', workerTree], {encoding: 'utf8', env: ENV, timeout: 120000});
    check('a land run from a linked worktree of the canonical checkout is refused',
      fromWorktree.status === 75 && /linked WORKTREE/.test(fromWorktree.stderr), fromWorktree.stderr);
    check('and that refusal still leaves the canonical checkout untouched',
      git(CANONICAL, 'rev-parse', 'HEAD').trim() === headBefore && reflogAfter() === reflogBefore);

    // 10f. A BASELINE MEASURED ON DEMAND MOVES THE CANONICAL CHECKOUT, SO IT IS THE LANE'S TOO - while `--record`,
    // which only reads a log, stays open because it moves nothing.
    const measure = q(['baseline', '--measure', '--command', 'echo never-runs'], {env: {WA_SESSION: '0f0f0f0f-1111-2222-3333-444444444444'}});
    check('a worker cannot measure a baseline in the canonical checkout',
      measure.status === 75 && /baseline --measure/.test(measure.stderr) && /landing is the orchestrator's/.test(measure.stderr), measure.stderr);
    check('and a refused baseline leaves the canonical HEAD where it was', git(CANONICAL, 'rev-parse', 'HEAD').trim() === headBefore);
    const recordLog = path.join(WORK, 'baseline-log');
    fs.writeFileSync(recordLog, 'not a test run: nothing named, nothing passed\n');
    const recordOnly = q(['baseline', '--record', recordLog], {env: {WA_SESSION: '0f0f0f0f-1111-2222-3333-444444444444'}});
    // The log this row writes names nothing, so `--record` refuses it for ITS reason (baseline_log_unnamed): what is
    // asserted is that the refusal is not the LANE's, which is what "stays open" means. A check on the exit code alone
    // would pass for any refusal at all - measured, because that is exactly what the first version did.
    check('and recording a log stays open to a worker (its refusal, if any, is not the lane\'s)',
      !/landing is the orchestrator's/.test(recordOnly.stderr), recordOnly.stderr);

    // 10g. --DRY-RUN FROM A WORKER IS ALLOWED: it merges and pushes nothing, and it is how a worker checks its branch.
    const dry = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION, '--dry-run'],
      {env: {WA_SESSION: '0f0f0f0f-1111-2222-3333-444444444444'}});
    check('a worker may dry-run', dry.status === 0, `${dry.stdout}\n${dry.stderr}`);
    check('the dry run merged and pushed nothing',
      git(CANONICAL, 'rev-parse', 'HEAD').trim() === headBefore && git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === headBefore);
    git(CANONICAL, 'worktree', 'remove', '--force', workerTree);
  }
  // A REVERT IS RE-JUDGED AT ITS TURN (Fable 01/12). The row is "fixed exists at the tip": red at A, so a revert
  // queued there lands; a fix lands at B; the next revert, decided before B, re-runs the row at its turn on B's tip,
  // finds it green and withdraws itself - named, exit 4, nothing merged. --rejudge on any other branch is refused.
  {
    const judgeFile = path.join(WORK, 'judge-x.sh');
    fs.writeFileSync(judgeFile, `#!/bin/sh\n# the row x: green when the tip it is given has the fix\ngit -C ${JSON.stringify(CANONICAL)} cat-file -e "$1:fixed" 2>/dev/null && exit 0; exit 1\n`);
    const judge = `sh ${JSON.stringify(judgeFile)}`;
    const HEALTH = `health@${os.hostname()}`;
    branch('factory/revert-aaaaaaaaaaaa', 'docs/revert-a.md', '# revert a\n');
    const atA = q(['land', '--branch', 'factory/revert-aaaaaaaaaaaa', '--owner', HEALTH, '--checks', 'echo fixture-checks-ran',
      '--rejudge', judge, '--rejudge-row', 'x']);
    check('red at its turn: the revert lands', atA.status === 0 && /re-judged at [0-9a-f]{12}: x is still red; the revert lands/.test(atA.stdout + atA.stderr), atA.stdout + atA.stderr);
    branch('change/the-fix', 'fixed', 'the fix\n');
    const fix = q(['land', '--branch', 'change/the-fix', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
    check('the fix lands at B', fix.status === 0, fix.stdout + fix.stderr);
    const atB = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
    branch('factory/revert-bbbbbbbbbbbb', 'docs/revert-b.md', '# revert b\n');
    const late = q(['land', '--branch', 'factory/revert-bbbbbbbbbbbb', '--owner', HEALTH, '--checks', 'echo fixture-checks-ran',
      '--rejudge', judge, '--rejudge-row', 'x']);
    check('green at its turn: the revert withdraws itself (exit 4)', late.status === 4, late.stdout + late.stderr);
    check('...named, with the row and the tip', new RegExp(`revert of bbbbbbbbbbbb withdrawn: x is green at ${atB.slice(0, 12)}`).test(late.stdout + late.stderr), late.stdout + late.stderr);
    check('...and nothing was merged or pushed', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === atB && git(CANONICAL, 'rev-parse', 'HEAD').trim() === atB);
    const row = qJson(['history', '--limit', '20']).find(r => r.action === 'withdrawn');
    check('the queue history records it as withdrawn', Boolean(row) && /withdrawn: x is green/.test(row.detail || ''), JSON.stringify(row));
    branch('change/not-a-revert', 'docs/not-a-revert.md', '# no\n');
    const wrong = q(['land', '--branch', 'change/not-a-revert', '--owner', SESSION, '--checks', 'echo fixture-checks-ran', '--rejudge', 'true']);
    check('--rejudge on a branch that is not a health revert is refused', wrong.status === 75 && /rejudge_not_a_revert/.test(wrong.stderr), wrong.stdout + wrong.stderr);
    check('...before anything merged', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === atB);
  }
  // A REFUSED LANDING NEVER REACHES MAIN (Fable 01/12; red before the fix). Measured 30/11: #219 held the lease and was
  // in its checks; #220's ENQUEUE ran the dead-holder recovery, which pushed #219's merge; #219 was refused, and #220
  // landed on top of it. Here: A merges and waits in its checks, B enqueues meanwhile, A is refused, B lands - and
  // origin/main never contains A's merge.
  {
    branch('change/refused-a', 'lua/core/refused_a.lua', 'return "a"\n');
    const goA = path.join(WORK, 'go-a');
    const checksA = `if [ -f lua/core/refused_a.lua ]; then while [ ! -f ${goA} ]; do sleep 0.2; done; echo "FAIL fixture-a (exit 1): a contract check only A fails"; exit 1; fi; echo fixture-checks-ran`;
    const originBeforeA = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
    const landerA = lander(['land', '--branch', 'change/refused-a', '--owner', SESSION, '--checks', checksA]);
    const outA = await waitFor(landerA, /merged change\/refused-a into main at ([0-9a-f]{12})/, 'A to merge and start its checks', 60000);
    const mergeA = git(CANONICAL, 'rev-parse', /merged change\/refused-a into main at ([0-9a-f]{12})/.exec(outA)[1]).trim();
    // B is cut from origin/main (the 30/11 case: #220's branch was its own worktree's, off origin/main).
    git(CANONICAL, 'fetch', '-q', 'origin');
    git(CANONICAL, 'branch', 'change/after-a', 'origin/main');
    {
      const wt = path.join(WORK, 'after-a-wt');
      git(CANONICAL, 'worktree', 'add', '-q', wt, 'change/after-a');
      fs.writeFileSync(path.join(wt, 'docs/after-a.md'), '# after a\n');
      git(wt, 'add', '-A'); git(wt, 'commit', '-q', '-m', 'change/after-a: a change');
      git(CANONICAL, 'worktree', 'remove', '--force', wt);
    }
    // B2 is cut from the canonical main WHILE A HOLDS IT: it carries A's unvetted merge.
    branch('change/rides-on-a', 'docs/rides-on-a.md', '# rides on a\n');
    const landerB = lander(['land', '--branch', 'change/after-a', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
    await waitFor(landerB, /enqueued/, 'B to enqueue while A is in its checks');
    await new Promise(resolve => setTimeout(resolve, 1500));
    const originDuringA = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
    fs.writeFileSync(goA, 'go\n'); // release A before judging, so a red here never leaves A waiting forever
    check('B\'s enqueue does not push A\'s merge while A\'s checks run', originDuringA === originBeforeA,
      `origin/main is ${originDuringA}, A's merge is ${mergeA}`);
    await landerA.ended;
    check('A is refused by its checks', landerA.code === 75 && /checks_failed/.test(landerA.out), `code ${landerA.code}: ${landerA.out.slice(-1500)}`);
    check('...and its refusal proves the rollback', /rolled back to [0-9a-f]{12} \(HEAD == [0-9a-f]{12}, proven\)/.test(landerA.out), landerA.out);
    await landerB.ended;
    check('B is granted and lands', landerB.code === 0, landerB.out);
    const mainAfter = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
    check('B\'s pushed history does not contain A\'s merge',
      spawnSync('git', ['-C', CANONICAL, 'merge-base', '--is-ancestor', mergeA, mainAfter]).status === 1, `main ${mainAfter} contains ${mergeA}`);
    check('...and B\'s merge sits directly on the base A started from', git(CANONICAL, 'rev-parse', `${mainAfter}^1`).trim() === originBeforeA);
    const rides = q(['land', '--branch', 'change/rides-on-a', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
    check('a branch that carries a refused landing\'s merge is refused before its push, by name',
      rides.status === 75 && /push_range_foreign: the pushed range carries 1 other landing merge/.test(rides.stderr) && rides.stderr.includes(mergeA.slice(0, 12)), rides.stdout + rides.stderr);
    check('...and origin/main still does not contain A\'s merge',
      spawnSync('git', ['-C', CANONICAL, 'merge-base', '--is-ancestor', mergeA, git(ORIGIN, 'rev-parse', 'refs/heads/main').trim()]).status === 1);
    check('...and its rollback is proven', /HEAD == [0-9a-f]{12}, proven/.test(rides.stderr + rides.stdout), rides.stdout + rides.stderr);
    // BY FACT, NOT ONLY BY SUBJECT (Fable 01/12): the same unlanded merge under a reworded subject. The queue's log knows
    // every merge it made by sha; the fixture records the reworded commit as A's merge, which is what the log would say
    // had the queue written that subject itself.
    const aId = Number((/#(\d+)/.exec(landerA.out) || [])[1]);
    const parentsA = git(CANONICAL, 'rev-list', '--parents', '-n', '1', mergeA).trim().split(' ').slice(1);
    const reworded = spawnSync('git', ['-C', CANONICAL, 'commit-tree', `${mergeA}^{tree}`, ...parentsA.flatMap(p => ['-p', p]), '-m', 'tidy docs'],
      {encoding: 'utf8', env: {...process.env, GIT_AUTHOR_NAME: 'f', GIT_AUTHOR_EMAIL: 'f@x', GIT_COMMITTER_NAME: 'f', GIT_COMMITTER_EMAIL: 'f@x'}}).stdout.trim();
    const fdb = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'));
    fdb.prepare("INSERT INTO log(at, queue_id, action, detail) VALUES (?, ?, 'merged', ?)").run(Math.floor(Date.now() / 1000), aId, reworded);
    fdb.close();
    git(CANONICAL, 'branch', '-f', 'change/rides-reworded', reworded);
    const rides2 = q(['land', '--branch', 'change/rides-reworded', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
    check('a foreign merge with a reworded subject is still refused, by the queue\'s own record',
      rides2.status === 75 && /push_range_foreign/.test(rides2.stdout + rides2.stderr) && new RegExp(`the queue's merge for #${aId}`).test(rides2.stdout + rides2.stderr), rides2.stdout + rides2.stderr);
    check('...and origin/main still does not contain it',
      spawnSync('git', ['-C', CANONICAL, 'merge-base', '--is-ancestor', reworded, git(ORIGIN, 'rev-parse', 'refs/heads/main').trim()]).status === 1);
  }
  // A ROW ENDED WHILE IT WAITED IS NEVER GRANTED (Fable 01/12; withdrawing #227 by hand showed it: the waiter left its
  // loop and took the lease). A holder keeps the lease; two landers wait; the first one's row is withdrawn from outside.
  // When the holder releases, the withdrawn lander exits naming its state, the NEXT waiter is granted and lands, and the
  // withdrawn branch never reaches main.
  {
    const hold = lander(['acquire', '--branch', 'change/holds', '--owner', SESSION, '--wait-seconds', '60']);
    const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the fixture holder to be granted'));
    branch('change/withdrawn-waiter', 'docs/withdrawn-waiter.md', '# withdrawn\n');
    branch('change/next-waiter', 'docs/next-waiter.md', '# next\n');
    const waiter = lander(['land', '--branch', 'change/withdrawn-waiter', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
    const waited = await waitFor(waiter, /#(\d+)[^\n]*waiting/, 'the first waiter to queue behind the holder');
    const waiterId = Number(/#(\d+)[^\n]*waiting/.exec(waited)[1]);
    const next = lander(['land', '--branch', 'change/next-waiter', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
    await waitFor(next, /#(\d+)[^\n]*waiting/, 'the second waiter to queue');
    const wdb = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'));
    wdb.prepare("UPDATE queue SET state='withdrawn', reason='fixture: withdrawn from outside' WHERE id=?").run(waiterId);
    wdb.close();
    q(['release', '--id', String(holdId), '--result', 'abandoned', '--evidence', 'fixture holder done']);
    await waiter.ended;
    check('a waiter whose row was withdrawn exits naming the state, without the lease',
      waiter.code === 75 && /ended while waiting: withdrawn/.test(waiter.out) && !/merged change\/withdrawn-waiter/.test(waiter.out), waiter.out);
    await next.ended;
    check('...the next waiter is granted and lands', next.code === 0, next.out);
    check('...and the withdrawn branch never merges into main',
      spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:docs/withdrawn-waiter.md']).status !== 0
        && spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:docs/next-waiter.md']).status === 0);
  }
  // WITHDRAW IS A VERB (factory law 9, Fable 01/12): the hand UPDATE that withdrew #227 becomes `withdraw`. A waiting row
  // withdrawn by the verb: its lander exits naming the state, the log names the writer, the branch never merges. A
  // granted row, a missing evidence, and a row already ended are refused.
  {
    const hold = lander(['acquire', '--branch', 'change/w-holds', '--owner', SESSION, '--wait-seconds', '60']);
    const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
    branch('change/w-unwanted', 'docs/w-unwanted.md', '# unwanted\n');
    const unwanted = lander(['land', '--branch', 'change/w-unwanted', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
    const queued = await waitFor(unwanted, /#(\d+)[^\n]*waiting/, 'the unwanted branch to queue');
    const unwantedId = Number(/#(\d+)[^\n]*waiting/.exec(queued)[1]);
    const noEvidence = q(['withdraw', '--id', String(unwantedId), '--owner', SESSION]);
    check('withdraw without evidence is refused', noEvidence.status === 75 && /evidence_required|withdraw needs --evidence/.test(noEvidence.stdout + noEvidence.stderr), noEvidence.stdout + noEvidence.stderr);
    const ofHolder = q(['withdraw', '--id', String(holdId), '--owner', SESSION, '--evidence', 'fixture: a holder is not withdrawn']);
    check('a row that holds the lease is not withdrawn', ofHolder.status === 75 && /not_waiting: #\d+ is granted/.test(ofHolder.stdout + ofHolder.stderr), ofHolder.stdout + ofHolder.stderr);
    const done = q(['withdraw', '--id', String(unwantedId), '--owner', SESSION, '--evidence', 'fixture: no longer wanted']);
    check('the verb withdraws a waiting row', done.status === 0 && /withdrawn \(change\/w-unwanted\)/.test(done.stdout + done.stderr), done.stdout + done.stderr);
    const again = q(['withdraw', '--id', String(unwantedId), '--owner', SESSION, '--evidence', 'fixture: twice']);
    check('...a second withdrawal is refused by the state', again.status === 75 && /not_waiting: #\d+ is withdrawn/.test(again.stdout + again.stderr), again.stdout + again.stderr);
    const logged = qJson(['history', '--limit', '30']).find(entry => entry.action === 'withdrawn' && /via landing-queue withdraw/.test(entry.detail || ''));
    check('...and the log names the writer', Boolean(logged), JSON.stringify(logged));
    q(['release', '--id', String(holdId), '--result', 'abandoned', '--evidence', 'fixture holder done']);
    await unwanted.ended;
    check('...its lander exits naming the state, never granted', unwanted.code === 75 && /ended while waiting: withdrawn/.test(unwanted.out), unwanted.out);
    check('...and the withdrawn branch never merges',
      spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:docs/w-unwanted.md']).status !== 0);
  }
  // A HOLDER HAS A BOUND (Fable 01/12: #236 held the lease 3007 s under "expires in 1800s"). Checks that run past it
  // are stopped by process group, the merge is rolled back, the refusal is checks_overrun (not a verdict), and the
  // phases row says where the seconds went.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    branch('change/slow-checks', 'scripts/slow-checks.sh', 'echo slow\n');
    const t0 = Date.now();
    const slow = q(['land', '--branch', 'change/slow-checks', '--owner', SESSION, '--checks', 'sleep 60; echo never'], {env: {WA_LANDING_CHECKS_BOUND: '2'}});
    const secs = (Date.now() - t0) / 1000;
    check('checks past the holder bound are stopped and refused as checks_overrun', slow.status === 75 && /checks_overrun: .*bound of 2s/.test(slow.stdout + slow.stderr), slow.stdout + slow.stderr);
    check('...within the bound plus the stop, not the command\'s 60 s', secs < 40, `${secs}s`);
    check('...nothing reached main', spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/slow-checks.sh']).status !== 0);
    const ph = qJson(['history', '--limit', '30']).find(e => e.action === 'phases' && /"checks":\d+/.test(e.detail || ''));
    check('...and the phases row counts the checks it spent', Boolean(ph), JSON.stringify(ph));
  }
  // THE BOUND MUST NOT MEASURE LOAD (law 7, Fable 01/12): past the bound with load1 at or above the overrun load, the
  // run goes on one bound at a time while it prints, lands, and the row says it was slow under load. A HOLDER IS
  // STOPPED FOR NO PROGRESS, NEVER FOR ELAPSED TIME (Fable 01/12: #297 was stopped at 2x900 s under load 23, printing).
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    branch('change/slow-under-load', 'scripts/slow-under-load.sh', 'echo s\n');
    const r = q(['land', '--branch', 'change/slow-under-load', '--owner', SESSION, '--checks', 'sleep 5; echo done'], {env: {WA_LANDING_CHECKS_BOUND: '3', WA_LANDING_OVERRUN_LOAD: '0'}});
    const o = r.stdout + r.stderr;
    check('a run past its bound under load goes on and lands', r.status === 0 && /slow under load [0-9.]+: past the 3s bound [0-9]+ time\(s\); it went on while it made progress/.test(o), o);
    check('...and the row records it (json)', qJson(['history', '--limit', '20']).some(e => e.action === 'slow-under-load' && /"bound":3/.test(e.detail || '')));
    // Past TWICE the bound, still printing: it goes on and lands (the old rule stopped it at 2x).
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    branch('change/slow-and-printing', 'scripts/slow-and-printing.sh', 'echo p\n');
    const p = q(['land', '--branch', 'change/slow-and-printing', '--owner', SESSION, '--checks', 'for i in 1 2 3 4 5; do echo row $i; sleep 2; done'], {env: {WA_LANDING_CHECKS_BOUND: '3', WA_LANDING_OVERRUN_LOAD: '0'}});
    const po = p.stdout + p.stderr;
    check('a run past twice its bound under load that is still printing is not stopped: it lands', p.status === 0 && /past the 3s bound [2-9] time\(s\); it went on/.test(po), po);
    // Past the bound under load with NO output since the last look: no progress, stopped.
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    branch('change/slow-and-silent', 'scripts/slow-and-silent.sh', 'echo q\n');
    const n = q(['land', '--branch', 'change/slow-and-silent', '--owner', SESSION, '--checks', 'echo start; sleep 14; echo late'], {env: {WA_LANDING_CHECKS_BOUND: '3', WA_LANDING_OVERRUN_LOAD: '0', WA_STALL_S: '4', WA_STALL_POLL_S: '1'}});
    const no = n.stdout + n.stderr;
    check('a run under load with no progress (no output, no CPU) is stopped by the no-progress watchdog, as an overrun', n.status !== 0 && /checks_overrun: the checks made no progress/.test(no), no);
  }
  // THE LEASE MUST NEVER IDLE WHILE SHIPS WAIT (Fable 01/12): the board says how long it has been free with ships waiting.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    const wd = path.join(CANONICAL, '.git', 'wa-factory', 'offlease-waiters');
    fs.mkdirSync(wd, {recursive: true});
    const wf = path.join(wd, `${process.pid}.json`);
    fs.writeFileSync(wf, JSON.stringify({since: Math.floor(Date.now() / 1000), branch: 'change/idle-probe', rank: 3}));
    const st = q(['status']).stdout;
    fs.rmSync(wf, {force: true});
    check('a free lease with a ship waiting says how long it has idled', /lease idle \d+ s while [1-9]\d* wait \(lease or off-lease\)/.test(st), st);
  }
  // A WHOLE-SUITE SHIP IS PROVEN OFF THE LEASE (Fable 01/12). The fixture's ship check is a stub that plans "full":
  // the lander runs it on origin/main + the branch in the off-lease tree before queuing, records the proof, and the
  // landing then needs no retest - the lease is held for the merge and push only.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const runs = path.join(WORK, 'stub-ship-runs');
    branch('change/stub-ship', 'scripts/ship-check.sh', '#!/usr/bin/env bash\nif [ "${1:-}" = --plan ]; then echo "plan ${STUB_PLAN:-full}"; exit 0; fi\necho "$PWD" >> "${STUB_SHIP_RUNS:-/dev/null}"\ncase "$PWD" in *offlease-tree) ;; *) [ "${STUB_SLOW_ON_LEASE:-0}" = 1 ] && sleep 60 ;; esac\necho "stub ship-check green"; exit 0\n');
    const stub = q(['land', '--branch', 'change/stub-ship', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
    check('(the fixture lands its stub ship check)', stub.status === 0, stub.stdout + stub.stderr);
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    branch('change/whole-suite', 'scripts/whole-suite.sh', 'echo whole\n');
    const ship = q(['land', '--branch', 'change/whole-suite', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs}});
    const out = ship.stdout + ship.stderr;
    check('a ship whose plan is the whole suite runs it off the lease, before it queues',
      /off the lease: change\/whole-suite@[0-9a-f]+ reaches the WHOLE suite/.test(out) && out.indexOf('off the lease') < out.indexOf('enqueued'), out);
    const ran = fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n') : [];
    check('...in the off-lease tree, once', ran.length === 1 && /wa-factory\/offlease-tree$/.test(ran[0]), JSON.stringify(ran));
    check('...and lands on that proof with no retest under the lease', ship.status === 0 && /retest skipped|already proven/.test(out) && !/retest required/.test(out), out);
    check('...the proof is a record (json)', qJson(['history', '--limit', '40']).some(e => { try { const f = JSON.parse(e.detail); return e.action === 'offlease-proven' && f.branch === 'change/whole-suite' && f.merged && f.digest; } catch { return false; } }));
    check('status names the off-lease tree and the unaccounted paths', /offlease: waiting \d+, oldest \d+ s, last proof \d+ s; unaccounted paths \(24 h\): \d+/.test(q(['status']).stdout), q(['status']).stdout);

    // A NARROW SHIP SLOWER THAN THE BOUND IS NEVER A DEAD END (Fable 01/12): stopped on the lease, it is proven off
    // the lease and re-enters; with main unmoved it then lands on that proof, no second on-lease run.
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const runs2 = path.join(WORK, 'stub-ship-runs-2');
    branch('change/slow-narrow', 'scripts/slow-narrow.sh', 'echo slow\n');
    const slowShip = q(['land', '--branch', 'change/slow-narrow', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs2, STUB_PLAN: 'narrow 1 row(s)', STUB_SLOW_ON_LEASE: '1', WA_LANDING_CHECKS_BOUND: '2'}});
    const o2 = slowShip.stdout + slowShip.stderr;
    const ran2 = fs.existsSync(runs2) ? fs.readFileSync(runs2, 'utf8').trim().split('\n') : [];
    // Moved by solo/lease-never-idles (Fable 01/12 07:47): a forced re-entry proves its OWN narrow plan at the door
    // (the static tree, minutes), never in the whole-suite off-lease line.
    check('a narrow ship stopped at the bound is proven on its own plan at the door and lands', slowShip.status === 0 && /checks_overrun/.test(o2) && /ran past the holder bound; proving its own plan/.test(o2), o2);
    check('...one on-lease run (stopped), one door run, nothing after', ran2.length === 2 && !/(offlease|static|door-proof)-tree$/.test(ran2[0]) && /door-proof-tree$/.test(ran2[1]), JSON.stringify(ran2));
    check('...and it is on main', spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/slow-narrow.sh']).status === 0);
  }
  // ONE QUEUE, CLASSES (Fable 01/12: the reach fix that made six landings cheap sat fourth behind them). A holder keeps
  // the lease; a feature queues, then a speed landing queues AFTER it. On release the speed landing is granted first,
  // and the feature lands after it, on top of it. An unknown class is refused before anything queues.
  {
    const bad = q(['land', '--branch', 'change/next-waiter', '--owner', SESSION, '--class', 'urgent', '--checks', 'echo fixture-checks-ran']);
    check('an unknown class is refused by name', bad.status === 75 && /unknown_class: --class urgent/.test(bad.stdout + bad.stderr), bad.stdout + bad.stderr);
    // The cases above end their holders by the acquire's own timeout: wait until the queue is free before holding.
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    const hold = lander(['acquire', '--branch', 'change/c-holds', '--owner', SESSION, '--wait-seconds', '60']);
    const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
    branch('change/c-feature', 'docs/c-feature.md', '# feature\n');
    branch('change/c-speed', 'docs/c-speed.md', '# speed\n');
    const feature = lander(['land', '--branch', 'change/c-feature', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
    await waitFor(feature, /#(\d+)[^\n]*waiting/, 'the feature to queue first');
    const speed = lander(['land', '--branch', 'change/c-speed', '--owner', SESSION, '--class', 'speed', '--checks', 'echo fixture-checks-ran']);
    await waitFor(speed, /#(\d+)[^\n]*waiting/, 'the speed landing to queue second');
    const st = qJson(['status']);
    check('status puts the later speed landing first, and says each class',
      st.waiting[0]?.branch === 'change/c-speed' && st.waiting[0]?.class === 'speed' && st.waiting[1]?.class === 'feature', JSON.stringify(st.waiting));
    q(['release', '--id', String(holdId), '--result', 'abandoned', '--evidence', 'fixture holder done']);
    await speed.ended; await feature.ended;
    check('...both land', speed.code === 0 && feature.code === 0, speed.out + feature.out);
    const order = git(ORIGIN, 'log', '--format=%s', '--first-parent', 'refs/heads/main').split('\n');
    const iSpeed = order.findIndex(s => /c-speed/.test(s)), iFeature = order.findIndex(s => /c-feature/.test(s));
    check('...the speed landing first: the feature merged on top of it', iSpeed > iFeature && iFeature >= 0, order.slice(0, 6).join(' | '));
    const enq = qJson(['history', '--limit', '40']).filter(e => e.action === 'enqueued' && /change\/c-(speed|feature)/.test(e.detail || ''));
    check('...and the log records each class', enq.some(e => /c-speed.*class speed/.test(e.detail)) && enq.some(e => /c-feature.*class feature/.test(e.detail)), JSON.stringify(enq));
  }
  // THE MERGE TRAIN (Fable 01/12). Three landings wait behind a holder; when it lets go, the first is granted, takes the
  // other two onto its train, runs the checks ONCE on the three merges, and lands all three in one push - each with its
  // own merge commit and its own decision record; the riders' landers exit 0 naming the train.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const TRAIN = {WA_LANDING_TRAIN: '1'};
    const runs = path.join(WORK, 'train-check-runs');
    const checks = `echo "$(git rev-parse HEAD)" >> ${runs}; echo fixture-checks-ran`;
    const hold = lander(['acquire', '--branch', 'change/t-holds', '--owner', SESSION, '--wait-seconds', '60']);
    const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
    const cars = ['t1', 't2', 't3'].map(n => { branch(`change/train-${n}`, `scripts/train-${n}.sh`, `echo ${n}\n`); return n; });
    const landers = [];
    for (const n of cars) {
      const l = lander(['land', '--branch', `change/train-${n}`, '--owner', SESSION, '--checks', checks], TRAIN);
      await waitFor(l, /#(\d+)[^\n]*waiting/, `train-${n} to queue`);
      landers.push(l);
    }
    q(['release', '--id', String(holdId), '--result', 'abandoned', '--evidence', 'fixture holder done']);
    for (const l of landers) await l.ended;
    check('a train lands every car', landers.every(l => l.code === 0), landers.map(l => l.out).join('\n----\n'));
    check('...the riders\' landers say which train carried them', /landed on train #\d+/.test(landers[1].out) && /landed on train #\d+/.test(landers[2].out), landers[1].out + landers[2].out);
    const ranOn = fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n') : [];
    check('...the checks ran ONCE, on the three merges', ranOn.length === 1, JSON.stringify(ranOn));
    const fp = git(ORIGIN, 'log', '--format=%s', '--first-parent', '-3', 'refs/heads/main').trim().split('\n');
    check('...each car keeps its own merge commit, in queue order', /train-t3/.test(fp[0]) && /train-t2/.test(fp[1]) && /train-t1/.test(fp[2]), fp.join(' | '));
    const hist = qJson(['history', '--limit', '80']);
    check('...and each has its own decision record', ['t1', 't2', 't3'].every(n => {
      const row = hist.find(e => e.action === 'enqueued' && new RegExp(`change/train-${n} `).test(e.detail || ''));
      return row && hist.some(e => e.action === 'push-decided' && e.queue_id === row.queue_id);
    }), JSON.stringify(hist.filter(e => /push-decided|train/.test(e.action))));
  }
  // A RED TRAIN IS SPLIT BY REACH: the failing name reads what one rider changed; that rider is refused, the rest run
  // again and land.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const TRAIN = {WA_LANDING_TRAIN: '1'};
    const checks = 'if [ -e scripts/test-bad-train.lua ]; then printf "lua\\tscripts/test-bad-train.lua\\n" >> "$WA_SHIP_FAILED"; echo "FAIL scripts/test-bad-train.lua"; exit 1; fi; echo fixture-checks-ran';
    const hold = lander(['acquire', '--branch', 'change/r-holds', '--owner', SESSION, '--wait-seconds', '60']);
    const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
    branch('change/red-g1', 'scripts/red-g1.sh', 'echo g1\n');
    branch('change/red-bad', 'scripts/test-bad-train.lua', 'print("bad")\n');
    branch('change/red-g2', 'scripts/red-g2.sh', 'echo g2\n');
    const ls = [];
    for (const b of ['change/red-g1', 'change/red-bad', 'change/red-g2']) {
      const l = lander(['land', '--branch', b, '--owner', SESSION, '--checks', checks], TRAIN);
      await waitFor(l, /#(\d+)[^\n]*waiting/, `${b} to queue`);
      ls.push(l);
    }
    q(['release', '--id', String(holdId), '--result', 'abandoned', '--evidence', 'fixture holder done']);
    for (const l of ls) await l.ended;
    const all = ls.map(l => l.out).join('\n----\n');
    const h2 = qJson(['history', '--limit', '120']);
    const badRow = h2.find(e => e.action === 'enqueued' && /change\/red-bad /.test(e.detail || ''));
    check('a red train EJECTS the rider its failing name reads (a record, not a refusal)', badRow && h2.some(e => e.queue_id === badRow.queue_id && e.action === 'ejected' && /test-bad-train\.lua/.test(e.detail)), JSON.stringify(h2.filter(e => badRow && e.queue_id === badRow.queue_id)));
    check('...and only its own lone run refuses it', ls[1].code === 75 && /checks_failed/.test(ls[1].out) && !/ended while waiting/.test(ls[1].out), ls[1].out);
    check('...and the rest land', ls[0].code === 0 && ls[2].code === 0, all);
    check('...main has the good cars and not the bad one',
      spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/red-g1.sh']).status === 0
      && spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/red-g2.sh']).status === 0
      && spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/test-bad-train.lua']).status !== 0, all);
  }
  // A FLAKY NAME NEVER CONVICTS A RIDER (Fable 01/12). The first train run is red on a name that reads rider X's change;
  // X is ejected (not refused), the rest land, and X - whose lone run is green - lands too. While X rides, withdraw on
  // it is refused: the train may already have decided its push.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const TRAIN = {WA_LANDING_TRAIN: '1'};
    const flag = path.join(WORK, 'flaky-flag'); fs.writeFileSync(flag, 'red');
    const slept = path.join(WORK, 'flaky-slept');
    const checks = `if [ -e ${flag} ] && [ -e scripts/flaky-x.sh ]; then [ -e ${slept} ] || { touch ${slept}; sleep 8; }; rm -f ${flag}; printf "lua\\tscripts/flaky-x.sh\\n" >> "$WA_SHIP_FAILED"; echo "FAIL scripts/flaky-x.sh"; exit 1; fi; echo fixture-checks-ran`;
    const hold = lander(['acquire', '--branch', 'change/f-holds', '--owner', SESSION, '--wait-seconds', '60']);
    const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
    branch('change/flaky-h', 'scripts/flaky-h.sh', 'echo h\n');
    branch('change/flaky-x', 'scripts/flaky-x.sh', 'echo x\n');
    branch('change/flaky-y', 'scripts/flaky-y.sh', 'echo y\n');
    const ls = []; const ids = [];
    for (const b of ['change/flaky-h', 'change/flaky-x', 'change/flaky-y']) {
      const l = lander(['land', '--branch', b, '--owner', SESSION, '--checks', checks], TRAIN);
      const w = await waitFor(l, /#(\d+)[^\n]*waiting/, `${b} to queue`);
      ids.push(Number(/#(\d+)[^\n]*waiting/.exec(w)[1])); ls.push(l);
    }
    q(['release', '--id', String(holdId), '--result', 'abandoned', '--evidence', 'fixture holder done']);
    // While the train's first run sleeps, X rides: a withdraw is refused by name.
    let riding = false;
    for (let i = 0; i < 480 && !riding; i++) { riding = /riding: .*flaky-x on train/.test(q(['status']).stdout); if (!riding) await new Promise(r => setTimeout(r, 250)); }
    const wd = q(['withdraw', '--id', String(ids[1]), '--owner', SESSION, '--evidence', 'fixture: withdraw while riding']);
    check('withdraw on a riding row is refused: it is the train\'s until it returns', riding && wd.status === 75 && /riding: #\d+ is riding train #\d+; withdraw it after it returns/.test(wd.stdout + wd.stderr), wd.stdout + wd.stderr);
    // The flake clears once X is ejected (its lone run is green).
    for (let i = 0; i < 120; i++) {
      if (qJson(['history', '--limit', '60']).some(e => e.queue_id === ids[1] && e.action === 'ejected')) break;
      await new Promise(r => setTimeout(r, 500));
    }
    fs.rmSync(flag, {force: true});
    for (const l of ls) await l.ended;
    const all = ls.map(l => l.out).join('\n----\n');
    const hx = qJson(['history', '--limit', '120']).filter(e => e.queue_id === ids[1]);
    check('a flaky name ejects rider X - never refuses it', hx.some(e => e.action === 'ejected') && !hx.some(e => e.action === 'refused'), JSON.stringify(hx));
    check('...the others land on the train, and X lands alone at its turn', ls.every(l => l.code === 0) && !/landed on train/.test(ls[1].out), all);
  }
  // A LANDING-PATH SHIP ARRIVES PROVEN (Fable 01/12, #262: 978 s of lease to learn two reds). A narrow ship that
  // touches a path that rides alone is proven off the lease before it queues, not on the lease. Moved by
  // solo/lease-never-idles (Fable 01/12 07:47: "proven means their OWN plan run off the lease, never the whole-suite
  // tree line"): it is proven at the door, in the static tree, and never waits in the off-lease line. Moved again by
  // solo/sqlite-open-helper: the proof runs in its own door-proof-tree, after the static tree is released.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const runs = path.join(WORK, 'alone-ship-runs');
    branch('change/landing-path-ship', 'scripts/fast.sh', '#!/usr/bin/env bash\necho fixture-fast\n');
    const r = q(['land', '--branch', 'change/landing-path-ship', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs, STUB_PLAN: 'narrow 1 row(s)'}});
    const ranIn = fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n') : [];
    check('a narrow ship that touches the landing path is proven off the lease before it queues', r.status === 0 && /touches the landing path/.test(r.stdout + r.stderr) && ranIn.length === 1 && /door-proof-tree$/.test(ranIn[0]), r.stdout + r.stderr + JSON.stringify(ranIn));
  }
  // THE PLAN BEFORE THE LEASE (Fable 01/12: four narrow ships waited behind one whole-suite proof). With the off-lease
  // tree's lease held by someone else, a narrow ship still learns its plan at the door and queues at once.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const items = path.join(CANONICAL, '.git', 'wa-factory');
    fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
    const leaseLib = path.join(path.dirname(CLI), 'lib', 'sqlite-lease.mjs');
    const holder = spawn(process.execPath, ['-e', `import(${JSON.stringify(leaseLib)}).then(m => { m.holdLease(${JSON.stringify(items)}, 'offlease-tree'); console.log('held'); setInterval(() => {}, 1000); })`], {stdio: ['ignore', 'pipe', 'inherit']});
    await new Promise(r => holder.stdout.once('data', r));
    try {
      branch('change/narrow-door', 'scripts/narrow-door.sh', 'echo n\n');
      const started = Date.now();
      const r = q(['land', '--branch', 'change/narrow-door', '--owner', SESSION], {env: {STUB_PLAN: 'narrow 1 row(s)'}});
      check('a narrow ship learns its plan at the door and never waits for the off-lease tree', r.status === 0 && /learned at the door/.test(r.stdout + r.stderr) && Date.now() - started < 60000, r.stdout + r.stderr);
    } finally { holder.kill('SIGKILL'); }
  }
  // THE OFF-LEASE LINE (Fable 01/12): with the first tree busy and nothing heavy beside it, a whole-suite ship takes the
  // SECOND tree; with both busy, the line is class order - a speed ship that came later is proven before a feature.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const items = path.join(CANONICAL, '.git', 'wa-factory');
    fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
    const leaseLib = path.join(path.dirname(CLI), 'lib', 'sqlite-lease.mjs');
    const holdSlot = name => { const h = spawn(process.execPath, ['-e', `import(${JSON.stringify(leaseLib)}).then(m => { m.holdLease(${JSON.stringify(items)}, ${JSON.stringify(name)}); console.log('held'); setInterval(() => {}, 1000); })`], {stdio: ['ignore', 'pipe', 'inherit']}); return new Promise(r => h.stdout.once('data', () => r(h))); };
    const runs = path.join(WORK, 'slot-runs');
    const h1 = await holdSlot('offlease-tree');
    try {
      branch('change/slot-two', 'scripts/slot-two.sh', 'echo s\n');
      const r = q(['land', '--branch', 'change/slot-two', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs, STUB_PLAN: 'full'}});
      const ran = fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n') : [];
      check('a whole-suite ship takes the second off-lease tree while the first is busy', r.status === 0 && ran.some(d => /offlease-tree-2$/.test(d)), r.stdout + r.stderr + JSON.stringify(ran));
      const h2 = await holdSlot('offlease-tree-2');
      try {
        git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
        branch('change/line-feature', 'scripts/line-feature.sh', 'echo f\n');
        branch('change/line-speed', 'scripts/line-speed.sh', 'echo s\n');
        const lf = lander(['land', '--branch', 'change/line-feature', '--owner', SESSION], {STUB_SHIP_RUNS: runs, STUB_PLAN: 'full'});
        await waitFor(lf, /waits for an off-lease tree/, 'the feature to wait for a tree');
        const ls = lander(['land', '--branch', 'change/line-speed', '--class', 'speed', '--owner', SESSION], {STUB_SHIP_RUNS: runs, STUB_PLAN: 'full'});
        await waitFor(ls, /waits for an off-lease tree/, 'the speed ship to wait for a tree');
        h2.kill('SIGKILL');
        await ls.ended; await lf.ended;
        const proven = qJson(['history', '--limit', '80']).filter(e => e.action === 'offlease-proven').map(e => JSON.parse(e.detail).branch);
        const iS = proven.indexOf('change/line-speed'), iF = proven.indexOf('change/line-feature');
        // history is newest first: the speed ship was proven first, so it sits LATER in this list
        check('...and the off-lease line is class order: the later speed ship is proven before the earlier feature', iS >= 0 && iF >= 0 && iS > iF && ls.code === 0 && lf.code === 0, JSON.stringify(proven) + ls.out + lf.out);
      } finally { h2.kill('SIGKILL'); }
    } finally { h1.kill('SIGKILL'); }
  }
  // STATIC FACTS AT THE DOOR (Fable 01/12: #242 held the lease 1944 s to learn orphan-tests). A branch that fails a
  // static check is refused BEFORE it queues; with the door off, the lease runs the static checks FIRST, before the
  // suite ever starts.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const ran = path.join(WORK, 'static-suite-ran');
    branch('change/static-red', 'scripts/wit-lint.sh', 'echo "wit-lint: fixture finding"; exit 1\n');
    const door = q(['land', '--branch', 'change/static-red', '--owner', SESSION, '--checks', `touch ${ran}`]);
    const enq = qJson(['history', '--limit', '40']).some(e => e.action === 'enqueued' && /change\/static-red /.test(e.detail || ''));
    check('a static finding is refused at the door, before the row queues', door.status === 75 && /static_failed: .*before it queues.*wit-lint: fixture finding/.test(door.stderr) && !enq && !fs.existsSync(ran), door.stdout + door.stderr);
    branch('change/static-red-lease', 'scripts/lint-wit-async.mjs', 'console.log("wit-async: fixture finding"); process.exit(1);\n');
    const onLease = spawnSync(process.execPath, [CLI, 'land', '--branch', 'change/static-red-lease', '--owner', SESSION, '--checks', `touch ${ran}`, '--repo', CANONICAL], {env: {...ENV, WA_LANDING_STATIC_DOOR: '0'}, encoding: 'utf8'});
    check('...and on the lease the static checks run first: refused before the suite starts', onLease.status === 75 && /static_failed/.test(onLease.stderr) && !fs.existsSync(ran), onLease.stdout + onLease.stderr);
    check('...and the board says a lease was spent on a static fact', /refused after holding the lease on a static check \(24 h\) 1 - RED/.test(q(['status']).stdout + q(['status']).stderr), q(['status']).stdout);
  }
  // A WAITER NEVER DECIDES WITH OLD CODE (Fable 01/12). A lander waits; main's queue code changes under it; the next
  // grant is made by the new code - the waiter re-executed itself from a snapshot of main, same row, same place.
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    const hold = lander(['acquire', '--branch', 'change/x-holds', '--owner', SESSION, '--wait-seconds', '60']);
    const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
    branch('change/reexec', 'scripts/reexec.sh', 'echo r\n');
    git(CANONICAL, 'checkout', '-q', 'main');
    // A SHIP (no --checks): after the re-exec its checks are main's scripts/ship-check.sh in the CANONICAL checkout,
    // not anything next to the snapshot, which holds only the queue's code.
    const shipRuns = path.join(WORK, 'reexec-ship-runs');
    const w = lander(['land', '--branch', 'change/reexec', '--owner', SESSION], {STUB_SHIP_RUNS: shipRuns, STUB_PLAN: 'narrow 1 row(s)'});
    const wId = Number(/#(\d+)[^\n]*waiting/.exec(await waitFor(w, /#(\d+)[^\n]*waiting/, 'the waiter to queue'))[1]);
    // main's queue code moves: the queue's own files, one line different.
    // + sqlite-open.mjs (solo/sqlite-open-helper): the queue's code imports it, so main's snapshot carries it.
    const files = ['scripts/landing-queue.mjs', 'scripts/lib/landing-queue.mjs', 'scripts/lib/sqlite-lease.mjs', 'scripts/lib/ship-select.mjs', 'scripts/lib/deploy-' + 'gate.mjs', 'scripts/lib/landing-baseline.mjs', 'scripts/lib/sqlite-open.mjs', 'scripts/lib/door-slots.mjs'];
    const src = path.resolve(path.dirname(CLI), '..');
    for (const f of files) { fs.mkdirSync(path.dirname(path.join(CANONICAL, f)), {recursive: true}); fs.copyFileSync(path.join(src, f), path.join(CANONICAL, f)); }
    fs.appendFileSync(path.join(CANONICAL, 'scripts/landing-queue.mjs'), '\n// fixture: the queue code moved\n');
    git(CANONICAL, 'add', '-A'); git(CANONICAL, 'commit', '-q', '-m', 'fixture: the queue code moves');
    git(CANONICAL, 'push', '-q', 'origin', 'main');
    q(['release', '--id', String(holdId), '--result', 'abandoned', '--evidence', 'fixture holder done']);
    await w.ended;
    const h = qJson(['history', '--limit', '60']).filter(e => e.queue_id === wId);
    const at = a => h.findIndex(e => e.action === a);
    check('a waiter whose queue code moved on main re-executes before it can grant', /re-executing this lander/.test(w.out) && at('reexec') >= 0, w.out + JSON.stringify(h));
    check('...the grant is made by the new code, on the same row', at('granted') >= 0 && h.every(e => e.queue_id === wId) && h.filter(e => e.action === 'enqueued').length === 1 && /resumed by a re-executed lander/.test(w.out), JSON.stringify(h));
    check('...and it lands', w.code === 0 && /landed/.test(w.out), w.out);
    const shipCwd = fs.existsSync(shipRuns) ? fs.readFileSync(shipRuns, 'utf8').trim().split('\n') : [];
    check('...its ship check ran from the canonical checkout, after the re-exec', shipCwd.length >= 1 && shipCwd.every(d => fs.realpathSync(d) === fs.realpathSync(CANONICAL)), JSON.stringify(shipCwd));
    // Put main back to a tree without the queue's code, so the case below is not run by a snapshot.
    for (const f of files) fs.rmSync(path.join(CANONICAL, f), {force: true});
    git(CANONICAL, 'add', '-A'); git(CANONICAL, 'commit', '-q', '-m', 'fixture: no queue code on main again');
    git(CANONICAL, 'push', '-q', 'origin', 'main');
  }
    // THE WORKER IS THE PROVER (lease-is-seconds, Fable 01/12). Measured on this node (landing-queue log #280-#296): 10
  // of 12 landings held the lease 223-1522 s, median 325 s, because the merged tree's checks ran ON the lease. So the
  // proof moves to the worker's own tree, as a command: `prove` merges the main the branch would land on into the
  // branch (job 1a), runs the ship check for its plan there at low priority (job 1b), hands the failing rows back with
  // the rounds counted (job 1c), or records the proof for the merged tree (job 1d). The landing that follows holds the
  // lease for the merge and the push only (job 2); a proof that no longer covers the tree - a commit after it, or main
  // moved since - never counts, and the tree is re-proven OFF the lease, for what moved (jobs 3 and 4).
  {
    for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    // Another lander's move of main: SIDE is caught up first, because a landing in this block has moved origin/main.
    const moveMain = (file, content, message) => {
      try { git(SIDE, 'pull', '-q', '--ff-only', 'origin', 'main'); } catch {}
      fs.mkdirSync(path.dirname(path.join(SIDE, file)), {recursive: true});
      fs.writeFileSync(path.join(SIDE, file), content);
      git(SIDE, 'add', '-A');
      git(SIDE, 'commit', '-q', '-m', message);
      git(SIDE, 'push', '-q', 'origin', 'main');
      // The canonical checkout follows origin/main before a landing, as every other case in this file does: an
      // acquire refuses a canonical tree that is behind it (recoverUnpushed, 'diverged').
      git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
    };
    const STUB = '#!/usr/bin/env bash\nif [ "${1:-}" = --plan ]; then echo "plan ${STUB_PLAN:-narrow 1 row(s)}"; exit 0; fi\necho "$PWD" >> "${STUB_SHIP_RUNS:-/dev/null}"\necho "${WA_SHIP_BASE_NAME:-}" >> "${STUB_SHIP_BASES:-/dev/null}"\nif [ "${STUB_PROVE_RED:-0}" = 1 ]; then printf "lua\\tscripts/test-prove-red.lua\\n" >> "${WA_SHIP_FAILED:-/dev/null}"; echo "FAIL scripts/test-prove-red.lua"; exit 1; fi\necho "stub ship-check green"; exit 0\n';
    const prove = (name, tree, env = {}) => spawnSync(process.execPath, [CLI, 'prove', '--branch', name, '--worktree', tree, '--owner', SESSION, '--repo', CANONICAL],
      {encoding: 'utf8', env: {...ENV, ...env}, timeout: 180000});
    const runsOf = file => (fs.existsSync(file) ? fs.readFileSync(file, 'utf8').trim().split('\n').filter(Boolean) : []);

    // (1a, 1b, 1d, 2) A worker proves its branch; the landing then merges and pushes only.
    branch('change/prove', 'scripts/ship-check.sh', STUB);
    const runs = path.join(WORK, 'prove-runs');
    const TREE = path.join(WORK, 'worker-tree-prove');
    git(CANONICAL, 'worktree', 'add', '-q', TREE, 'change/prove');
    moveMain('docs/prove-main.md', '# main moved before the proof\n', 'fixture: main moves before the worker proves');
    const beforeProve = git(CANONICAL, 'rev-parse', 'change/prove').trim();
    const bases = path.join(WORK, 'prove-bases');
    const proved = prove('change/prove', TREE, {STUB_SHIP_RUNS: runs, STUB_SHIP_BASES: bases});
    const provedOut = proved.stdout + proved.stderr;
    check('prove merges the main the branch would land on into the branch (job 1a)',
      proved.status === 0 && /merged origin\/main [0-9a-f]{12} into the branch at [0-9a-f]{12}[^\n]*\(job 1a\)/.test(provedOut)
      && git(CANONICAL, 'rev-parse', 'change/prove').trim() !== beforeProve
      && /^merge origin\/main \([0-9a-f]{12}\) into change\/prove$/.test(git(CANONICAL, 'log', '-1', '--format=%s', 'change/prove').trim()), provedOut);
    // AMENDMENT 2 (01/12 18:41Z): the merge reaches main, so it is authored and committed as the repository's own
    // identity - the one the lander's commits have - never an invented one.
    check('...and the merge commit carries the repository identity, author and committer (amendment 2)',
      git(CANONICAL, 'log', '-1', '--format=%an|%ae|%cn|%ce', 'change/prove').trim()
        === 'Magaav|73175452+Magaav@users.noreply.github.com|Magaav|73175452+Magaav@users.noreply.github.com',
      git(CANONICAL, 'log', '-1', '--format=%an|%ae|%cn|%ce %s', 'change/prove').trim());
    check('...runs the ship check for its plan in the WORKER tree, at low priority (job 1b)',
      /plan narrow 1 row\(s\), running bash scripts\/ship-check.sh in .*worker-tree-prove at low priority/.test(provedOut)
      && runsOf(runs).length === 1 && fs.realpathSync(runsOf(runs)[0]) === fs.realpathSync(TREE), provedOut + JSON.stringify(runsOf(runs)));
    check('...in a base tree of its own, so no other proof slot can hold its red-row re-run (amendment 16:00Z)',
      runsOf(bases).length === 1 && runsOf(bases)[0] === 'ship-base-work-1', JSON.stringify(runsOf(bases)));
    check('...and records the proof for the merged tree (job 1d: the tree sha, written by the run)',
      /green in \d+s on origin\/main [0-9a-f]{12} \+ the branch/.test(provedOut)
      && qJson(['history', '--limit', '40']).some(e => { try { const f = JSON.parse(e.detail); return e.action === 'worker-proven' && f.branch === 'change/prove' && f.merged && f.base && f.digest; } catch { return false; } }), provedOut);
    const landed = q(['land', '--branch', 'change/prove', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs}});
    const landedOut = landed.stdout + landed.stderr;
    const landedId = rowIdOf(landedOut);
    const phases = qJson(['history', '--limit', '40']).filter(e => e.action === 'phases' && e.queue_id === landedId).map(e => { try { return JSON.parse(e.detail); } catch { return {}; } });
    check('a landing on a worker-proven branch holds the lease for the merge and the push only (job 2)',
      landed.status === 0 && /the worker proved [0-9a-f]{12} in its own tree/.test(landedOut) && /merges and pushes only/.test(landedOut)
      && !/retest required/.test(landedOut) && runsOf(runs).length === 1, landedOut);
    check('...and its phases row spends nothing on checks', phases.length > 0 && phases.every(p => !Number(p.checks)), JSON.stringify(phases));

    // (4) A COMMIT AFTER THE PROOF VOIDS IT. The branch tip is another tree, so the proof does not cover what would be
    // pushed; the door proves it again, off the lease, and the landing is still a merge and a push.
    branch('change/prove-moved', 'docs/prove-moved.md', '# moves\n');
    const runs2 = path.join(WORK, 'prove-runs-2');
    const TREE2 = path.join(WORK, 'worker-tree-moved');
    git(CANONICAL, 'worktree', 'add', '-q', TREE2, 'change/prove-moved');
    const bases2 = path.join(WORK, 'prove-bases-2');
    check('(the fixture proves a second branch)', prove('change/prove-moved', TREE2, {STUB_SHIP_RUNS: runs2, STUB_SHIP_BASES: bases2}).status === 0);
    fs.writeFileSync(path.join(TREE2, 'lua/core/prove-moved.lua'), 'return 3\n');
    git(TREE2, 'add', '-A');
    git(TREE2, 'commit', '-q', '-m', 'change/prove-moved: a commit after the proof');
    const movedLand = q(['land', '--branch', 'change/prove-moved', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs2, STUB_SHIP_BASES: bases2}});
    const movedOut = movedLand.stdout + movedLand.stderr;
    check('a commit after the proof voids it - and the branch still lands',
      movedLand.status === 0 && /the worker's proof is for [0-9a-f]{12} and the branch has moved since - a commit after a proof voids it/.test(movedOut), movedOut);
    check('...the tree that lands is proven OFF the lease, not on it',
      runsOf(runs2).length === 2 && /door-proof-tree$/.test(runsOf(runs2)[1]) && !runsOf(runs2).some(dir => fs.realpathSync(dir) === fs.realpathSync(CANONICAL)), JSON.stringify(runsOf(runs2)) + movedOut);
    check('...and the door re-proves it in a base tree of its own (amendment 16:00Z)', JSON.stringify(runsOf(bases2)) === JSON.stringify(['ship-base-work-1', 'ship-base-door-1']), JSON.stringify(runsOf(bases2)));

    // (3) MAIN MOVES UNDER A PROOF: only what moved is proven again, in a proof tree, and the landing is still a merge.
    branch('change/prove-upstream', 'docs/prove-upstream.md', '# upstream\n');
    const runs3 = path.join(WORK, 'prove-runs-3');
    const TREE3 = path.join(WORK, 'worker-tree-upstream');
    git(CANONICAL, 'worktree', 'add', '-q', TREE3, 'change/prove-upstream');
    check('(the fixture proves a third branch)', prove('change/prove-upstream', TREE3, {STUB_SHIP_RUNS: runs3}).status === 0);
    const provenTree = git(CANONICAL, 'rev-parse', 'change/prove-upstream').trim();
    moveMain('lua/core/prove-upstream-main.lua', 'return 4\n', 'fixture: main moves after the proof');
    const upLand = q(['land', '--branch', 'change/prove-upstream', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs3}});
    const upOut = upLand.stdout + upLand.stderr;
    check('main moving under a proof re-proves it, in a proof tree, for what moved (job 3)',
      upLand.status === 0 && /was proven, and main moved since/.test(upOut)
      && new RegExp('the diff is from ' + provenTree.slice(0, 12) + ', where it was last proven').test(upOut)
      && runsOf(runs3).length === 2 && /door-proof-tree$/.test(runsOf(runs3)[1]), upOut + JSON.stringify(runsOf(runs3)));
    check('...and that landing spends the lease on the merge and the push only', !/retest required/.test(upOut), upOut);

    // (amendment 01/12 16:00Z) The off-lease line's red-row re-run is in the SLOT's base tree: measured 16:00Z, an
    // off-lease ship-check waited 40+ min on the one ship-base-background lock another slot's confirmation held.
    // A TEST-RELEVANT change: a docs-only branch's tree digest is main's own, which the earlier rows have already
    // proven (a docs move cannot change a check), so the off-lease line would rightly skip it.
    branch('change/prove-full', 'lua/core/prove-full.lua', 'return 5\n');
    const runs4 = path.join(WORK, 'prove-runs-4');
    const bases4 = path.join(WORK, 'prove-bases-4');
    const full = q(['land', '--branch', 'change/prove-full', '--owner', SESSION], {env: {STUB_PLAN: 'full', STUB_SHIP_RUNS: runs4, STUB_SHIP_BASES: bases4}});
    check('an off-lease proof takes the base tree of its own slot',
      full.status === 0 && runsOf(bases4).length === 1 && /^ship-base-offlease-[12]$/.test(runsOf(bases4)[0]) && /offlease-tree/.test(runsOf(runs4)[0] || ''),
      full.stdout + full.stderr + JSON.stringify(runsOf(bases4)) + JSON.stringify(runsOf(runs4)));

    // (1c) RED ROWS COME BACK TO THE SAME WORKER, BOUNDED: three rounds, then the status line says needs a human.
    branch('change/prove-red', 'docs/prove-red.md', '# red\n');
    const TREE4 = path.join(WORK, 'worker-tree-red');
    git(CANONICAL, 'worktree', 'add', '-q', TREE4, 'change/prove-red');
    const reds = [];
    for (let round = 1; round <= 3; round++) reds.push(prove('change/prove-red', TREE4, {STUB_PROVE_RED: '1'}));
    const redOut = reds.map(r => r.stdout + r.stderr).join('\n---\n');
    check('a red prove hands the failing rows back, with its round',
      reds.every(r => r.status === 1) && /RED in \d+s \(round 1 of 3\) - fix the rows below/.test(redOut) && /red: scripts\/test-prove-red\.lua/.test(redOut), redOut);
    check('...the third round says NEEDS A HUMAN', /round 3 of 3\) - NEEDS A HUMAN/.test(redOut), redOut);
    const redStatus = q(['status']).stdout;
    check('...and the status line counts the rounds and the branch that needs a human',
      /worker proofs \(24 h\): \d+ proven, \d+ red round\(s\), rounds 3 per branch; needs a human: 1 \(change\/prove-red\) - RED/.test(redStatus), redStatus);
    check('(the fixture proves it green after the rounds)', prove('change/prove-red', TREE4).status === 0);
    const greenStatus = q(['status']).stdout;
    check('...and a green proof takes the branch off the needs-a-human line', /needs a human: 0/.test(greenStatus), greenStatus);

    // (1a, conflict) A CONFLICT GOES BACK TO THE SAME WORKER, NAMED, AND NOTHING IS PROVEN.
    branch('change/prove-conflict', 'docs/a.md', '# branch side\n');
    const TREE5 = path.join(WORK, 'worker-tree-conflict');
    git(CANONICAL, 'worktree', 'add', '-q', TREE5, 'change/prove-conflict');
    const conflictTip = git(CANONICAL, 'rev-parse', 'change/prove-conflict').trim();
    moveMain('docs/a.md', '# main side\n', 'fixture: a conflicting main move');
    const conflicted = prove('change/prove-conflict', TREE5);
    const conflictOut = conflicted.stdout + conflicted.stderr;
    check('a conflict comes back to the same worker with its paths, and nothing is proven',
      conflicted.status === 75 && /prove_conflict: origin\/main [0-9a-f]{12} does not merge into change\/prove-conflict \(round 1 of 3\)/.test(conflictOut)
      && /docs\/a\.md/.test(conflictOut) && git(CANONICAL, 'rev-parse', 'change/prove-conflict').trim() === conflictTip
      && git(TREE5, 'status', '--porcelain').trim() === ''
      && !qJson(['history', '--limit', '40']).some(e => { try { return e.action === 'worker-proven' && JSON.parse(e.detail).branch === 'change/prove-conflict'; } catch { return false; } }), conflictOut);

    // A TREE WITH NO SHIP CHECK HAS NO PLAN TO RUN: refused by name, before anything is merged into the branch.
    branch('change/prove-noship', 'docs/prove-noship.md', '# no ship check\n');
    git(CANONICAL, 'checkout', '-q', 'change/prove-noship');
    try { git(CANONICAL, 'rm', '-q', 'scripts/ship-check.sh'); } catch {}
    git(CANONICAL, 'commit', '-q', '-m', 'change/prove-noship: no ship check in this tree');
    git(CANONICAL, 'checkout', '-q', 'main');
    const TREE6 = path.join(WORK, 'worker-tree-noship');
    git(CANONICAL, 'worktree', 'add', '-q', TREE6, 'change/prove-noship');
    const noShipTip = git(CANONICAL, 'rev-parse', 'change/prove-noship').trim();
    const noShip = prove('change/prove-noship', TREE6);
    check('a tree with no ship check is refused by name, before anything is merged',
      noShip.status === 75 && /prove_no_ship_check/.test(noShip.stdout + noShip.stderr) && git(CANONICAL, 'rev-parse', 'change/prove-noship').trim() === noShipTip,
      noShip.stdout + noShip.stderr);

    // NO IDENTITY, NO MERGE (amendment 2): a repository with no configured identity refuses the proof, before any
    // merge is made. Both configs are blanked for the length of one call, and restored at once.
    branch('change/prove-noid', 'docs/prove-noid.md', '# no identity\n');
    const TREE7 = path.join(WORK, 'worker-tree-noid');
    git(CANONICAL, 'worktree', 'add', '-q', TREE7, 'change/prove-noid');
    const noIdTip = git(CANONICAL, 'rev-parse', 'change/prove-noid').trim();
    const blankHome = path.join(WORK, 'home-no-identity');
    fs.mkdirSync(blankHome, {recursive: true});
    let noId;
    try {
      git(CANONICAL, 'config', '--unset', 'user.name');
      git(CANONICAL, 'config', '--unset', 'user.email');
      noId = prove('change/prove-noid', TREE7, {HOME: blankHome, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_SYSTEM: '/dev/null'});
    } finally {
      try { git(CANONICAL, 'config', 'user.name', 'Magaav'); } catch {}
      try { git(CANONICAL, 'config', 'user.email', '73175452+Magaav@users.noreply.github.com'); } catch {}
    }
    check('a repository with no identity is refused by name, and nothing is merged',
      noId.status === 75 && /prove_no_identity: .*has no identity configured/.test(noId.stdout + noId.stderr)
        && git(CANONICAL, 'rev-parse', 'change/prove-noid').trim() === noIdTip,
      noId.stdout + noId.stderr);


    // A BOUND ON CONCURRENT PROVES (amendment 2): WA_PROVE_SLOTS at a time, a slot for each, its own base tree each,
    // and a third prove that waits and says whose work it is waiting for. The stub holds until the test lets go.
    {
      const HOLD_STUB = '#!/usr/bin/env bash\nif [ "${1:-}" = --plan ]; then echo "plan narrow 1 row(s)"; exit 0; fi\necho "$PWD" >> "${STUB_SHIP_RUNS:-/dev/null}"\necho "${WA_SHIP_BASE_NAME:-}" >> "${STUB_SHIP_BASES:-/dev/null}"\ni=0; while [ ! -e "${STUB_PROVE_HOLD:-/nonexistent}" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done\necho "stub ship-check green"; exit 0\n';
      const hold = path.join(WORK, 'prove-slot-hold');
      const slotRuns = path.join(WORK, 'prove-slot-runs');
      const slotBases = path.join(WORK, 'prove-slot-bases');
      const slotEnv = {WA_PROVE_SLOTS: '2', STUB_PROVE_HOLD: hold, STUB_SHIP_RUNS: slotRuns, STUB_SHIP_BASES: slotBases};
      const trees = [];
      for (const n of ['1', '2', '3']) {
        branch('change/slot-' + n, 'scripts/ship-check.sh', HOLD_STUB);
        const tree = path.join(WORK, 'worker-tree-slot-' + n);
        git(CANONICAL, 'worktree', 'add', '-q', tree, 'change/slot-' + n);
        trees.push(tree);
      }
      const proves = ['1', '2', '3'].map((n, i) => lander(['prove', '--branch', 'change/slot-' + n, '--worktree', trees[i], '--owner', SESSION], slotEnv));
      // Which of the three waits is a race, not a fact: wait for ANY of them to say it, so the row measures the
      // bound and the line, not the scheduler.
      let waited = '';
      for (let i = 0; i < 600 && !waited; i++) {
        const said = proves.find(p => /waiting for a prove slot/.test(p.out));
        if (said) waited = said.out; else await new Promise(r => setTimeout(r, 100));
      }
      check('a third prove waits for a slot, one line, naming the two it waits for',
        /waiting for a prove slot \(2 at a time\): change\/slot-\d \(pid \d+, \d+ s\), change\/slot-\d \(pid \d+, \d+ s\)/.test(waited), waited);
      for (let i = 0; i < 120 && runsOf(slotRuns).length < 2; i++) await new Promise(r => setTimeout(r, 100));
      check('...and only two ship checks run while both slots are taken', runsOf(slotRuns).length === 2, JSON.stringify(runsOf(slotRuns)));
      fs.writeFileSync(hold, 'go');
      for (const p of proves) await p.ended;
      const slotNames = runsOf(slotBases);
      check('...then all three run, each in the base tree of its slot',
        proves.every(p => p.code === 0) && runsOf(slotRuns).length === 3
          && slotNames.length === 3 && new Set(slotNames).size === 2 && slotNames.every(n => /^ship-base-work-[12]$/.test(n)),
        proves.map(p => p.code).join(',') + ' ' + JSON.stringify(slotNames) + proves.map(p => p.out).join('\n'));
    }

    // A DIRTY TREE HAS NO SHA TO PROVE: the proof names the tree, so uncommitted work is refused by name.
    fs.writeFileSync(path.join(TREE, 'docs/prove-dirty.md'), '# uncommitted\n');
    const dirty = prove('change/prove', TREE);
    check('prove refuses a dirty tree by name: a proof names the tree it ran on',
      dirty.status === 75 && /prove_dirty: .*uncommitted change\(s\): \?\? docs\/prove-dirty\.md/.test(dirty.stdout + dirty.stderr), dirty.stdout + dirty.stderr);
  }

// A GATE THAT CANNOT BE RUN IS UNKNOWN, NOT A DRIFTING PIN (28/11). The gate is executed from the CANONICAL
// checkout (landing-queue.mjs runs `bash <canonical>/scripts/landing-component-gate.sh`), so the case is a
// canonical tree without it - not a branch that deletes it, which changes nothing. Before the fix the spawn
// exited 127 and the queue blamed a pin nobody had compared to anything. LAST on purpose: it moves the
// fixture's main under every case above.
{
  fs.unlinkSync(path.join(CANONICAL, 'scripts/landing-component-gate.sh'));
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', 'fixture: no component gate in this tree');
  git(CANONICAL, 'push', '-q', 'origin', 'main');
  const noGate = q(['land', '--branch', 'change/proven', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a tree whose component-pin gate cannot be run is refused as unknown, not as drift',
    noGate.status === 75 && /component_gate_unknown/.test(noGate.stderr) && !/component_not_reproducible/.test(noGate.stderr),
    noGate.stdout + noGate.stderr);
}

console.log(`landing queue: ${passed} checks passed in ${Math.round((Date.now() - started) / 1000)}s`);
  console.log(`fixture kept for evidence: ${WORK}`);
} catch (error) {
  console.error(`landing queue: FAILED after ${passed} checks: ${error.message}`);
  console.error(`fixture for diagnosis: ${WORK}`);
  process.exitCode = 1;
}
