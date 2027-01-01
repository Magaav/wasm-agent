#!/usr/bin/env node
// THE FIXTURE THE LANDING QUEUE'S EVIDENCE IS MEASURED ON (split 01/12). It is a real repository with a real bare
// remote, a real queue database and real processes - no mock of the thing under test. It was ONE row of 202 checks and
// 535 s (measured 01/12 09:44 and again at 07:47Z the same day); the checks are now seven rows by subject
// (scripts/test-landing-queue*.mjs, wired in scripts/fast.sh), and each row calls createQueueFixture() for itself, so
// the rows run in parallel and share nothing: its own origin, canonical checkout, side checkout, home (with a lane
// token), ledger and temp dir.
//
// What the fixture gives a case is what the one file gave it, in the same order and with the same meaning.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import {spawn, spawnSync} from 'node:child_process';
import {DatabaseSync} from 'node:sqlite';
import {fileURLToPath} from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const CLI = path.join(REPO, 'scripts', 'landing-queue.mjs');

// THE ROW JUDGES THE LANE FROM OUTSIDE A SESSION (Fable 26/11): `land` refuses a process that runs under a `wa` CLI -
// that is the guard - and this row's parent IS one when it is started from a chat (a person's run, an agent's run, the
// runner when the orchestrator drives it). The gate starts it from plain bash and never reaches this branch. From a
// session the row detaches ONCE with `setsid`, so the same file judges the same thing in both places instead of
// skipping its own subject; both halves say which shape ran.
//
// A PART CALLS IT FIRST, with its own import.meta.url: the re-exec has to start the PART, not this file.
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
// A DETACHED RUN STILL OWES THE RUNNER ITS VERDICT (measured 01/12). `setsid --fork` was called and the row exited on
// its status line, which setsid prints at once: under a session the row reported "ok (50ms)" while the checks ran on in
// a process fast.sh later killed as a leak (`fast: LEAK pid ... outlived its row and is stopped`) - a green row that had
// proved nothing, and one that would have become seven. So the detached run writes its exit code where this process can
// read it, and this process does not exit until it does.
const STATUS_FILE = 'WA_LANE_TEST_STATUS';
const STATUS_WAIT_MS = 900000; // longer than any row's own watchdog: a row that hangs is named by the runner, not here
export async function detachUnderWaCli(entryUrl) {
  if (process.env.WA_LANE_TEST_DETACHED) return;
  const ancestor = underWaCli();
  if (!ancestor) return;
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-lane-status-'));
  const status = path.join(dir, `status-${process.pid}`);
  console.log(`landing queue: this run is under ${ancestor}, and a land refuses that; detaching once so the lane cases judge a real lane`);
  spawnSync('setsid', ['--fork', process.execPath, fileURLToPath(entryUrl), ...process.argv.slice(2)],
    {stdio: 'inherit', env: {...process.env, WA_LANE_TEST_DETACHED: '1', [STATUS_FILE]: status}});
  const deadline = Date.now() + STATUS_WAIT_MS;
  while (Date.now() < deadline) {
    if (fs.existsSync(status)) {
      const code = Number(fs.readFileSync(status, 'utf8').trim());
      fs.rmSync(dir, {recursive: true, force: true});
      process.exit(Number.isFinite(code) ? code : 1);
    }
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  console.error(`landing queue: the detached run never reported its verdict within ${STATUS_WAIT_MS / 1000}s; nothing was proved`);
  process.exit(1);
}

// One fixture per row: everything a case may touch, and the six helpers every part used in the one file.
export function createQueueFixture({part}) {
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
  // EVERY WORKER MARKER THE QUEUE REFUSES A LAND ON (scripts/lib/lane-guard.mjs, LANE_MARKERS + WASM_AGENT_IN_TURN):
  // the fixture is a lane, so it must look like one. Found the hard way on 01/12: the row was run inside a turn, the
  // ambient WASM_AGENT_IN_TURN=1 survived (only two of the five were deleted), and `land` refused every case with
  // "land from a worker ... is refused" - six rows red for an environment the runner never meant to hand them. The
  // cases that TEST a marker set it explicitly per call, which still wins over this.
  delete ENV.WASM_AGENT_SESSION_ID;
  delete ENV.WA_SESSION_ID;
  delete ENV.WA_SESSION;
  delete ENV.WA_MISSION;
  delete ENV.WASM_AGENT_IN_TURN;
  delete ENV.WA_LANDING_QUEUE_DIR;
  // A fresh fixture starts its own queue. The parent lander may have exhausted
  // its five re-execs before starting main health. Keep its depth out of this queue.
  delete ENV.WA_LANDING_REEXEC_DEPTH;
  delete ENV.WA_LANDING_NO_REEXEC;
  // A FIXTURE NEVER NOTES A REAL SESSION (session-control C): a prove or an act by another session tells the starter with
  // `wa session note`; here that binary is `true` unless a case names its own stub.
  ENV.WA_FACTORY_NOTE_BIN = 'true';
  ENV.WA_FACTORY_EVENT_BIN = 'true';
  delete ENV.WA_FACTORY_PROOF_ATTEMPT;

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
      await new Promise(resolve => setTimeout(resolve, 25));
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

  // THE QUEUE TO BE FREE, ASKED FOR AT THE EVENT (measured 01/12): the case blocks used to ask `status` once a second and
  // pay a whole second for an answer that arrives in 30 ms - 13 of them in one run. Same question, asked four times a
  // second, and the bound is the old one (90 polls), so no wait can last longer than it did before.
  async function waitUntilFree() {
    for (let i = 0; i < 90; i++) {
      if (qJson(['status']).verdict === 'free') return;
      await new Promise(r => setTimeout(r, 250));
    }
  }
  // A HOLDER THE FIXTURE RELEASES ITSELF. The row belongs to SESSION, so the release must name that owner: without
  // `--owner` the queue refuses it (not_your_lease, exit 75), the fixture ignored the refusal, and the holder then lived
  // its whole 60 s `--wait-seconds` lease while the next case waited for the tree. Seven releases did that, and they were
  // 420 s of the file's 535 s (measured 01/12 07:47Z). A refused release is a broken fixture, so this one throws.
  function endHolder(id) {
    const result = q(['release', '--id', String(id), '--owner', SESSION, '--result', 'abandoned', '--evidence', 'fixture holder done']);
    if (result.status !== 0) throw new Error(`release #${id} failed: ${result.stderr || result.stdout}`);
    return result;
  }
  // EVERY PART ENDS THE SAME WAY: its own checks, its own fixture, one line naming the row and its count, and on a red the
  // fixture kept for diagnosis (the address the one-file suite printed).
  const label = `landing queue (${part})`;
  async function run(body) {
    try {
      await body();
      console.log(`${label}: ${passed} checks passed in ${Math.round((Date.now() - started) / 1000)}s`);
      console.log(`fixture kept for evidence: ${WORK}`);
    } catch (error) {
      console.error(`${label}: FAILED after ${passed} checks: ${error.message}`);
      console.error(`fixture for diagnosis: ${WORK}`);
      process.exitCode = 1;
    } finally {
      // THE VERDICT THE DETACHING PROCESS WAITS FOR (see detachUnderWaCli): the row's exit code, written where the
      // process that started the detached run can read it. Absent when nothing detached.
      const status = process.env[STATUS_FILE];
      if (status) { try { fs.writeFileSync(status, String(process.exitCode || 0)); } catch {} }
    }
  }
  return {REPO, CLI, SESSION, OTHER, WORK, ORIGIN, CANONICAL, SIDE, LEDGER, ENV, HOME_DIR, LANE_TOKEN,
    check, git, q, qJson, rowIdOf, lander, waitFor, release, fixture, branch, upstreamMove, waitUntilFree, endHolder, run};
}
