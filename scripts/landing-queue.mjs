#!/usr/bin/env node
// The landing queue's command line: who may land on the canonical checkout, in what order, from what
// evidence a dead holder is reclaimed, whether the canonical tree is dirty and owned by nobody, and
// whether an upstream move forces a retest. The mechanics live in scripts/lib/landing-queue.mjs; the
// procedure this wraps is skills/git-orchestrator/SKILL.md, "3. Push under the sole lock".
//
// Usage:
//   node scripts/landing-queue.mjs status [--repo <dir>] [--json]
//   node scripts/landing-queue.mjs acquire --branch <name> [--owner <session id>] [--no-wait]
//                                          [--wait-timeout <s>] [--lease-seconds <s>] [--repo <dir>]
//   node scripts/landing-queue.mjs pin --commit <sha> [--pin-dir <dir>] [--install-dir <dir>]
//                                       [--owner <session id>] [--wait-timeout <s>] [--repo <dir>]
//   node scripts/landing-queue.mjs prune-pins [--pin-dir <dir>] [--install-dir <dir>] [--keep <sha,...>]
//                                            [--keep-max <n>] [--builds-excluded-by <reason>] [--repo <dir>] [--json]
//   node scripts/landing-queue.mjs record --tree <ref> [--command "<what ran>"] [--owner <id>]
//   node scripts/landing-queue.mjs prove --branch <name> [--worktree <dir>] [--owner <id>] [--json]
//                                          (a worker, before it ends: merge origin/main into its branch, run the
//                                           ship check in its own tree at low priority, record the proof or hand
//                                           the failing rows back - lease-is-seconds, job 1; before any of that it
//                                           PARSES every file the branch changes - scripts/parse-check.mjs - and
//                                           refuses refused(does_not_parse: <file>:<line>))
//   node scripts/landing-queue.mjs submit --branch <name> --commit <sha> [--mission <name>] [--priority]
//                                          [--note <text>] [--json] [--repo <dir>]
//   node scripts/landing-queue.mjs land --branch <name> [--class speed|revert|fix|feature] [--checks "<cmd>"] [--dry-run] [--no-push]
//                                       [--owner <session id>] [--lease-seconds <s>] [--repo <dir>]
//   node scripts/landing-queue.mjs preflight --branch <name> [--checks "<cmd>"] [--worktree <dir>]
//                                           [--lane gate|none] [--owner <session id>] [--repo <dir>]
//   node scripts/landing-queue.mjs release --id <n> [--result landed|abandoned] [--evidence <text>]
//   node scripts/landing-queue.mjs reconcile --id <n> --evidence <text> [--force]
//   node scripts/landing-queue.mjs classify --from <rev> --to <rev> [--repo <dir>] [--json]
//   node scripts/landing-queue.mjs who [--branch <name>] [--json]   (who proved, who approved, who acted: one line per branch)
//   node scripts/landing-queue.mjs act --branch <name> --action approved|queued --by <session id> [--id <request>] [--sha <sha>] [--json]
//                                          (a door's act, recorded; the starter of the branch's proof is told, best-effort)
//   node scripts/landing-queue.mjs baseline [--command "<cmd>"] [--commit <rev>] [--record <log>] [--exit-code <n>]
//                                          [--measure] [--source <label>] [--repo <dir>] [--json]
//   node scripts/landing-queue.mjs history [--limit <n>] [--json] [--repo <dir>]
//   node scripts/landing-queue.mjs history --proves [--limit <n>] [--json] [--repo <dir>]
//                                       (the proof records: one line per proof, newest first)
//   node scripts/landing-queue.mjs seat --owner orchestrator:<uuid> --hold <s> [--heartbeat <s>] [--repo <dir>]
//                                       (HOLD a model-free owner seat while this process runs, for --hold seconds -
//                                        required, at most 7200: land and prove accept --owner orchestrator:<uuid> as
//                                        `seat-process` until it ends; RENEW it by starting another before then)
//
// Exit codes: 0 the command's own success; 75 refused (named, terminal - a refusal is never retried
// by itself); 76 the queue or the repository could not answer.
import {MERGE_DRIVERS} from './lib/merge-drivers.mjs';
import {QUEUE_ROOTS, codeClosure, treeReader, commitReader} from './lib/queue-code.mjs';
import path from 'node:path';
import fs from 'node:fs';
import os from 'node:os';
import {isBusy} from './lib/sqlite-open.mjs';
import {parseChanged, doesNotParseLine} from './parse-check.mjs';
import crypto from 'node:crypto';
import {spawn, spawnSync, execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {
  QueueError, classifyDelta, treeDigest, candidateTree, canonicalDirt, describeDirt, git, gitOk,
  mainWorktree, openQueue, queueDir, logRow, resolveOwner, holderOf, reclaimPass, grantNext,
  queuePosition, waitingRows, classOf, heartbeat, resolveCommit, bootId, hostName, proofOf, recordProof,
  baselineOf, recordBaseline, checkCommandKey, recoverUnpushed, writeHolder, clearHolder, gitCommonDir,
  ORCHESTRATOR_SEAT, SEAT_BEAT_SECONDS, SEAT_HOLD_MAX, seatMalformed, claimSeat, beatSeat, endSeat,
  TRAIN_MAX, TRAIN_ALONE_WHY, LANDING_PATH, changedPaths, touchesTrainAlone, touchesLandingPath,
} from './lib/landing-queue.mjs';
import {parseCheckLog, baselineRecord, judgeRun, describeRun} from './lib/landing-baseline.mjs';
import {deployGate} from './lib/deploy-gate.mjs';
import {sessionContext} from './lib/lane-guard.mjs';
import {waAncestor as waAncestorOf, LANE_MARKERS} from './lib/lane-guard.mjs';
import {flakyList, forgive, runAloneWith} from './lib/proof-forgive.mjs';
import {holdLease, leaseHeld, releaseLease, tryLease} from './lib/sqlite-lease.mjs';
import {takeDoorSlotSync, releaseDoorSlot} from './lib/door-slots.mjs';
import {proveSlots, proveEnvironment} from './lib/prove-budget.mjs';
import {SHIP_CHECK, shipOutcome} from './lib/ship-select.mjs';
import {proofRecordLine, proofRecords, parseProofLog, buildProofRecord, ownRowsNotJudged,
  proofWindows, proofStatusLine, doorProofRows, proofTableRows, proofTableLine, PROOF_TABLE_HEADER} from './lib/proof-records.mjs';

const now = () => Math.floor(Date.now() / 1000);
// THE QUEUE'S OWN TOOLCHAIN (30/11, #180): the per-landing publish failed cargo_missing because the caller's PATH
// had no ~/.cargo/bin - a landing's result must not depend on which shell started it. The standard rustup
// location is added when cargo is not already on PATH; nothing else is changed.
(function ensureToolchain() {
  const dirs = (process.env.PATH || '').split(path.delimiter).filter(Boolean);
  const has = dir => fs.existsSync(path.join(dir, 'cargo'));
  if (dirs.some(has)) return;
  const rustup = path.join(os.homedir(), '.cargo', 'bin');
  if (has(rustup)) process.env.PATH = [rustup, ...dirs].join(path.delimiter);
})();
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const say = line => console.log(`landing-queue: ${line}`);

function parseArgs(argv) {
  const options = {json: false};
  const flags = new Set(['--json', '--no-wait', '--dry-run', '--no-push', '--force', '--measure', '--proves', '--code']);
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (!arg.startsWith('--')) throw new QueueError(`unexpected argument '${arg}'`, 75, 'usage');
    if (flags.has(arg)) { options[arg.slice(2).replace(/-([a-z])/g, (_, c) => c.toUpperCase())] = true; continue; }
    const value = argv[++i];
    if (value === undefined) throw new QueueError(`${arg} needs a value`, 75, 'usage');
    options[arg.slice(2).replace(/-([a-z])/g, (_, c) => c.toUpperCase())] = value;
  }
  return options;
}

function emit(value, options, human) {
  if (options.json) process.stdout.write(`${JSON.stringify(value, null, 2)}\n`);
  else if (human) say(human);
  return value;
}

function open(options) {
  const repo = path.resolve(options.repo || process.cwd());
  const canonical = mainWorktree(repo);
  const dir = queueDir(repo, options.dir);
  return {repo, canonical, dir, db: openQueue(dir)};
}

const age = seconds => (seconds === null || seconds === undefined ? 'now' : `${Math.max(0, now() - seconds)}s`);

// RELEASE ROWS OF OLDER LANDINGS. Until 30/11 a landing published the node binaries for what it pushed and recorded
// the verdict per target in its row; `status` still reads those rows (previous_release, release_warnings). A ship
// publishes nothing since then: scripts/factory-artifact.sh builds and signs the newest health-green commit in the
// release lane's own environment (see the end of commandLand).
const RELEASE_TARGETS = ['aarch64-unknown-linux-gnu', 'x86_64-unknown-linux-gnu'];
const RELEASE_OK = new Set(['published', 'covered']);

// THE FULL SUITE BESIDE THE TRAIN (five-lanes step 3): every landing starts scripts/factory-health.sh detached, at
// nice 19. It measures the newest tip once (a flock: a run already going measures whatever is newest when it
// ends), reverts through this queue a landing that turned a row red, and asks the release lane for an artifact of a
// tip it proved green. The fixtures and WA_FACTORY_HEALTH=0 skip it.
function startHealth({canonical, say}) {
  if (process.env.WA_LANDING_FIXTURE === '1' || process.env.WA_FACTORY_HEALTH === '0') return;
  const script = path.join(canonical, 'scripts', 'factory-health.sh');
  if (!fs.existsSync(script)) return;
  try {
    const child = spawn('nice', ['-n', '19', 'bash', script, '--repo', canonical], {cwd: canonical, detached: true, stdio: 'ignore'});
    child.unref();
    say(`health started beside the train (pid ${child.pid}; <git dir>/wa-factory/health.log)`);
  } catch (error) { say(`health not started: ${error.message}`); }
}

// A MISSION THAT LANDS LEAVES NOTHING BEHIND (R3, Fable 03/12). Measured on avell 03/12: the session of a mission
// that had landed (7a5d6ea2) kept a repeating wake the node fired 56 times in 22 hours - a landing never reached
// `mission.sh clean`, the one verb that ended its sessions. Beside the train like the health run, never on it: after the
// push and the readback, `mission.sh landed <branch>` ends the sessions of the mission whose env names this branch,
// once the node says they are settled. Detached, so nothing here waits on it or can turn a landing into a refusal; the
// fixtures and WA_LANDING_MISSION_END=0 skip it (a fixture's branches must never reach a real mission directory).
function startMissionEnd({canonical, branch, say}) {
  if (process.env.WA_LANDING_FIXTURE === '1' || process.env.WA_LANDING_MISSION_END === '0') return;
  const script = path.join(canonical, 'scripts', 'mission.sh');
  if (!fs.existsSync(script)) return;
  try {
    const dir = path.join(gitOk(canonical, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim(), 'wa-factory');
    fs.mkdirSync(dir, {recursive: true});
    const log = fs.openSync(path.join(dir, 'mission-end.log'), 'a');
    const child = spawn('nice', ['-n', '19', 'bash', script, 'landed', branch], {cwd: canonical, detached: true, stdio: ['ignore', log, log]});
    child.unref();
    fs.closeSync(log);
    say(`mission sessions of ${branch} are ended beside the train once settled (pid ${child.pid}; <git dir>/wa-factory/mission-end.log)`);
  } catch (error) { say(`mission sessions of ${branch} not ended: ${error.message}`); }
}

// One line an operator reads: every target's own verdict, never an aggregate that hides one of them.
const describeRelease = release => `${release.state} (${
  RELEASE_TARGETS.map(target => `${target}=${(release.targets && release.targets[target] || {}).state || 'unknown'}`).join(', ')
}): ${release.detail}${release.tag ? ` [${release.tag}]` : ''}`;

// ---- the previous landing's release, and the row that says it is not covered ---------------------
//
// MEASURED 2026-11-11: the aarch64 publish for db0ec1f9 failed silently - the landing recorded it and
// nothing read it - and only the NEXT landing exposed it, after a commit with no installable binary had
// been on main for an hour. A landing is the moment a commit becomes installable, so an uncovered landed
// commit is a standing fact the next lander (and any person reading `status`) has to see BEFORE it acts.
//
// It is a named warning row, never a refusal: the merge is pushed and read back by the time the publisher
// runs, and an uncovered release is a fact about the release, not a reason to unland a commit or to stop
// the next landing. `status` therefore still exits 0; the row is what fails loudly.
function normalizeRelease(release) {
  if (!release || typeof release !== 'object') return null;
  if (release.targets && typeof release.targets === 'object') return release;
  // A row recorded before the queue published both targets: one target, one verdict. Normalized here so
  // an old row is read as what it says instead of being reported as "no release at all".
  if (!release.target) return {...release, targets: {}};
  return {...release,
    targets: {[release.target]: {state: release.state, tag: release.tag || '', detail: release.detail || ''}}};
}

function previousLanding(db) {
  // A `release`d acquire also ends as 'landed' and carries no result: only a row that actually merged
  // (its result names the commit) is a landing whose release verdict can be read.
  const row = db.prepare("SELECT id, owner, branch, ended_at, result FROM queue WHERE state='landed' AND result IS NOT NULL AND result != '' ORDER BY id DESC LIMIT 1").get();
  if (!row || !row.result) return null;
  let result;
  try { result = JSON.parse(row.result); } catch { return null; }
  // A ship carries no release since the publish left it (30/11): no release, no verdict, no warning.
  if (!result.release) return {id: row.id, owner: row.owner, branch: row.branch, landed_at: row.ended_at, commit: result.merged || '', release: null};
  return {id: row.id, owner: row.owner, branch: row.branch, landed_at: row.ended_at,
    commit: result.merged || '', release: normalizeRelease(result.release)};
}

// The verdict per target, then a WARNING row for every target that is not published or covered.
function releaseVerdict(landing) {
  if (!landing || !landing.release) return {lines: [], warnings: []};
  const sha = String(landing.commit || '').slice(0, 12) || 'unknown';
  const release = landing.release;
  const states = release
    ? RELEASE_TARGETS.map(target => `${target}=${(release.targets[target] || {}).state || 'unknown'}`).join(', ')
    : 'none recorded';
  const lines = [`release for ${sha} (landed by ${landing.branch} #${landing.id}, ${age(landing.landed_at)} ago): ${states}`];
  const warnings = [];
  if (!release) {
    warnings.push(`WARNING release_uncovered ${sha}: the landing recorded no release verdict at all`);
    return {lines, warnings};
  }
  for (const target of RELEASE_TARGETS) {
    const state = (release.targets[target] || {}).state || 'unknown';
    if (RELEASE_OK.has(state)) continue;
    const detail = (release.targets[target] || {}).detail || release.detail || '';
    warnings.push(`WARNING release_uncovered ${sha} ${target}: ${state}${detail ? ` - ${detail}` : ''}`
      + `${release.log ? ` (log ${release.log})` : ''}`);
  }
  return {lines, warnings};
}

// ---- status -------------------------------------------------------------------------------------
function commandStatus(options) {
  const {repo, canonical, dir, db} = open(options);
  const reclaimed = reclaimPass(db, dir);
  const holder = holderOf(db, dir);
  const waiting = waitingRows(db);
  const dirt = canonicalDirt(canonical);
  // What a dead lander left in the canonical checkout. Read without touching anything: the next
  // acquire finishes (or rolls back) it, and this line says which before anyone queues.
  const recovery = recoverUnpushed({canonical, db, apply: false, say: () => {}});
  // What a landing here would tolerate, before anyone queues: the recorded known-failures baseline of
  // the main that is checked out. A session should be able to read it without landing once (it is the
  // question every improvised judge on 2026-11-10 was really asking), and an empty answer is a fact
  // too: the next red candidate measures one baseline and pays for it once.
  const upstream = resolveCommit(repo, 'origin/main');
  const command = options.command || 'bash scripts/fast.sh';
  const previous = previousLanding(db);
  const verdict = releaseVerdict(previous);
  const baseline = upstream ? baselineOf(db, {digest: treeDigest(canonical, upstream).retest, command}) : null;
  // JOB 5: what a landing costs the lease (median seconds, target 30) and the worker proofs that make it cheap.
  const landed24 = db.prepare("SELECT started_at, ended_at FROM queue WHERE state='landed' AND ended_at>?").all(now() - 86400);
  const leaseSecs = landed24.map(row => Math.max(0, Number(row.ended_at) - Number(row.started_at))).sort((a, b) => a - b);
  const leaseSeconds = {
    median: leaseSecs.length ? leaseSecs[Math.floor(leaseSecs.length / 2)] : null,
    landed: leaseSecs.length,
    worst: leaseSecs.length ? leaseSecs[leaseSecs.length - 1] : null,
    target: 30,
  };
  const workerProofs = workerProofStatus(db);
  // A PROOF THAT DIED BETWEEN TWO LOOKS IS RECORDED BY THE NEXT LOOK (job 1): status already reclaims a dead lander's
  // lease; this is the same rule for a prove, whose started record the next reader turns into a "died" line.
  const itemsDir = path.join(gitOk(canonical, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim(), 'wa-factory');
  const diedProofs = reclaimProveStarts(itemsDir);
  const proofFile = proofRecordsFile(itemsDir);
  const proofs = proofWindows(proofRecords(readFileText(proofFile)), now());
  const state = {
    lease_seconds: leaseSeconds,
    worker_proofs: workerProofs,
    // WHO PROVED, WHO APPROVED, WHO ACTED (session-control C): one entry per branch acted on in 24 h, newest first.
    who: recentWho(db),
    proofs,
    canonical,
    queue_dir: dir,
    holder: holder && {
      id: holder.id, owner: holder.owner, owner_source: holder.owner_source, branch: holder.branch,
      kind: holder.kind || 'landing',
      started_at: holder.started_at, held_seconds: now() - holder.started_at,
      heartbeat_seconds_ago: now() - (holder.heartbeat_at || holder.started_at),
      expires_in: Math.max(0, (holder.expires_at || 0) - now()), lease_held: holder.lease_held,
      pid: holder.pid, reason: holder.reason || '',
    },
    waiting: waiting.map((row, index) => ({
      position: index + 1, id: row.id, owner: row.owner, branch: row.branch, class: row.class || 'feature', waiting_seconds: now() - row.created_at,
    })),
    reclaimed,
    recovery: recovery.action === 'none' ? null : recovery,
    canonical_dirt: {dirty: dirt.dirty, count: dirt.count, files: dirt.files},
    verdict: holder ? 'busy' : 'free',
    baseline: baseline && {command: checkCommandKey(command), names: baseline.names || [],
      source: baseline.source || '', measured_on: baseline.commit || '', recorded_by: baseline.recorded_by || ''},
    // The commit before this one, read at the START of every look at the queue: a landing whose release is
    // not covered must not wait for the next landing to be visible.
    previous_release: previous && {id: previous.id, branch: previous.branch, commit: previous.commit,
      landed_at: previous.landed_at, release: previous.release},
    release_warnings: verdict.warnings,
  };
  if (options.json) return emit(state, options);
  const lines = [];
  lines.push(holder
    ? `holder #${holder.id} ${holder.owner} (${holder.owner_source}) on ${holder.branch}${holder.kind === 'deploy' ? ' [deploy: pinning a build commit]' : ''}, held ${age(holder.started_at)}${holder.lease_held ? '' : ' [LEASE NOT HELD - reclaimable]'}, expires in ${Math.max(0, (holder.expires_at || 0) - now())}s`
    : 'free: nobody holds the canonical checkout');
  {
    const items = path.join(gitOk(canonical, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim(), 'wa-factory');
    const off = offLeaseStatus(db, items);
    // THE LEASE MUST NEVER IDLE WHILE SHIPS WAIT (Fable 01/12).
    if (!holder) {
      const waitingNow = db.prepare("SELECT COUNT(*) n FROM queue WHERE state='waiting'").get().n;
      const n = waitingNow + off.waiting;
      const lastEnd = db.prepare('SELECT MAX(ended_at) t FROM queue').get().t;
      if (n > 0 && lastEnd) { const idle = Math.max(0, now() - lastEnd); lines.push(`lease idle ${idle} s while ${n} wait (lease or off-lease)${idle > 60 ? ' - RED' : ''}`); }
    }
    lines.push(`offlease: waiting ${off.waiting}, oldest ${off.oldest} s, last proof ${off.lastSeconds === null ? 'none' : `${off.lastSeconds} s`}; unaccounted paths (24 h): ${off.unaccounted.length}${off.unaccounted.length ? ` (${off.unaccounted.slice(0, 5).join(', ')}${off.unaccounted.length > 5 ? ', ...' : ''})` : ''}`);
  }
  lines.push(`lease seconds: median ${leaseSeconds.median === null ? 'none in 24 h' : `${leaseSeconds.median} s`} (${leaseSeconds.landed} landed in 24 h${leaseSeconds.worst === null ? '' : `, worst ${leaseSeconds.worst} s`}) - target ${leaseSeconds.target}${leaseSeconds.median !== null && leaseSeconds.median > leaseSeconds.target ? ' - RED, the checks are on the lease' : ''}`);
  {
    const w = workerProofs;
    lines.push(`worker proofs (24 h): ${w.proven} proven, ${w.rounds} red round(s), rounds ${w.max} per branch; needs a human: ${w.needs_human.length}${w.needs_human.length ? ` (${w.needs_human.slice(0, 5).join(', ')}) - RED` : ''}`);
  }
  {
    // ONE LINE PER PROOF, AGGREGATED (job 2): the last 24 h against the 24 h before, from the proof records
    // themselves (never from a memory of them). "landing-queue history --proves --limit N" is the same rows in long form.
    for (const died of diedProofs) lines.push(`proof died without an end record: ${died.branch || 'unknown'} at ${String(died.sha).slice(0, 12) || 'no tree'} (${died.why}) - recorded`);
    lines.push(proofStatusLine(proofs));
    if (!proofs.current.proofs && !proofs.previous.proofs) lines.push(`proof records: none in 48 h (they are written at ${proofFile})`);
  }
  {
    const riders = db.prepare("SELECT id, branch, train FROM queue WHERE state='riding' ORDER BY id").all();
    if (riders.length) lines.push(`riding: ${riders.map(r => `#${r.id} ${r.branch} on train #${r.train}`).join(', ')}`);
    // THE TRAIN ON THE BOARD (Fable 01/12): its size and the checks seconds per landed row; OVER BOUND when a train's
    // checks passed the holder's bound.
    // STATIC FACTS OFF THE LEASE: a lease spent learning one must stay 0.
    {
      const since = now() - 86400;
      const onLease = db.prepare("SELECT COUNT(*) AS n FROM queue WHERE state='refused' AND code='static_failed' AND ended_at>?").get(since).n;
      let atDoor = 0;
      try { atDoor = fs.readFileSync(path.join(dir, '..', 'wa-factory', 'static-refusals.tsv'), 'utf8').split('\n').filter(l => Number(l.split('\t')[0]) > since).length; } catch {}
      lines.push(`static: refused at the door (24 h) ${atDoor}; refused after holding the lease on a static check (24 h) ${onLease}${onLease ? ' - RED, must be 0' : ''}`);
    }
    const lastTrain = db.prepare("SELECT queue_id, detail FROM log WHERE action='train' ORDER BY id DESC LIMIT 1").get();
    if (lastTrain) {
      let size = 1; try { size = 1 + JSON.parse(lastTrain.detail).riders.length; } catch {}
      const ph = db.prepare("SELECT detail FROM log WHERE action='phases' AND queue_id=? ORDER BY id DESC LIMIT 1").get(lastTrain.queue_id);
      let checksS = null; try { checksS = ph ? Number(JSON.parse(ph.detail).checks || 0) : null; } catch {}
      const landedN = db.prepare("SELECT COUNT(*) AS n FROM queue WHERE (id=? OR train=?) AND state='landed'").get(lastTrain.queue_id, lastTrain.queue_id).n;
      const bound = checksBoundSeconds(db);
      lines.push(`train: last #${lastTrain.queue_id} size ${size}, checks ${checksS === null ? '?' : checksS} s, ${landedN ? Math.round((checksS || 0) / landedN) : '?'} s per landed row${checksS !== null && checksS > bound ? ` - OVER BOUND (${bound} s)` : ''}`);
    }
  }
  if (waiting.length) {
    lines.push(`waiting ${waiting.length}: ` + waiting.map((row, i) => `#${i + 1} #${row.id} ${row.owner} (${row.branch}, ${row.class || 'feature'}, ${age(row.created_at)})`).join(', '));
  }
  lines.push(dirt.dirty
    ? `canonical ${canonical}: DIRTY ${dirt.count} file(s) - ${describeDirt(dirt)}${holder ? ' (the holder is landing, so this may be its merge)' : ' - belongs to nobody holding the lease; a landing is refused until it is clean'}`
    : `canonical ${canonical}: clean`);
  lines.push(baseline
    ? `baseline for ${String(upstream).slice(0, 12)} with \`${checkCommandKey(command)}\`: ${(baseline.names || []).length} known failure(s) (${baseline.source || 'recorded'}, measured on ${String(baseline.commit || '').slice(0, 12)} by ${baseline.recorded_by || 'an earlier landing'}) - a landing is refused only for a failure this list does not have`
    : `baseline for ${String(upstream).slice(0, 12)} with \`${checkCommandKey(command)}\`: none recorded - the next red candidate measures one, once, and records it`);
  for (const line of [...verdict.lines, ...verdict.warnings]) lines.push(line);
  for (const entry of reclaimed) lines.push(`reclaimed #${entry.id} (${entry.owner}): ${entry.reason}`);
  if (recovery.action !== 'none') {
    lines.push(recovery.action === 'refused'
      ? `canonical recovery: REFUSED ${recovery.code}: ${recovery.reason}`
      : `canonical recovery: ${recovery.action} ${String(recovery.branch || '')} (HEAD ${String(recovery.head || '').slice(0, 12)} is ${recovery.ahead} commit(s) ahead of origin/main) - the next acquire records it`);
  }
  say(lines.join('\nlanding-queue: '));
  return state;
}

// ---- acquire ------------------------------------------------------------------------------------
//
// Enqueues, waits, and then STAYS ALIVE holding the lease until the row ends - the same shape as
// `gate-lane.mjs acquire`, and for the same reason: the lease is the proof of life, so the process
// that owns the claim must be the process that lives through it. A caller that keeps its own runner
// backgrounds this command, does its work, and ends the claim with `release --id <n>`; `land` does
// the same thing in one process instead.
async function commandAcquire(options) {
  const {repo, dir, db} = open(options);
  const {id, lease, row} = await enqueueAndWait(options);
  if (!row) return {granted: false, exit: 75};
  if (options.noHold) return {id, lease, granted: true, row};
  say(`#${id} holding the lease in pid ${process.pid}; end it with \`release --id ${id}\`${options.waitSeconds ? ` (or it ends after ${options.waitSeconds}s)` : ''}`);
  const deadline = options.waitSeconds ? now() + Number(options.waitSeconds) : null;
  for (;;) {
    const current = db.prepare('SELECT state,reason FROM queue WHERE id=?').get(id);
    if (current.state !== 'granted') {
      releaseLease(lease);
      say(`#${id} ended (${current.state}): ${current.reason || ''}`);
      return {id, granted: true, state: current.state};
    }
    if (deadline && now() > deadline) {
      db.prepare("UPDATE queue SET state='abandoned', reason=?, ended_at=? WHERE id=?").run(`acquire released after ${options.waitSeconds}s without a landing`, now(), id);
      logRow(db, id, 'abandoned', `acquire released after ${options.waitSeconds}s without a landing`);
      releaseLease(lease);
      say(`#${id} released after ${options.waitSeconds}s without a landing`);
      return {id, granted: true, state: 'abandoned'};
    }
    await sleep(500);
  }
}

// One place that turns "I want to land" into a row and a held lease, used by both `acquire` and
// `land`. It refuses a dirty tree that belongs to nobody BEFORE queueing (a lander that waits ten
// minutes to be told its destination is dirty has been charged the wait for nothing - the measured
// cost of the same class: ~25 minutes of canonical edits blocked a deploy for ~7).
// ---- A WAITER NEVER DECIDES WITH OLD CODE (Fable 01/12) ---------------------------------------------------------------
// A lander runs the queue code it loaded when it started; a lander that waited through a landing of the queue itself
// would grant by rules main no longer has (01/12: #243 granted ahead of a speed row by pre-#240 code). Each waiter
// compares the blobs of the code it loaded with origin/main's, and when they differ it re-executes from a SNAPSHOT of
// origin/main's queue code (never the canonical working tree, which can hold a holder's unpushed candidate), keeping
// its row (--resume-row: same id, same place).
// THE SNAPSHOT'S FILES ARE DERIVED, NOT LISTED (law 22, 15/12): QUEUE_CODE is the closure of every file the queue's
// code imports or reads by a path anchored at its own location (scripts/lib/queue-code.mjs owns the rule), so a new
// import or a new read joins the snapshot with no edit here. A hand list stood here and missed a new file four times
// (02/12 proof-records.mjs, 11/12 prove-budget.mjs, 15/12 proof-forgive.mjs and node-binaries.sh): each time the
// snapshot could not start and a 20+ minute proof found it. scripts/test-queue-code-closure.mjs is the row.
const SELF_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const QUEUE_CODE = codeClosure(QUEUE_ROOTS, treeReader(SELF_ROOT));
const blobOf = text => crypto.createHash('sha1').update(`blob ${Buffer.byteLength(text)}\0`).update(text).digest('hex');
const LOADED_CODE = (() => {
  try { return QUEUE_CODE.map(p => blobOf(fs.readFileSync(path.join(SELF_ROOT, p)))).join(','); } catch { return null; }
})();
let codeCheckedAt = '';
// The origin/main sha whose queue code differs from what this process loaded, or null (same code, or not answerable:
// a tree without the queue's code on main - the fixtures - never re-executes).
function newerQueueCode(canonical) {
  if (!LOADED_CODE || process.env.WA_LANDING_NO_REEXEC === '1') return null;
  const tip = resolveCommit(canonical, 'origin/main');
  if (!tip || tip === codeCheckedAt) return null;
  const blobs = QUEUE_CODE.map(p => { const r = git(canonical, ['rev-parse', '-q', '--verify', `${tip}:${p}`]); return r.status === 0 ? String(r.stdout).trim() : null; });
  if (blobs.some(b => !b)) { codeCheckedAt = tip; return null; }
  if (blobs.join(',') === LOADED_CODE) { codeCheckedAt = tip; return null; }
  return tip;
}
function reexecFromMain({canonical, dir, db, id, tip, log}) {
  const depth = Number(process.env.WA_LANDING_REEXEC_DEPTH || 0);
  if (depth >= 5) { log(`#${id} queue code moved again but this lander already re-executed ${depth} times; staying`); codeCheckedAt = tip; return null; }
  const snap = path.join(dir, 'queue-code', tip.slice(0, 12));
  if (!fs.existsSync(path.join(snap, 'scripts', 'landing-queue.mjs'))) {
    const tmp = `${snap}.tmp-${process.pid}`;
    fs.rmSync(tmp, {recursive: true, force: true}); fs.mkdirSync(tmp, {recursive: true});
    // main's OWN closure, read from main's commit: the files main's code imports and reads, not the ones this process has.
    const present = codeClosure(QUEUE_ROOTS, commitReader(canonical, tip));
    const arc = spawnSync('bash', ['-c', 'git -C "$1" archive "$2" -- "${@:4}" | tar -x -C "$3"', 'x', canonical, tip, tmp, ...present], {encoding: 'utf8'});
    if (arc.status !== 0) { log(`#${id} could not snapshot origin/main ${tip.slice(0, 12)}'s queue code (${String(arc.stderr).trim()}); staying`); codeCheckedAt = tip; return null; }
    fs.rmSync(snap, {recursive: true, force: true}); fs.renameSync(tmp, snap);
  }
  const argv = process.argv.slice(2);
  const at = argv.indexOf('--resume-row'); if (at >= 0) argv.splice(at, 2);
  logRow(db, id, 'reexec', JSON.stringify({from: LOADED_CODE.slice(0, 12), main: tip, pid: process.pid}));
  log(`#${id} the queue's code on main moved (${tip.slice(0, 12)}): re-executing this lander on it, same row, same place`);
  const child = spawnSync(process.execPath, [path.join(snap, 'scripts', 'landing-queue.mjs'), ...argv, '--resume-row', String(id)],
    {stdio: 'inherit', env: {...process.env, WA_LANDING_REEXEC_DEPTH: String(depth + 1)}});
  process.exit(child.status === null ? 76 : child.status);
}

async function enqueueAndWait(options) {
  if (!options.branch) throw new QueueError('this command needs --branch <name>', 75, 'usage');
  const {repo, canonical, dir, db} = open(options);
  // THE OWNER IS CHECKED WHEN THE LANDER STARTS (Fable 01/12): a lander that spent an hour proving its branch off the
  // lease is still its owner - its own live process is the presence; re-asking the ledger here threw a green proof away.
  const owner = options.ownerResolved || resolveOwner(options);
  const branch = options.branch;
  const log = options.log || say;
  // A claim that looks free may still be the residue of a lander that died between its merge and its
  // push: reclaim the dead row first, then finish (or undo) the effect it left in the tree before the
  // dirty check reads it. Both are logged; neither is inferred from a timeout.
  reclaimPass(db, dir);
  const recovery = fs.existsSync(stuckFile(dir)) ? {action: 'none'} : recoverUnpushed({canonical, db, apply: true, say: log});
  if (recovery.action === 'refused') {
    throw new QueueError(`${recovery.code}: ${recovery.reason}.\n`
      + `  The canonical checkout ${canonical} is not a landing's to finish: a person must decide whether that`
      + ` commit is pushed, rebased or dropped. Nothing was merged and nothing was pushed.`, 75, recovery.code);
  }
  const holderBefore = holderOf(db, dir);
  const dirt = canonicalDirt(canonical);
  if (!holderBefore && dirt.dirty) {
    throw new QueueError(
      `dirty_canonical: ${canonical} has ${dirt.count} uncommitted change(s) and nobody holds the landing lease: ${describeDirt(dirt)}.\n`
      + '  The canonical checkout is not an editor: work in your own worktree (a change/<name> branch),'
      + ' commit and push it, and let the landing queue merge it. Whoever these edits belong to must'
      + ' commit them on a branch or revert them before any landing can start.', 75, 'dirty_canonical');
  }
  const base = resolveCommit(repo, 'origin/main');
  if (!base) throw new QueueError(`origin/main is not resolvable in ${repo}; fetch first`, 75, 'no_base');
  let lease = crypto.randomUUID();
  let id;
  if (options.resumeRow) {
    // A re-executed lander takes its own row back: same id, same place.
    const row = db.prepare('SELECT * FROM queue WHERE id=?').get(Number(options.resumeRow));
    if (!row || row.branch !== branch || !['waiting', 'riding', 'granted', 'landed'].includes(row.state)) {
      throw new QueueError(`resume_refused: #${options.resumeRow} is not a live row of ${branch} (${row ? row.state : 'missing'})`, 75, 'resume_refused');
    }
    id = row.id; lease = row.lease;
    db.prepare('UPDATE queue SET pid=? WHERE id=?').run(process.pid, id);
    log(`#${id} resumed by a re-executed lander (pid ${process.pid}); still ${row.state}`);
  } else {
  const rowClass = classOf({kind: options.kind, requested: options.class, branch});
  db.prepare(`INSERT INTO queue(owner,owner_source,owner_evidence,branch,worktree,canonical,kind,class,state,lease,pid,host,boot,base,created_at,lease_seconds)
              VALUES(?,?,?,?,?,?,?,?,'waiting',?,?,?,?,?,?,?)`)
    .run(owner.id, owner.source, JSON.stringify(owner.evidence), branch, path.resolve(options.repo || process.cwd()),
      canonical, options.kind === 'deploy' ? 'deploy' : 'landing', rowClass, lease, process.pid, hostName(), bootId(), base, now(),
      Number(options.leaseSeconds || (options.kind === 'deploy' ? 300 : 1800)));
  id = Number(db.prepare('SELECT last_insert_rowid() AS id').get().id);
  logRow(db, id, 'enqueued', `${owner.id} (${owner.source}) ${options.kind === 'deploy' ? 'deploy-pin ' : ''}branch ${branch} on ${canonical}, base ${base.slice(0, 12)}, class ${rowClass}`);
  log(`#${id} enqueued for ${owner.id} (${owner.source}): branch ${branch}, base ${base.slice(0, 12)}`);
  }

  if (options.noWait) {
    const position = queuePosition(db, id);
    const holder = holderOf(db, dir);
    db.prepare("UPDATE queue SET state='refused', reason=?, ended_at=? WHERE id=?").run('no-wait: refused without waiting', now(), id);
    logRow(db, id, 'refused', `no-wait; position ${position}, holder ${holder ? `#${holder.id} ${holder.owner}` : 'none'}`);
    emit({id, granted: false, position, holder: holder && {id: holder.id, owner: holder.owner, branch: holder.branch}}, options,
      `#${id} NOT granted (--no-wait): position ${position}, ${holder ? `holder #${holder.id} ${holder.owner} on ${holder.branch}` : 'no holder'}`);
    return {id, granted: false, position, exit: 75};
  }
  const granted = await waitForLease({db, dir, id, lease, options: {...options, log}, canonical});
  if (!granted.granted) return granted;
  return {id, lease, granted: true, row: db.prepare('SELECT * FROM queue WHERE id=?').get(id)};
}

async function waitForLease({db, dir, id, lease, options, canonical}) {
  const log = options.log || say;
  const deadline = options.waitTimeout ? now() + Number(options.waitTimeout) : null;
  let announced = -1;
  let saidStuck = false;
  for (;;) {
    // A STUCK QUEUE GRANTS NOTHING (Fable 01/12): a rollback that could not be proven leaves stuck.json, and until a
    // person clears it every waiter keeps waiting - nobody is handed a tree whose state nobody can vouch for.
    const stuck = fs.existsSync(stuckFile(dir)) ? fs.readFileSync(stuckFile(dir), 'utf8').trim() : '';
    if (stuck && !saidStuck) { saidStuck = true; log(`#${id} waiting: the queue is STUCK and grants nothing: ${stuck}`); }
    // Before this waiter may grant anything, its code must be main's.
    if (options.verb === 'land' && canonical) { const tip = newerQueueCode(canonical); if (tip) reexecFromMain({canonical, dir, db, id, tip, log}); }
    const granted = stuck ? null : grantNext(db, dir);
    const row = db.prepare('SELECT * FROM queue WHERE id=?').get(id);
    if (row.state !== 'waiting') {
      // ONLY A GRANT ENDS THE WAIT WITH THE LEASE (01/12: withdrawing #227 by hand showed it). A row someone else
      // ended while it waited (withdrawn, refused, abandoned) is over: until now the loop broke out and took the
      // lease anyway, granting a row nobody granted.
      if (row.state === 'granted') break;
      // RIDING: the holder took this row onto its train; it lands in that push or comes back to 'waiting'.
      if (row.state === 'riding') { await sleep(1000); continue; }
      if (row.state === 'landed') {
        log(`#${id} landed on train #${row.train}: ${row.reason || ''}`);
        return {id, granted: false, state: 'landed', train: row.train, exit: 0};
      }
      log(`#${id} ended while waiting: ${row.state}${row.reason ? ` (${row.reason})` : ''}; nothing was granted`);
      return {id, granted: false, state: row.state, exit: 75};
    }
    const position = queuePosition(db, id);
    const holder = holderOf(db, dir);
    if (granted && granted.id === id) break;
    if (position !== announced) {
      announced = position;
      log(`#${id} waiting: position ${position} of ${waitingRows(db).length + 1}; holder ${holder ? `#${holder.id} ${holder.owner} on ${holder.branch} for ${age(holder.started_at)}` : 'none'}`);
    }
    if (deadline && now() > deadline) {
      db.prepare("UPDATE queue SET state='refused', reason=?, ended_at=? WHERE id=?")
        .run(`waited ${options.waitTimeout}s without the lease`, now(), id);
      logRow(db, id, 'refused', `timeout after ${options.waitTimeout}s; position ${position}`);
      throw new QueueError(`wait_timeout: #${id} waited ${options.waitTimeout}s; position ${position}, holder ${holder ? `#${holder.id} ${holder.owner}` : 'none'}; nothing was landed`, 75, 'wait_timeout');
    }
    await sleep(400);
  }
  // The lease was granted to this row: take the OS lock BEFORE saying so, so the proof of life
  // precedes the claim and a process killed right here leaves a free tree, not a stuck one.
  holdLease(dir, lease);
  db.prepare('UPDATE queue SET pid=?, host=?, boot=? WHERE id=?').run(process.pid, hostName(), bootId(), id);
  const row = db.prepare('SELECT * FROM queue WHERE id=?').get(id);
  // Publish the holder for the tool-layer guard (lua/core/canonical_guard.lua). The row remains the authority.
  writeHolder(dir, row);
  const waited = now() - row.created_at;
  const behind = waitingRows(db).filter(other => other.id !== id).length;
  logRow(db, id, 'granted', `after waiting ${waited}s; ${behind} still waiting; expires in ${row.expires_at - now()}s`);
  log(`#${id} GRANTED to ${row.owner} on ${row.branch} after waiting ${waited}s (base ${row.base.slice(0, 12)}, lease ${lease.slice(0, 8)}, expires in ${row.expires_at - now()}s); ${behind} waiting`);
  return {id, lease, dir, granted: true, row, waited};
}

// ---- pin ---------------------------------------------------------------------------------------
//
// A deploy must not build from the canonical checkout while a landing may merge into it. Measured on
// wasm_the_first (2026-11-10, three deploys): landing #28 merged 3bea7b97 - which rewrites
// lua/core/server.lua - into the canonical tree while a deploy was reading it, and the deploy staged
// one commit and verified another (`stale embedded module: lua/core/server.lua`). Retrying the stage
// (commit 2231fc6f) treated the symptom; this is the coordination it was missing.
//
// `pin` takes the queue's lease - so it waits for a landing in progress, and a landing waits for it -
// and uses that moment to create a DETACHED worktree at the exact commit the deploy will build. The
// lease is then ended with evidence and every later step of the deploy reads the pinned tree, which no
// landing can move. The lease is short (one resolve, one worktree add); the build is not behind it.
const PIN_ROOT_DEFAULT = () => path.join(os.tmpdir(), 'wa-deploy-pins');

function ensurePinnedWorktree({canonical, commit, pinDir}) {
  const root = path.join(pinDir, commit);
  const usable = () => {
    if (!fs.existsSync(path.join(root, '.git'))) return false;
    const head = git(root, ['rev-parse', 'HEAD']).status === 0 ? gitOk(root, ['rev-parse', 'HEAD']).trim() : '';
    return head === commit;
  };
  if (usable()) return {root, reused: true};
  if (fs.existsSync(root)) {
    spawnSync('git', ['-C', canonical, 'worktree', 'remove', '--force', root], {encoding: 'utf8'});
    fs.rmSync(root, {recursive: true, force: true});
    // A removed worktree takes its build output with it (docs/ONEROOT.md): the node's one build root is
    // named after the tree path, so a pin that goes without it leaves a directory nothing can reuse.
    // Best effort: the next build's sweep deletes an island whose tree is gone anyway.
    spawnSync('bash', [path.join(canonical, 'scripts', 'lib', 'build-target.sh'), 'forget', root], {encoding: 'utf8'});
  }
  spawnSync('git', ['-C', canonical, 'worktree', 'prune'], {encoding: 'utf8'});
  fs.mkdirSync(pinDir, {recursive: true});
  const added = spawnSync('git', ['-C', canonical, 'worktree', 'add', '--detach', '--force', root, commit], {encoding: 'utf8'});
  if (added.status !== 0) {
    throw new QueueError(`pin_failed: cannot create a pinned worktree for ${commit.slice(0, 12)} at ${root}: ${String(added.stderr || added.stdout || '').trim().split('\n').slice(-2).join(' | ')}`,
      76, 'pin_failed');
  }
  const head = gitOk(root, ['rev-parse', 'HEAD']).trim();
  if (head !== commit) {
    throw new QueueError(`pin_mismatch: the pinned worktree ${root} is at ${head.slice(0, 12)}, not ${commit.slice(0, 12)}; refusing to build something that cannot say what it is`, 76, 'pin_mismatch');
  }
  return {root, reused: false};
}

// ---- pruning the pins a deploy no longer needs ---------------------------------------------------
//
// WHY. A pinned worktree is a whole checkout of this repository - measured on avell 2026-11-22 with
// `du -sh /tmp/wa-deploy-pins/*`: 128 MB each - and until this code nothing removed one. Nineteen of
// them (2.5 GB) had accumulated by that night, /tmp is a 16 G tmpfs with a per-user quota, the quota was
// hit and the next install refused (`deploy.log` 2026-11-22T16:29Z, 5ea23581):
//
//   refused(deploy_pin_failed): could not pin 5ea235817c4b...: cannot create a pinned worktree ...:
//   No space left on device
//
// The deploy that was blocked could not clean up after itself: creating the pin is what needed the room.
// So the prune happens twice, and in this order - here, BEFORE a pin is created (a full disk can no
// longer stop the next install), and again in scripts/deploy.sh after a successful install (so the set
// left behind is exactly the trees a retry or a rollback would reuse).
//
// WHAT IS KEPT IS AN ALLOW-LIST, built from records and never from a guess:
//   * every commit the node's own install records name - `commit=`, `binary_commit=` and `build_pin=`
//     from <install>/installed.txt and <install>/rollback/installed.txt (`--install-dir`): the build
//     this node runs, and the one `wa update <node> --rollback` returns to;
//   * the commit the caller is pinning right now (`--keep`), which outranks the records because it is
//     the tree being built in this very call;
//   * the newest pins by directory mtime, filling the set up to PIN_KEEP_MAX: a Lua fast-path install
//     keeps the installed binary and pins nothing (measured on avell 2026-11-22, `build_pin=unpinned`
//     in installed.txt), so the records name fewer trees than a retry would reuse;
//   * a pin a live process is inside - a build, named with its pid - and, when this machine cannot be
//     asked which processes are alive at all (`/proc` absent), every pin, because an unknown is not a yes.
// Everything else is removed with `git worktree remove` (then `--force`, which a build's leftovers need),
// `git worktree prune` and the tree's build output (`build-target.sh forget`, the same call the reuse
// path above makes). A removal that FAILS is named and left in place: this is housekeeping on /tmp and it
// can never undo an install that already happened.
const PIN_NAME = /^[0-9a-f]{40}(?:[0-9a-f]{24})?$/;
const PIN_RECORD_FIELDS = ['commit', 'binary_commit', 'build_pin'];
const PIN_KEEP_MAX = 2;

const lastLineOf = result =>
  String((result && (result.stderr || result.stdout)) || '').trim().split(/\r?\n/).filter(Boolean).slice(-1)[0]
  || `exit ${result && result.status}`;

function pinKeepsFromRecords(installDir) {
  const keeps = [];
  for (const [file, label] of [
    [path.join(installDir, 'installed.txt'), 'installed.txt'],
    [path.join(installDir, 'rollback', 'installed.txt'), 'rollback/installed.txt'],
  ]) {
    let text;
    try { text = fs.readFileSync(file, 'utf8'); } catch { continue; }
    for (const raw of text.split('\n')) {
      const match = /^([a-z_]+)=(.*)$/.exec(raw.trim());
      if (!match || !PIN_RECORD_FIELDS.includes(match[1])) continue;
      const sha = match[2].trim().toLowerCase();
      // `unpinned`, `unknown` and an empty field are not commits: the SHAPE decides, not the presence of
      // the key - a record that cannot name a commit must not be read as naming one.
      if (!PIN_NAME.test(sha)) continue;
      keeps.push({sha, why: `${label}:${match[1]}=`});
    }
  }
  return keeps;
}

// The pids with a working directory inside `pinDir`, and what could not be asked. A build (cargo, rustc,
// a node stage) runs with its cwd in the pinned tree, so this is what "in use by a running build" means.
//
// WHAT AN UNREADABLE PROCESS IS, MEASURED RATHER THAN ASSUMED (avell, 23/11, `node` over /proc: 575 pids,
// 240 with a readable cwd, 334 without): 302 of the 334 have an EMPTY cmdline - kernel threads and zombies,
// which have no working directory to be inside anything - and 33 are real programs owned by root or another
// uid (`/sbin/init`, \`NetworkManager\`, \`dbus-broker\`, ...), whose cwd a non-root reader may not follow.
// The two are not the same kind of fact and must not be counted together: the first cannot be a build, the
// second is an UNKNOWN, and an unknown is the caller's to weigh (pruneDeployPins keeps every pin when one is
// unexplained and nothing proves no build can be running).
function readText(file) {
  try { return fs.readFileSync(file, 'utf8'); } catch { return null; }
}

function readCmdline(procRoot, pid) {
  const raw = readText(path.join(procRoot, pid, 'cmdline'));
  // null is "could not read it either" - an unknown, not an empty program.
  if (raw === null) return null;
  return raw.split('\u0000').filter(Boolean).join(' ').trim();
}

function readUid(procRoot, pid) {
  const status = readText(path.join(procRoot, pid, 'status'));
  const match = status && /^Uid:\s+(\d+)/m.exec(status);
  return match ? Number(match[1]) : null;
}

function pinProcessUsers(pinDir, procRoot = '/proc', ownUid = process.getuid ? process.getuid() : null) {
  const users = new Map();
  const own = [];
  let others = 0;
  let noProgram = 0;
  let entries;
  try { entries = fs.readdirSync(procRoot); }
  catch {
    return {known: false, users, own, others, noProgram, why: `${procRoot} cannot be read`};
  }
  const prefix = pinDir.endsWith(path.sep) ? pinDir : pinDir + path.sep;
  // The pin a path is inside, or '' when it is outside every pin.
  const pinOf = location => {
    if (!location || !location.startsWith(prefix)) return '';
    const name = location.slice(prefix.length).split(path.sep)[0];
    return PIN_NAME.test(name) ? name : '';
  };
  const use = (pin, pid, how) => { if (!users.has(pin)) users.set(pin, {pid, how}); };
  for (const name of entries) {
    if (!/^[0-9]+$/.test(name)) continue;
    const pid = Number(name);
    // TWO WAYS IN, NOT ONE. A build normally runs with its cwd in the pinned tree, but a binary started
    // FROM the pinned tree (a test harness out of the pinned target dir, a script that cd's away) has its
    // cwd elsewhere and its exe right there - measured on this node: the deploy's own proof binaries run
    // from the pin. So a process is a user of a pin when EITHER its cwd or its exe is inside it.
    // Linux appends " (deleted)" to an exe whose file was replaced under it: the path is still the pin's.
    let exe = null;
    try { exe = fs.readlinkSync(path.join(procRoot, name, 'exe')).replace(/ \(deleted\)$/, ''); } catch {}
    const fromExe = pinOf(exe);
    if (fromExe) use(fromExe, pid, `exe ${exe}`);
    let cwd = null;
    try { cwd = fs.readlinkSync(path.join(procRoot, name, 'cwd')); }
    catch {
      // WHAT AN UNREADABLE PROCESS IS, MEASURED RATHER THAN ASSUMED (avell, 23/11: 575 pids, 240 readable,
      // 334 not): 301 have an empty cmdline - kernel threads and zombies, no working directory by
      // definition - and 33 are real programs. Only a pid of THIS uid is "cannot tell": a build of this
      // tree runs as this uid (the pins are ours, 0755, so no other user can write into one), and this
      // uid's processes are readable, so one that is not is an anomaly worth stopping for. The others are
      // named and left out of scope; a ROOT process sitting in a pin stays the residual risk.
      const cmdline = readCmdline(procRoot, name);
      if (cmdline === '') { noProgram += 1; continue; }
      const uid = readUid(procRoot, name);
      if (ownUid === null || uid === null || uid === ownUid) own.push({pid, uid, cmd: cmdline === null ? 'unknown' : cmdline});
      else others += 1;
      continue;
    }
    const fromCwd = pinOf(cwd);
    if (fromCwd) use(fromCwd, pid, `cwd ${cwd}`);
  }
  return {known: true, users, own, others, noProgram, why: ''};
}

function pinsIn(pinDir) {
  let entries;
  try { entries = fs.readdirSync(pinDir, {withFileTypes: true}); }
  catch (error) {
    if (error.code === 'ENOENT') return [];
    throw new QueueError(`cannot list the pin directory ${pinDir}: ${error.message}`, 76, 'pin_dir_unreadable');
  }
  // Only a real directory whose whole name is a commit: a symlink, a note or a half-written name is not
  // something this code removes.
  return entries.filter(entry => entry.isDirectory() && PIN_NAME.test(entry.name)).map(entry => entry.name);
}

function registeredWorktrees(canonical) {
  const out = git(canonical, ['worktree', 'list', '--porcelain']);
  if (out.status !== 0) return null;
  return String(out.stdout || '').split(/\n\n+/)
    .map(block => block.split('\n').find(line => line.startsWith('worktree ')))
    .filter(Boolean)
    .map(line => path.resolve(line.slice('worktree '.length).trim()));
}

function removePinTree({canonical, dir}) {
  const plain = git(canonical, ['worktree', 'remove', dir]);
  let reason = '';
  if (plain.status !== 0) {
    reason = lastLineOf(plain);
    const forced = git(canonical, ['worktree', 'remove', '--force', dir]);
    if (forced.status !== 0) {
      // A directory no worktree registers is what a killed or disk-full `git worktree add` leaves behind,
      // and it is exactly the residue that filled /tmp: it holds no editable state, and the caller has
      // already established that no live process is inside it.
      const registered = registeredWorktrees(canonical);
      if (registered && !registered.includes(path.resolve(dir)) && fs.existsSync(dir)) {
        try { fs.rmSync(dir, {recursive: true, force: true}); }
        catch (error) { return {removed: false, why: `${lastLineOf(forced)}; and the directory could not be deleted: ${error.message}`}; }
        spawnSync('bash', [path.join(canonical, 'scripts', 'lib', 'build-target.sh'), 'forget', dir], {encoding: 'utf8'});
        return {removed: true, why: `a directory git did not register (${reason})`};
      }
      return {removed: false, why: lastLineOf(forced)};
    }
    reason = `needed --force: ${reason}`;
  }
  git(canonical, ['worktree', 'prune']);
  // The build output is named after the tree, so it goes with it (docs/ONEROOT.md); best effort, like the
  // reuse path above: the next build's sweep deletes an island whose tree is gone anyway.
  spawnSync('bash', [path.join(canonical, 'scripts', 'lib', 'build-target.sh'), 'forget', dir], {encoding: 'utf8'});
  return {removed: true, why: reason};
}

function pruneDeployPins({canonical, pinDir, keeps = [], keepMax = PIN_KEEP_MAX, procRoot = '/proc',
  buildsExcludedBy = '', log = () => {}}) {
  const result = {pinDir, liveness: 'known', liveness_why: '', uninspected: 0, uninspected_own: 0,
    uninspected_others: 0, uninspected_no_program: 0, builds_excluded_by: buildsExcludedBy, blind: [], kept: [], removed: [], failed: []};
  const names = pinsIn(pinDir);
  if (names.length === 0) return result;
  const live = pinProcessUsers(pinDir, procRoot);
  result.liveness = live.known ? 'known' : 'unknown';
  result.liveness_why = live.why;
  result.uninspected = live.noProgram + live.own.length + live.others;
  result.uninspected_own = live.own.length;
  result.uninspected_others = live.others;
  result.uninspected_no_program = live.noProgram;
  // CANNOT TELL = KEEP THE PIN. A real program whose working directory nobody could read may be a build
  // running from any of these trees, and this code has no way to rule that out - so it removes nothing at
  // all and says which processes and why. The one thing that turns the unknown into an answer is a CALLER
  // that can prove no other build exists (`--builds-excluded-by`, e.g. the deploy's own build lock): the
  // proof replaces the inference, and the line then says so instead of the count.
  const blind = live.known && live.own.length > 0 && !buildsExcludedBy;
  result.blind = blind ? live.own.slice(0, 3) : [];
  const chosen = new Map();
  const cap = Number.isFinite(keepMax) && keepMax > 0 ? keepMax : PIN_KEEP_MAX;
  for (const entry of keeps) {
    if (chosen.size >= cap) break;
    const sha = String(entry && entry.sha !== undefined ? entry.sha : entry).toLowerCase();
    if (!names.includes(sha) || chosen.has(sha)) continue;
    chosen.set(sha, (entry && entry.why) || 'named by the caller');
  }
  if (chosen.size < cap) {
    const newest = names.map(name => {
      try { return {name, at: fs.statSync(path.join(pinDir, name)).mtimeMs}; }
      catch { return {name, at: 0}; }
    }).sort((a, b) => b.at - a.at);
    for (const entry of newest) {
      if (chosen.size >= cap) break;
      if (!chosen.has(entry.name)) chosen.set(entry.name, `one of the ${cap} newest pins`);
    }
  }
  for (const [name, seen] of live.users) if (!chosen.has(name)) chosen.set(name, `a live process is inside it (pid ${seen.pid}, ${seen.how})`);
  for (const name of names) {
    if (!live.known) {
      result.kept.push({name, why: chosen.get(name) || `nothing could say which processes are alive (${live.why}), so nothing was removed`});
      continue;
    }
    if (blind) {
      result.kept.push({name, why: chosen.get(name) || `${live.own.length} process(es) of this user could not be inspected and no lock proves no build is running, so nothing was removed`});
      continue;
    }
    if (chosen.has(name)) { result.kept.push({name, why: chosen.get(name)}); continue; }
    const removal = removePinTree({canonical, dir: path.join(pinDir, name)});
    if (removal.removed) result.removed.push({name, why: removal.why});
    else result.failed.push({name, why: removal.why});
  }
  for (const entry of result.kept) log(`pin prune: kept ${entry.name.slice(0, 12)} (${entry.why})`);
  for (const entry of result.removed) log(`pin prune: removed ${entry.name.slice(0, 12)}${entry.why ? ` (${entry.why})` : ''}`);
  for (const entry of result.failed) log(`pin prune: could not remove ${entry.name.slice(0, 12)}: ${entry.why} - left in place, and the deploy goes on`);
  return result;
}

function pinKeeps(options, pinning) {
  const keeps = [];
  if (pinning) keeps.push({sha: pinning, why: 'the commit this pin builds'});
  const dirs = (Array.isArray(options.installDir) ? options.installDir : [options.installDir]).filter(Boolean);
  for (const dir of dirs) keeps.push(...pinKeepsFromRecords(path.resolve(dir)));
  for (const sha of String(options.keep || '').split(/[\s,]+/)) if (sha) keeps.push({sha, why: 'named by --keep'});
  return keeps;
}

async function commandPin(options) {
  if (!options.commit) throw new QueueError('pin needs --commit <sha> (the exact commit to build)', 75, 'usage');
  const {repo, canonical, dir, db} = open(options);
  const owner = resolveOwner({...options, allowDeploy: true});
  const commit = resolveCommit(repo, options.commit);
  if (!commit) throw new QueueError(`pin: cannot resolve ${options.commit} in ${repo}`, 75, 'pin_commit_unknown');
  const branchRef = gitOk(canonical, ['symbolic-ref', '--short', '-q', 'HEAD']).trim();
  if (branchRef !== 'main') {
    throw new QueueError(`pin_not_on_main: ${canonical} has HEAD on '${branchRef || 'detached'}'; a deploy pins a commit from the canonical main, never from another branch`, 75, 'pin_not_on_main');
  }
  const dirt = canonicalDirt(canonical);
  if (dirt.dirty) {
    throw new QueueError(`pin_dirty_canonical: ${canonical} has ${dirt.count} uncommitted change(s) and cannot say which commit is deployed: ${describeDirt(dirt)}. Commit them in their own worktree, or revert them; nothing was pinned`,
      75, 'pin_dirty_canonical');
  }
  const fetch = git(canonical, ['fetch', 'origin', '--prune']);
  if (fetch.status !== 0) say(`pin: warning: git fetch failed (${String(fetch.stderr || '').trim().split('\n').pop()}); pinning against the last known origin/main`);
  const upstream = resolveCommit(canonical, 'origin/main');
  const onMain = upstream && git(canonical, ['merge-base', '--is-ancestor', commit, upstream]).status === 0;
  if (!onMain) {
    throw new QueueError(`pin_not_on_main: ${commit.slice(0, 12)} is not contained in origin/main ${String(upstream || '').slice(0, 12)}; a deploy installs a commit that is on main`, 75, 'pin_not_on_main');
  }
  const pinDir = path.resolve(options.pinDir || PIN_ROOT_DEFAULT());
  const quiet = options.json ? () => {} : say;
  const acquired = await enqueueAndWait({...options, log: quiet, branch: options.branch || `deploy/${commit.slice(0, 12)}`, kind: 'deploy', allowDeploy: true});
  if (!acquired.granted) return acquired;
  const id = acquired.id;
  const finish = (state, reason, extra = {}) => {
    db.prepare('UPDATE queue SET state=?, reason=?, ended_at=?, result=? WHERE id=?').run(state, reason, now(), extra.result || '', id);
    logRow(db, id, state, reason);
    clearHolder(dir, id);
    releaseLease(acquired.lease);
    quiet(`#${id} ${state}: ${reason}`);
  };
  try {
    // Prune BEFORE the new tree is created: a pin directory with no room left in it is what stopped the
    // install of 5ea23581 (2026-11-22), and the pin that could not be created could not clean up either.
    // A bad --keep-max is a usage error and stops the call here, outside the catch below: only the
    // housekeeping itself is allowed to fail quietly.
    const keepMax = pinKeepMax(options);
    let pruned = null;
    try {
      pruned = pruneDeployPins({canonical, pinDir, keeps: pinKeeps(options, commit), keepMax,
        procRoot: options.procRoot || '/proc', buildsExcludedBy: options.buildsExcludedBy || '', log: quiet});
    } catch (error) {
      // Housekeeping never fails a pin: a pin is what a deploy builds, a prune is what keeps /tmp usable.
      quiet(`pin prune: ${String(error.message).split('\n')[0]} - the pin is created anyway`);
    }
    const pinned = ensurePinnedWorktree({canonical, commit, pinDir});
    const reason = `pinned ${commit.slice(0, 12)} at ${pinned.root} for a deploy to build from (canonical ${canonical} stays free; ${pinned.reused ? 'an existing pinned tree was reused' : 'a detached worktree was created'}); the lease is released and a landing may proceed`;
    db.prepare('UPDATE queue SET candidate_tree=?, verified_tree=? WHERE id=?').run(commit, commit, id);
    finish('pinned', reason, {result: JSON.stringify({commit, pin: pinned.root, reused: pinned.reused, owner: owner.id})});
    return emit({id, commit, pin: pinned.root, reused: pinned.reused, canonical,
      prune: pruned && {removed: pruned.removed.length, kept: pruned.kept.length, failed: pruned.failed.length}}, options, reason);
  } catch (error) {
    finish('abandoned', `error: ${error.code || 'failed'}: ${String(error.message).split('\n')[0]}`);
    throw error;
  }
}

// `prune-pins` is the same rule as a command, because a deploy prunes twice: before it pins (inside `pin`)
// and after the install that proved which commit the node runs (scripts/deploy.sh step 8b). It takes no
// lease: it writes no row and reads nothing a landing writes, and it removes only a directory whose whole
// name is a commit, inside the pin directory it was given.
function pinKeepMax(options) {
  const max = options.keepMax === undefined ? PIN_KEEP_MAX : Number(options.keepMax);
  if (!Number.isInteger(max) || max < 1) {
    throw new QueueError(`--keep-max must be a positive integer, not '${options.keepMax}'`, 75, 'usage');
  }
  return max;
}

function commandPrunePins(options) {
  const repo = path.resolve(options.repo || process.cwd());
  const canonical = mainWorktree(repo);
  const pinDir = path.resolve(options.pinDir || PIN_ROOT_DEFAULT());
  // A --json answer is one object on stdout: the human lines are suppressed there, never mixed in.
  const result = pruneDeployPins({canonical, pinDir, keeps: pinKeeps(options), keepMax: pinKeepMax(options),
    procRoot: options.procRoot || '/proc', buildsExcludedBy: options.buildsExcludedBy || '',
    log: options.json ? () => {} : say});
  // The line has to say what it did NOT know, and on what basis it went on anyway. The count is split,
  // because the two halves are different facts: a pid of this user nobody could inspect is an anomaly that
  // stops the removal, and every other user's process is reported and out of scope (a build of this tree
  // runs as this user; the pins are ours, 0755, so no other user can write into one).
  const seen = [
    result.uninspected_own ? `${result.uninspected_own} process(es) of this user not inspected` : '',
    result.uninspected_others ? `${result.uninspected_others} process(es) of other users not inspected` : '',
    result.uninspected_no_program ? `${result.uninspected_no_program} with no program (kernel threads, zombies)` : '',
  ].filter(Boolean).join(', ');
  const summary = `pin prune: ${result.removed.length} removed, ${result.kept.length} kept, ${result.failed.length} left in place in ${pinDir}`
    + (seen ? ` (${seen})` : '')
    + (result.liveness === 'unknown' ? ` - nothing was removed: ${result.liveness_why}` : '')
    + (result.blind.length
      ? ` - nothing was removed: ${result.uninspected_own} process(es) of this user could not be inspected (${result.blind.map(p => `pid ${p.pid} ${p.cmd.slice(0, 40)}`).join('; ')}), so it cannot be told whether a build runs from a pin`
      : '')
    + (result.builds_excluded_by ? ` - no other build can be running (${result.builds_excluded_by})` : '');
  return emit(result, options, summary);
}

// ---- record -------------------------------------------------------------------------------------
//
// A producer runs its focused checks in its own worktree and records what they proved, keyed by the
// retest digest of the tree they ran on. Any later landing whose candidate has the same
// test-relevant inputs reuses that record instead of re-running - which is what makes a docs-only
// upstream move free, and why a branch that lands on a moved main does not pay for its suite twice.
function commandRecord(options) {
  const {repo, db} = open(options);
  const owner = resolveOwner(options);
  const requested = options.tree || options.branch;
  if (!requested) throw new QueueError('record needs --tree <ref> (the tree your checks ran on)', 75, 'usage');
  const tree = resolveCommit(repo, requested);
  if (!tree) throw new QueueError(`record: cannot resolve ${requested} in ${repo}`, 75, 'record_tree_unknown');
  const digest = treeDigest(repo, tree);
  recordProof(db, {digest: digest.retest, tree, by: owner.id, command: options.command || 'recorded by the producer', log: options.log || ''});
  logRow(db, 0, 'recorded', `${owner.id} recorded a proof for tree ${tree.slice(0, 12)} (retest digest ${digest.retest.slice(0, 12)}, ${digest.retest_inputs} test inputs)`);
  return emit({tree, digest: digest.retest, inputs: digest.retest_inputs, compiled: digest.compiled}, options,
    `recorded a proof for ${requested} (${tree.slice(0, 12)}): retest digest ${digest.retest.slice(0, 12)} over ${digest.retest_inputs} test inputs`);
}

// `release` ends a claim the caller owns. Ownership is the harness session that enqueued the row,
// proven the same way as everywhere else, or the very process that holds the lock: an external runner
// that backgrounded `acquire` releases as its session, and nothing else can release its claim. A row
// claimed by another session is ended by a person with `reconcile --evidence`, which logs why.
function ownedRow(db, options) {
  if (!options.id) throw new QueueError('this command needs --id <n> (the row acquire printed)', 75, 'usage');
  const row = db.prepare('SELECT * FROM queue WHERE id=?').get(Number(options.id));
  if (!row) throw new QueueError(`no queue row #${options.id}`, 75, 'queue_row_missing');
  const owner = resolveOwner(options);
  if (row.pid !== process.pid && row.owner !== owner.id) {
    throw new QueueError(`not_your_lease: #${row.id} belongs to ${row.owner} (pid ${row.pid}); ${owner.id} cannot release it. A person ends another session's claim with \`reconcile --id ${row.id} --evidence <text>\``, 75, 'not_your_lease');
  }
  if (row.state !== 'granted') throw new QueueError(`#${row.id} is ${row.state}, not granted: ${row.reason || ''}`, 75, 'not_granted');
  return row;
}

// ---- classify -----------------------------------------------------------------------------------
function commandClassify(options) {
  if (!options.from || !options.to) throw new QueueError('classify needs --from <rev> --to <rev>', 75, 'usage');
  const repo = path.resolve(options.repo || process.cwd());
  const delta = classifyDelta(repo, options.from, options.to);
  if (options.json) return emit(delta, options);
  say(`${delta.from.slice(0, 12)}..${delta.to.slice(0, 12)}: ${delta.commits} commit(s), ${delta.paths.length} path(s): ${delta.retest.why}`);
  say(`retest ${delta.retest.required ? 'REQUIRED' : 'not required'} (branch suite ${delta.retest.branch_suite ? 'rerun' : 'skipped'}, baseline ${delta.retest.baseline ? 'rerun' : 'skipped'}); compiled inputs ${delta.compiled_moved ? 'changed' : 'unchanged'} (${delta.digest.before_compiled.slice(0, 12)} -> ${delta.digest.after_compiled.slice(0, 12)})`);
  for (const entry of delta.paths.slice(0, 25)) {
    say(`  ${entry.status} ${entry.path} [${entry.class}${entry.test_relevant ? ', can change a check' : ', documentation only'}]`);
  }
  if (delta.paths.length > 25) say(`  ... +${delta.paths.length - 25} more`);
  return delta;
}

// ---- running the checks, and what the tree already fails -----------------------------------------
//
// A landing's checks are judged against the known-failures baseline of the main it lands on
// (scripts/lib/landing-baseline.mjs), not against zero: on wasm_the_first, main itself fails twelve
// Lua checks because the installed node's component set is behind the tree, so "zero failures" is a
// condition no correct branch can reach, and demanding it made five sessions improvise their own
// judge. What a landing must prove is that it is not WORSE than main:
//
//   * no failing check that main does not already fail (a new name, or a passing one now failing);
//   * no more failing checks than main, and no section (rust, prompt-docs, ...) that main passed;
//   * an environment-only failure (`cannot fork`, exit 125/126 - scripts/lib/fast-environment.sh) is
//     never a verdict on the code: it is retried once, serially, and only then named as blocked.
//
// The baseline is recorded per (check command, machine, retest digest of main's tree) and reused, so
// a landing pays for a pristine run only when no measurement exists for that tree - and a landing
// that succeeded records the measurement it just made of the merged tree as the baseline for the new
// main, so the next landing on it pays nothing at all.

// THE HOLDER'S BOUND: twice the median checks phase of the last 20 landings that ran checks, capped at 900 s (Fable
// 01/12), never under 120 s; 900 s until five landings have a measured checks phase. WA_LANDING_CHECKS_BOUND
// (seconds) overrides it - the queue's own fixtures, and a person who says so.
const OVERRUN_LOAD = Number(process.env.WA_LANDING_OVERRUN_LOAD || 12);
export function checksBoundSeconds(db) {
  const forced = Number(process.env.WA_LANDING_CHECKS_BOUND || 0);
  if (forced > 0) return forced;
  const rows = db.prepare("SELECT detail FROM log WHERE action='phases' ORDER BY id DESC LIMIT 200").all();
  const seconds = [];
  for (const row of rows) {
    try { const p = JSON.parse(row.detail); if (Number(p.checks) > 0) seconds.push(Number(p.checks)); } catch {}
    if (seconds.length >= 20) break;
  }
  if (seconds.length < 5) return 900;
  seconds.sort((a, b) => a - b);
  const median = seconds[Math.floor(seconds.length / 2)];
  return Math.max(120, Math.min(900, 2 * median));
}

// A BOUND IS A FACT, NOT A HOPE (Fable 01/12: #236 held the lease 3007 s under a lease that "expired in 1800s"):
// with timeoutMs the command runs in its own process group, and past the bound the whole group is stopped (TERM,
// then KILL 10 s later) and the result says overrun - never a verdict on the code.
// The machine's 1-minute load, read where it is (law 7: a bound must not measure load).
function load1() {
  try { return Number(fs.readFileSync('/proc/loadavg', 'utf8').split(' ')[0]) || 0; } catch { return os.loadavg()[0] || 0; }
}

// extend(): asked EACH time the timeout fires; a number of ms > 0 lets the run go on that much longer, 0 stops it.
// A PROOF IS JUDGED WHERE HEALTH IS JUDGED: OUTSIDE ANY wa PROCESS TREE (factory-unjam, 15/12). Measured: the wa
// orchestrator proved change/land-free@98f113446 with `mission.sh prove` from its own turn, so the ship check ran
// under `wa serve` with WASM_AGENT_IN_TURN=1, and install-guards and update-two-truths were red twice ("upgrade:
// refused inside a turn running on the node it would replace", scripts/lib/turn-guard.sh) while main-health had both
// green on the same base - 28 minutes and a slot for a verdict about where the proof ran, not about the branch. So a
// prove started under a wa ancestor runs its ship check as a transient user unit (systemd-run --user --pipe --wait:
// same stdio, same exit code, the parent chain is systemd's), with the turn and session markers removed - the
// environment main-health has. A host without systemd-run runs it in place and says so.
// WA_PROVE_UNDER_WA=1 is the row's seam (a test cannot manufacture a `wa serve` ancestor).
export const TURN_MARKERS = ['WASM_AGENT_IN_TURN', ...LANE_MARKERS];
function outsideWa({command, env, cwd, say: tell = () => {}}) {
  const ancestor = process.env.WA_PROVE_UNDER_WA === '1' ? 'wa (WA_PROVE_UNDER_WA)'
    : (waAncestorOf(process.pid, {node: true}) || (String(env.WASM_AGENT_IN_TURN || '') === '1' ? 'a turn (WASM_AGENT_IN_TURN=1)' : null));
  if (!ancestor) return {command, env};
  const clean = {...env};
  for (const marker of TURN_MARKERS) delete clean[marker];
  const probe = spawnSync('systemd-run', ['--user', '--quiet', '--version'], {encoding: 'utf8', env: clean});
  if (probe.error || probe.status !== 0) {
    tell('prove: this run is under ' + ancestor + ' and systemd-run --user is not available, so the ship check runs in place; rows that refuse inside a turn will be red here and green in main-health');
    return {command, env: clean};
  }
  const names = Object.keys(clean).filter(name => /^[A-Za-z_][A-Za-z0-9_]*$/.test(name));
  const wrapped = ['systemd-run', '--user', '--pipe', '--wait', '--collect', '--quiet', '--working-directory=' + cwd,
    ...names.map(name => '--setenv=' + name), 'bash', '-c', command].map(shellQuote).join(' ');
  tell('prove: this run is under ' + ancestor + '; the ship check runs outside it (systemd-run --user), without ' + TURN_MARKERS.join(', ') + ', as main-health does');
  return {command: wrapped, env: clean};
}
function shellQuote(text) { return "'" + String(text).replace(/'/g, "'\\''") + "'"; }

function captureCommand({cwd, command, log, env = process.env, echo = true, timeoutMs = 0, extend = null}) {
  return new Promise(resolve => {
    const child = spawn(command, {shell: true, cwd, env, detached: timeoutMs > 0});
    let overrun = false, timer = null, extended = null;
    if (timeoutMs > 0) {
      const fire = () => {
        const more = extend ? Number(extend()) || 0 : 0;
        if (more > 0) { extended = {at: Date.now(), load: load1(), times: (extended ? extended.times : 0) + 1}; timer = setTimeout(fire, more); return; }
        overrun = true;
        try { process.kill(-child.pid, 'SIGTERM'); } catch {}
        setTimeout(() => { try { process.kill(-child.pid, 'SIGKILL'); } catch {} }, 10000).unref();
      };
      timer = setTimeout(fire, timeoutMs);
    }
    let output = '';
    const take = chunk => { const text = chunk.toString(); output += text; if (echo) process.stdout.write(text); };
    child.stdout.on('data', take);
    child.stderr.on('data', take);
    child.on('error', error => {
      try { fs.writeFileSync(log, `${output}\n${error.message}\n`, 'utf8'); } catch { /* the row carries it */ }
      resolve({code: 127, output: `${output}\n${error.message}`, log, error: String(error.message)});
    });
    child.on('close', code => {
      if (timer) clearTimeout(timer);
      try { fs.writeFileSync(log, output, 'utf8'); } catch { /* the row carries it */ }
      if (overrun) { resolve({code: 124, output, log, overrun: true, extended}); return; }
      resolve({code: code === null ? 126 : code, output, log, extended});
    });
  });
}

// THE BINARY IS THE RUNNER'S TO RESOLVE, AND IT IS NEVER HANDED ONE FROM ANOTHER COMMIT (mission
// prove-environment-sees-what-health-sees, 02/12). This used to pick a WA_BIN for a tree whose PATH had no
// `wa`: the canonical checkout's release binary, else ~/.local/bin/wa. MEASURED on 73f94e74, the release-cuts
// prove: the queue's own process runs from an orchestrator turn (PATH=/usr/local/bin:/usr/bin, no `wa`), so
// this function set WA_BIN=/home/victor/.local/bin/wa - a build of 81611d2a, an OLDER commit whose version line
// says v0.1.3 while the tree says v0.1.4 - and every row of that prove was graded by it. scripts/fast.sh
// honours an explicit WA_BIN as the caller's choice (scripts/lib/fast-binary.sh), so the whole run was about
// bytes main did not have: pin-label and build-info were red "on main" in the prove and green in main-health,
// which grades with a binary of the tip's own compiled inputs.
//
// So the environment here is the caller's and nothing more: scripts/fast.sh resolves (and, when it must,
// builds) the tree's own binary exactly as main-health does, and it refuses BY NAME when it cannot - which is
// an honest "could not run" (the queue's environment verdict), never a verdict taken with another commit's
// node. The parameter stays because every call site passes the tree it is about, and a reader of those lines
// should be able to see which tree a run is for.
function checksEnvironment(canonical, extra = {}) {
  void canonical;
  return {...process.env, ...extra};
}

function judgedRun(captured, what) {
  const run = parseCheckLog(captured.output, {exitCode: captured.code});
  return {run, what, log: captured.log, code: captured.code};
}

// The baseline for the main this landing starts from: the recorded one when the tree's check inputs
// are unchanged, otherwise ONE measurement of that commit in the CANONICAL CHECKOUT, recorded so no
// later landing on the same inputs pays for it again.
//
// Why the canonical checkout and not a fresh `git worktree`: measured here on 2026-11-10 (row #27),
// the same commit checked out in a throw-away worktree failed a DIFFERENT set of checks than the same
// commit in the canonical directory (in the worktree: test-binding-runtime, test-capability-inventory,
// test-changes-roundtrip, test-cli-bash-restart; in the canonical checkout: the graph/codemode/features
// set the installed component set produces). The difference is state the worktree does not have and
// the directory does, and a baseline not measured where the candidate runs refuses correct branches.
// So the baseline is main's own commit, detached, in the canonical checkout, under the lease; the tree
// is put back on `main` before anything else happens. A record whose `source` is `pristine` (the older
// worktree measurement) is never reused: it is not the same environment.
async function ensureBaseline({id, canonical, upstream, command, dir, db, say, by = 'queue'}) {
  const digest = treeDigest(canonical, upstream).retest;
  const cached = baselineOf(db, {digest, command});
  if (cached && cached.source !== 'pristine') {
    say(`#${id} baseline reused: ${(cached.names || []).length} known failure(s) recorded for main's check inputs ${digest.slice(0, 12)} by ${cached.recorded_by || 'an earlier landing'} (${cached.source || 'recorded'}), measured on ${String(cached.commit || '').slice(0, 12)}; no extra run`);
    return cached;
  }
  say(`#${id} no usable baseline for main ${upstream.slice(0, 12)} with \`${checkCommandKey(command)}\` (check inputs ${digest.slice(0, 12)}); measuring it once, in this checkout`);
  const checkout = git(canonical, ['checkout', '--quiet', '--detach', upstream]);
  if (checkout.status !== 0) {
    throw new QueueError(`baseline_unavailable: cannot put ${canonical} at ${upstream.slice(0, 12)} to measure the baseline: ${String(checkout.stderr || checkout.stdout || '').trim().split('\n').slice(-2).join(' | ')}. Nothing was merged or pushed.`,
      75, 'baseline_unavailable');
  }
  let captured;
  try {
    captured = await captureCommand({
      cwd: canonical, command, env: checksEnvironment(canonical), echo: false,
      log: path.join(dir, `baseline-${upstream.slice(0, 12)}.log`),
    });
  } finally {
    const back = git(canonical, ['checkout', '--quiet', 'main']);
    if (back.status !== 0) {
      throw new QueueError(`baseline_checkout_stuck: measured the baseline but could not put ${canonical} back on main: ${String(back.stderr || back.stdout || '').trim().split('\n').slice(-2).join(' | ')}. Nothing was merged or pushed; the checkout is at ${upstream.slice(0, 12)}, detached, and a person must put it back on main.`,
        76, 'baseline_checkout_stuck');
    }
  }
  const run = parseCheckLog(captured.output, {exitCode: captured.code});
  if (!run.named && !run.ok) {
    throw new QueueError(`baseline_unavailable: '${checkCommandKey(command)}' exited ${captured.code} on ${upstream.slice(0, 12)} without naming a failing test, so a by-name comparison would be a guess. Run a check command that prints \`FAIL <section> <name> (exit N)\` lines (scripts/fast.sh does). Nothing was merged or pushed.`,
      75, 'baseline_unavailable');
  }
  const record = baselineRecord({run, command: checkCommandKey(command), commit: upstream, digest, host: hostName(), source: 'canonical'});
  recordBaseline(db, {digest, command, commit: upstream, record, by});
  logRow(db, 0, 'baseline', `measured on ${upstream.slice(0, 12)} in ${canonical} (check inputs ${digest.slice(0, 12)}) with '${checkCommandKey(command)}': ${record.names.length} known failure(s), exit ${captured.code}`);
  say(`#${id} baseline measured on ${upstream.slice(0, 12)}: ${record.names.length} known failure(s)${record.names.length ? ` (${record.names.slice(0, 4).join(', ')}${record.names.length > 4 ? ', ...' : ''})` : ''}; recorded for check inputs ${digest.slice(0, 12)}`);
  return record;
}

// ---- re-checking a "new" failure -----------------------------------------------------------------
//
// Measured here on 2026-11-10 (rows #27, #28 and #30): the set of checks this machine fails MOVES
// between runs - within eight minutes the same main failed graph/codemode/cli-view, then a disjoint
// completion-packet/context-usage set, then the first set again, and the same five rows run directly
// failed identically on main and on the merge. The installed component set and the load on a shared
// node change under a run, so "a name the baseline does not have" is not by itself the branch's fault,
// and refusing a correct branch is the failure this whole change exists to remove.
//
// The attribution used here is A-B-A, the classic answer to a flaky environment, and it measures the
// TREE and nothing else: the named Lua rows are run directly (the row recipe of scripts/fast.sh's
// lua_run: this binary, this tree as the Lua root, a scratch home, no node, no rendezvous) on main,
// then on the merged tree, then on main again. Running the rows directly rather than through the
// check command is deliberate: the baseline tree carries its own scripts/, and an older runner there
// would not honour a "just these rows" request - which is exactly how row #30 got a false answer.
//
//   * fails in EITHER main run -> unstable on this machine, never charged to the branch;
//   * passes both main runs and the merged run -> the branch's: the landing is refused;
//   * passes on the merged tree -> transient, reported and not charged.
//
// It runs only when a candidate would otherwise be refused, and only over the rows involved.
function luaRowsOf(run) {
  return [...new Set(run.failures.map(failure => failure.name)
    .filter(name => /^lua scripts\/[^ ]+\.lua$/.test(name))
    .map(name => name.slice(4)))].sort();
}

// One row, the way scripts/fast.sh runs it: WA_SCRIPT with this tree as WASM_AGENT_LUA_ROOT, its own
// scratch home and its own database, no rendezvous and no relay. Returns true when the row passed.
function runLuaRow({binary, cwd, row, timeoutMs = 180000}) {
  // A row the tree does not have cannot fail there. This is the whole difference between "main passes
  // it" and "main never had it", and it is what makes a row a branch ADDS measurable.
  if (!fs.existsSync(path.join(cwd, row))) return {row, ok: true, code: null, last: 'not in this tree'};
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-recheck-'));
  try {
    const result = spawnSync(binary, ['--db', path.join(home, 't.db')], {
      cwd, timeout: timeoutMs, encoding: 'utf8',
      env: {...process.env, WASM_AGENT_LUA_ROOT: cwd, WASM_AGENT_HOME: home,
        WASM_AGENT_RENDEZVOUS: '', WASM_AGENT_RELAY: '', WASM_AGENT_MANAGED: '0', WA_SCRIPT: row},
    });
    return {row, ok: result.status === 0, code: result.status, last: String(result.output || '').trim().split(/\r?\n/).filter(Boolean).slice(-1)[0] || ''};
  } finally {
    try { fs.rmSync(home, {recursive: true, force: true}); } catch { /* windows may hold a handle */ }
  }
}

function runLuaRows({binary, cwd, rows, log, label}) {
  const outcomes = new Map();
  const lines = [`# ${label}: ${rows.length} row(s) in ${cwd}`];
  for (const row of rows) {
    const outcome = runLuaRow({binary, cwd, row});
    outcomes.set(row, outcome.ok);
    lines.push(`${outcome.ok ? 'pass' : 'FAIL'} ${row} (exit ${outcome.code}) ${outcome.last.slice(0, 160)}`);
  }
  try { fs.writeFileSync(log, `${lines.join('\n')}\n`, 'utf8'); } catch { /* the row carries it */ }
  return outcomes;
}

function hostBinary(canonical) {
  const dirs = String(process.env.PATH || '').split(path.delimiter).filter(Boolean);
  const onPath = dirs.flatMap(dir => [path.join(dir, process.platform === 'win32' ? 'wa.exe' : 'wa'), path.join(dir, 'wa')])
    .find(candidate => { try { return fs.statSync(candidate).isFile(); } catch { return false; } });
  if (onPath) return onPath;
  for (const candidate of [path.join(canonical, 'rust', 'target', 'release', 'wa.exe'),
    path.join(canonical, 'rust', 'target', 'release', 'wa'),
    path.join(os.homedir(), '.local', 'bin', 'wa')]) {
    if (fs.existsSync(candidate)) return candidate;
  }
  return 'wa';
}

// main -> merged -> main, on the same rows, seconds apart, each in the tree that HOLDS that state.
//
// WHERE EACH LEG RUNS (the golden-path landing's regression, 12/12). The merge this landing judges is made in the LANE
// (laneTree), and the canonical checkout stays on main for the whole run. This function used to measure the merged leg by
// checking the merged commit out of the canonical tree; once the merge moved to the lane, that leg ran on MAIN's tree,
// where a row the branch ADDS does not exist - and a row a tree does not have cannot fail there (runLuaRow). A brand-new
// failing row was therefore reported as "passed on the merged tree when measured alone, so transient", nothing was
// charged, and change/broken LANDED: a red branch reported success to its caller. So the merged leg is measured where the
// merge lives - the lane, never moved and never checked out - and main's two legs in a throwaway worktree detached at
// the base, made and removed here. The canonical checkout is not touched at all.
async function recheckNewFailures({id, canonical, lane, merged, upstream, baseDigest, command, baseline, names, dir, db, say}) {
  const wanted = names.filter(name => /^lua scripts\/[^ ]+\.lua$/.test(name));
  const outsideLua = names.filter(name => !/^lua scripts\/[^ ]+\.lua$/.test(name));
  const result = {reproduced: [], unstable: [], transient: [], outside_lua: outsideLua};
  if (wanted.length === 0) return result;
  const rows = wanted.map(name => name.slice(4));
  const binary = hostBinary(canonical);
  say(`#${id} ${rows.length} new row(s); measuring them on main, merged, main (A-B-A) before calling them the branch's`);
  // THE MERGED LEG IS MEASURED WHERE THE MERGE IS (see above): the lane's working tree, read back first, so a leg that
  // would judge some other tree refuses instead of answering. A leg that cannot be measured is unproven, never a pass.
  const laneHead = resolveCommit(lane, 'HEAD');
  if (laneHead !== merged) {
    throw new QueueError(`recheck_unavailable: the lane ${lane} is at ${String(laneHead).slice(0, 12)}, not at the merged tree ${String(merged).slice(0, 12)} this row was checked on, so the merged leg cannot be measured where it lives. Nothing was pushed.`,
      75, 'recheck_unavailable');
  }
  // A leg judged on a row the tree has edited is not the merged tree's answer, so the rows themselves are read back
  // clean (a check that leaves an artifact elsewhere in the lane is reported, never refused: the tree it measured is
  // still the tree the check saw).
  const editedRows = String(git(lane, ['status', '--porcelain=v1', '--untracked-files=normal', '--', ...rows]).stdout || '')
    .split('\n').map(line => line.trim()).filter(Boolean);
  if (editedRows.length) {
    throw new QueueError(`recheck_unavailable: the lane ${lane} has uncommitted change(s) in the row(s) to re-check: ${editedRows.join(', ')}. The merged leg would judge something other than the merged tree. Nothing was pushed.`,
      75, 'recheck_unavailable');
  }
  const laneDirt = canonicalDirt(lane);
  if (laneDirt.dirty) say(`#${id} the lane has ${laneDirt.count} uncommitted change(s) after the check (${describeDirt(laneDirt)}); the named rows are clean, so they are measured as the merged tree has them`);
  // Main's two legs get a tree of their own: a throwaway worktree of this repository, detached at the base, never the
  // canonical checkout (which this landing does not move) and never the lane (which holds the merge).
  const holderDir = path.join(gitCommonDir(canonical), 'wa-factory');
  let holder = null;
  let mainTree = null;
  let onMainFirst, onMerged, onMainAgain;
  try {
    try {
      fs.mkdirSync(holderDir, {recursive: true});
      holder = fs.mkdtempSync(path.join(holderDir, 'recheck-'));
      mainTree = path.join(holder, 'tree');
    } catch (error) {
      throw new QueueError(`recheck_unavailable: cannot make a tree beside the lane to re-check ${rows.join(' ')} on main ${upstream.slice(0, 12)}: ${String(error && error.message || error)}. Nothing was pushed.`,
        75, 'recheck_unavailable');
    }
    const add = git(canonical, ['worktree', 'add', '--detach', '-q', mainTree, upstream]);
    if (add.status !== 0) {
      throw new QueueError(`recheck_unavailable: cannot put a clean tree at ${upstream.slice(0, 12)} to re-check ${rows.join(' ')}: ${String(add.stderr || add.stdout || '').trim().split('\n').slice(-2).join(' | ')}. Nothing was pushed.`,
        75, 'recheck_unavailable');
    }
    if (resolveCommit(mainTree, 'HEAD') !== upstream) {
      throw new QueueError(`recheck_unavailable: the measurement tree ${mainTree} is at ${String(resolveCommit(mainTree, 'HEAD')).slice(0, 12)}, not at main ${upstream.slice(0, 12)}, so a re-check there would judge the wrong tree. Nothing was pushed.`,
        75, 'recheck_unavailable');
    }
    onMainFirst = runLuaRows({binary, cwd: mainTree, rows, log: path.join(dir, `recheck-a1-${upstream.slice(0, 12)}.log`), label: `main ${upstream.slice(0, 12)}`});
    onMerged = runLuaRows({binary, cwd: lane, rows, log: path.join(dir, `recheck-b-${merged.slice(0, 12)}.log`), label: `merged tree ${merged.slice(0, 12)}`});
    onMainAgain = runLuaRows({binary, cwd: mainTree, rows, log: path.join(dir, `recheck-a2-${upstream.slice(0, 12)}.log`), label: `main ${upstream.slice(0, 12)} again`});
  } finally {
    if (mainTree) git(canonical, ['worktree', 'remove', '--force', mainTree]);
    if (holder) { try { fs.rmSync(holder, {recursive: true, force: true}); } catch { /* windows may hold a handle */ } }
  }
  result.unstable = rows.filter(row => !onMainFirst.get(row) || !onMainAgain.get(row))
    .map(row => `lua ${row}`);
  const suspects = rows.filter(row => onMainFirst.get(row) && onMainAgain.get(row));
  result.reproduced = suspects.filter(row => !onMerged.get(row)).map(row => `lua ${row}`);
  result.transient = suspects.filter(row => onMerged.get(row)).map(row => `lua ${row}`);
  if (result.unstable.length) {
    say(`#${id} fails on main too, so not this branch's: ${result.unstable.join(', ')} (unstable on this machine)`);
    // main was measured more recently than the baseline was: keep the fresher fact, so the next
    // landing on the same check inputs does not pay to discover it again.
    const merged = [...new Set([...(baseline.names || []), ...result.unstable])].sort();
    recordBaseline(db, {digest: baseDigest, command, commit: upstream, by: 'queue',
      record: {...baseline, names: merged, failed_checks: Math.max(Number(baseline.failed_checks) || 0, merged.length),
        environment_names: [...new Set([...(baseline.environment_names || []), ...result.unstable])].sort(),
        source: 'recheck', at: Math.floor(Date.now() / 1000)}});
  }
  if (result.transient.length) say(`#${id} passed on the merged tree when measured alone, so transient: ${result.transient.join(', ')}`);
  if (result.reproduced.length) say(`#${id} passes on main twice and fails on the merged tree: ${result.reproduced.join(', ')}`);
  return result;
}

// ---- land ---------------------------------------------------------------------------------------
// ------------------------------------------------------------------ WHO MAY LAND (Fable 26/11)
//
// MEASURED 26/11 21:46Z: a worker ran `landing-queue.mjs land --branch change/codemode-seam-leaves-the-host` FROM ITS
// OWN WORKTREE, the merge went into the CANONICAL checkout, and the unpushed merge 5ed64ea4 diverged main from
// origin/main and blocked the install for twenty minutes. Every protection the queue had was about the TREE or the ROW
// (dirty canonical, who holds the lease); none asked WHO was asking. `--dry-run` was the only thing between a worker and
// main, and a worker does not pass it.
//
// So the two verbs that write the canonical checkout or push - `land` and `reconcile` - require the LANDING LANE, and
// the refusal names the way forward. Three facts, any one of which refuses, checked before anything is opened or
// written:
//
//   1. A SESSION/WORKER MARKER in the environment: WASM_AGENT_SESSION_ID, WA_SESSION_ID, WA_SESSION, WA_MISSION or
//      WASM_AGENT_IN_TURN=1 - the harness's own word for "this is a turn", and docs/LANDING-QUEUE.md:211 already names
//      the first two as the harness-env marker.
//   2. A SESSION ANCESTOR: an ancestor process that is a `wa` CLI (scripts/lib/turn-guard.sh's rule, one language
//      further out). MEASURED while writing this: a tool shell under a `wa chat --once` turn carries NONE of the
//      markers above, so the environment alone would have let this very session land - the process tree is the fact
//      that does not go stale.
//   3. THE REPO IS A LINKED WORKTREE OF THE CANONICAL CHECKOUT: a worker's tree is a worktree of the canonical one, and
//      that is exactly the 21:46Z shape. The canonical itself and an independent clone (the orchestrator's
//      `_orch/tree`) are the lane's shapes and pass.
//
// And the lane must HOLD ITS TOKEN: `<home>/.wasm-agent/lane/land.token`, a regular file, mode 0600 or stricter, 32
// characters or more. The path is NOT readable from an environment variable (an override is a bypass) and no flag or
// variable skips any of this. `--dry-run` stays open to everyone: it merges and pushes nothing.
function laneTokenPath() {
  const home = process.env.WASM_AGENT_HOME || process.env.HOME || '';
  return path.join(home, '.wasm-agent', 'lane', 'land.token');
}

/// Why `land`/`reconcile` may not run here, or null. `extra` is the row's seam (env, ppidWalk, token, canonical).
function laneProblem(verb, options, extra = {}) {
  const worker = sessionContext(extra);
  if (worker) {
    return `landing is the orchestrator's: ${verb} from a worker (${worker}) is refused and nothing was written. `
      + `A worker does not land its own branch - write READY <sha> in your ready file and the orchestrator lands it. `
      + `A dry run is open to you: --dry-run merges and pushes nothing.`;
  }
  const token = extra.token !== undefined ? extra.token : laneTokenPath();
  let stat = null;
  try { stat = fs.lstatSync(token); } catch { stat = null; }
  if (!stat) {
    return `landing is the orchestrator's: ${verb} needs the lane token at ${token} and it is not there. `
      + `The lane creates it once: mkdir -p ${path.dirname(token)} && (umask 077; head -c 32 /dev/urandom | base64 > ${token}). `
      + `Write READY <sha> in your ready file if you are a worker; nothing was written.`;
  }
  if (!stat.isFile()) {
    return `landing is the orchestrator's: the lane token ${token} is not a regular file, so it is refused and nothing was written.`;
  }
  const mode = stat.mode & 0o777;
  if ((mode & 0o077) !== 0) {
    return `landing is the orchestrator's: the lane token ${token} is mode 0${mode.toString(8)} - it must be 0600 or stricter, because a token any reader can take is not a token. Nothing was written.`;
  }
  let body = '';
  try { body = fs.readFileSync(token, 'utf8').trim(); } catch { body = ''; }
  if (body.length < 32) {
    return `landing is the orchestrator's: the lane token ${token} holds ${body.length} character(s); 32 or more are required. Nothing was written.`;
  }
  // A worker's own tree is the 21:46Z shape: a worktree OF the canonical checkout. The canonical itself and an
  // independent clone are the lane's shapes and pass.
  const repo = path.resolve(options.repo || process.cwd());
  let canonical = extra.canonical || null;
  try { canonical = canonical || mainWorktree(repo); } catch { canonical = null; }
  if (canonical && path.resolve(repo) !== path.resolve(canonical)) {
    let commonA = null;
    let commonB = null;
    try { commonA = gitCommonDir(repo); commonB = gitCommonDir(canonical); } catch { commonA = null; }
    if (commonA && commonB && commonA === commonB) {
      return `landing is the orchestrator's: ${verb} was asked to run from ${repo}, which is a linked WORKTREE of the `
        + `canonical checkout ${canonical}. A landing merges into the canonical tree; running the queue from a worker's `
        + `own worktree is the 26/11 incident (an unpushed merge that diverged main). Run it from ${canonical} or from an `
        + `independent clone, or write READY <sha> in your ready file. Nothing was written.`;
    }
  }
  return null;
}

function requireTheLane(verb, options, extra = {}) {
  const problem = laneProblem(verb, options, extra);
  if (problem) throw new QueueError(problem, 75, verb === 'reconcile' ? 'lane_only' : 'lane_token');
}

// ---- off the lease: a whole-suite candidate is proven before it queues ------------------------------------------
// Fable 01/12: "unaccounted path -> whole suite must not hold the lease". A ship whose plan (ship-check --plan) is the
// whole suite runs it HERE, before the row is enqueued: on origin/main merged with the branch, in ONE stable worktree
// (<git dir>/wa-factory/offlease-tree, one at a time - a stable path is a warm build), with no lease. Green records a
// proof for that merged tree's retest digest and an 'offlease-proven' row (branch, tip, merged commit). The landing
// then needs no retest when main's check inputs did not move, and otherwise selects only what moved since that tree
// (WA_SHIP_DIFF_BASE). Red refuses before anything is queued. A narrow plan skips this: on the lease it is cheap.
export function offLeaseProvenFor(db, branch, tip) {
  if (!tip) return null;
  // A worker's own proof counts here too (lease-is-seconds job 2): it is the tree the branch was proven on, and so the
  // tree a retest after an upstream move diffs from.
  const rows = db.prepare("SELECT detail FROM log WHERE action IN ('offlease-proven','worker-proven') ORDER BY id DESC LIMIT 400").all();
  for (const row of rows) {
    let fact = null; try { fact = JSON.parse(row.detail); } catch { continue; }
    const on = fact && (fact.tip || fact.merged);
    if (fact && fact.branch === branch && (fact.tip === tip || fact.merged === tip) && on && fact.merged) return fact.merged;
  }
  return null;
}

// Who is waiting for the off-lease tree, as files (one per waiting pid), so status can say "waiting N, oldest S s".
const offleaseWaitDir = items => path.join(items, 'offlease-waiters');
export function offLeaseStatus(db, items) {
  const dir = offleaseWaitDir(items);
  let waiting = 0, oldest = 0;
  try {
    for (const name of fs.readdirSync(dir)) {
      const pid = Number(name.replace(/\.json$/, ''));
      try { process.kill(pid, 0); } catch { continue; }
      const w = JSON.parse(fs.readFileSync(path.join(dir, name), 'utf8'));
      waiting++; oldest = Math.max(oldest, now() - Number(w.since || now()));
    }
  } catch {}
  const last = db.prepare("SELECT detail FROM log WHERE action='offlease-proven' ORDER BY id DESC LIMIT 1").get();
  let lastSeconds = null; try { lastSeconds = last ? JSON.parse(last.detail).seconds : null; } catch {}
  // Unaccounted paths: what ship-check named "the whole suite" in the last 24 h (items/unaccounted.tsv).
  const paths = new Set();
  try {
    for (const line of fs.readFileSync(path.join(items, 'unaccounted.tsv'), 'utf8').split('\n')) {
      const [at, p] = line.split('\t'); if (p && now() - Number(at) < 86400) paths.add(p);
    }
  } catch {}
  return {waiting, oldest, lastSeconds, unaccounted: [...paths]};
}

const CLASS_RANK = {speed: 0, revert: 1, deploy: 1, fix: 2, feature: 3};
const OFFLEASE_SLOTS = [['offlease-tree', 'offlease-tree'], ['offlease-tree-2', 'offlease-tree-2']];
// The heavy runs beside a second proof: health's full suite, the lease holder's checks, the first tree's proof.
function heavyRuns(items, db) {
  let n = 0;
  try { const pid = Number(fs.readFileSync(path.join(items, 'health.pid'), 'utf8').trim()); if (pid > 0) { process.kill(pid, 0); n++; } } catch {}
  if (db.prepare("SELECT 1 FROM queue WHERE state='granted' LIMIT 1").get()) n++;
  return n;
}
function offleaseLine(items) {
  const line = [];
  try {
    for (const name of fs.readdirSync(offleaseWaitDir(items))) {
      const pid = Number(name.replace(/\.json$/, ''));
      try { process.kill(pid, 0); } catch { continue; }
      try { const w = JSON.parse(fs.readFileSync(path.join(offleaseWaitDir(items), name), 'utf8')); line.push({pid, rank: Number(w.rank ?? 3), since: Number(w.since || 0)}); } catch {}
    }
  } catch {}
  return line.sort((a, b) => a.rank - b.rank || a.since - b.since || a.pid - b.pid);
}
// A proof runs low (scripts/lib/low-priority.sh: nice 19, idle IO, 4 jobs, its own component root and base tree). A tree
// without the wrapper (a fixture, a tree from before it) runs at nice 19 + idle IO, never at the lease's priority.
const LOW_CMD = (command) => `if [ -f scripts/lib/low-priority.sh ]; then bash scripts/lib/low-priority.sh ${command}; else nice -n 19 ionice -c3 ${command}; fi`;
async function takeOffleaseSlot(items, {db, rank, branch}) {
  const deadline = Date.now() + 4 * 3600 * 1000;
  let said = false;
  while (Date.now() < deadline) {
    const head = offleaseLine(items)[0];
    if (!head || head.pid === process.pid) {
      for (const [i, [lease, dirName]] of OFFLEASE_SLOTS.entries()) {
        if (i > 0 && heavyRuns(items, db) + 1 >= 3) continue;   // the first tree's proof counts as one
        if (tryLease(items, lease)) return {tree: path.join(items, dirName), slot: i + 1, lease};
      }
    }
    if (!said) { said = true; say(`off the lease: ${branch} waits for an off-lease tree (class rank ${rank}; head of the line: ${head && head.pid === process.pid ? 'this one' : `pid ${head && head.pid}`})`); }
    await sleep(2000);
  }
  return null;
}

async function offLeaseProof(options, {canonical, dir, db, owner, plan: doorPlan = null}) {
  if (!options.ship || options.dryRun || process.env.WA_LANDING_OFFLEASE === '0') return {action: 'skipped'};
  // forced: a ship stopped at the holder's bound comes back here (Fable 01/12): nothing slower than the bound runs on
  // the lease, and nothing is unlandable - it is proven off the lease whatever its plan says.
  const forced = Boolean(options.offLeaseForced);
  // JOB 3 (lease-is-seconds): a proof covers the TREE this branch would produce on the main it would land on, never a
  // tip by itself. Main moves between a proof and its landing, the tree changes, and then - and only then - is the ship
  // proven again, for what moved since the base it was proven on.
  const state = provenTree(db, canonical, options.branch);
  const {tip} = state;
  if (!tip) return {action: 'skipped'};
  // Forced means the checks exceeded the lease bound, not that a green door proof expired.
  // A full door plan would otherwise run a second time on the off-lease line. Match the fresh
  // candidate's proof, not just the last green for this branch (main may have moved again).
  const doorProven = state.proof?.command === SHIP_CHECK && state.proven?.at === 'door'
    && state.proven.tip === tip && state.proven.merged === state.proof.tree && state.proven.digest === state.digest;
  if (state.proof && (!forced || doorProven)) {
    say(`off the lease: ${options.branch} would produce ${String(state.tree).slice(0, 12)} on ${state.base.slice(0, 12)}, already proven by ${state.proof.verified_by} ${age(state.proof.verified_at)} ago (${state.proof.command})`);
    return {action: 'proven-before'};
  }
  if (state.conflict) return {action: 'skipped', why: 'does not merge (the queue will say so)'};
  // THE PLAN BEFORE THE LEASE (Fable 01/12: four narrow ships waited behind one whole-suite proof to learn a plan that
  // takes seconds). The static door learned it on the same merge; a narrow ship that is not a landing-path ship goes
  // straight to the queue and never waits for the off-lease tree.
  // Landing-path ships proved their own plan at the door; a forced re-entry with a narrow plan was stopped by load,
  // not by its size (the bound now lets a loaded run go on) - neither waits behind whole-suite proofs (Fable 01/12).
  if (doorPlan && !doorPlan.startsWith('plan full')) {
    say(`off the lease: ${options.branch} ${doorPlan} (learned at the door)${forced ? ' - a narrow re-entry' : ''} - it runs on the lease`);
    return {action: 'narrow', plan: doorPlan};
  }
  const items = path.join(gitOk(canonical, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim(), 'wa-factory');
  fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
  // THE OFF-LEASE LINE IS ORDERED LIKE THE LEASE, AND HAS TWO TREES (Fable 01/12: 8 waiting, oldest 1204 s, on one
  // unordered tree). A candidate waits here, off the queue - and says so (offLeaseStatus); only the head of the line
  // (class order, then age) takes a tree; the second tree is taken only while fewer than three heavy runs go on.
  fs.mkdirSync(offleaseWaitDir(items), {recursive: true});
  const waitFile = path.join(offleaseWaitDir(items), `${process.pid}.json`);
  const rank = CLASS_RANK[classOf({kind: options.kind, requested: options.class, branch: options.branch})] ?? 3;
  fs.writeFileSync(waitFile, JSON.stringify({since: now(), branch: options.branch, rank}));
  let slot;
  try { slot = await takeOffleaseSlot(items, {dir, db, rank, branch: options.branch}); } finally { fs.rmSync(waitFile, {force: true}); }
  if (!slot) return {action: 'skipped', why: 'no off-lease tree within 4 h'};
  const tree = slot.tree;
  try {
    spawnSync('git', ['-C', canonical, 'fetch', '-q', 'origin', 'main'], {encoding: 'utf8'});
    const base = resolveCommit(canonical, 'origin/main');
    const gitIn = (...args) => spawnSync('git', ['-C', tree, ...args], {encoding: 'utf8'});
    if (spawnSync('git', ['-C', tree, 'rev-parse', '--git-dir'], {encoding: 'utf8'}).status !== 0) {
      fs.rmSync(tree, {recursive: true, force: true});
      spawnSync('git', ['-C', canonical, 'worktree', 'prune'], {encoding: 'utf8'});
      if (spawnSync('git', ['-C', canonical, 'worktree', 'add', '--detach', '-q', tree, base], {encoding: 'utf8'}).status !== 0) return {action: 'skipped', why: 'no worktree'};
    }
    gitIn('merge', '--abort'); gitIn('checkout', '-q', '--detach', '--force', base); gitIn('clean', '-qfd');
    const merge = gitIn('-c', 'user.name=Victor', '-c', 'user.email=vic.scar@gmail.com', '-c', 'rerere.enabled=false', ...MERGE_DRIVERS, 'merge', '--no-ff', '--no-edit', '-q', tip);
    if (merge.status !== 0) { gitIn('merge', '--abort'); return {action: 'skipped', why: 'does not merge (the queue will say so)'}; }
    const merged = gitIn('rev-parse', 'HEAD').stdout.trim();
    // A FIXED DIR IS PINNED BEFORE IT IS TRUSTED (law 4, Fable 01/12): clean, HEAD read back, and what it serves
    // recorded in the worktree's OWN git dir (never in the tree, which must read clean).
    const serves = path.join(gitIn('rev-parse', '--absolute-git-dir').stdout.trim(), 'wa-serves');
    fs.writeFileSync(serves, `${merged}\n`);
    const pinned = () => gitIn('rev-parse', 'HEAD').stdout.trim() === merged && gitIn('status', '--porcelain', '--untracked-files=no').stdout.trim() === ''
      && fs.readFileSync(serves, 'utf8').trim() === merged;
    if (!pinned()) return {action: 'unknown', why: 'the off-lease tree did not read back as the merge it was set to'};
    // ONLY WHAT MOVED (job 3): the diff is measured from the tree this branch was last proven on, so a proof after an
    // upstream move pays for what main changed, not for the branch again.
    const prior = state.proven && state.proven.merged && state.proven.merged !== merged ? state.proven.merged : null;
    if (prior) say(`off the lease: this branch was proven on ${prior.slice(0, 12)}; re-proving what moved since then, not the branch again`);
    // A BASE TREE OF ITS OWN (amendment 01/12 16:00Z: an off-lease ship-check sat 40+ min on the ONE shared
    // ship-base-background lock, held by another slot's confirmation): the red-row re-run on main writes its own
    // tree, per slot, so two proofs about main never queue on each other.
    const env = {...checksEnvironment(canonical), WA_SHIP_BASE: base, WA_SHIP_BASE_NAME: 'ship-base-offlease-' + slot.slot,
      ...(prior ? {WA_SHIP_DIFF_BASE: prior} : {})};
    const plan = spawnSync('bash', ['scripts/ship-check.sh', '--plan'], {cwd: tree, encoding: 'utf8', env});
    const planLine = String(plan.stdout || '').split('\n').find(l => l.startsWith('plan ')) || '';
    // A landing-path ship rides alone and holds the lease, so it arrives PROVEN, whatever its plan (Fable 01/12, #262).
    const alone = touchesLandingPath(canonical, base, options.branch);
    if (!forced && !alone && !planLine.startsWith('plan full')) { say(`off the lease: ${options.branch} ${planLine || 'has no plan'} - it runs on the lease`); return {action: 'narrow', plan: planLine}; }
    say(`off the lease: ${options.branch}@${tip.slice(0, 12)} ${forced ? 'ran past the holder bound on the lease' : alone ? 'touches the landing path (it rides alone, so it arrives proven)' : 'reaches the WHOLE suite'}; running it on ${merged.slice(0, 12)} (origin/main ${base.slice(0, 12)} + the branch) in ${tree}, before it queues`);
    const started = Date.now();
    const startedAt = now();
    const log = path.join(dir, `offlease-${tip.slice(0, 12)}.log`);
    // THE RUN'S OWN ARTIFACTS, KEPT (mission every-proof-leaves-a-record, job 1): the phase seconds and the result file
    // are what make the difference between the checks' seconds and the Lua rows', and ship-check deletes its own.
    const phasesFile = path.join(dir, `offlease-phases-${tip.slice(0, 12)}.json`);
    const resultFile = path.join(dir, `offlease-result-${tip.slice(0, 12)}.json`);
    fs.rmSync(phasesFile, {force: true});
    fs.rmSync(resultFile, {force: true});
    const captured = await captureCommand({cwd: tree, command: LOW_CMD(SHIP_CHECK), log,
      env: {...env, WA_SHIP_PHASES: phasesFile, WA_SHIP_RESULT: resultFile}});
    const took = Math.round((Date.now() - started) / 1000);
    // ONE LINE PER PROOF, ANY END (job 1): the off-lease proof is a proof, and it says so where the other ones do.
    const proofRecord = fields => ({mission: '', branch: options.branch, sha: merged, base, diff_base: prior, started_at: startedAt,
      ended_at: now(), planned_scope: planLine, logFacts: parseProofLog(readFileText(log)), phases: readFileJson(phasesFile),
      result: readFileJson(resultFile), log, ...fields});
    // A proof is for the tree that was checked: one that no longer reads back as the merge is unknown, not green.
    if (captured.code === 0 && !pinned()) {
      say(`off the lease: green, but the tree no longer reads back as ${merged.slice(0, 12)} - unknown, no proof recorded; the landing runs its own checks`);
      finishProof(items, proofRecord({verdict: 'died', why: 'the tree no longer reads back as ' + merged.slice(0, 12) + ' after the run'}));
      return {action: 'unknown', why: 'tree moved under the run'};
    }
    if (captured.code === 0) {
      finishProof(items, proofRecord({verdict: 'green'}));
      const digestRetest = treeDigest(canonical, merged).retest;
      recordProof(db, {digest: digestRetest, tree: merged, by: owner.id, command: SHIP_CHECK, log: `offlease ${log}; exit 0 in ${took}s`});
      logRow(db, 0, 'offlease-proven', JSON.stringify({branch: options.branch, tip, merged, digest: digestRetest, seconds: took, forced}));
      say(`off the lease: green in ${took}s; queuing with proof ${merged.slice(0, 12)}`);
      return {action: 'proven', merged, seconds: took};
    }
    if (captured.code === 1) {
      finishProof(items, proofRecord({verdict: 'red'}));
      logRow(db, 0, 'offlease-refused', JSON.stringify({branch: options.branch, tip, merged, exit: 1, seconds: took, log}));
      throw new QueueError(`checks_failed: off the lease, ${SHIP_CHECK} on ${merged.slice(0, 12)} (origin/main ${base.slice(0, 12)} + ${options.branch}) found a failure this branch adds (${took}s). Nothing was queued, merged or pushed. Log ${log}`, 75, 'checks_failed');
    }
    finishProof(items, proofRecord({verdict: 'died', why: SHIP_CHECK + ' exited ' + captured.code + ': the machine, not the code'}));
    say(`off the lease: ${SHIP_CHECK} exited ${captured.code} (the machine, not the code); the landing runs its own checks`);
    return {action: 'unknown', code: captured.code};
  } finally { releaseLease(slot.lease); }
}

// ---- THE WORKER IS THE PROVER (lease-is-seconds, Fable 01/12) -------------------------------------
//
// MEASURED (landing-queue log, #280-#296): 10 of 12 landings held the lease 223-1522 s, median 325 s, because the
// merged tree's checks ran ON the lease - and two refusals held it 1463 s and 906 s with nothing landed. The lease is
// one resource for the whole node; a suite on it is the queue. So the proof moves to the tree that is being proved:
// a worker's own worktree, before the worker ends.
//
// EVERY PROOF WRITES ONE LINE WHEN IT ENDS - green, red or died (mission every-proof-leaves-a-record, 02/12), in
// <git dir>/wa-factory/items.tsv (kind "proof"; scripts/lib/proof-records.mjs): its clock, its seconds, the tree and
// base, what was selected of what exists, the seconds of checks and of Lua rows, the names, the phase seconds, the
// slot and the load - and status sums the last 24 h against the 24 h before.
//
// `prove` is the deterministic step (job 1) - never the model's sentence:
//   a. merge origin/main into the branch, in the worker's tree; a conflict is named with its paths, aborted, and goes
//      back to the same worker;
//   b. run scripts/ship-check.sh for the branch's plan in that tree, at low priority (scripts/lib/low-priority.sh), so
//      health's suite and the lease holder keep the cores;
//   c. red: the failing rows are handed back (each one named); rounds of it are counted and the status line says
//      "needs a human" when the session proving it has spent three (another session's prove is a fresh review);
//   d. green: the proof is recorded for the MERGED TREE (its sha, and the retest digest its checks can read), so the
//      landing that follows finds it and the lease does the merge and the push only (job 2).
//
// What it never does: take the landing lease, write the canonical checkout, enqueue a row, merge into main or push.
// A worker that runs it is still a worker; the lane is still the orchestrator's.
const PROVE_ROUNDS_MAX = () => Math.max(1, Number(process.env.WA_PROVE_ROUNDS_MAX || 3));

// The last proof a worker's own tree recorded for its branch (any tree), newest first.
export function lastWorkerProof(db, branch) {
  const rows = db.prepare("SELECT detail FROM log WHERE action='worker-proven' ORDER BY id DESC LIMIT 200").all();
  for (const row of rows) {
    let fact = null; try { fact = JSON.parse(row.detail); } catch { continue; }
    if (fact && fact.branch === branch && fact.merged) return fact;
  }
  return null;
}

// The last proof made for this branch by anything off the lease (a worker tree, or an off-lease tree).
export function lastProvenFact(db, branch) {
  const rows = db.prepare("SELECT action, detail FROM log WHERE action IN ('worker-proven','offlease-proven') ORDER BY id DESC LIMIT 400").all();
  for (const row of rows) {
    let fact = null; try { fact = JSON.parse(row.detail); } catch { continue; }
    if (fact && fact.branch === branch && fact.merged) return {...fact, source: row.action};
  }
  return null;
}

// THE TREE THIS BRANCH WOULD PRODUCE ON THE MAIN IT WOULD LAND ON, and the proof for it. Job 3: a proof covers a TREE,
// not a tip - main moves, the tree changes, and only then is anything re-proven.
export function provenTree(db, canonical, branch) {
  const base = resolveCommit(canonical, 'origin/main');
  const tip = resolveCommit(canonical, branch);
  const proven = lastProvenFact(db, branch);
  if (!base || !tip) return {base, tip, tree: null, digest: null, proof: null, proven, conflict: false};
  const tree = candidateTree(canonical, base, tip);
  if (!tree) return {base, tip, tree: null, digest: null, proof: null, proven, conflict: false};
  if (typeof tree === 'object') return {base, tip, tree: null, digest: null, proof: null, proven, conflict: true};
  const digest = treeDigest(canonical, tree).retest;
  return {base, tip, tree, digest, proof: proofOf(db, digest), proven, conflict: false};
}

// Job 3's other half: the tree to diff FROM when a ship that was proven has to be proven again because main moved.
// Null when there is nothing to re-prove (never proven, already covered, or the same tree).
export function reproveFrom(db, canonical, branch, merged, digest = null) {
  if (!merged) return null;
  const proven = lastProvenFact(db, branch);
  if (!proven || !proven.merged) return null;
  if (proven.merged === merged) return null;
  try { if (proofOf(db, digest ?? treeDigest(canonical, merged).retest)) return null; } catch { return null; }
  return proven.merged;
}

// Job 5: the worker proofs of the last 24 h, and the branches that have spent their rounds (needs a human). Rounds are
// counted per branch since its last green proof: a green run is round zero again, and a landed branch starts over.
export function workerProofStatus(db) {
  const since = now() - 86400;
  const rows = db.prepare("SELECT action, detail FROM log WHERE action IN ('worker-proven','worker-refused','worker-conflict','worker-unknown') ORDER BY id DESC LIMIT 400").all();
  const branches = new Map();
  let proven = 0, rounds = 0;
  for (const row of rows) {
    let fact = null; try { fact = JSON.parse(row.detail); } catch { continue; }
    if (!fact || !fact.branch) continue;
    const at = Number(fact.at || 0);
    const red = row.action === 'worker-refused' || row.action === 'worker-conflict';
    if (at >= since) { if (row.action === 'worker-proven') proven += 1; else if (red) rounds += 1; }
    const entry = branches.get(fact.branch) || {branch: fact.branch, rounds: 0, by_rounds: {}, names: [], green: false, last: null, tree: null};
    if (!entry.green) {
      if (row.action === 'worker-proven') { entry.green = true; entry.tree = fact.merged || null; }
      else if (red) {
        entry.rounds += 1;
        // WHO SPENT THEM (session-control C): the rounds per prover, so another session's prove is a fresh review.
        entry.by_rounds[fact.by || 'unknown'] = (entry.by_rounds[fact.by || 'unknown'] || 0) + 1;
        entry.last = row.action;
        if (Array.isArray(fact.names) && fact.names.length) entry.names = fact.names;
        entry.tree = fact.merged || entry.tree;
      }
    }
    branches.set(fact.branch, entry);
  }
  const red = [...branches.values()].filter(entry => !entry.green && entry.rounds > 0);
  const max = PROVE_ROUNDS_MAX();
  return {
    proven, rounds, max,
    branches: red,
    needs_human: red.filter(entry => entry.rounds >= max).map(entry => entry.branch),
  };
}

// One row per round, so the count is a record and not a memory: what ran, on which tree, and what it said.
// -> {rounds, mine, by_rounds, others, needs_human}: the branch's red rounds since its last green, and this prover's own.
// A PROVER SPENDS ITS OWN ROUNDS (session-control C, Victor 16/12). Measured 16/12: "RED (round 3 of 3) - NEEDS A
// HUMAN: this branch has spent its rounds" stopped a session ~30 min for a test-only fix; the label asked for a fresh
// review, and a prove by ANOTHER session is one. So "needs a human" counts the asking session's rounds: another
// session's prove runs as its round 1 and says whose rounds came before. Nothing here refuses a prove - it never did.
// The same prove is an ACT on the branch: when another session started its current proof, the starter is told (noteStarter).
function recordProveRound(db, row, tell = () => {}) {
  const before = branchWho(db, row.branch);
  logRow(db, 0, row.action, JSON.stringify({...row, at: now()}));
  if (before && before.started_by && row.by && before.started_by !== row.by) {
    const line = noteLine(noteStarter({starter: before.started_by, actor: row.by, verb: 're-proved', branch: row.branch}));
    if (line) tell('prove ' + row.branch + ': ' + line);
  }
  const entry = workerProofStatus(db).branches.find(e => e.branch === row.branch);
  const byRounds = entry ? entry.by_rounds : {};
  const mine = entry ? (byRounds[row.by || 'unknown'] || 0) || 1 : 1;
  const others = Object.entries(byRounds).filter(([by]) => by !== (row.by || 'unknown')).map(([by, n]) => ({by, rounds: n}));
  return {rounds: entry ? entry.rounds : 1, mine, by_rounds: byRounds, others, needs_human: mine >= PROVE_ROUNDS_MAX()};
}

// The two labels a red round can carry. Spent: whose rounds they were, and that another session or a human may prove it
// again. Fresh: this prover's rounds are its own, and the rounds before it were another session's.
const whoSpent = spend => Object.keys(spend.by_rounds).map(shortWho).join(', ') || 'unknown';
function roundsSpentLabel(spend) {
  return ' - NEEDS A HUMAN: this branch has spent its rounds; rounds spent by ' + whoSpent(spend) + ': another session or a human may prove it again';
}
function freshReviewLabel(spend) {
  const before = spend.others.reduce((n, o) => n + o.rounds, 0);
  return before ? ' (a fresh review: ' + before + ' round(s) before it were spent by ' + spend.others.map(o => shortWho(o.by)).join(', ') + ')' : '';
}

// ---- who proved, who approved, who acted (session-control C, Victor 16/12: "just informative") ------------------
//
// Measured 16/12: session 19fbb350 approved and landed (#638) a proof session 7b270076 had started, and 7b270076
// learned it only by reading 19fbb350's transcript - both had committed toward the same fixture. The queue's log table
// already names the prover of every round (the worker-* rows' `by`) and the session of every landing (its queue row's
// owner); a session's act through the door (approved, queued) is one row more, 'factory-act' (`landing-queue.mjs act`).
// This reads them into ONE line per branch - `wa factory land` and `wa factory status` print it. It refuses nothing
// (laws 14-16): the line and the note inform, and a note that cannot be posted is a line, never a failed step.
const WHO_WORKER = {'worker-proven': 'proved (green)', 'worker-refused': 'proved (red)', 'worker-conflict': 'proved (conflict)', 'worker-unknown': 'proved (no verdict)'};
export const ACT_VERBS = new Set(['approved', 'queued']);
export const shortWho = id => {
  const s = String(id || '');
  return /^[0-9a-f]{8}-[0-9a-f]{4}-/i.test(s) ? s.slice(0, 8) : (s || '-');
};
export function agoText(seconds) {
  const s = Math.max(0, Math.round(Number(seconds) || 0));
  if (s < 60) return s + ' s ago';
  if (s < 3600) return Math.floor(s / 60) + ' min ago';
  if (s < 48 * 3600) return (s / 3600).toFixed(1) + ' h ago';
  return Math.floor(s / 86400) + ' d ago';
}
export function whoLine(who, at = now()) {
  const last = who.last;
  return 'proof started by ' + shortWho(who.started_by) + ' \u00b7 approved by ' + shortWho(who.approved_by)
    + ' \u00b7 last ' + (last ? shortWho(last.by) + ' ' + last.verb + ' ' + agoText(at - last.at) : '-');
}
// Every branch's who, from ONE read of the log, newest row first. started_by is the prover of the branch's newest round
// (the current proof), approved_by the newest approval made through the door, last the newest of either or a landing.
export function whoByBranch(db, {at = now(), limit = 4000} = {}) {
  const rows = db.prepare(`SELECT l.id, l.at, l.queue_id, l.action, l.detail, q.owner, q.branch AS queue_branch
    FROM log l LEFT JOIN queue q ON q.id = l.queue_id
    WHERE l.action IN ('worker-proven','worker-refused','worker-conflict','worker-unknown','factory-act','landed')
    ORDER BY l.id DESC LIMIT ?`).all(limit);
  const map = new Map();
  for (const row of rows) {
    let fact = {};
    if (row.action !== 'landed') { try { fact = JSON.parse(row.detail) || {}; } catch { continue; } }
    const branch = row.action === 'landed' ? row.queue_branch : fact.branch;
    if (!branch) continue;
    const who = map.get(branch) || {branch, started_by: undefined, approved_by: null, approved_at: null, last: null};
    const act = row.action === 'landed' ? {by: row.owner || null, verb: 'landed', at: Number(row.at), id: row.queue_id}
      : row.action === 'factory-act' ? {by: fact.by || null, verb: String(fact.verb || 'acted'), at: Number(fact.at || row.at), id: fact.id || null}
      : {by: fact.by || null, verb: WHO_WORKER[row.action], at: Number(fact.at || row.at)};
    if (!who.last) who.last = act;
    if (WHO_WORKER[row.action] && who.started_by === undefined) who.started_by = fact.by || null;
    if (row.action === 'factory-act' && fact.verb === 'approved' && !who.approved_by) { who.approved_by = fact.by || null; who.approved_at = act.at; }
    map.set(branch, who);
  }
  for (const who of map.values()) {
    if (who.started_by === undefined) who.started_by = null;
    who.line = whoLine(who, at);
  }
  return map;
}
export function branchWho(db, branch, opts) { return whoByBranch(db, opts).get(branch) || null; }
// The branches anyone acted on in the last day, newest first (`status --json` .who, the factory screen's who lines).
export function recentWho(db, {at = now(), since = 86400, limit = 10} = {}) {
  return [...whoByBranch(db, {at}).values()].filter(w => w.last && at - w.last.at <= since)
    .sort((a, b) => b.last.at - a.last.at).slice(0, limit);
}

// THE STARTER IS TOLD, ONCE PER ACT (job 2): `wa session note <starter> "<actor> <verb> <branch> (#<id>)" --by <actor>
// --label Factory`. The verb is change/session-note's (A1): until it is on main `wa` answers "unknown command", and that
// is a line here, never a failed step. WA_FACTORY_NOTE_BIN names the binary (the fixtures' stub); otherwise `wa`.
export function noteStarter({starter, actor, verb, branch, id, env = process.env}) {
  if (!starter || !actor || starter === actor) return {posted: false, skipped: true};
  const text = actor + ' ' + verb + ' ' + branch + (id ? ' (#' + id + ')' : '');
  let ran;
  try {
    ran = spawnSync(env.WA_FACTORY_NOTE_BIN || 'wa', ['session', 'note', starter, text, '--by', actor, '--label', 'Factory'],
      {encoding: 'utf8', timeout: 20000, env, stdio: ['ignore', 'pipe', 'pipe']});
  } catch (error) { ran = {status: null, error}; }
  if (ran.status === 0 && !ran.error) return {posted: true, to: starter, text};
  const said = String(ran.stderr || ran.stdout || '').trim().split('\n')[0].slice(0, 160);
  return {posted: false, to: starter, text, why: ran.error ? ran.error.message : 'exit ' + ran.status + (said ? ': ' + said : '')};
}
export const noteLine = note => (!note || note.skipped) ? null
  : note.posted ? 'note to ' + shortWho(note.to) + ': ' + note.text
  : 'note to ' + shortWho(note.to) + ' NOT posted (' + note.why + '): best-effort, nothing else changed';

// ---- one line per proof (mission every-proof-leaves-a-record, 02/12) --------------------------------------------
//
// WHERE: <git dir>/wa-factory/items.tsv, the file scripts/ship-check.sh and scripts/fast.sh already append what a
// run did to - a new KIND of line there ("proof"), never a second store. WA_PROOF_RECORDS names another path (a
// node whose items live elsewhere, or a caller that wants the write to fail on purpose).
const proofRecordsFile = items => process.env.WA_PROOF_RECORDS || path.join(items, 'items.tsv');

// A FAILURE TO WRITE THE RECORD NEVER CHANGES THE VERDICT (job 1): one stderr line, by name, and the proof ends
// with the verdict and the exit code it earned.
function writeProofRecord(items, record) {
  const file = proofRecordsFile(items);
  try {
    fs.mkdirSync(path.dirname(file), {recursive: true});
    fs.appendFileSync(file, proofRecordLine(record), 'utf8');
    return true;
  } catch (error) {
    console.error('landing-queue: proof record NOT written (' + file + '): ' + error.message
      + " - the proof's verdict (" + record.verdict + ') and its exit code are unchanged');
    return false;
  }
}

const readFileText = file => { try { return fs.readFileSync(file, 'utf8'); } catch { return ''; } };
const readFileJson = file => { try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return null; } };

// THE BRANCH'S OWN ROWS: every Lua row scripts/required-rows.sh gives for the branch's own diff (the same map the plan
// used, asked again), plus every changed path that is itself a row, PLUS the checks this diff reaches (Fable 02/12
// 12:22Z: "a check is a row too" - prove-environment's own check-prove-environment is exactly that case). A row in
// this set was added or touched by this branch, so Fable's rule applies to it - and to nothing else.
function ownRowsOf(tree, diffBase) {
  const base = diffBase || 'origin/main';
  const changed = String(gitOk(tree, ['diff', '--name-only', base]) || '').trim().split('\n').filter(Boolean);
  const own = new Set(changed.filter(file => /^scripts\/test-[^/]*\.lua$/.test(file)));
  const asked = spawnSync('bash', ['scripts/required-rows.sh', base], {cwd: tree, encoding: 'utf8', timeout: 180000});
  for (const line of String(asked.stdout || '').split('\n')) {
    const name = line.trim();
    if (!name || name.startsWith('#') || name === '*') continue;
    own.add(name);
  }
  return {rows: [...own], checks: ownChecksOf(tree, changed), changed: changed.length, asked: asked.status === 0,
    why: String(asked.stderr || '').split('\n')[0] || ''};
}

// WHICH CHECKS THIS DIFF REACHES. The check map owns that answer (wa_fast_checks_for, scripts/lib/fast-rows.sh) and it
// is asked in the tree being proved, not copied here. A CORE check is not this diff's (it is a contract over the whole
// tree and no path maps to it), so the map's own "core:" why is left out. A tree too old for the map - or a fixture
// with no scripts/fast.sh - falls back to the plain half of it: a check whose own script the diff changes.
function ownChecksOf(tree, changed) {
  const names = new Set();
  if (!changed.length) return [...names];
  const asked = spawnSync('bash', ['-c', '. scripts/lib/fast-rows.sh 2>/dev/null; type -t wa_fast_checks_for >/dev/null && wa_fast_checks_for "$@"',
    'wa-own-checks', ...changed], {cwd: tree, encoding: 'utf8', timeout: 180000});
  for (const line of String(asked.stdout || '').split('\n')) {
    const [kind, name, why = ''] = line.split('\t');
    if (kind !== 'run' || !name || why.startsWith('core:')) continue;
    names.add(name);
  }
  if (names.size) return [...names];
  const runner = readFileText(path.join(tree, 'scripts', 'fast.sh'));
  const diff = new Set(changed);
  for (const line of runner.split('\n')) {
    const m = /^\s*check\s+(\S+)\s+(?:bash|node)\s+(\S+)/.exec(line);
    if (m && diff.has(m[2])) names.add(m[1]);
  }
  return [...names];
}

// WHO WAS JUDGED ALONE (Fable 02/12 12:22Z): a "flaky" name that PASSED when it was re-run alone on THIS tree was
// judged (green, alone) and must not block a proof; one that did not pass, or did not run, was judged by nobody. That
// alone result exists in one place - scripts/ship-check.sh's items.tsv line "mixed on confirmation (here2 <state>,
// main2 <state>)" - and it is read back for OUR tree (the line names the short HEAD it was measured on). A name with
// no line at all is NOT judged: unknown is never yes.
function flakyAloneJudged(items, head, since) {
  const judged = new Map();
  const head12 = String(head || '').slice(0, 12);
  for (const line of readFileText(path.join(items, 'items.tsv')).split('\n')) {
    const fields = line.split('\t');
    if (fields.length < 4 || fields[1] !== 'flaky') continue;
    if (Number(fields[0]) < Number(since || 0)) continue;
    const measured = String(fields[4] || '');
    if (head12 && measured && !(measured.startsWith(head12) || head12.startsWith(measured))) continue;
    judged.set(fields[2], /here2 green/.test(fields[3]));
  }
  return judged;
}

// The detached Factory door subscribes before launch. Publish only after the
// standalone prover has released its leases, never from inside the merge lane.
// This is evidence, not an approval. CLI failure cannot change a proof's exit.
function publishProof({owner, attempt, record, branch, tip, recorded, refusal}) {
  if (!owner || !attempt || (!record && !refusal)) return;
  if (process.env.WA_LANDING_FIXTURE === '1' && !process.env.WA_FACTORY_EVENT_BIN) return;
  const verdict = record?.verdict || 'refused';
  const receipt = {owner, attempt, base: record?.base || '', seconds: record?.seconds || 0,
    log: record?.log || '', recorded: Boolean(recorded), why: record?.why || refusal || '', red: record?.red || []};
  try {
    const env = {...process.env};
    delete env.WA_SCRIPT;
    delete env.WA_FACTORY_PROOF_ATTEMPT;
    const args = ['events', 'record', '--kind', 'factory', '--step', 'proof.' + verdict, '--result', verdict,
      '--source', 'factory-prover', '--branch', record?.branch || branch, '--proof', JSON.stringify(receipt)];
    const sha = record?.sha || tip;
    if (sha) args.push('--sha', sha);
    const ran = spawnSync(env.WA_FACTORY_EVENT_BIN || 'wa', args,
      {encoding: 'utf8', timeout: 5000, env, stdio: ['ignore', 'pipe', 'pipe']});
    if (ran.error || ran.status !== 0) throw ran.error || new Error('exit ' + ran.status + ': ' + String(ran.stderr || ran.stdout).slice(0, 180));
  } catch (error) {
    console.error('landing-queue: proof notification failed for ' + attempt + ': ' + error.message + '; check proof history');
  }
}

// THE ONE LINE, WRITTEN WHEN A PROOF ENDS - ANY END. Returns the record so a caller can print it or a row can read it.
function finishProof(items, fields) {
  const record = buildProofRecord(fields);
  if (fields.delivery) {
    record.attempt = fields.delivery.attempt;
    record.owner = fields.delivery.owner;
    fields.delivery.record = record;
  }
  const recorded = writeProofRecord(items, record);
  if (fields.delivery) fields.delivery.recorded = recorded;
  return record;
}

// A PROOF THAT NOBODY SAW END (job 1, "died"): the slot file IS the proof's started record - branch, tree, base,
// pid, slot, load, started. A reader that finds one whose pid is gone writes the record the killed prover could
// not, with what that file proves and no more, and clears it. It takes no lease, merges nothing and runs nothing.
function reclaimProveStarts(items) {
  const died = [];
  let names = [];
  try { names = fs.readdirSync(proveSlotDir(items)).filter(name => /^slot-\d+\.json$/.test(name)); } catch { return died; }
  for (const name of names) {
    const file = path.join(proveSlotDir(items), name);
    const fact = readFileJson(file);
    if (!fact) continue;
    const pid = Number(fact.pid || 0);
    if (!pid) continue;
    let alive = true;
    try { process.kill(pid, 0); } catch { alive = false; }
    if (alive) continue;
    // THE SLOT MAY HAVE BEEN TAKEN AGAIN between the read and the unlink: only the same holder's file is cleared.
    const again = readFileJson(file);
    if (!again || Number(again.pid) !== pid || Number(again.since) !== Number(fact.since)) continue;
    const delivery = fact.attempt && fact.owner ? {attempt: fact.attempt, owner: fact.owner} : null;
    const record = finishProof(items, {delivery, mission: fact.mission || '', branch: fact.branch || '', sha: fact.tree || '',
      base: fact.base || '', started_at: Number(fact.started || fact.since) || 0, ended_at: now(), verdict: 'died',
      why: 'no end record: pid ' + pid + ' is gone', slot: Number(fact.slot) || null,
      load: fact.load === undefined ? null : fact.load, retest: Boolean(fact.retest), retest_from: fact.retest_from || ''});
    try { fs.rmSync(file, {force: true}); } catch {}
    if (delivery) publishProof(delivery);
    died.push(record);
  }
  return died;
}

const proveSlug = branch => String(branch).replace(/[^a-z0-9]+/gi, '-').replace(/^-+|-+$/g, '').slice(0, 60) || 'branch';

// THE REPOSITORY'S OWN IDENTITY (amendment 2, 01/12 18:41Z): the merge the worker makes reaches main, so it is
// authored and committed as the lander's commits are - the configured user.name/user.email, never an invented one.
function repoIdentity(canonical) {
  const read = key => String(git(canonical, ['config', key]).stdout || '').trim();
  return {name: read('user.name'), email: read('user.email')};
}

// A BOUND ON CONCURRENT PROVES (amendment 2). Five workers ending together meant five ship checks (some whole plans,
// ~40 min each) on one node and every red one in ONE base tree. A prove takes one of WA_PROVE_SLOTS slots (default: about a fifth of the cores, lib/prove-budget.mjs)
// as a lease in <git dir>/wa-factory - the same primitive the off-lease line uses - and its base tree is the slot's
// own (ship-base-work-<slot>). A prove that finds both taken waits, and says whose work it is waiting for.
const proveSlotDir = items => path.join(items, 'prove-slots');
const proveSlotFile = (items, slot) => path.join(proveSlotDir(items), `slot-${slot}.json`);

// Who holds the slots, as a fact about live processes: a file names a holder only while its pid is alive.
function proveSlotHolders(items, count) {
  const holders = [];
  for (let i = 1; i <= count; i++) {
    let fact = null;
    try { fact = JSON.parse(fs.readFileSync(proveSlotFile(items, i), 'utf8')); } catch { continue; }
    const pid = Number(fact && fact.pid ? fact.pid : 0);
    let alive = false;
    try { if (pid > 0) { process.kill(pid, 0); alive = true; } } catch { alive = false; }
    if (!alive) continue;
    holders.push(`${fact.branch || 'unknown'} (pid ${pid}, ${Math.max(0, now() - Number(fact.since || now()))} s)`);
  }
  return holders;
}

async function takeProveSlot(items, branch, delivery) {
  const count = proveSlots();
  // A LEASE NEEDS ITS DIRECTORY: openDb does not create one, and a missing dir would make every tryLease answer
  // 'held' - a prove that waits four hours for a slot nobody holds (measured while writing this).
  fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
  fs.mkdirSync(proveSlotDir(items), {recursive: true});
  const deadline = Date.now() + 4 * 3600 * 1000;
  let said = false;
  while (Date.now() < deadline) {
    for (let i = 1; i <= count; i++) {
      const lease = 'prove-slot-' + i;
      if (!tryLease(items, 'prove-slot-' + i)) continue;
      fs.writeFileSync(proveSlotFile(items, i), JSON.stringify({branch, pid: process.pid, since: now(),
        owner: delivery.owner, attempt: delivery.attempt, tree: delivery.tip}));
      return {slot: i, lease, items};
    }
    if (!said) {
      said = true;
      const holders = proveSlotHolders(items, count);
      say(`prove ${branch}: waiting for a prove slot (${count} at a time)${holders.length ? `: ${holders.join(', ')}` : ''}`);
    }
    await sleep(2000);
  }
  return null;
}

function releaseProveSlot(slot) {
  if (!slot) return;
  try { fs.rmSync(proveSlotFile(slot.items, slot.slot), {force: true}); } catch {}
  releaseLease(slot.lease);
}

// THE STARTED RECORD GROWS AS THE PROOF LEARNS (job 1): the slot file already holds the holder's pid, so it is the
// one place a later reader can find a proof that never ended. The merge, the tree and the base are added the moment
// they are known - a killed prove still says what it was proving.
function noteProveSlot(slot, facts) {
  if (!slot) return;
  const file = proveSlotFile(slot.items, slot.slot);
  const current = readFileJson(file);
  if (!current || Number(current.pid) !== process.pid) return;
  try { fs.writeFileSync(file, JSON.stringify({...current, ...facts})); } catch { /* the record survives without it */ }
}

// Early feedback on the clean worker tip, never a verdict: main can introduce or repair a finding,
// and the ship plan and baseline still own attribution. No proof, round or static-door state here.
function adviseStructure(tree, tip, branch, quiet) {
  const start = Date.now();
  const warn = message => console.error(`landing-queue: prove ${branch}@${tip.slice(0, 12)} structural preflight (advisory; proof continues): ${message}`);
  try {
    // No rename detection: both ends affect ownership. The orphan scan costs ~7 s here;
    // target candidate/runner edits and removed readers. Other reference edits are still
    // covered by the authoritative merged-tree scan.
    const diff = gitOk(tree, ['diff', '--name-status', '-z', '--no-renames', `origin/main...${tip}`, '--']).split('\0');
    let locks = false, map = false, orphans = false;
    for (let i = 0; i + 1 < diff.length; i += 2) {
      const file = diff[i + 1];
      locks ||= /^(scripts|factory)\/.*\.(sh|mjs|cjs)$/.test(file) || file === 'scripts/factory-locks.tsv';
      map ||= diff[i] !== 'M' || file === 'factory/module-map.json' || file === 'scripts/check-module-map.mjs';
      orphans ||= /^(scripts|lua|jobs)\//.test(file)
        || (diff[i] === 'D' && !/^(docs|records|review|releases)\//.test(file));
    }
    const checks = [
      [locks, 'factory-locks', 'scripts/test-factory-locks.mjs'],
      [map, 'module-map', 'scripts/check-module-map.mjs'],
      [orphans, 'orphan-tests', 'scripts/test-orphan-tests.mjs'],
    ].filter(([needed]) => needed);
    if (!checks.length) return;
    const tracked = new Set(gitOk(tree, ['ls-tree', '--name-only', tip, '--', ...checks.map(c => c[2])]).split('\n'));
    const ran = [];
    for (const [, name, file] of checks) {
      if (!tracked.has(file)) continue;
      const timeout = name === 'orphan-tests' ? 15000 : 5000;
      const result = spawnSync(process.execPath, [file], {cwd: tree, encoding: 'utf8', timeout, killSignal: 'SIGKILL'});
      ran.push(name);
      if (result.status === 0) continue;
      const lines = `${result.stdout || ''}\n${result.stderr || ''}`.trim().split(/\r?\n/);
      const first = lines.findIndex(line => /^FAIL/.test(line));
      const detail = lines.slice(Math.max(0, first)).slice(0, 4).join(' | ').slice(0, 600);
      warn(`${name} (${result.error?.code || result.signal || 'exit ' + result.status}): ${detail} [node ${file}]`);
    }
    if (ran.length) quiet(`prove ${branch}: structural preflight (advisory) ${ran.join(', ')} in ${Date.now() - start} ms`);
  } catch (error) {
    warn(`incomplete: ${error.message}`);
  }
}

async function commandProve(options) {
  const watched = process.env.WA_FACTORY_PROOF_ATTEMPT;
  delete process.env.WA_FACTORY_PROOF_ATTEMPT;
  const delivery = {attempt: watched || crypto.randomUUID(), owner: options.owner, branch: options.branch};
  try {
    return await runProve(options, delivery);
  } catch (error) {
    // A preflight refusal is not a failed check. No synthetic proof row.
    if (watched && !delivery.record) delivery.refusal = error.code || 'preflight';
    throw error;
  } finally {
    publishProof(delivery);
  }
}

async function runProve(options, delivery) {
  if (!options.branch) throw new QueueError('prove needs --branch <name> (the branch your worktree holds)', 75, 'usage');
  const {repo, canonical, dir, db} = open(options);
  const owner = resolveOwner(options);
  const branch = String(options.branch).replace(/^refs\/heads\//, '').replace(/^origin\//, '');
  const tip = resolveCommit(canonical, branch);
  Object.assign(delivery, {owner: owner.id, branch, tip});
  if (!tip) throw new QueueError('prove: cannot resolve ' + branch + ' in ' + canonical, 75, 'prove_branch_unknown');
  const explicit = options.worktree ? path.resolve(options.worktree) : null;
  const worktree = explicit
    ? {path: explicit, head: gitOk(explicit, ['rev-parse', 'HEAD']).trim(), branch}
    : worktreeFor(canonical, branch, tip);
  if (!worktree) {
    throw new QueueError('prove_worktree_required: ' + branch + ' (' + tip.slice(0, 12) + ') is not checked out in a worktree of ' + canonical + ', so there is no tree to prove'
      + '\n  name the tree your branch is in: prove --branch ' + branch + ' --worktree <dir>'
      + '\n  or make one: bash ' + path.join(canonical, 'scripts', 'new-worktree.sh') + ' ' + proveSlug(branch) + ' --canonical ' + canonical, 75, 'prove_worktree_required');
  }
  if (worktree.head !== tip) {
    throw new QueueError('prove_worktree_moved: ' + worktree.path + ' is at ' + String(worktree.head).slice(0, 12) + ' and ' + branch + ' is at ' + tip.slice(0, 12)
      + '; a proof is for the tree it ran on, so commit (or check out the tip) first', 75, 'prove_worktree_moved');
  }
  // A DIRTY TREE HAS NO SHA TO PROVE: the proof names the tree, and uncommitted work is not in it.
  const dirt = gitOk(worktree.path, ['status', '--porcelain', '--untracked-files=normal']).trim();
  if (dirt) {
    const files = dirt.split('\n').filter(Boolean);
    throw new QueueError('prove_dirty: ' + worktree.path + ' has ' + files.length + ' uncommitted change(s): ' + files.slice(0, 6).join(', ') + (files.length > 6 ? ', ...' : '')
      + '. Commit them first: a proof records the tree sha it ran on, and a dirty tree has none.', 75, 'prove_dirty');
  }
  // A FILE THAT DOES NOT PARSE IS REFUSED IN SECONDS, BEFORE ANYTHING IS QUEUED (mission prove-request-parses-first,
  // Fable 02/12 16:10Z): a "\n" escape that had become a real newline in lua/core/services_cli.lua:282 reached a
  // 15-minute proof, and nothing between that commit and the proof had parsed a single file of the branch (stack-2,
  // 16:05Z). scripts/parse-check.mjs is the ONE owner of "does this parse" - one list of parsers, each file read from
  // the BRANCH'S COMMIT and not from a worktree - and it is asked here, before a prove slot is taken, before
  // origin/main is merged and before any ship check runs. A failure answers refused(does_not_parse: <file>:<line>).
  const parsed = parseChanged({repo: canonical, base: 'origin/main', ref: branch});
  if (parsed.base_unknown) {
    throw new QueueError('prove_base_unknown: origin/main does not resolve in ' + canonical + '; nothing was proven', 75, 'prove_base_unknown');
  }
  if (!parsed.ok) {
    const refusedLine = parsed.failures.length
      ? doesNotParseLine(parsed)
      : 'refused(no_parser: ' + (parsed.unavailable[0] ? parsed.unavailable[0].file : 'a changed file') + ')';
    const named = parsed.failures.map(f => '\n  ' + f.file + ':' + f.line + ' (' + f.parser + ': ' + f.detail + ')').join('')
      + parsed.unavailable.map(u => '\n  ' + u.file + ': nothing on this node parses ' + u.language + ', so it was not judged').join('');
    throw new QueueError(refusedLine + named
      + '\n  ' + parsed.checked.length + ' added or modified file(s) of origin/main...' + branch
      + ' were read from the commit and judged' + (parsed.parsers.length ? ' with ' + parsed.parsers.join(', ') : '')
      + ' in ' + parsed.seconds + ' s.'
      + (parsed.failures.length
        ? '\n  Is it a fixture that must not parse (an invalid .json a reader must refuse, a .lua a repair path must find)?'
          + ' Then it belongs in NOT_SOURCE in scripts/parse-check.mjs, by name and with its reason: the gate skips a listed file'
          + ' and says so. That list is the only exemption - there is no env switch.'
        : '')
      + '\n  Nothing was merged, proven, enqueued or pushed: fix the file, commit it, and prove again.',
      75, parsed.failures.length ? 'does_not_parse' : 'parse_check_no_parser');
  }
  if (!options.json) {
    say('prove ' + branch + ': ' + parsed.checked.length + ' added or modified file(s) of origin/main...' + branch + ' parse'
      + (parsed.parsers.length ? ' (' + parsed.parsers.join(', ') + ')' : '') + ' in ' + parsed.seconds + ' s');
  }
  if (!fs.existsSync(path.join(worktree.path, 'scripts', 'ship-check.sh'))) {
    throw new QueueError('prove_no_ship_check: ' + worktree.path + ' has no scripts/ship-check.sh, so this tree has no plan to run. Nothing was proven, merged into the branch, enqueued or pushed.', 75, 'prove_no_ship_check');
  }
  // NO IDENTITY, NO MERGE (amendment 2): the merge commit is a commit on main, and main's commits carry the
  // repository's configured identity. Refused before anything is merged.
  const identity = repoIdentity(canonical);
  if (!identity.name || !identity.email) {
    throw new QueueError('prove_no_identity: ' + canonical + " has no identity configured (user.name='" + identity.name + "', user.email='" + identity.email + "'), and the merge commit prove makes becomes a commit on main: it must carry it.\n  Set it: git -C " + canonical + " config user.name \"<name>\" && git -C " + canonical + " config user.email \"<address>\"\n  Nothing was merged, enqueued or pushed.", 75, 'prove_no_identity');
  }
  const quiet = options.json ? () => {} : say;
  const items = path.join(gitOk(canonical, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim(), 'wa-factory');
  // A PROOF THAT DIED IS A RECORD TOO (mission every-proof-leaves-a-record, job 1): before this prove takes a slot,
  // the reader clears every started record whose prover is gone - one line per proof, died, with what the file proves.
  for (const died of reclaimProveStarts(items)) quiet('prove ' + (died.branch || 'unknown') + ': a proof started at ' + new Date(died.started_at * 1000).toISOString() + ' never ended (' + died.why + '); recorded');
  // A SLOT BEFORE THE WORK (amendment 2): the node proves WA_PROVE_SLOTS branches at a time, and a prove that has to
  // wait says whose work it is waiting for.
  // ONE PROOF PER BRANCH AT A TIME (factory-unjam, 15/12). Measured: two sessions proved change/land-free together
  // (pids 808735 and 3119031, 33 min apart), each took a slot of five, and both then queued on the same suite and
  // component locks inside the one worktree they shared - two slots spent for one answer. A second prove of a branch
  // is refused by name while the first is alive (a kernel-held lease, so a dead prover frees it at once).
  const branchLease = 'prove-branch-' + proveSlug(branch);
  fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
  if (!tryLease(items, branchLease)) {
    const who = readFileJson(path.join(items, 'prove-branches', proveSlug(branch) + '.json')) || {};
    throw new QueueError('prove_running: ' + branch + ' is already being proven' + (who.pid ? ' by pid ' + who.pid + (who.owner ? ' for ' + who.owner : '') + ' since ' + new Date(Number(who.since || 0) * 1000).toISOString() : '')
      + '; its verdict will be in `landing-queue.mjs history`. Wait for it instead of proving the same branch twice. Nothing was merged or proven.', 75, 'prove_running');
  }
  fs.mkdirSync(path.join(items, 'prove-branches'), {recursive: true});
  try { fs.writeFileSync(path.join(items, 'prove-branches', proveSlug(branch) + '.json'), JSON.stringify({branch, pid: process.pid, owner: owner.id, since: now()})); } catch {}
  adviseStructure(worktree.path, tip, branch, quiet);
  const slot = await takeProveSlot(items, branch, delivery).catch((error) => { releaseLease(branchLease); throw error; });
  if (!slot) releaseLease(branchLease);
  if (!slot) throw new QueueError('prove_no_slot: ' + branch + ' waited 4 h for one of ' + proveSlots() + ' prove slots on ' + canonical + '; nothing was merged, proven, enqueued or pushed (the holders are in ' + proveSlotDir(items) + ')', 75, 'prove_no_slot');
  try {
    // THE MAIN IT WOULD LAND ON (job 1a): fetched here, and merged INTO THE BRANCH, so the tree that is proven is the
    // tree the queue will push - not the branch's tip on an older main.
    spawnSync('git', ['-C', worktree.path, 'fetch', '-q', 'origin', 'main'], {encoding: 'utf8'});
    const base = resolveCommit(canonical, 'origin/main');
    if (!base) throw new QueueError('prove_base_unknown: origin/main does not resolve in ' + canonical + '; nothing was proven', 75, 'prove_base_unknown');
    let head = tip;
    // THE PROOF'S OWN START (job 1): its clock, its slot, the machine's load, the main it proves against, and whether
    // main moved since an earlier green of this branch. It goes into the slot file - the started record a later reader
    // needs when this process is killed before it can write its line.
    const startedAt = now();
    const loadStart = load1();
    const earlier = lastProvenFact(db, branch);
    const retest = Boolean(earlier && earlier.base && earlier.base !== base);
    const proofFacts = {delivery, mission: (String(worktree.path).match(/\/missions\/([^/]+)\//) || [])[1] || '',
      branch, base, started_at: startedAt, slot: slot.slot, load: loadStart,
      retest, retest_from: retest ? earlier.base : null};
    noteProveSlot(slot, {mission: proofFacts.mission, tree: tip, base, started: startedAt, load: loadStart,
      retest: proofFacts.retest, retest_from: proofFacts.retest_from});
    const contains = spawnSync('git', ['-C', worktree.path, 'merge-base', '--is-ancestor', base, tip], {encoding: 'utf8'});
    if (contains.status !== 0) {
      const merge = spawnSync('git', ['-C', worktree.path, '-c', 'user.name=' + identity.name, '-c', 'user.email=' + identity.email,
        '-c', 'rerere.enabled=false', ...MERGE_DRIVERS, 'merge', '--no-ff', '--no-edit', '-q', '-m', 'merge origin/main (' + base.slice(0, 12) + ') into ' + branch, base], {encoding: 'utf8'});
      if (merge.status !== 0) {
        const conflicts = String(spawnSync('git', ['-C', worktree.path, 'diff', '--name-only', '--diff-filter=U'], {encoding: 'utf8'}).stdout || '').trim().split('\n').filter(Boolean);
        spawnSync('git', ['-C', worktree.path, 'merge', '--abort'], {encoding: 'utf8'});
        // AN END WITH NO VERDICT ON ANY ROW (job 1): the merge never happened, so the record says exactly that.
        finishProof(items, {...proofFacts, sha: tip, ended_at: now(), verdict: 'red', why: 'merge conflict, no row ran',
          logFacts: {...parseProofLog(''), red: conflicts.slice(0, 5)}});
        const rounds = recordProveRound(db, {action: 'worker-conflict', branch, tip, base, names: conflicts, by: owner.id}, quiet).mine;
        const not = conflicts.length ? conflicts.join(', ') : 'see git status';
        throw new QueueError('prove_conflict: origin/main ' + base.slice(0, 12) + ' does not merge into ' + branch + ' (round ' + rounds + ' of ' + PROVE_ROUNDS_MAX() + ').'
          + '\n  Yours to resolve, in ' + worktree.path + ': ' + not
          + '\n  The merge was aborted and nothing was proven, enqueued, merged into main or pushed.', 75, 'prove_conflict');
      }
    }
    // DERIVED FILES FOLLOW THE TREE THAT IS PROVEN (factory-root 15/12, law 22): main's change and the branch's are each
    // correct alone, and a generated file (lua/core/refusal_codes.lua, the wit deps) can be stale only on the merged
    // tree - 8 proofs on 15/12 went red on exactly that. scripts/regenerate.sh is the one owner of "what is derived".
    // It runs on EVERY proof, not only after a merge: measured 15/12, the item-29 branch (5fbd70d1b) and
    // bash-fails-loudly (03759fa20) were stale on their OWN codes, or had merged main by hand, so no merge happened here
    // and test-refusal-contract went red after a full proof, each fixed by hand with gen-refusal-codes --write. What it
    // wrote goes into the merge commit when this proof made one (as lua/core/land.lua M.regenerate does at the
    // landing), else into one commit of its own on the branch - the same class of write as the merge commit.
    const madeMerge = contains.status !== 0;
    const regen = fs.existsSync(path.join(worktree.path, 'scripts', 'regenerate.sh'))
      ? spawnSync('bash', ['scripts/regenerate.sh', '--quiet'], {cwd: worktree.path, encoding: 'utf8', timeout: 600000})
      : {status: 0, stdout: ''};
    const regenChanged = String(regen.stdout || '').split('\n').map(l => /^regenerate: changed (\S+)$/.exec(l)).filter(Boolean).map(m => m[1]);
    if (regen.status !== 0) quiet('prove ' + branch + ': regenerate' + (madeMerge ? ' after the merge' : '') + ' FAILED (exit ' + regen.status + '): ' + String(regen.stdout || regen.stderr || '').trim().split('\n').slice(-3).join(' | ') + ' - the proof goes on and its rows name it');
    else if (regenChanged.length) {
      spawnSync('git', ['-C', worktree.path, 'add', '--', ...regenChanged], {encoding: 'utf8'});
      const write = spawnSync('git', ['-C', worktree.path, '-c', 'user.name=' + identity.name, '-c', 'user.email=' + identity.email,
        'commit', '-q', ...(madeMerge ? ['--amend', '--no-edit'] : ['-m', 'regenerate derived files: ' + regenChanged.join(', ') + ' (scripts/regenerate.sh, run by prove)'])], {encoding: 'utf8'});
      quiet('prove ' + branch + ': regenerated' + (madeMerge ? ' after the merge' : '') + ': ' + regenChanged.join(', ')
        + (write.status === 0 ? (madeMerge ? ' (in the merge commit)' : ' (in a commit of its own)') : ' (commit FAILED: ' + String(write.stderr || '').trim() + ')'));
    }
    head = gitOk(worktree.path, ['rev-parse', 'HEAD']).trim();
    if (contains.status !== 0) {
      // The merge is a commit like any other: it carries the repository's identity, author and committer.
      quiet('prove ' + branch + ': merged origin/main ' + base.slice(0, 12) + ' into the branch at ' + head.slice(0, 12) + ' as ' + identity.name + ' <' + identity.email + '> (job 1a)');
    }
    noteProveSlot(slot, {tree: head});
    // ITS OWN BASE TREE, PER SLOT (amendment 01/12 16:00Z, and amendment 2): a red proof re-runs its names on main in a
    // tree no other slot writes, so a worker's proof never waits on the door's, the off-lease line's or another
    // proof's base lock.
    const env = proveEnvironment(checksEnvironment(canonical), base, slot.slot,
      Math.max(1, proveSlotHolders(items, proveSlots()).length));
    // Opt in only after provisioning a private, node-local pool. The authoring tree still
    // owns the merge and the after-check; neither the plan nor the build may write there.
    const pool = env.WA_VERIFICATION_STATE ? ['python3', path.join(SELF_ROOT, 'factory', 'verification-pool.py'),
      '--state', env.WA_VERIFICATION_STATE, 'run', '--repo', canonical, '--commit', head, '--owner', branch, '--'] : [];
    const [planner, ...args] = [...pool, 'bash', 'scripts/ship-check.sh', '--plan'];
    const planRun = spawnSync(planner, args, {cwd: worktree.path, encoding: 'utf8', timeout: 300000, env});
    if (pool.length && planRun.status !== 0) {
      // A failed admission isn't a red plan or permission to retry in the authoring tree.
      const why = 'verification planning failed: ' + String(planRun.error || planRun.stderr || planRun.status).trim().slice(-2000);
      finishProof(items, {...proofFacts, sha: head, ended_at: now(), verdict: 'died', why, logFacts: parseProofLog('')});
      quiet(why);
      return {ok: false, exit: 75, branch, tree: head, base, why};
    }
    const planLine = String(planRun.stdout || '').split('\n').find(line => line.startsWith('plan ')) || '';
    const failedFile = path.join(dir, 'prove-failed-' + proveSlug(branch) + '-' + head.slice(0, 12) + '.tsv');
    const log = path.join(dir, 'prove-' + proveSlug(branch) + '-' + head.slice(0, 12) + '.log');
    // THE RUN'S OWN ARTIFACTS, KEPT (job 1): the fast result file is where the seconds of the checks and the seconds of
    // the Lua rows are told apart, and scripts/ship-check.sh writes it into a temp dir it deletes (WA_SHIP_RESULT).
    const resultFile = path.join(dir, 'prove-result-' + proveSlug(branch) + '-' + head.slice(0, 12) + '.json');
    const phasesFile = path.join(dir, 'prove-phases-' + proveSlug(branch) + '.json');
    fs.rmSync(failedFile, {force: true});
    fs.rmSync(resultFile, {force: true});
    fs.rmSync(phasesFile, {force: true});
    // LOW PRIORITY (job 1b): the proof runs beside the lease and beside health, never in front of them.
    quiet('prove ' + branch + '@' + head.slice(0, 12) + ': ' + (planLine || 'no plan') + ', running ' + SHIP_CHECK + ' in ' + worktree.path + ' at low priority (prove slot ' + slot.slot + ' of ' + proveSlots() + ')');
    const started = Date.now();
    const command = pool.length ? [...pool, 'bash', '-c', LOW_CMD(SHIP_CHECK)].map(shellQuote).join(' ') : LOW_CMD(SHIP_CHECK);
    const placed = outsideWa({command, cwd: worktree.path, say: quiet,
      env: {...env, WA_SHIP_FAILED: failedFile, WA_SHIP_PHASES: phasesFile, WA_SHIP_RESULT: resultFile}});
    const captured = await captureCommand({cwd: worktree.path, command: placed.command, log, env: placed.env});
    const took = Math.round((Date.now() - started) / 1000);
    // WHAT THE RUN SAID, READ BACK ONCE (job 1): the log's own lines, the check's phase seconds and the runner's result.
    const logFacts = parseProofLog(readFileText(log));
    const runPhases = readFileJson(phasesFile);
    const runResult = readFileJson(resultFile);
    const recordOf = fields => ({...proofFacts, sha: head, diff_base: base, ended_at: now(), planned_scope: planLine, logFacts, phases: runPhases,
      result: runResult, log, ...fields});
    const after = {head: gitOk(worktree.path, ['rev-parse', 'HEAD']).trim(), clean: gitOk(worktree.path, ['status', '--porcelain']).trim() === ''};
    if (captured.code === 0 && (!after.clean || after.head !== head)) {
      quiet('prove ' + branch + ': the tree moved under the run (' + after.head.slice(0, 12) + ', ' + (after.clean ? 'clean' : 'dirty') + '); no proof recorded');
      // NO VERDICT ABOUT THE TREE THIS PROOF NAMES (job 1): the run proved something else.
      finishProof(items, recordOf({verdict: 'died', why: 'tree moved under the run: HEAD ' + after.head.slice(0, 12) + (after.clean ? ', clean' : ', dirty')}));
      return {ok: false, exit: 75, branch, tree: head, seconds: took, log, why: 'tree moved under the run'};
    }
    if (captured.code === 0) {
      // FABLE'S RULE, IN THE PROVER (02/12): a row THIS branch's own diff adds or touches that the check classified
      // "already red on main" or "flaky" was never judged, so this proof is not green - and it says which row. Rows the
      // diff does not touch keep that classification: for them it is the truth and the rule says nothing.
      // THE CUT (Fable 02/12 12:22Z): only a row NOBODY JUDGED blocks, and only if this branch's own diff adds or
      // touches it. "already red on main" (red here and on the base) is nobody's verdict; a "flaky" row that PASSED
      // when re-run alone on this tree WAS judged (green, alone) and stays "flaky, not charged"; a "flaky" that did not
      // pass alone, or did not run, is nobody's verdict too. Without this cut every 50-row plan under load 20 goes red
      // on one timing flake, and the line stops.
      const classified = [...(logFacts.classified_main_red || []), ...(logFacts.classified_flaky || [])];
      const aloneJudged = classified.length ? flakyAloneJudged(items, head, startedAt) : new Map();
      const notJudgedNames = [...(logFacts.classified_main_red || []),
        ...(logFacts.classified_flaky || []).filter(name => aloneJudged.get(name) !== true)];
      const own = notJudgedNames.length ? ownRowsOf(worktree.path, base) : {rows: [], checks: [], changed: 0};
      const ownSet = new Set([...own.rows, ...own.checks]);
      const notJudged = notJudgedNames.filter(name => ownSet.has(name));
      if (notJudged.length) {
        finishProof(items, recordOf({verdict: 'red', why: 'own row not judged', own_row: notJudged,
          not_judged: notJudgedNames, flaky_green_alone: (logFacts.classified_flaky || []).filter(name => aloneJudged.get(name) === true),
          logFacts: {...logFacts, red: notJudged}}));
        const spend = recordProveRound(db, {action: 'worker-refused', branch, merged: head, base, seconds: took, plan: planLine, names: notJudged, by: owner.id, own_row: notJudged}, quiet);
        const rounds = spend.mine;
        const needsHuman = spend.needs_human;
        const line = 'prove ' + branch + '@' + head.slice(0, 12) + ': RED: own row not judged (' + notJudged.join(', ') + ') in ' + took + 's (round ' + rounds + ' of ' + PROVE_ROUNDS_MAX() + ')'
          + (needsHuman ? roundsSpentLabel(spend) : ' - a row your own diff adds or touches was classified "already red on main" or "flaky", so nothing judged it: run it alone and make it green' + freshReviewLabel(spend));
        quiet(line);
        return emit({ok: false, exit: 1, branch, tree: head, base, seconds: took, rounds, needs_human: needsHuman, names: notJudged, own_row: notJudged, slot: slot.slot, log}, options, line);
      }
      finishProof(items, recordOf({verdict: 'green', not_judged: notJudgedNames,
        flaky_green_alone: (logFacts.classified_flaky || []).filter(name => aloneJudged.get(name) === true)}));
      const digest = treeDigest(canonical, head).retest;
      recordProof(db, {digest, tree: head, by: owner.id, command: SHIP_CHECK, log: 'prove ' + log + '; exit 0 in ' + took + 's'});
      const rounds = recordProveRound(db, {action: 'worker-proven', branch, merged: head, base, seconds: took, plan: planLine, by: owner.id, digest}, quiet).mine;
      const line = 'prove ' + branch + '@' + head.slice(0, 12) + ': green in ' + took + 's on origin/main ' + base.slice(0, 12) + ' + the branch (' + (planLine || 'no plan') + '); the proof is for that tree, so a landing of this branch merges and pushes only (round ' + rounds + ' of ' + PROVE_ROUNDS_MAX() + ')';
      quiet('  log ' + log);
      return emit({ok: true, exit: 0, branch, tree: head, base, digest, plan: planLine, seconds: took, rounds, slot: slot.slot, log, owned_by: owner.id}, options, line);
    }
    if (captured.code === 1) {
      const names = readShipFailed(failedFile);
      // A FLAKY ROW IS JUDGED ALONE BEFORE IT IS CHARGED (land-free item 5, scripts/lib/proof-forgive.mjs): when EVERY
      // red row is on the flaky list the factory screen reads, each one is re-run alone on this tree and charged only if
      // it is red alone and the branch touches its module. All forgiven: the proof is green, and names each one.
      const flaky = flakyList(readFileText(path.join(items, 'items.tsv')), now());
      if (names.length && names.every(n => flaky.has(n.name))) {
        const changed = String(gitOk(worktree.path, ['diff', '--name-only', base]) || '').trim().split('\n').filter(Boolean);
        const map = readFileJson(path.join(worktree.path, 'factory', 'module-map.json')) || {modules: []};
        const aloneDir = path.join(dir, 'prove-alone', String(process.pid));
        const judged = forgive({names, flaky, changed, map, runAlone: runAloneWith({repo: canonical, tree: path.join(aloneDir, 'tree'), commit: head,
          work: path.join(aloneDir, 'work'), log: path.join(aloneDir, 'alone.log'), scriptsRoot: SELF_ROOT})});
        for (const f of judged.forgiven) quiet('prove ' + branch + ': forgiven ' + f.name + ': ' + f.why);
        for (const c of judged.charged) quiet('prove ' + branch + ': charged ' + c.name + ': ' + c.why);
        if (!judged.charged.length) {
          finishProof(items, recordOf({verdict: 'green', not_judged: [], forgiven: judged.forgiven}));
          const digest = treeDigest(canonical, head).retest;
          recordProof(db, {digest, tree: head, by: owner.id, command: SHIP_CHECK, log: 'prove ' + log + '; exit 1 in ' + took + 's, every red row forgiven: ' + judged.forgiven.map(f => f.name).join(', ')});
          const rounds = recordProveRound(db, {action: 'worker-proven', branch, merged: head, base, seconds: took, plan: planLine, by: owner.id, digest}, quiet).mine;
          const line = 'prove ' + branch + '@' + head.slice(0, 12) + ': green in ' + took + 's on origin/main ' + base.slice(0, 12) + ' + the branch (' + (planLine || 'no plan') + '); '
            + judged.forgiven.length + ' flaky row(s) forgiven by name: ' + judged.forgiven.map(f => f.name).join(', ') + ' (round ' + rounds + ' of ' + PROVE_ROUNDS_MAX() + ')';
          quiet('  log ' + log);
          return emit({ok: true, exit: 0, branch, tree: head, base, digest, plan: planLine, seconds: took, rounds, slot: slot.slot, log, owned_by: owner.id, forgiven: judged.forgiven}, options, line);
        }
      }
      finishProof(items, recordOf({verdict: 'red'}));
      const spend = recordProveRound(db, {action: 'worker-refused', branch, merged: head, base, seconds: took, plan: planLine, names: names.map(n => n.name), by: owner.id}, quiet);
      const rounds = spend.mine;
      const rows = names.length ? names.map(n => '  red: ' + n.name + (n.section ? ' (' + n.section + ')' : '')).join('\n') : '  (no failing name was recorded; the log is ' + log + ')';
      const needsHuman = spend.needs_human;
      const line = 'prove ' + branch + '@' + head.slice(0, 12) + ': RED in ' + took + 's (round ' + rounds + ' of ' + PROVE_ROUNDS_MAX() + ')' + (needsHuman ? roundsSpentLabel(spend) : ' - fix the rows below and prove again' + freshReviewLabel(spend));
      quiet(rows);
      return emit({ok: false, exit: 1, branch, tree: head, base, seconds: took, rounds, needs_human: needsHuman, names: names.map(n => n.name), slot: slot.slot, log}, options, line);
    }
    // NO VERDICT, AND WHOSE RULE SAID SO (mission every-proof-leaves-a-record, coordinating with
    // prove-environment-sees-what-health-sees): their environment verdict exits 3 like the machine does, so the record
    // names the check's own line instead of calling every exit 3 "the machine".
    const envLine = (logFacts.environment_line || '') || ((logFacts.environment || []).length ? 'environment differs from main-health: ' + logFacts.environment.join(' ') : '');
    finishProof(items, recordOf({verdict: 'died', not_judged: [], why: envLine || (SHIP_CHECK + ' exited ' + captured.code + ': the machine, not the code')}));
    recordProveRound(db, {action: 'worker-unknown', branch, merged: head, base, seconds: took, exit: captured.code, plan: planLine, by: owner.id}, quiet);
    const line = 'prove ' + branch + '@' + head.slice(0, 12) + ': ' + SHIP_CHECK + ' exited ' + captured.code + ' in ' + took + 's - the machine, not the code; nothing was proven (log ' + log + ')';
    quiet(line);
    return {ok: false, exit: 75, branch, tree: head, base, seconds: took, exit_code: captured.code, slot: slot.slot, log};
  } finally { releaseProveSlot(slot); releaseLease(branchLease); }
}


// ---- the train's helpers ------------------------------------------------------------------------------------------
// TRAIN_MAX, TRAIN_ALONE, LANDING_PATH, changedPaths and touchesTrainAlone live in scripts/lib/landing-queue.mjs: the lane runner
// (scripts/q-runner.mjs) hands this queue every request that can ride by the SAME rule the holder takes riders by.
// THE LANDING PATH, PRINTED FOR THE CHECK TABLE (amendment 02/12 10:04Z, mission contract-checks-are-rows): the
// checks that judge the landing queue answer to the SAME paths the queue calls its own - QUEUE_CODE (the derived
// closure of the code a snapshot starts with, whose change makes a waiter re-exec) and LANDING_PATH (what rides
// alone, above) - so `wa_fast_check_map` (scripts/lib/fast-rows.sh) asks for them here instead of keeping a second,
// hand-written copy of what the landing path is. LANDING_PATH is a rule over changed paths and not a list, so it is
// matched against the files this tree HAS: a new file under a prefix the rule covers is printed the day it is
// committed, and the rule itself still judges a changed path at landing time.
function landingPaths(root = SELF_ROOT) {
  const paths = new Set(QUEUE_CODE);
  const listing = git(root, ['ls-files']);
  if (listing.status === 0) {
    for (const p of String(listing.stdout || '').split('\n')) if (p && LANDING_PATH.test(p)) paths.add(p);
  }
  return [...paths].sort();
}
// THE TRAIN IS HANDED OVER, NOT FOUND (13/12: #177 and #178 queued 1 s apart and landed one at a time). The lane runner
// starts every request that can ride at once and names the others with --train-with; each passes the static door (one
// at a time) before it queues, so the holder can reach this point before its siblings are 'waiting'. It waits for them
// here, bounded (WA_LANDING_TRAIN_GATHER_S, default 180 s): a sibling has arrived once it has a row of its own -
// waiting, or already ended (refused at the door, say). Past the bound it goes without the late ones, which keep their
// place and land after it.
async function gatherRiders(db, {id, branches, handoffAt}) {
  if (!branches.length) return;
  const holder = db.prepare('SELECT created_at FROM queue WHERE id=?').get(id);
  // A sibling can finish while this member is still proving at the static door.
  const entered = holder?.created_at || now();
  const since = Number.isSafeInteger(handoffAt) && handoffAt > 0 && handoffAt <= entered
    ? handoffAt : entered - 120;
  const boundS = Number(process.env.WA_LANDING_TRAIN_GATHER_S || 180);
  const arrived = b => Boolean(db.prepare('SELECT 1 FROM queue WHERE branch=? AND id<>? AND created_at>=? LIMIT 1').get(b, id, since));
  let late = branches.filter(b => !arrived(b));
  if (!late.length) return;
  say(`#${id} train: waiting up to ${boundS}s for ${late.join(', ')} (handed over with this landing, not queued yet)`);
  const deadline = Date.now() + boundS * 1000;
  while (late.length && Date.now() < deadline) { await sleep(250); late = late.filter(b => !arrived(b)); }
  if (late.length) say(`#${id} train: ${late.join(', ')} did not queue within ${boundS}s; the train goes without them`);
}
// The failing names a check run recorded (ship-check's WA_SHIP_FAILED: "section<TAB>name" per line).
function readShipFailed(file) {
  try { return fs.readFileSync(file, 'utf8').split('\n').filter(Boolean).map(l => { const [section, ...rest] = l.split('\t'); return {section, name: rest.join('\t')}; }); }
  catch { return []; }
}
// THE SUSPECT, BY REACH: the member whose change a failing name reads - it changed the failing file itself, or the
// failing file's text names a path it changed (the naming rule scripts/lib/fast-rows.sh uses), or a failing crate
// section is a crate it changed. Exactly one member, or null (ambiguous: no split by guessing).
export function trainSuspect(canonical, upstream, members, names) {
  if (!names.length) return null;
  const hits = [];
  for (const m of members) {
    let paths = [];
    try { paths = changedPaths(canonical, upstream, m.branch); } catch { continue; }
    for (const n of names) {
      let why = '';
      if (paths.includes(n.name)) why = `it changed ${n.name}`;
      else if (n.section !== 'lua' && n.section !== 'checks' && paths.some(p => p.startsWith(`rust/${n.name}/`))) why = `it changed crate ${n.name}`;
      else {
        let text = '';
        try { text = fs.readFileSync(path.join(canonical, n.name), 'utf8'); } catch {}
        const named = text && paths.find(p => text.includes(p));
        if (named) why = `${n.name} names ${named}`;
      }
      if (why) { hits.push({...m, why}); break; }
    }
  }
  return hits.length === 1 ? hits[0] : null;
}

// ---- the static checks -------------------------------------------------------------------------------------------------
// Sub-10 s checks that read only the tree. They run at ENQUEUE on origin/main + the branch, off the lease, and refuse
// before the row queues; on the lease they run FIRST, before any suite. A check the tree does not have is not run.
const STATIC_CHECKS = [
  ['orphan-tests', 'scripts/test-orphan-tests.mjs', ['node', 'scripts/test-orphan-tests.mjs']],
  ['wit-lint', 'scripts/wit-lint.sh', ['bash', 'scripts/wit-lint.sh']],
  ['wit-async', 'scripts/lint-wit-async.mjs', ['node', 'scripts/lint-wit-async.mjs']],
];
// {failed: [{name, tail}], ran: [names], seconds}. Exit 1 is a finding; anything else (a timeout, a crash) is not
// this branch's fact and is left to the suite.
function runStaticChecks(tree) {
  const started = Date.now();
  const failed = []; const ran = [];
  for (const [name, file, argv] of STATIC_CHECKS) {
    if (!fs.existsSync(path.join(tree, file))) continue;
    const r = spawnSync(argv[0], argv.slice(1), {cwd: tree, encoding: 'utf8', timeout: 60000, env: {...process.env, WA_STATIC_DOOR: '1'}});
    ran.push(name);
    if (r.status === 1) failed.push({name, tail: String((r.stdout || '') + (r.stderr || '')).trim().split('\n').slice(-4).join(' | ')});
  }
  return {failed, ran, seconds: Math.round((Date.now() - started) / 1000)};
}
// A DOOR WAIT NEVER BLOCKS INSIDE SQLITE (01/12: three landers died "database is locked" in holdLease's 300 s busy wait
// while a door proof held the static tree). It polls tryLease, says so once, and gives up named after an hour.
function waitLeaseSync(items, uuid, what, {deadlineS = 3600} = {}) {
  const until = Date.now() + deadlineS * 1000;
  let said = false;
  for (;;) {
    const lease = tryLease(items, uuid);
    if (lease) return lease;
    if (Date.now() > until) throw new QueueError(`door_busy: ${what} stayed held for ${deadlineS}s; nothing was queued - run the land again`, 75, 'door_busy');
    if (!said) { said = true; say(`${what}: held by another lander; waiting`); }
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 2000);
  }
}

function staticDoor(options, ctx) {
  const out = {};
  const planLine = staticDoorChecks(options, {...ctx, out});
  // The proof runs AFTER the static tree is released, in its own tree: a minutes-long proof never holds the door
  // every other lander needs for seconds.
  if (out.proof) doorProof(options, {...ctx, ...out.proof});
  return planLine;
}

// A speculative result is private until the real static door has independently merged and
// selected its scope. Include the expected parent tree: two merges can arrive at the same
// content from different baselines. lastProvenFact must not see a prediction as a worker proof.
function doorCandidateKey(repo, base, tip, merged, diffBase) {
  return crypto.createHash('sha256').update(JSON.stringify([
    gitOk(repo, ['rev-parse', base + '^{tree}']).trim(), tip,
    gitOk(repo, ['rev-parse', merged + '^{tree}']).trim(), diffBase || '',
  ])).digest('hex');
}

function previewNext(options) {
  requireTheLane('preview', options);
  const {canonical, dir, db} = open(options);
  const {tip, base, branch} = options;
  const parents = String(options.predecessors || '').split(',');
  if (![base, tip, ...parents].every(sha => /^[0-9a-f]{40}$/.test(sha))
      || parents.includes(tip) || resolveCommit(canonical, branch) !== tip || resolveCommit(canonical, 'origin/main') !== base) return;
  const items = path.join(dir, '..', 'wa-factory');
  if (heavyRuns(items, db) >= 2) return;
  // No branch, index or worktree is moved by this prediction. Any conflict abandons it.
  let parent = base;
  for (const sha of [...parents, tip]) {
    const tree = candidateTree(canonical, parent, sha);
    if (typeof tree !== 'string' || !tree) return;
    const merged = gitOk(canonical, ['-c', 'user.name=landing-queue', '-c', 'user.email=queue@localhost',
      'commit-tree', tree, '-p', parent, '-p', sha, '-m', 'Queue prediction']).trim();
    if (sha === tip) {
      const diffBase = reproveFrom(db, canonical, branch, merged);
      if (!diffBase) return;
      const key = doorCandidateKey(canonical, parent, tip, merged, diffBase);
      const previewLease = 'preview-' + key;
      fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
      if (fs.existsSync(path.join(dir, previewLease + '.json')) || !tryLease(items, previewLease)) return;
      try {
        return doorProof(options, {canonical, dir, db, owner: {id: 'queue-preview'}, merged, tip,
          base: parent, diffBase, preview: true, why: 'is next behind the active train', planLine: 'predicted merge'});
      } finally { releaseLease(previewLease); }
    }
    parent = merged;
  }
}

function doorProof(options, {canonical, dir, db, owner, merged, tip, planLine, base, diffBase = null, why = null, preview = false}) {
  const items = path.join(dir, '..', 'wa-factory');
  // One of WA_DOOR_SLOTS door slots (scripts/lib/door-slots.mjs; Fable 01/12): never one tree for every lander.
  const key = doorCandidateKey(canonical, base, tip, merged, diffBase);
  const receipt = path.join(dir, 'preview-' + key + '.json');
  if (!preview && leaseHeld(items, 'preview-' + key)) {
    say('static door: joining the active predicted proof for ' + merged.slice(0, 12));
    const deadline = Date.now() + 3600000;
    while (Date.now() < deadline && leaseHeld(items, 'preview-' + key)) {
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 250);
    }
  }
  if (!preview && fs.existsSync(receipt)) {
    const evidence = readFileJson(receipt);
    if (evidence?.key === key && evidence.log && fs.existsSync(evidence.log)) {
      const digest = treeDigest(canonical, merged).retest;
      recordProof(db, {digest, tree: merged,
        by: owner.id, command: SHIP_CHECK, log: evidence.log});
      logRow(db, 0, 'offlease-proven', JSON.stringify({branch: options.branch, tip, merged,
        seconds: evidence.seconds, at: 'preview', digest}));
      say('static door: reused the predicted merge proof for ' + merged.slice(0, 12));
      return;
    }
  }
  const slot = takeDoorSlotSync(items, options.branch, preview ? {deadlineS: 0, spareOnly: true} : {say});
  const tree = path.join(items, slot.name);
  try {
    if (!fs.existsSync(path.join(tree, '.git'))) {
      fs.rmSync(tree, {recursive: true, force: true});
      git(canonical, ['worktree', 'prune']);
      const add = git(canonical, ['worktree', 'add', '-q', '--detach', tree, merged]);
      if (add.status !== 0) { say(`static door: no proof tree (${String(add.stderr).trim()}); the lease runs its checks`); return; }
    }
    if (git(tree, ['checkout', '-q', '--detach', '--force', merged]).status !== 0
        || git(tree, ['clean', '-q', '-fd']).status !== 0 || resolveCommit(tree, 'HEAD') !== merged) { say('static door: the proof tree did not read back as the merge; the lease runs its checks'); return; }
    const started = Date.now();
    const startedAt = now();
    const stem = preview ? `preview-${key}` : `door-proof-${tip.slice(0, 12)}`;
    const log = path.join(dir, stem + '.log');
    const phasesFile = path.join(dir, preview ? stem + '-phases.json' : `door-proof-phases-${tip.slice(0, 12)}.json`);
    const resultFile = path.join(dir, preview ? stem + '-result.json' : `door-proof-result-${tip.slice(0, 12)}.json`);
    fs.rmSync(phasesFile, {force: true});
    fs.rmSync(resultFile, {force: true});
    say(`static door: ${options.branch} ${why || (options.offLeaseForced ? 'ran past the holder bound' : 'touches the landing path')}; proving its own plan (${planLine}) on ${merged.slice(0, 12)} in ${tree}${diffBase ? ` (the diff is from ${diffBase.slice(0, 12)}, where it was last proven)` : ''}`);
    const run = spawnSync('bash', ['-c', LOW_CMD(SHIP_CHECK)], {cwd: tree, encoding: 'utf8', timeout: 3600000, maxBuffer: 256 << 20,
      env: {...checksEnvironment(canonical), WA_SHIP_BASE: base, WA_SHIP_BASE_NAME: 'ship-base-door-' + slot.slot,
        WA_SHIP_PHASES: phasesFile, WA_SHIP_RESULT: resultFile,
        WA_SHIP_DIFF_BASE: diffBase || base}});
    fs.writeFileSync(log, `${run.stdout || ''}${run.stderr || ''}`);
    const took = Math.round((Date.now() - started) / 1000);
    // ONE LINE PER PROOF, ANY END (job 1): the door proof is a proof too.
    const proofRecord = fields => ({mission: '', branch: options.branch, sha: merged, base,
      diff_base: diffBase, started_at: startedAt, ended_at: now(), planned_scope: planLine, logFacts: parseProofLog(readFileText(log)),
      phases: readFileJson(phasesFile), result: readFileJson(resultFile), log, ...fields});
    if (preview) {
      // Only the direct green path is transferable. A red forgiven against a hypothetical
      // baseline is never evidence about real main. Foreground proof handles all other exits.
      const directGreen = run.status === 0 && /^ship-check: green in \d+s$/.test(String(run.stdout || '').trimEnd().split('\n').at(-1));
      const reusable = directGreen && resolveCommit(tree, 'HEAD') === merged &&
        !gitOk(tree, ['status', '--porcelain', '--untracked-files=no']).trim();
      logRow(db, 0, 'preview-finished', JSON.stringify({branch: options.branch, tip, key, seconds: took,
        reusable, exit: run.status, log}));
      if (reusable) {
        const tmp = receipt + '.' + process.pid;
        fs.writeFileSync(tmp, JSON.stringify({key, log, seconds: took}));
        fs.renameSync(tmp, receipt);
      }
      return;
    }
    if (run.status === 0) {
      finishProof(items, proofRecord({verdict: 'green'}));
      const digest = treeDigest(canonical, merged).retest;
      recordProof(db, {digest, tree: merged, by: owner.id, command: SHIP_CHECK, log: `door ${log}; exit 0 in ${took}s`});
      logRow(db, 0, 'offlease-proven', JSON.stringify({branch: options.branch, tip, merged, digest, seconds: took, forced: false, at: 'door'}));
      say(`static door: its own plan green in ${took}s; it goes to the lease proven`);
    } else if (run.status === 1) {
      finishProof(items, proofRecord({verdict: 'red'}));
      logRow(db, 0, 'offlease-refused', JSON.stringify({branch: options.branch, tip, merged, exit: 1, seconds: took, log, at: 'door'}));
      throw new QueueError(`checks_failed: at the door, ${SHIP_CHECK} on ${merged.slice(0, 12)} (origin/main + ${options.branch}) found a failure this branch adds (${took}s). Nothing was queued. Log ${log}`, 75, 'checks_failed');
    } else {
      finishProof(items, proofRecord({verdict: 'died', why: SHIP_CHECK + ' exited ' + run.status + ': the machine, not the code'}));
      say(`static door: its own plan exited ${run.status} (the machine, not the code) in ${took}s; the lease runs it`);
    }
  } finally { releaseDoorSlot(slot); }
}

function staticDoorChecks(options, {canonical, dir, db = null, owner = null, out = {}}) {
  if (process.env.WA_LANDING_STATIC_DOOR === '0') return;
  const items = path.join(dir, '..', 'wa-factory');
  fs.mkdirSync(items, {recursive: true});
  const tree = path.join(items, 'static-tree');
  // A tree with none of the checks (on main or on the branch) has nothing to learn here - unless it is a ship, whose
  // PLAN is learned here too, so a narrow ship never waits behind the off-lease tree just to learn it (Fable 01/12).
  const hasChecks = STATIC_CHECKS.some(([, file]) => ['origin/main', options.branch].some(ref => git(canonical, ['cat-file', '-e', `${ref}:${file}`]).status === 0));
  if (!hasChecks && !options.ship) return null;
  fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
  const lease = waitLeaseSync(items, 'static-tree', 'the static door');
  try {
    if (!fs.existsSync(path.join(tree, '.git'))) {
      fs.rmSync(tree, {recursive: true, force: true});
      const add = git(canonical, ['worktree', 'add', '-q', '--detach', tree, 'origin/main']);
      if (add.status !== 0) { say(`static door: no tree (${String(add.stderr).trim()}); the landing runs them first instead`); return; }
    }
    git(tree, ['merge', '--abort']);
    const base = resolveCommit(canonical, 'origin/main');
    if (git(tree, ['reset', '-q', '--hard', base]).status !== 0) return null;
    git(tree, ['clean', '-q', '-fd']);
    const tip = resolveCommit(canonical, options.branch);
    if (!tip) return null;
    const m = git(tree, ['-c', 'user.name=landing-queue', '-c', 'user.email=landing-queue@localhost', '-c', 'rerere.enabled=false', ...MERGE_DRIVERS, 'merge', '-q', '--no-ff', '-m', 'static door', tip]);
    if (m.status !== 0) { git(tree, ['merge', '--abort']); return null; }   // the landing names a conflict itself
    const res = hasChecks ? runStaticChecks(tree) : {failed: [], ran: [], seconds: 0};
    // --plan can materialise a base worktree and build the engine, all while holding the shared
    // static tree. An ordinary hit needs no plan; offLeaseProof and the lease check their own
    // candidates. Forced re-entry still needs routing when the proof wasn't made at the door.
    const merged = !res.failed.length && db ? resolveCommit(tree, 'HEAD') : null;
    const digest = merged ? treeDigest(canonical, merged).retest : null;
    let already = digest ? proofOf(db, digest) : null;
    let planLine = null;
    if (options.ship && merged && (!already || options.offLeaseForced) && fs.existsSync(path.join(tree, 'scripts', 'ship-check.sh'))) {
      const plan = spawnSync('bash', ['scripts/ship-check.sh', '--plan'], {cwd: tree, encoding: 'utf8', timeout: 120000,
        env: {...checksEnvironment(canonical), WA_SHIP_BASE: base}});
      planLine = String(plan.stdout || '').split('\n').find(l => l.startsWith('plan ')) || null;
    }
    if (!res.failed.length) {
      if (res.ran.length) say(`static door: ${res.ran.join(', ')} green on origin/main + ${options.branch} (${res.seconds}s)${planLine ? `; ${planLine}` : ''}`);
      // A NARROW LANDING-PATH SHIP ARRIVES PROVEN ON ITS OWN PLAN (Fable 01/12): it runs that plan here, on the same
      // merge, in minutes - never in the whole-suite line, which is for plan=full only.
      // A forced re-entry (stopped at the holder's bound) proves its own narrow plan here the same way.
      // A SHIP ARRIVES PROVEN, OR IS PROVEN HERE (job 2/3): the landing-path rule and a forced re-entry, and - new with
      // lease-is-seconds - a ship that WAS proven and whose proof no longer covers the tree this merge produces (main
      // moved under it). That re-proof runs here, off the lease, and for what moved only. A tree that already has a
      // proof is never run again: the proof is the record.
      // A worker may have finished during --plan.
      if (!already && digest) already = proofOf(db, digest);
      const staleFrom = !already && merged ? reproveFrom(db, canonical, options.branch, merged, digest) : null;
      if (!already && planLine && db && (options.offLeaseForced || staleFrom || (!planLine.startsWith('plan full') && touchesLandingPath(canonical, resolveCommit(canonical, 'origin/main'), options.branch)))) {
        out.proof = {merged, base, tip, planLine, diffBase: staleFrom || null, why: staleFrom ? 'was proven, and main moved since' : options.offLeaseForced ? 'ran past the holder bound' : 'touches the landing path'};
      } else if (already) {
        say(`static door: ${options.branch} on ${merged.slice(0, 12)} is already proven (${already.verified_by}); no proof run`);
      }
      return planLine;
    }
    const line = res.failed.map(f => `${f.name}: ${f.tail}`).join('; ');
    fs.appendFileSync(path.join(items, 'static-refusals.tsv'), `${now()}\t${options.branch}\t${res.failed.map(f => f.name).join(',')}\n`);
    throw new QueueError(`static_failed: ${options.branch} merged on origin/main fails a static check before it queues (${res.seconds}s, off the lease): ${line}. Nothing was queued.`, 75, 'static_failed');
  } finally {
    git(tree, ['merge', '--abort']);
    releaseLease('static-tree');
    try { lease.close(); } catch {}
  }
}

async function commandLand(options) {
  if (!options.branch) throw new QueueError('land needs --branch <name>', 75, 'usage');
  // A SHIP PICKS ITS OWN CHECKS (five-lanes step 1, 30/11; Victor: "a landing runs NO gate; the gate runs only at
  // release"). The command is scripts/ship-check.sh - the rows and checks the diff reaches, a failure re-run on
  // main by name - and its exit is the verdict. A caller cannot ask for the full suite on a ship: that was the
  // day's root cause (every landing ran `bash scripts/fast.sh`, 10-25 min, half the refusals noise). The queue's
  // own fixtures name a stub command under WA_LANDING_FIXTURE=1, and nothing else may.
  if (options.checks && process.env.WA_LANDING_FIXTURE !== '1') {
    throw new QueueError(`ship_checks_fixed: a ship runs ${SHIP_CHECK} (the rows and checks its diff reaches); --checks is refused on land. `
      + 'The full suite runs beside the train (main-health) and at release (wa factory release); preflight --checks still runs anything on a branch.', 75, 'usage');
  }
  options.ship = !options.checks;
  if (options.ship) options.checks = SHIP_CHECK;
  // A health revert (scripts/factory-health.sh) may be landed by the machine's health identity; nothing else may.
  options.allowHealth = /^factory\/revert-[0-9a-f]{12}$/.test(options.branch);
  // --dry-run merges and pushes nothing, so it stays open to everyone (and is how a worker checks its own branch).
  if (!options.dryRun) requireTheLane('land', options);
  const {repo, canonical, dir, db} = open(options);
  // THE LANE OWNS AN ADMITTED REQUEST TO THE END (land-free): --lane-admitted counts only past requireTheLane (the
  // lane's unit, with its token), never on a dry run, and it skips nothing but the owner's liveness.
  const owner = resolveOwner({...options, laneAdmitted: options.dryRun ? null : (options.laneAdmitted || null)});
  options.ownerResolved = owner;
  // Before this lander touches anything: what did the LAST landing publish? Printed per target, with a
  // named warning row for each target it left uncovered - a lander that is about to make a commit
  // installable reads the standing fact first, and the row never blocks it.
  if (!options.resumeRow) {
    // STATIC FACTS ARE LEARNED AT THE DOOR (Fable 01/12: #242 held the lease 1944 s to learn orphan-tests).
    const plan = options.dryRun ? null : staticDoor(options, {canonical, dir, db, owner});
    await offLeaseProof(options, {canonical, dir, db, owner, plan});
  }
  const acquired = await enqueueAndWait(options);
  if (!acquired.granted) return acquired;
  const id = acquired.id;
  const lease = acquired.lease;
  let released = false;
  // Where this landing started on the canonical tree, and whether its merge reached origin. An ERROR after
  // the merge and before the push used to leave the merge on the canonical main (only the named refusals
  // rolled back), and the next acquire's recovery then pushed it as "a dead holder's decision": measured 30/11,
  // #176 abandoned on baseline_unavailable with checks that never ran, and #177's acquire pushed it 13 s later.
  let startedAt = null;
  let pushed = false;
  // THE LANE TREE (EVOLUTION-PLAN section 4): the fixed worktree this landing merges, builds and proves in.
  let lane = null;
  // WHERE A LANDING'S SECONDS GO (Fable 30/11: "report where those 300 s go"): each phase's seconds since the
  // last mark, logged as one 'phases' row on every outcome, so wa factory status can show the split.
  const phases = {};
  let phaseAt = Date.now();
  const mark = name => { const t = Date.now(); phases[name] = (phases[name] || 0) + Math.round((t - phaseAt) / 1000); phaseAt = t; };
  const finish = (state, reason, extra = {}) => {
    if (released) return;
    released = true;
    // A train that does not land returns its riders to their places (they were never this row's to refuse).
    if (state !== 'landed') db.prepare("UPDATE queue SET state='waiting', train=NULL WHERE train=? AND state='riding'").run(id);
    mark('rest');
    logRow(db, id, 'phases', JSON.stringify(phases));
    const row = db.prepare('SELECT * FROM queue WHERE id=?').get(id);
    db.prepare('UPDATE queue SET state=?, reason=?, ended_at=?, result=?, code=? WHERE id=?').run(state, reason, now(), extra.result || '', extra.code || (state === 'refused' ? String(reason).split(':')[0] : null), id);
    logRow(db, id, state, reason);
    clearHolder(dir, id);
    releaseLease(lease);
    const next = waitingRows(db)[0];
    say(`#${id} ${state}: ${reason}${next ? `; next is #${next.id} ${next.owner} (${next.branch}, waiting ${age(next.created_at)})` : '; nobody waiting'}`);
  };
  try {
    // 1. The destination must be ours and at the baseline. A dirty canonical tree here is a refusal
    //    too: the merge has to start from a tree that is exactly origin/main.
    const dirt = canonicalDirt(canonical);
    if (dirt.dirty) {
      finish('refused', `dirty_canonical: ${dirt.count} uncommitted change(s) in ${canonical}: ${describeDirt(dirt)}`);
      throw new QueueError(`dirty_canonical: ${canonical} has ${dirt.count} uncommitted change(s) while holding the lease: ${describeDirt(dirt)}. A landing merges into a clean tree; nothing was merged or pushed.`, 75, 'dirty_canonical');
    }
    const branchRef = gitOk(canonical, ['symbolic-ref', '--short', '-q', 'HEAD']).trim();
    if (branchRef !== 'main') {
      finish('refused', `canonical_not_on_main: HEAD is ${branchRef || 'detached'}`);
      throw new QueueError(`canonical_not_on_main: ${canonical} has HEAD on '${branchRef || 'detached'}'; the canonical checkout must be on main`, 75, 'canonical_not_on_main');
    }
    const fetch = git(canonical, ['fetch', 'origin', '--prune']);
    if (fetch.status !== 0) say(`#${id} warning: git fetch failed (${String(fetch.stderr || '').trim().split('\n').pop()}); classifying against the last known origin/main`);
    let upstream = resolveCommit(canonical, 'origin/main');
    let headAt = resolveCommit(canonical, 'HEAD');
    if (headAt !== upstream) {
      // Another node, or another session's landing, moved main while this row waited. Catching the
      // canonical checkout up is a fast-forward of the same commit - it publishes nothing and merges
      // nothing, so the lander does it under its own lease. A checkout that has diverged is a person's
      // problem and is named as one.
      const ancestor = git(canonical, ['merge-base', '--is-ancestor', headAt, upstream]);
      if (ancestor.status !== 0) {
        finish('refused', `canonical_diverged: HEAD ${headAt.slice(0, 12)} and origin/main ${upstream.slice(0, 12)} have diverged`);
        throw new QueueError(`canonical_diverged: ${canonical} is at ${headAt.slice(0, 12)} and origin/main is ${upstream.slice(0, 12)}, and neither contains the other; reconcile the canonical checkout by hand (nothing was merged or pushed)`, 75, 'canonical_diverged');
      }
      const ff = git(canonical, ['merge', '--ff-only', upstream]);
      if (ff.status !== 0) {
        finish('refused', `canonical_update_failed: ${String(ff.stderr || '').trim().split(String.fromCharCode(10)).slice(-2).join(' | ')}`);
        throw new QueueError(`canonical_update_failed: cannot fast-forward ${canonical} to origin/main ${upstream.slice(0, 12)}: ${String(ff.stderr || '').trim().split(String.fromCharCode(10)).slice(-2).join(' | ')}`, 75, 'canonical_update_failed');
      }
      say(`#${id} canonical fast-forwarded ${headAt.slice(0, 12)}..${upstream.slice(0, 12)} to origin/main (another lander moved it while this row waited)`);
      headAt = resolveCommit(canonical, 'HEAD');
    }
    startedAt = headAt;
    // THE BASE IS ORIGIN/MAIN AS FETCHED UNDER THE LEASE (Fable 01/12), and the merge starts from exactly it.
    if (headAt !== upstream) {
      finish('refused', `base_not_origin_main: HEAD ${headAt.slice(0, 12)} is not origin/main ${upstream.slice(0, 12)} after the catch-up`);
      throw new QueueError(`base_not_origin_main: ${canonical} is at ${headAt.slice(0, 12)} and origin/main is ${upstream.slice(0, 12)}; a landing merges onto origin/main exactly (nothing was merged or pushed)`, 75, 'base_not_origin_main');
    }

    // A REVERT IS RE-JUDGED AT ITS TURN (Fable 01/12). A health revert was decided on an older tip; a fix may have
    // landed while it waited (#227 waited behind #225, which fixed the very row it was reverting for). So at the head
    // of the queue, on the tip it would land on, the row that made it red runs again (`--rejudge <command>`, given the
    // tip as its last argument; exit 0 green, 1 red, anything else unjudged). Green: the revert WITHDRAWS itself,
    // named, exit 4, nothing merged. Red or unjudged: its reason still holds (or cannot be shown not to), so it lands.
    if (options.rejudge) {
      if (!/^factory\/revert-[0-9a-f]{12}$/.test(options.branch || '')) {
        finish('refused', `rejudge_not_a_revert: ${options.branch}`);
        throw new QueueError(`rejudge_not_a_revert: --rejudge is for factory/revert-<sha12> branches only, not ${options.branch}`, 75, 'rejudge_not_a_revert');
      }
      const culprit = options.branch.slice('factory/revert-'.length);
      const judged = spawnSync('bash', ['-c', `${options.rejudge} "$1"`, 'rejudge', headAt],
        {cwd: canonical, encoding: 'utf8', timeout: 3600 * 1000, maxBuffer: 64 * 1024 * 1024});
      const row = options.rejudgeRow || 'its row';
      if (judged.status === 0) {
        const reason = `revert of ${culprit} withdrawn: ${row} is green at ${headAt.slice(0, 12)}`;
        finish('withdrawn', reason);
        return emit({id, withdrawn: true, branch: options.branch, tip: headAt, row, exit: 4}, options);
      }
      say(`#${id} revert of ${culprit} re-judged at ${headAt.slice(0, 12)}: ${row} is ${judged.status === 1 ? 'still red' : `unjudged (exit ${judged.status})`}; the revert lands`);
    }

    // 2. What moved upstream while this row waited, and does it force a rerun? The digest decides;
    //    the classification explains it.
    const row = heartbeat(db, id, lease);
    const delta = classifyDelta(canonical, row.base, upstream);
    const tree = candidateTree(canonical, upstream, options.branch);
    if (tree && typeof tree === 'object' && tree.conflict) {
      finish('refused', `conflict: ${options.branch} does not merge onto ${upstream.slice(0, 12)}: ${tree.detail}`);
      throw new QueueError(`merge_conflict: ${options.branch} does not merge cleanly onto origin/main ${upstream.slice(0, 12)} (named blocked input; the queue never resolves a conflict): ${tree.detail}`, 75, 'merge_conflict');
    }
    let digest = treeDigest(canonical, tree);
    const baselineDigest = treeDigest(canonical, upstream);
    const proof = proofOf(db, digest.retest);
    let rerun = !proof;
    // THE WORKER'S OWN PROOF (jobs 2 and 4): the branch's last proof in its own tree, compared by sha with the tip that
    // is being landed. A commit after the proof is another tree and voids it; a proof for another tree never counts -
    // what counts is a proof for the tree this landing pushes, which is the digest below because that is what a check
    // can read.
    const workerProof = options.ship ? lastWorkerProof(db, options.branch) : null;
    const branchTip = options.ship ? resolveCommit(canonical, options.branch) : null;
    const baselineRerun = digest.retest !== baselineDigest.retest && !proofOf(db, baselineDigest.retest);
    if (delta.paths.length === 0) {
      say(`#${id} upstream did not move (${upstream.slice(0, 12)}); ${proof ? `candidate tree ${tree.slice(0, 12)} already proven ${age(proof.verified_at)} ago by ${proof.verified_by}` : 'no proof recorded for this candidate'}`);
    } else {
      say(`#${id} upstream moved ${row.base.slice(0, 12)}..${upstream.slice(0, 12)}: ${delta.retest.why}`
        + ` -> ${rerun ? `RETEST REQUIRED (candidate retest digest ${digest.retest.slice(0, 12)} has no proof)` : `retest skipped (candidate retest digest ${digest.retest.slice(0, 12)} already proven by ${proof.verified_by} ${age(proof.verified_at)} ago, ${proof.command})`}`
        + `; baseline ${baselineRerun ? 'rerun' : 'skipped'}`);
      if (rerun && delta.test_relevant_paths.length) {
        for (const moved of delta.test_relevant_paths.slice(0, 8)) say(`#${id}   changed test input: ${moved}`);
        if (delta.test_relevant_paths.length > 8) say(`#${id}   ... +${delta.test_relevant_paths.length - 8} more`);
      }
    }
    const staleWorkerProof = Boolean(workerProof) && workerProof.merged !== branchTip;
    if (staleWorkerProof) {
      say(`#${id} the worker's proof is for ${String(workerProof.merged).slice(0, 12)} and the branch has moved since - a commit after a proof voids it${rerun ? '' : '; the tree that lands has its own proof'}`);
    } else if (workerProof && proof) {
      say(`#${id} the worker proved ${String(workerProof.merged).slice(0, 12)} in its own tree (${workerProof.seconds}s): this landing merges and pushes only`);
    } else if (workerProof) {
      say(`#${id} the worker's proof is for ${String(workerProof.merged).slice(0, 12)}, and this landing would push ${String(tree).slice(0, 12)}: it does not count`);
    }
    db.prepare('UPDATE queue SET delta=?, candidate_tree=?, rerun=?, verified_digest=? WHERE id=?')
      .run(JSON.stringify({counts: delta.counts, retest: delta.retest, commits: delta.commits, paths: delta.paths.length}), tree, rerun ? 1 : 0, digest.retest, id);

    // (A retest with no check command used to be refused here, retest_required. A ship always has its command now
    // - SHIP_CHECK, see the top of land() - so a required retest simply runs it.)
    if (options.dryRun) {
      finish('refused', `dry-run: would merge ${options.branch} onto ${upstream.slice(0, 12)}` + (rerun ? ' after a retest' : ' with no retest'));
      return {id, granted: true, dry_run: true, rerun, candidate_tree: tree};
    }

    // 3. The merge, the push, the readback - the landing itself. The token is re-read before each
    //    effect: a revoked holder (reconcile --force) must not push.
    heartbeat(db, id, lease);
    // BEFORE THE MERGE: does this diff touch what any pinned component is BUILT from, and does that
    // component still rebuild to its own line? A pin can be wrong while its `# SOURCES` line is right
    // (27/11: bytes built with the diagnosis toolchain override), and no other landing check compares
    // "what this tree builds" with "what this tree pins". Refuses before anything is merged.
    const componentGate = spawnSync('bash', [path.join(canonical, 'scripts', 'landing-component-gate.sh'),
      resolveCommit(canonical, 'origin/main'), options.branch], {cwd: canonical, encoding: 'utf8', timeout: 45 * 60 * 1000});
    for (const line of String(componentGate.stdout || '').trim().split(/\r?\n/).filter(Boolean).slice(-6)) say(`#${id} ${line}`);
    // A GATE THAT CANNOT BE EXECUTED IS NOT A GATE THAT SAID THE PIN DRIFTED (28/11). The gate is run FROM THE TREE
    // IT JUDGES; a tree without scripts/landing-component-gate.sh made the spawn exit 127, which is neither 0 nor 2,
    // so the branch below reported `component_not_reproducible` about a comment nobody had compared to anything -
    // two rows (test-landing-queue, test-landing-baseline) went red for a reason that was a missing tool. 126 is
    // "found but not executable" and 127 is "not found": both are unknown, and unknown is never a pass or a drift.
    const unanswerable = componentGate.status === 2 || componentGate.status === 126 || componentGate.status === 127;
    if (unanswerable) {
      const why = `component_gate_unknown: the component pin gate could not answer (${String(componentGate.stderr || componentGate.stdout || '').trim().split(/\r?\n/).filter(Boolean).slice(-1)[0] || 'no reason'}); nothing was merged`;
      finish('refused', why);
      throw new QueueError(why, 75, 'component_gate_unknown');
    }
    if (componentGate.status !== 0) {
      const why = `component_not_reproducible: ${options.branch} touches a pinned component's inputs and the tree does not build it to the line components.lock pins; commit the pin with the change, built with the tree's own toolchain. Nothing was merged`;
      finish('refused', why);
      throw new QueueError(why, 75, 'component_not_reproducible');
    }
    // THE LANE, NOT THE OPERATOR'S CHECKOUT (EVOLUTION-PLAN section 4): one fixed worktree, reset to this base, and
    // every effect of the landing - the merge, the train, the rows, the checks, the push - happens in it, so a session
    // that moves the canonical checkout cannot kill the run.
    lane = laneTree(canonical, headAt, {db, say: line => say(`#${id} ${line}`)});
    if (resolveCommit(lane, 'origin/main') !== upstream) {
      const nowMain = resolveCommit(lane, 'origin/main');
      finish('refused', `lane_base_moved: the lane finished a dead lander's push and origin/main is now ${String(nowMain).slice(0, 12)}, not the ${upstream.slice(0, 12)} this row classified against; it keeps its place and goes again`);
      throw new QueueError(`lane_base_moved: origin/main is ${String(nowMain).slice(0, 12)} after the lane's recovery, not ${upstream.slice(0, 12)}; nothing was merged for ${options.branch}`, 75, 'lane_base_moved');
    }
    const containing = git(lane, ['merge-base', '--is-ancestor', options.branch, 'HEAD']);
    let merged = headAt;
    if (containing.status === 0) {
      say(`#${id} ${options.branch} is already contained in main at ${headAt.slice(0, 12)}; nothing to merge`);
    } else {
      const subject = gitOk(canonical, ['log', '-1', '--format=%s', options.branch]).trim();
      const merge = git(lane, ['-c', 'rerere.enabled=false', ...MERGE_DRIVERS, 'merge', '--no-ff', '-m', `merge(${options.branch}): ${subject}`, options.branch]);
      if (merge.status !== 0) {
        git(lane, ['merge', '--abort']);
        finish('refused', `merge_failed: ${String(merge.stderr || merge.stdout || '').trim().split('\n').slice(-3).join(' | ')}`);
        throw new QueueError(`merge_failed: ${options.branch} onto ${upstream.slice(0, 12)}: ${String(merge.stderr || merge.stdout || '').trim().split('\n').slice(-3).join(' | ')}; the merge was aborted and main is unchanged`, 75, 'merge_failed');
      }
      merged = resolveCommit(lane, 'HEAD');
      // The fact the push check reads (Fable 01/12): every merge the queue makes is recorded by sha, so a merge of a
      // row that never landed is recognised whatever its subject says.
      logRow(db, id, 'merged', merged);
      say(`#${id} merged ${options.branch} into main at ${merged.slice(0, 12)} (${rerun ? 'after a retest' : 'no rebase, no retest'})`);
    mark('merge');
    }
    // THE MERGE TRAIN (Fable 01/12: "10 serial landings at ~6 min is an hour; one train of <=6 is one check run").
    // The holder takes up to five more waiting rows of its own class, in queue order, merges each onto this merge (each
    // keeps its own merge commit and its own decision record), and the checks run ONCE on the result. Green: all land
    // in one push. Red: the failing names point at a suspect (trainSuspect); that rider is refused and the rest re-run;
    // a red that names the holder or no single rider sends every rider back to its place and judges the holder alone.
    // Not on a train: a row that touches the landing path or the sentinel (it rides alone), a row proven off the lease
    // (its proof is for its own tree), a deploy pin, a dry run.
    // STATIC CHECKS FIRST ON THE LEASE: a fact the tree states is learned in seconds, not after the suite.
    if (merged !== headAt && process.env.WA_LANDING_STATIC_DOOR !== 'lease-off') {
      const st = runStaticChecks(lane);
      if (st.failed.length) {
        mark('checks');
        const rollback = proveRollback(lane, dir, db, id, headAt);
        const line = st.failed.map(f => `${f.name}: ${f.tail}`).join('; ');
        finish('refused', `static_failed on the lease (${st.seconds}s, before any suite): ${line}; rolled back (${rollback.line})`, {code: 'static_failed'});
        throw new QueueError(`static_failed: ${options.branch} on ${merged.slice(0, 12)}: ${line}; nothing was pushed (${rollback.line}).`, 75, 'static_failed');
      }
    }
    const train = [];
    const holderMerge = merged;
    const holderClass = (db.prepare('SELECT class FROM queue WHERE id=?').get(id) || {}).class || 'feature';
    // PROVEN BRANCHES RIDE (golden path 12/12). Every factory branch is proven off the lease before it queues, and a
    // proven row used to be barred from holding or riding a train - so the train never fired: 1 of the last 299
    // landings came within 60 s of another, the median gap was 19.5 min, and parallel workers still landed one at a
    // time. A proof is for the branch's own tree; the train runs its checks once on the MERGED tree anyway, so a proven
    // row loses nothing by riding. WA_LANDING_TRAIN_PROVEN=0 restores the old rule.
    const provenRide = process.env.WA_LANDING_TRAIN_PROVEN !== '0';
    // THE TRAIN IS ON BY DEFAULT, AND ITS ONE SWITCH IS OFF (13/12): WA_LANDING_TRAIN=0 turns it off. A ship's check
    // judges every rider's change, so a ship holds a train with no setting at all - the lane (q-runner --lander
    // landing-queue) lands ships and needs nothing in its unit. A holder that named its own --checks would make that
    // narrowed command the only check its riders get, so it holds a train only where WA_LANDING_TRAIN=1 asks (the
    // fixtures). EVERY LANDING SAYS ITS DECISION on a `train-decision:` line - holding, alone: why, or off: why - and
    // the lane runner logs it per landing.
    const trainOff = process.env.WA_LANDING_TRAIN === '0' ? 'WA_LANDING_TRAIN=0'
      : !(options.ship || process.env.WA_LANDING_TRAIN === '1') ? 'this landing names its own --checks (a train needs the ship check, or WA_LANDING_TRAIN=1)'
      : options.offLeaseForced ? 'a forced re-entry past the holder bound is judged on its own tree'
      : merged === headAt ? 'nothing was merged'
      : '';
    const aloneWhy = trainOff ? '' : touchesTrainAlone(canonical, upstream, options.branch) ? TRAIN_ALONE_WHY
      : (!provenRide && options.ship && offLeaseProvenFor(db, options.branch, resolveCommit(canonical, options.branch))) ? 'proven off the lease and WA_LANDING_TRAIN_PROVEN=0'
      : '';
    const trainAllowed = !trainOff && !aloneWhy;
    if (trainOff) say(`#${id} train-decision: off: ${trainOff}`);
    else if (aloneWhy) say(`#${id} train-decision: alone: ${aloneWhy}`);
    if (trainAllowed) {
      await gatherRiders(db, {id, handoffAt: Number(options.trainHandoffAt), branches: String(options.trainWith || '').split(',').map(s => s.trim()).filter(b => b && b !== options.branch)});
      const skipped = [];
      const candidates = db.prepare(`SELECT id, branch FROM queue WHERE state='waiting' AND kind='landing' AND class=? AND id<>? AND alone=0 ORDER BY id LIMIT 12`).all(holderClass, id);
      for (const rider of candidates) {
        if (train.length >= TRAIN_MAX - 1) break;
        const tip = resolveCommit(canonical, rider.branch);
        if (!tip) { skipped.push(`#${rider.id} ${rider.branch}: no tip`); continue; }
        if (touchesTrainAlone(canonical, upstream, rider.branch)) { skipped.push(`#${rider.id} ${rider.branch}: ${TRAIN_ALONE_WHY}`); continue; }
        if (!provenRide && offLeaseProvenFor(db, rider.branch, tip)) { skipped.push(`#${rider.id} ${rider.branch}: proven off the lease`); continue; }
        // Taken atomically: a row its lander withdrew a moment ago is not taken.
        if (db.prepare(`UPDATE queue SET state='riding', train=? WHERE id=? AND state='waiting'`).run(id, rider.id).changes !== 1) continue;
        const subject = gitOk(canonical, ['log', '-1', '--format=%s', rider.branch]).trim();
        const m = git(lane, ['-c', 'rerere.enabled=false', ...MERGE_DRIVERS, 'merge', '--no-ff', '-m', `merge(${rider.branch}): ${subject}`, rider.branch]);
        if (m.status !== 0) {
          git(lane, ['merge', '--abort']);
          db.prepare(`UPDATE queue SET state='waiting', train=NULL WHERE id=? AND state='riding'`).run(rider.id);
          say(`#${id} train: #${rider.id} ${rider.branch} does not merge onto the train; it keeps its place`);
          skipped.push(`#${rider.id} ${rider.branch}: does not merge onto the train`);
          continue;
        }
        const sha = resolveCommit(lane, 'HEAD');
        logRow(db, rider.id, 'merged', sha);
        logRow(db, rider.id, 'riding', JSON.stringify({train: id, merge: sha}));
        train.push({id: rider.id, branch: rider.branch, tip, merge: sha});
      }
      if (train.length) {
        merged = resolveCommit(lane, 'HEAD');
        rerun = true;
        say(`#${id} train: ${train.length} more on this landing (${train.map(t => `#${t.id} ${t.branch}`).join(', ')}); the checks run once on ${merged.slice(0, 12)}`);
        logRow(db, id, 'train', JSON.stringify({riders: train.map(t => ({id: t.id, branch: t.branch, merge: t.merge}))}));
        say(`#${id} train-decision: holding ${train.map(t => `#${t.id} ${t.branch}`).join(', ')}${skipped.length ? `; not riding: ${skipped.join('; ')}` : ''}`);
      } else {
        say(`#${id} train-decision: alone: ${skipped.length ? `no waiting ${holderClass} landing could ride (${skipped.join('; ')})` : `no other ${holderClass} landing was waiting`}`);
      }
      mark('train');
    }
    // A required retest runs on the MERGED tree, because that is the tree the landing pushes and the
    // only tree whose result means anything here. It runs before the push, so a failure rolls the
    // merge back to exactly the base the landing started from and nothing is published. It is judged
    // against main's known-failures baseline (see ensureBaseline above), not against zero.
    let candidateRun = null;
    if (rerun) {
      const boundS = checksBoundSeconds(db);
      const failedFile = path.join(dir, `ship-failed-${id}.tsv`);
      const phasesFile = path.join(dir, `ship-phases-${id}.json`);
      // PROVEN OFF THE LEASE (offLeaseProof): the diff a retest selects from is the tree this branch was proven on,
      // so a whole-suite branch whose base moved pays only for what moved.
      const proven = options.ship ? offLeaseProvenFor(db, options.branch, resolveCommit(canonical, options.branch)) : null;
      const shipEnv = {WA_SHIP_FAILED: failedFile, ...(options.ship ? {WA_SHIP_PHASES: phasesFile, ...(proven && !train.length ? {WA_SHIP_DIFF_BASE: proven} : {})} : {})};
      fs.rmSync(failedFile, {force: true});
      say(`#${id} retest required; running ${options.checks} on the merged tree ${merged.slice(0, 12)} (bound ${boundS}s${proven ? `; the diff is from ${proven.slice(0, 12)}, where this branch was proven off the lease` : ''})`);
      const started = Date.now();
      // NO PROGRESS HAS ONE OWNER (Fable 01/12: #297 was stopped at 2x900 s under load 23 while it still printed rows):
      // the checks run under scripts/no-progress-watchdog.sh - no output, no CPU in the tree and no lock wait for
      // WA_STALL_S stops them, and that STALLED is an overrun, never a verdict. Past the bound under load the queue no
      // longer stops a holder for elapsed time; below OVERRUN_LOAD the bound is still an overrun, as before.
      // The watchdog beside this code (a re-executed lander runs from a snapshot of main's queue code), else the
      // checkout's; a tree with neither (an old fixture) runs the checks bare, under the bound alone.
      const watchdog = [path.join(SELF_ROOT, 'scripts', 'no-progress-watchdog.sh'), path.join(canonical, 'scripts', 'no-progress-watchdog.sh')].find(p => fs.existsSync(p));
      const sq = s => `'${String(s).replace(/'/g, `'\\''`)}'`;
      let captured = await captureCommand({
        cwd: lane, command: watchdog ? `bash ${sq(watchdog)} --name checks -- bash -c ${sq(options.checks)}` : options.checks, env: checksEnvironment(lane, shipEnv),
        log: path.join(dir, `checks-${merged.slice(0, 12)}.log`), timeoutMs: boundS * 1000,
        // THE BOUND MUST NOT MEASURE LOAD (law 7, Fable 01/12): past the bound with load1 at or above OVERRUN_LOAD the
        // run goes on, one bound at a time, and the row says it was slow under load; below it, it is an overrun.
        extend: () => load1() >= OVERRUN_LOAD ? boundS * 1000 : 0,
      });
      if (!captured.overrun && /^STALLED checks: /m.test(captured.output || '')) captured = {...captured, overrun: true, stalled: true};
      if (captured.extended) {
        say(`#${id} slow under load ${captured.extended.load.toFixed(1)}: past the ${boundS}s bound ${captured.extended.times} time(s); it went on while it made progress`);
        logRow(db, id, 'slow-under-load', JSON.stringify({load1: captured.extended.load, bound: boundS, extended: captured.extended.times}));
      }
      // The ship's own phases, in the queue's phases row (law 1: a record, not a parsed line).
      try { const sp = JSON.parse(fs.readFileSync(phasesFile, 'utf8')); for (const [k, v] of Object.entries(sp)) phases[`ship_${k}`] = Number(v) || 0; fs.rmSync(phasesFile, {force: true}); } catch {}
      if (captured.overrun) {
        mark('checks');
        const rollback = proveRollback(lane, dir, db, id, headAt);
        finish('refused', captured.stalled ? `checks_overrun: the checks made no progress (STALLED: no output, no CPU, no lock wait for WA_STALL_S) on ${merged.slice(0, 12)} and were stopped; rolled back to ${headAt.slice(0, 12)} (${rollback.line}); evidence ${captured.log}` : `checks_overrun: the checks passed their bound of ${boundS}s (2x the median checks phase, cap 900 s) on ${merged.slice(0, 12)} and were stopped; rolled back to ${headAt.slice(0, 12)} (${rollback.line}); evidence ${captured.log}`);
        throw new QueueError(`checks_overrun: ${options.checks} ran past its bound of ${boundS}s on ${merged.slice(0, 12)} and was stopped. Not a verdict on ${options.branch}: the merge was rolled back to ${headAt.slice(0, 12)} (${rollback.line}), nothing was pushed, and the next row is granted. The log so far is ${captured.log}.`, 75, 'checks_overrun');
      }
      let took = Math.round((Date.now() - started) / 1000);
      let judged = judgedRun(captured, 'merged tree');
      // A green candidate needs no baseline at all: there is nothing to compare. Only a red one has to
      // be read against what main already fails, and only then is the baseline measured (if nobody has
      // recorded one for main's check inputs).
      // A SHIP's check already compared its failures with main, by name, on main's own tree: its exit is the
      // verdict, and no baseline keyed by command text is needed (that key made #176-#178 abandon with
      // baseline_unavailable on a narrowed command nobody had measured on main).
      let baseline = judged.run.ok || options.ship ? null : await ensureBaseline({id, canonical, upstream, command: options.checks, dir, db, say});
      let outcome = judged.run.ok ? {verdict: 'pass', why: 'the checks passed'}
        : options.ship ? shipOutcome(captured, judged.run) : judgeRun({baseline, run: judged.run});
      if (outcome.verdict === 'environment') {
        // Never a verdict on the code: one serial retry on the same tree (WA_FAST_JOBS=1, which
        // scripts/fast.sh honours), and only then a named "could not run".
        say(`#${id} the failures are the machine, not the tree (${outcome.why}); retrying ${options.checks} once, serially`);
        const retryStarted = Date.now();
        captured = await captureCommand({
          cwd: lane, command: options.checks, env: checksEnvironment(lane, {WA_FAST_JOBS: '1', WA_FAST_SERIAL: '1'}),
          log: path.join(dir, `checks-${merged.slice(0, 12)}-retry.log`),
        });
        took = Math.round((Date.now() - retryStarted) / 1000);
        judged = judgedRun(captured, 'merged tree, serial retry');
        outcome = judged.run.ok ? {verdict: 'pass', why: 'the serial retry passed'}
          : options.ship ? shipOutcome(captured, judged.run) : judgeRun({baseline, run: judged.run});
      }
      candidateRun = judged.run;
      if (outcome.verdict === 'worse' && !options.ship) {
        // "A name main does not fail" is not the branch's fault by itself on a machine whose failures
        // move between runs: re-check the new names on main's own tree, and charge only what
        // reproduces on the merged tree and passes on main.
        const recheck = await recheckNewFailures({id, canonical, lane, merged, upstream, baseDigest: treeDigest(canonical, upstream).retest,
          command: options.checks, baseline, names: outcome.new_failures || [], dir, db, say});
        // One name once: a crate's FAIL line can be both a strict section's and outside the Lua recheck (29/11:
        // 'rust wa-capabilities, rust wa-capabilities').
        const charged = [...new Set([...(outcome.strict || []).filter(name => (outcome.new_failures || []).includes(name)),
          ...recheck.reproduced, ...recheck.outside_lua])];
        if (charged.length === 0) {
          outcome = {...outcome, verdict: 'pass', charged: [],
            why: `only failures this machine also fails on main right now (${[...recheck.unstable, ...recheck.transient].join(', ')})`};
          db.prepare('UPDATE queue SET reason=? WHERE id=?').run(`recheck: ${recheck.unstable.length} unstable on main, ${recheck.transient.length} transient`, id);
          logRow(db, id, 'recheck', `${recheck.unstable.length} new name(s) fail on main too (unstable on this machine): ${recheck.unstable.join(', ') || 'none'}; ${recheck.transient.length} did not reproduce on the merged tree: ${recheck.transient.join(', ') || 'none'}`);
        } else {
          outcome = {...outcome, verdict: 'worse', new_failures: charged,
            // Only Lua rows are re-run on main; the others are judged against the recorded baseline, and the line
            // says which is which instead of claiming a recheck that did not happen.
            why: `${charged.length} new failing check(s) on the merged tree: `
              + [recheck.reproduced.length ? `${recheck.reproduced.join(', ')} (pass on main twice and fail on the merged tree)` : '',
                charged.filter(name => !recheck.reproduced.includes(name)).length
                  ? `${charged.filter(name => !recheck.reproduced.includes(name)).join(', ')} (main's baseline passes them)` : '']
                .filter(Boolean).join('; ')};
          judged = {...judged, run: {...judged.run, failures: judged.run.failures.filter(failure => charged.includes(failure.name))}};
        }
      }
      // A RED TRAIN IS SPLIT BY REACH, NOT BY TURNS: the names that failed point at the member whose change they read.
      // THE TRAIN NEVER REFUSES A RIDER (Fable 01/12): reach is evidence for EJECTING, not a verdict - a flaky name, or a
      // red that the holder and a rider make together, would convict the wrong row. The suspect goes back to 'waiting'
      // marked alone (never on a train again) and its own lone landing is the only run that can refuse it.
      let ejected = null;
      while (outcome.verdict !== 'pass' && outcome.verdict !== 'environment' && train.length) {
        const names = readShipFailed(failedFile);
        const suspect = trainSuspect(canonical, upstream, [{id, branch: options.branch}, ...train], names);
        let keep = [];
        // Still red on the SAME names without the ejected row: the ejection was wrong - say so, judge the holder alone.
        const sameAgain = ejected && names.some(n => ejected.names.includes(n.name));
        if (sameAgain) logRow(db, ejected.id, 'ejection-wrong', JSON.stringify({train: id, names: names.map(n => n.name)}));
        if (suspect && suspect.id !== id && !ejected) {
          const fact = {train: id, names: names.map(n => n.name), why: suspect.why};
          db.prepare("UPDATE queue SET state='waiting', train=NULL, alone=1 WHERE id=? AND state='riding'").run(suspect.id);
          logRow(db, suspect.id, 'ejected', JSON.stringify(fact));
          say(`#${id} train red: ${fact.names.join(', ')} read what ${suspect.branch} changed (${suspect.why}); #${suspect.id} is EJECTED - back to its place, judged alone at its turn - and the rest run again`);
          ejected = {id: suspect.id, names: fact.names};
          keep = train.filter(t => t.id !== suspect.id);
        } else {
          for (const t of train) db.prepare("UPDATE queue SET state='waiting', train=NULL WHERE id=? AND state='riding'").run(t.id);
          say(`#${id} train red: ${names.length ? names.map(n => n.name).join(', ') : 'no failing name recorded'} ${suspect ? `reads what this row (${options.branch}) changed` : 'points at no single rider'}; every rider goes back to its place and this row is judged alone`);
        }
        git(lane, ['reset', '-q', '--hard', holderMerge]);
        train.length = 0;
        for (const t of keep) {
          const subject = gitOk(canonical, ['log', '-1', '--format=%s', t.branch]).trim();
          const m = git(lane, ['-c', 'rerere.enabled=false', ...MERGE_DRIVERS, 'merge', '--no-ff', '-m', `merge(${t.branch}): ${subject}`, t.branch]);
          if (m.status !== 0) { git(lane, ['merge', '--abort']); db.prepare("UPDATE queue SET state='waiting', train=NULL WHERE id=? AND state='riding'").run(t.id); continue; }
          const sha = resolveCommit(lane, 'HEAD');
          logRow(db, t.id, 'merged', sha);
          train.push({...t, merge: sha});
        }
        merged = resolveCommit(lane, 'HEAD');
        fs.rmSync(failedFile, {force: true});
        say(`#${id} train: running ${options.checks} again on ${merged.slice(0, 12)} (${train.length} rider(s))`);
        captured = await captureCommand({cwd: lane, command: options.checks, env: checksEnvironment(lane, shipEnv),
          log: path.join(dir, `checks-${merged.slice(0, 12)}.log`), timeoutMs: boundS * 1000});
        if (captured.overrun) {
          mark('checks');
          const rollback = proveRollback(lane, dir, db, id, headAt);
          finish('refused', `checks_overrun: the train re-run passed its bound of ${boundS}s on ${merged.slice(0, 12)}; rolled back to ${headAt.slice(0, 12)} (${rollback.line})`);
          throw new QueueError(`checks_overrun: the train re-run passed its bound of ${boundS}s on ${merged.slice(0, 12)}; nothing was pushed (${rollback.line}).`, 75, 'checks_overrun');
        }
        judged = judgedRun(captured, 'train re-run');
        // The run that measures the tree that will be pushed is the LAST one: the new main's baseline must not carry
        // an ejected row's failure (it would excuse that row's own lone run).
        candidateRun = judged.run;
        if (!judged.run.ok && !options.ship && !baseline) baseline = await ensureBaseline({id, canonical, upstream, command: options.checks, dir, db, say});
        outcome = judged.run.ok ? {verdict: 'pass', why: 'the checks passed on the re-run train'}
          : options.ship ? shipOutcome(captured, judged.run) : judgeRun({baseline, run: judged.run});
      }
      fs.rmSync(failedFile, {force: true});
      if (outcome.verdict !== 'pass') {
        mark('checks');
        const rollback = proveRollback(lane, dir, db, id, headAt);
        const detail = describeRun(judged.run);
        if (outcome.verdict === 'environment') {
          finish('refused', `environment_blocked: the checks could not run on ${merged.slice(0, 12)} (unchanged after a serial retry): ${outcome.why}; rolled back to ${headAt.slice(0, 12)} (${rollback.line})`);
          throw new QueueError(`environment_blocked: ${outcome.why}.\n${detail}\n`
            + `  This is the machine (fork/spawn limits), not a verdict on ${options.branch}: the merge was rolled back to ${headAt.slice(0, 12)} (${rollback.line}) and nothing was pushed. Retry the landing; no code change is needed. The check log is ${judged.log}.`,
          75, 'environment_blocked');
        }
        finish('refused', `checks_failed: ${outcome.verdict} on ${merged.slice(0, 12)}: ${outcome.why}; rolled back to ${headAt.slice(0, 12)} (${rollback.line})`);
        throw new QueueError(`checks_failed: ${outcome.why}` + (outcome.baseline_environment && outcome.baseline_environment.length ? ` (main's own environment-only failures: ${outcome.baseline_environment.join(', ')})` : '') + `.\n${detail}\n`
          + `  ${options.branch} is WORSE than main's baseline for check inputs ${treeDigest(canonical, upstream).retest.slice(0, 12)}: a failing name main does not fail, or a stricter section it passes. The merge was rolled back to ${headAt.slice(0, 12)} (${rollback.line}) and nothing was pushed. The check log is ${judged.log}.`,
        75, 'checks_failed');
      }
      say(`#${id} checks passed in ${took}s on ${merged.slice(0, 12)}: ${outcome.why}`);
    mark('checks');
      if (train.length) digest = treeDigest(canonical, merged);
      recordProof(db, {digest: digest.retest, tree: train.length ? merged : tree, by: owner.id, command: options.checks, log: `merged ${merged}; ${outcome.why}`});
    }
    // 4. The deploy gate: the preconditions a deploy of this tree would refuse, decided HERE, on the
    //    merged tree, before the push. A landing is the moment a commit becomes installable, and a
    //    commit no deploy can install is not a landing - it is a second landing, minutes later, on the
    //    node that discovered it (2026-11-11: a stale `rust/wa-sentinel/Cargo.lock`). See
    //    scripts/lib/deploy-gate.mjs for which deploy refusals each check covers, and for the two it
    //    honestly does not (a machine without cargo or a sha256 tool prints a named skip, never a pass).
    //
    //    It runs after the retest (a tree whose checks fail is refused before its deployability is
    //    asked about) and before `--no-push`, because "would this tree install" is worth knowing even
    //    for a local merge.
    let gate = null;
    if (merged === headAt) {
      say(`#${id} deploy gate skipped: main did not move (${merged.slice(0, 12)} is already origin/main)`);
    } else {
      gate = deployGate({root: lane, commit: merged, dir, say: line => say(`#${id} ${line}`)});
      for (const check of gate.checks) {
        say(`#${id} deploy gate ${check.state === 'ok' ? 'ok' : check.state.toUpperCase()}: ${check.name} - ${check.detail}`);
      }
      if (!gate.ok) {
        const rollback = proveRollback(lane, dir, db, id, headAt);
        finish('refused', `undeployable: ${gate.why}; rolled back to ${headAt.slice(0, 12)} (${rollback.line})`);
        throw new QueueError(`undeployable: a deploy of this tree cannot work, and a landing is what makes a commit installable.\n${gate.why}\n`
          + `  These are the deploy's own preconditions (scripts/lib/deploy-gate.mjs): ${gate.checks.map(check => `${check.name}=${check.state}`).join(', ')}.\n`
          + `  The merge was rolled back to ${headAt.slice(0, 12)} (${rollback.line}) and nothing was pushed. Fix it in ${options.branch} and land again.`,
        75, 'undeployable');
      }
      logRow(db, id, 'deploy-gate', gate.line);
    }
    mark('deploy_gate');
    if (options.noPush) {
      finish('abandoned', `no-push: merged ${merged.slice(0, 12)} locally, not pushed`);
      return {id, granted: true, merged, pushed: false, gate};
    }
    heartbeat(db, id, lease);
    // THE PUSH ADVANCES MAIN BY THIS LANDING ONLY (Fable 01/12): its first-parent line from origin/main is its own merge
    // (or nothing, when the branch was already contained) - never a merge some other landing left in the tree - and
    // origin/main is still the base this landing merged onto.
    const remoteNow = gitOk(canonical, ['ls-remote', 'origin', 'refs/heads/main']).trim().split(/\s+/)[0];
    // AN EMPTY ANSWER IS THE REMOTE, NOT A MOVED MAIN (land-free; #206, a GitHub outage: `git ls-remote` silent 20 s). It
    // was read as "origin/main moved to  while this landing held the lease" - an empty sha - and rejected `other`, for
    // good. It is named for what it is, so the lane re-queues the same sha (lib/lane-lease.mjs rejectionClass).
    if (!remoteNow) {
      const rollback = proveRollback(lane, dir, db, id, headAt);
      finish('refused', `remote_unreachable: git ls-remote origin answered nothing; rolled back to ${headAt.slice(0, 12)} (${rollback.line})`);
      throw new QueueError(`remote_unreachable: git ls-remote origin answered nothing before the push. Nothing was pushed; the merge was rolled back (${rollback.line}).`, 75, 'remote_unreachable');
    }
    const line = gitOk(canonical, ['rev-list', '--first-parent', `${upstream}..${merged}`]).trim().split('\n').filter(Boolean);
    // A train's first-parent line is exactly its own merges: the holder's, then each rider's.
    const ours = new Set([holderMerge, ...train.map(t => t.merge)].filter(sha => sha !== headAt));
    const ownOnly = merged === upstream ? line.length === 0 : (line.length === ours.size && line.every(sha => ours.has(sha)));
    // ...and no OTHER landing's merge rides along on the branch side: a branch cut from the canonical main while a
    // landing held it carries that landing's unvetted merge (measured in the test of this rule). A worker's own merge
    // of origin/main is not a landing merge: it carries no landing, whatever its subject says, and rides along fine.
    // ONE SIGNAL, THE FACT (Fable 02/12): a commit in the range that the queue's OWN log recorded as the merge of
    // ANOTHER row whose landing did not land. Never the subject - `merge(<branch>): ` is a form anyone can write, and
    // wa's own merge of origin/main writes it (measured 02/12 16:35Z: stack-2b's own merge 2c5092aa5 carried that
    // subject and every landing of that branch was refused push_range_foreign; it landed by hand after a rewrite on a
    // copy). The queue's log cannot be written by a branch, so it is the only witness of a merge whose landing did not
    // land. A branch's own merge of origin/main is never in that log, so it is never read as one.
    // ...and the fact is read with a LEFT JOIN (Fable 02/12, 16:45:39Z): the record is the log's, so it outlives the row
    // it names. A recorded merge whose queue row was pruned or removed by hand is still the merge of a row whose landing
    // did not land - a missing row is not a landing, and it is the case where nobody would ever undo the record.
    const inRange = gitOk(canonical, ['log', '--format=%H %s', `${upstream}..${merged}`]).trim().split('\n').filter(Boolean)
      .map(entry => { const [sha, ...rest] = entry.split(' '); return {sha, subject: rest.join(' ')}; });
    const unlanded = sha => db.prepare("SELECT log.queue_id AS id, queue.state AS state FROM log LEFT JOIN queue ON queue.id = log.queue_id WHERE log.action='merged' AND log.detail=? AND log.queue_id<>? AND (queue.state IS NULL OR queue.state<>'landed') LIMIT 1").get(sha, id);
    const foreign = inRange.filter(commit => !ours.has(commit.sha) && commit.sha !== merged).flatMap(commit => {
      const fact = unlanded(commit.sha);
      return fact ? [`${commit.sha} (the queue's merge for #${fact.id}, ${fact.state ? `which ended ${fact.state}` : 'whose row is gone'}) ${commit.subject}`] : [];
    });
    if (remoteNow !== upstream || !ownOnly || foreign.length) {
      const why = remoteNow !== upstream
        ? `origin/main moved to ${String(remoteNow).slice(0, 12)} while this landing held the lease (its base is ${upstream.slice(0, 12)})`
        : !ownOnly ? `the pushed range ${upstream.slice(0, 12)}..${merged.slice(0, 12)} has ${line.length} first-parent commit(s), not only this landing's merge`
        : `the pushed range carries ${foreign.length} other landing merge(s) that origin/main does not have: ${foreign.map(entry => entry.slice(0, 12) + entry.slice(40, 140)).join('; ')} - ${options.branch} was cut from a canonical main a landing was holding; rebuild it from origin/main`;
      const rollback = proveRollback(lane, dir, db, id, headAt);
      finish('refused', `push_range_foreign: ${why}; rolled back to ${headAt.slice(0, 12)} (${rollback.line})`);
      throw new QueueError(`push_range_foreign: ${why}. Nothing was pushed; the merge was rolled back (${rollback.line}).`, 75, 'push_range_foreign');
    }
    // The decision, recorded before the effect: recovery finishes a dead holder's push only when this row exists.
    // Each rider has its own record of the same decision.
    logRow(db, id, 'push-decided', merged);
    for (const t of train) logRow(db, t.id, 'push-decided', merged);
    // THE PUSH IS THE LANE'S, BY AN EXPLICIT REFSPEC: the lane holds the merged tree; main is the one ref it advances.
    const push = git(lane, ['push', 'origin', `${merged}:refs/heads/main`]);
    if (push.status !== 0) {
      finish('refused', `push_failed: ${String(push.stderr || '').trim().split('\n').slice(-3).join(' | ')}`);
      throw new QueueError(`push_failed: ${String(push.stderr || '').trim().split('\n').slice(-3).join(' | ')}; the merge is local only (main is unchanged on origin)`, 75, 'push_failed');
    }
    const readback = gitOk(canonical, ['ls-remote', 'origin', 'refs/heads/main']).trim().split(/\s+/)[0];
    if (readback !== merged) {
      finish('refused', `readback_mismatch: pushed ${merged.slice(0, 12)} and origin/main is ${readback.slice(0, 12)}`);
      throw new QueueError(`readback_mismatch: pushed ${merged.slice(0, 12)} but origin/main reads ${readback.slice(0, 12)}`, 76, 'readback_mismatch');
    }
    pushed = true;
    // THE OPERATOR'S CHECKOUT IS CATCH-UP, NOT THE LANDING (EVOLUTION-PLAN section 4): the lane landed and pushed, and
    // the canonical checkout is fast-forwarded to it only when it is clean and on main - a move that publishes nothing
    // and merges nothing. A tree a session is using is named, never moved.
    {
      const canonicalRef = gitOk(canonical, ['symbolic-ref', '--short', '-q', 'HEAD']).trim();
      const canonicalDirtNow = canonicalDirt(canonical);
      const canonicalHead = resolveCommit(canonical, 'HEAD');
      if (canonicalHead === merged) {
        // already there (a landing that did not move main, or a lander that ran on the canonical tree)
      } else if (canonicalRef !== 'main' || canonicalDirtNow.dirty) {
        say(`#${id} canonical ${canonical} left at ${String(canonicalHead).slice(0, 12)} (${canonicalRef === 'main' ? `${canonicalDirtNow.count} uncommitted change(s)` : `HEAD on '${canonicalRef || 'detached'}'`}): the landing was the lane's; origin/main is ${merged.slice(0, 12)}`);
      } else {
        const catchUp = git(canonical, ['merge', '--ff-only', merged]);
        say(catchUp.status === 0
          ? `#${id} canonical ${canonical} fast-forwarded to ${merged.slice(0, 12)} (clean and on main; the landing itself was the lane's)`
          : `#${id} canonical ${canonical} was NOT fast-forwarded (${String(catchUp.stderr || catchUp.stdout || '').trim().split('\n').slice(-1)[0]}); origin/main is ${merged.slice(0, 12)}`);
      }
    }
    for (const t of train) {
      const why = `${t.branch} landed at ${merged.slice(0, 12)} on train #${id} (its merge ${t.merge.slice(0, 12)})`;
      db.prepare("UPDATE queue SET state='landed', reason=?, ended_at=? WHERE id=? AND state='riding'").run(why, now(), t.id);
      logRow(db, t.id, 'landed', why);
    }
    say(`#${id} pushed main ${headAt.slice(0, 12)}..${merged.slice(0, 12)}; readback origin refs/heads/main = ${readback.slice(0, 12)}`);
    mark('push');
    // The merged tree was just measured by a full run of the check command, and main is now exactly
    // that tree, so that measurement IS the known-failures baseline of the new main - recorded here so
    // the next landing on it pays no pristine run at all. Recorded after the readback, so nothing is
    // recorded for a commit that did not land.
    if (candidateRun) {
      const landedDigest = treeDigest(canonical, merged).retest;
      const record = baselineRecord({run: candidateRun, command: checkCommandKey(options.checks), commit: merged, digest: landedDigest, host: hostName(), source: 'candidate'});
      recordBaseline(db, {digest: landedDigest, command: options.checks, commit: merged, record, by: owner.id});
      say(`#${id} baseline recorded for the new main: ${record.names.length} known failure(s) at check inputs ${landedDigest.slice(0, 12)}; the next landing on it needs no pristine run`);
    }
    // A landing makes a commit installable, so it publishes the prebuilt binary for it. This runs
    // AFTER the push and the readback, so nothing here can make main's content depend on a build; a
    // failure is recorded, never rolled back into a refusal of a landing that already happened.
    // A SHIP PUBLISHES NOTHING (Fable 30/11, after #184-#191: every per-landing publish failed on signing, and the
    // ship queue's environment runs branch code and branch tests, so it must hold nothing worth stealing - no vault
    // URL, no signing access). Ship = merge, the checks its diff reaches, push. The binaries are the RELEASE lane's:
    // scripts/factory-artifact.sh builds and signs the newest commit factory health proved green, in its own
    // environment. (History: the publish ran inside the lease until #187, then beside the train until this commit.)
    finish('landed', `${options.branch} landed at ${merged.slice(0, 12)} in ${now() - acquired.row.created_at}s (${rerun ? 'retested' : 'no retest'}; upstream ${delta.retest.why})`,
      {result: JSON.stringify({merged, upstream, rerun, delta: delta.counts})});
    startHealth({canonical, say: line => say(`#${id} ${line}`)});
    for (const landed of [options.branch, ...train.map(t => t.branch)]) {
      startMissionEnd({canonical, branch: landed, say: line => say(`#${id} ${line}`)});
    }
    return {id, granted: true, merged, pushed: true, rerun};
  } catch (error) {
    // An error that is not already a terminal state leaves the claim abandoned, never silently held.
    const row = db.prepare('SELECT state FROM queue WHERE id=?').get(id);
    if (row && row.state === 'granted') {
      // A merge that was not pushed is not a landing: the canonical tree goes back to where this landing
      // started, and the merge stays reachable on a ref (nothing anybody saw is destroyed).
      let rollback = '';
      const head = resolveCommit(lane || canonical, 'HEAD');
      if (!pushed && startedAt && head && head !== startedAt) {
        const keep = `refs/wa/abandoned/${head.slice(0, 12)}`;
        const kept = git(canonical, ['update-ref', keep, head]).status === 0;
        const proof = proveRollback(lane || canonical, dir, db, id, startedAt);
        rollback = `; rolled back to ${startedAt.slice(0, 12)} (${proof.line}${kept ? `, merge kept on ${keep}` : ''})`;
      }
      finish('abandoned', `error: ${error.code || 'failed'}: ${String(error.message).split('\n')[0]}${rollback}`);
    }
    throw error;
  }
}

// ---- the lane tree: one fixed worktree a landing owns -----------------------------------------------------------
//
// EVOLUTION-PLAN section 4, and the failure it names: a proof used to run in the node's own canonical checkout (on this
// node /home/victor/wasm-agent/checkout), and it died with "the tree moved under the run" whenever a session or the
// operator moved that tree. The lane fixes that with ONE worktree at a fixed path under the repository's common git dir
// - inside the repository, never the operator's checkout - that no session owns and nobody moves, and that every
// landing resets to the base it merges onto before it merges. <git common dir>/wa-factory/lane-tree; a caller may name
// another path with WA_LANDING_LANE_TREE (the lane row does, to judge its own lane).
//
// It is CREATED DETACHED AND READ BACK (law 4, Fable 01/12): HEAD is the base and the tree is clean, or the landing
// refuses with lane_not_pinned rather than merging into a tree that cannot say what it is. Nothing in this function
// touches the canonical checkout except to read its worktree list and its object store.
function laneTree(canonical, base, {db = null, say = () => {}} = {}) {
  const lane = path.resolve(process.env.WA_LANDING_LANE_TREE || path.join(gitCommonDir(canonical), 'wa-factory', 'lane-tree'));
  const listed = () => gitOk(canonical, ['worktree', 'list', '--porcelain']).split(/\n\n+/)
    .map(block => (block.split('\n').find(line => line.startsWith('worktree ')) || '').slice('worktree '.length).trim())
    .filter(Boolean);
  const registered = listed().includes(lane) && git(lane, ['rev-parse', '--git-dir']).status === 0;
  if (!registered) {
    fs.rmSync(lane, {recursive: true, force: true});
    git(canonical, ['worktree', 'prune']);
    const add = git(canonical, ['worktree', 'add', '--detach', '-q', lane, base]);
    if (add.status !== 0) {
      throw new QueueError(`lane_unavailable: cannot create the lane worktree ${lane} at ${base.slice(0, 12)}: ${String(add.stderr || add.stdout || '').trim().split('\n').slice(-2).join(' | ')}; nothing was merged`, 76, 'lane_unavailable');
    }
    say(`the lane tree ${lane} was created at ${base.slice(0, 12)} (one fixed tree, no session owns it)`);
  } else if (db) {
    // WHAT A DEAD LANDER LEFT IN IT, decided by the queue's own recovery rule (recoverUnpushed): a merge whose row
    // recorded the push decision is pushed and read back; anything else is kept on a rescue ref and put back. A refusal
    // here never blocks the queue - the lane is nobody's tree, so its residue is named and kept, never held.
    const residue = resolveCommit(lane, 'HEAD');
    if (residue && residue !== resolveCommit(canonical, 'origin/main')) {
      const recovered = recoverUnpushed({canonical: lane, db, apply: true, say});
      say(`the lane held ${residue.slice(0, 12)} from an earlier landing: ${recovered.action}${recovered.reason ? ` - ${recovered.reason}` : ''}`);
      if (recovered.action === 'refused' || recovered.action === 'none' || recovered.action === 'would_roll_back') {
        const keep = `refs/wa/lane/${residue.slice(0, 12)}`;
        if (git(lane, ['update-ref', keep, residue]).status === 0) say(`the lane's ${residue.slice(0, 12)} is kept on ${keep}`);
      }
    }
  }
  // PINNED BEFORE IT IS TRUSTED: detached at exactly the base, nothing uncommitted, read back.
  git(lane, ['merge', '--abort']);
  git(lane, ['reset', '-q', '--hard', base]);
  git(lane, ['clean', '-qfd']);
  const head = resolveCommit(lane, 'HEAD');
  const dirt = canonicalDirt(lane);
  if (head !== base || dirt.dirty) {
    throw new QueueError(`lane_not_pinned: the lane tree ${lane} is at ${String(head).slice(0, 12)}${dirt.dirty ? ` with ${dirt.count} uncommitted change(s)` : ''}, not at ${base.slice(0, 12)} clean; nothing was merged`, 76, 'lane_not_pinned');
  }
  return lane;
}

// A REFUSAL PROVES ITS ROLLBACK (Fable 01/12). "rolled back to <base>" was a sentence: the reset's status went only into
// the thrown text, and nothing checked HEAD afterwards. Now the reset is followed by the fact - HEAD is the base and the
// tree is clean - and a failed proof is STUCK: a stuck.json beside the queue, a log row, a loud line, and no grant to
// anyone until a person puts the tree back and removes the file.
function proveRollback(canonical, dir, db, id, to) {
  const reset = git(canonical, ['reset', '--hard', to]);
  const head = resolveCommit(canonical, 'HEAD');
  const dirt = canonicalDirt(canonical);
  if (reset.status === 0 && head === to && !dirt.dirty) return {ok: true, line: `HEAD == ${to.slice(0, 12)}, proven`};
  const why = `rollback_unproven: #${id} reset to ${to.slice(0, 12)} ${reset.status === 0 ? 'ran' : 'FAILED'} and HEAD is ${head ? head.slice(0, 12) : 'unreadable'}${dirt.dirty ? ` with ${dirt.count} uncommitted change(s)` : ''}`;
  fs.writeFileSync(stuckFile(dir), `${JSON.stringify({at: now(), id, to, head, why})}\n`);
  logRow(db, id, 'stuck', why);
  say(`STUCK: ${why}. The queue grants nothing until a person puts ${canonical} at ${to.slice(0, 12)} and removes ${stuckFile(dir)}`);
  return {ok: false, line: `${why} - queue STUCK`};
}
const stuckFile = dir => path.join(dir, 'stuck.json');

// ---- preflight ----------------------------------------------------------------------------------
//
// THE PREFLIGHT LANE: run a branch's checks on its own tree, without the landing lease, and record what
// they proved for the landing that will reuse it.
//
// WHY IT EXISTS. `land` runs the checks on the MERGED tree inside the canonical checkout, under the
// one landing lease. That is correct and it is also why a session that wants to know whether its branch
// is good has had two bad options: wait for the lease (a queue of landings behind it) or run the suite
// by hand and have nobody be able to point at the result. Measured 2026-11-11: three sessions ran the
// fast path in their own worktrees while one landed, the lander's retest hit `cannot fork` and was
// refused `environment_blocked`, and two of the three results were thrown away because there was no
// record to attach them to.
//
// WHAT IT IS. The same check command, on the branch's OWN worktree, at the branch's OWN tip, admitted by
// the gate lane (scripts/gate-lane.mjs) so N preflights and a landing do not contend for the cores, and
// on success `recordProof` for the tree's retest digest - the same evidence table `record` writes, so
// `land --branch <name>` finds it and skips the retest it would otherwise have to run.
//
// WHAT IT IS NOT. It does not take the landing lease, touch the canonical checkout, merge anything or
// push anything: it cannot block a lander, and it cannot publish. `queue` rows are untouched (the one
// proof row IS the record). A red run records nothing and exits 1 - the check's own result, never a
// refusal.
const GATE_LANE = fileURLToPath(new URL('./gate-lane.mjs', import.meta.url));
const lastLines = (text, count = 2) => String(text || '').trim().split('\n').slice(-count).join(' | ').slice(0, 300);

// The worktree that holds this branch - the tree the preflight runs in. `git worktree list --porcelain`
// is the only answer to "where is this branch checked out": a branch that is not checked out anywhere
// can be checked by `--worktree <dir>` pointing at a clean tree already at that tip, and otherwise the
// refusal names the command that would make one.
function worktreeFor(repo, branch, expected) {
  const out = gitOk(repo, ['worktree', 'list', '--porcelain']);
  let current = null;
  const found = [];
  for (const line of out.split('\n')) {
    if (line.startsWith('worktree ')) current = {path: line.slice('worktree '.length).trim(), branch: '', head: ''};
    else if (current && line.startsWith('HEAD ')) current.head = line.slice(5).trim();
    else if (current && line.startsWith('branch ')) current.branch = line.slice('branch '.length).trim().replace(/^refs\/heads\//, '');
    else if (current && line.trim() === '') { found.push(current); current = null; }
  }
  if (current) found.push(current);
  return found.find(entry => entry.branch === branch && entry.head === expected)
    || found.find(entry => entry.head === expected)
    || null;
}

async function commandPreflight(options) {
  if (!options.branch) throw new QueueError('preflight needs --branch <name> (the branch whose tree is checked)', 75, 'usage');
  const {repo, canonical, dir, db} = open(options);
  // An owner is required for the proof (it is evidence: who ran what, on which tree), and it is the same
  // harness-session check every other command makes - but no lease is taken and no queue row is made.
  const owner = resolveOwner(options);
  const branch = options.branch.replace(/^refs\/heads\//, '').replace(/^origin\//, '');
  const tip = resolveCommit(canonical, options.branch) || resolveCommit(canonical, `origin/${branch}`);
  if (!tip) throw new QueueError(`preflight: cannot resolve ${options.branch} in ${canonical}`, 75, 'preflight_branch_unknown');
  const explicit = options.worktree ? path.resolve(options.worktree) : null;
  let worktree = explicit ? {path: explicit, head: gitOk(explicit, ['rev-parse', 'HEAD']).trim(), branch} : worktreeFor(canonical, branch, tip);
  if (!worktree) {
    throw new QueueError(`preflight_worktree_required: ${branch} (${tip.slice(0, 12)}) is not checked out in a worktree of ${canonical}, so there is no tree to run its checks on.\n`
      + `  Make one: bash ${path.join(canonical, 'scripts', 'new-worktree.sh')} ${branch.replace(/[^a-z0-9]+/gi, '-')} --canonical ${canonical}  (it creates the tree under the node's one root, docs/ONEROOT.md)\n`
      + `  Or by hand: git -C ${canonical} worktree add ${path.join(process.env.WASM_AGENT_HOME || process.env.HOME || '~', '.wasm-agent', 'worktrees', branch.replace(/[^a-z0-9]+/gi, '-'))} ${branch}\n`
      + `  Or name an existing clean tree at that tip: --worktree <dir>`, 75, 'preflight_worktree_required');
  }
  if (worktree.head !== tip) {
    throw new QueueError(`preflight_worktree_moved: ${worktree.path} is at ${String(worktree.head).slice(0, 12)} and ${branch} is at ${tip.slice(0, 12)}; a preflight records a proof for the tree it ran on, so it refuses a tree that is not the branch's tip (commit, or check out the tip first)`, 75, 'preflight_worktree_moved');
  }
  const command = options.checks || 'bash scripts/fast.sh';
  const log = path.resolve(options.log || path.join(dir, `preflight-${branch.replace(/[^a-z0-9]+/gi, '-')}-${tip.slice(0, 12)}.log`));
  fs.mkdirSync(path.dirname(log), {recursive: true});
  const quiet = options.json ? () => {} : say;
  quiet(`preflight ${branch} (${tip.slice(0, 12)}) in ${worktree.path}: ${command} - no landing lease, admitted by the gate lane`);
  const lane = options.lane === 'none' ? null : GATE_LANE;
  let status;
  let captured = '';
  const started = Date.now();
  if (lane && fs.existsSync(lane)) {
    const args = [lane, 'run', '--cwd', worktree.path, '--label', `preflight:${branch}`,
      '--log', log, '--wait-seconds', String(options.waitSeconds || 3600), '--', 'bash', '-c', command];
    const result = spawnSync(process.execPath, args, {encoding: 'utf8', windowsHide: true,
      env: {...process.env, WA_PREFLIGHT: '1'}});
    status = result.status === null ? -1 : result.status;
    captured = fs.existsSync(log) ? fs.readFileSync(log, 'utf8') : '';
    if (status === 75 || status === 76) {
      throw new QueueError(`preflight_lane_blocked: the gate lane refused a slot for this preflight (exit ${status}): ${lastLines(String(result.stderr || '')) || 'no reason printed'}.\n`
        + `  The lane serializes CPU-heavy gates on this node so a landing's retest is not starved; the slot it is waiting behind is named by \`node scripts/gate-lane.mjs status\`.\n`
        + `  To run outside the lane on purpose: --lane none (and say so in the report).`, 75, 'preflight_lane_blocked');
    }
  } else {
    if (!lane && options.lane !== 'none') quiet('preflight: the gate lane is not beside this command, so the checks run unadmitted (what --lane none does)');
    const result = spawnSync('bash', ['-c', command], {cwd: worktree.path, encoding: 'utf8', windowsHide: true,
      env: {...process.env, WA_PREFLIGHT: '1'}});
    status = result.status === null ? -1 : result.status;
    captured = `${result.stdout || ''}${result.stderr || ''}`;
    fs.writeFileSync(log, captured);
  }
  const took = Math.round((Date.now() - started) / 1000);
  const run = parseCheckLog(captured, {exitCode: status});
  // The runner's own skip count, from its summary line: a skip is not a pass, and a proof recorded
  // over one says so rather than reading as a fully covered tree.
  const skipped = Number((/fast path (?:ok|FAILED) \([^)]*?,\s*(\d+)\s+skipped/.exec(captured) || [])[1] || 0);
  const digest = treeDigest(canonical, tip);
  if (status !== 0) {
    logRow(db, 0, 'preflight', `${owner.id} ran \`${command}\` on ${branch}@${tip.slice(0, 12)} and it FAILED (exit ${status}, ${took}s); nothing recorded. Log ${log}`);
    const detail = describeRun(run);
    quiet(`preflight ${branch} FAILED in ${took}s (exit ${status}); nothing was recorded, so the landing will run its own checks.${detail ? `\n${detail}` : ''}\n  log ${log}`);
    return {id: 0, branch, tree: tip, ok: false, exit_code: status, log, seconds: took, run};
  }
  recordProof(db, {digest: digest.retest, tree: tip, by: owner.id, command, log: `preflight ${log}; exit 0 in ${took}s`});
  logRow(db, 0, 'preflight', `${owner.id} proved ${branch}@${tip.slice(0, 12)} with \`${command}\` in ${took}s (retest digest ${digest.retest.slice(0, 12)}); a landing of ${branch} on this base needs no rerun. Log ${log}`);
  const line = `preflight ${branch} (${tip.slice(0, 12)}) passed in ${took}s and recorded a proof for retest digest ${digest.retest.slice(0, 12)}: \`land --branch ${branch}\` reuses it instead of running \`${command}\` again`;
  quiet(line);
  quiet(`  log ${log}${skipped ? `; the run SKIPPED ${skipped} check(s) - a skip is not a pass` : ''}`);
  return emit({id: 0, branch, tree: tip, ok: true, exit_code: 0, log, seconds: took, digest: digest.retest,
    command, skipped, recorded: true}, options);
}

// ---- release / reconcile ------------------------------------------------------------------------
function commandRelease(options) {
  const {dir, db} = open(options);
  const row = ownedRow(db, options);
  const state = ['abandoned', 'pinned'].includes(options.result) ? options.result : 'landed';
  const reason = options.evidence || `${state} by its holder (pid ${process.pid})`;
  db.prepare('UPDATE queue SET state=?, reason=?, ended_at=? WHERE id=?').run(state, reason, now(), row.id);
  logRow(db, row.id, state, reason);
  clearHolder(dir, row.id);
  releaseLease(row.lease);
  const next = waitingRows(db)[0];
  say(`#${row.id} ${state}: ${reason}${next ? `; next is #${next.id} ${next.owner} (${next.branch}, waiting ${age(next.created_at)})` : '; nobody waiting'}`);
  return {id: row.id, state};
}

// WITHDRAW IS A VERB, NOT A HAND EDIT (factory law 9, Fable 01/12). MEASURED 01/12: #227 (a health revert) was withdrawn
// by an UPDATE on the queue's database, and that exposed a waiter that granted itself. A waiting row is ended here:
// the lane (or its own owner) names the row and the evidence, the row becomes 'withdrawn' with a log row that names the
// writer, and its lander - which re-reads its row on every pass - exits naming the state and is never granted. A row
// that holds the lease is not a waiting row: it ends by its own refusal or by reconcile, never by a withdrawal.
function commandWithdraw(options) {
  requireTheLane('withdraw', options);
  const {db} = open(options);
  if (!options.id) throw new QueueError('withdraw needs --id <n>', 75, 'usage');
  if (!options.evidence || String(options.evidence).trim().length < 8) {
    throw new QueueError('withdraw needs --evidence saying why the row is no longer wanted (it is the record of the decision)', 75, 'evidence_required');
  }
  const row = db.prepare('SELECT * FROM queue WHERE id=?').get(Number(options.id));
  if (!row) throw new QueueError(`no queue row #${options.id}`, 75, 'queue_row_missing');
  // A RIDING ROW IS THE TRAIN'S UNTIL IT RETURNS (Fable 01/12): the holder may already have decided to push it.
  if (row.state === 'riding') {
    throw new QueueError(`riding: #${row.id} is riding train #${row.train}; withdraw it after it returns (the train lands it, or puts it back in its place)`, 75, 'riding');
  }
  if (row.state !== 'waiting') {
    throw new QueueError(`not_waiting: #${row.id} is ${row.state}${row.state === 'granted' ? ' (it holds the lease: it ends by its own refusal, or by reconcile)' : `: ${row.reason || ''}`}; only a waiting row is withdrawn`, 75, 'not_waiting');
  }
  const writer = `${options.owner || process.env.WA_SESSION || 'unknown'} via landing-queue withdraw (pid ${process.pid}, ${hostName()})`;
  const reason = `withdrawn: ${String(options.evidence).trim()}`;
  const changed = db.prepare("UPDATE queue SET state='withdrawn', reason=?, ended_at=? WHERE id=? AND state='waiting'").run(reason, now(), row.id).changes;
  if (!changed) throw new QueueError(`not_waiting: #${row.id} left the waiting state while it was being withdrawn`, 75, 'not_waiting');
  logRow(db, row.id, 'withdrawn', `${reason}; by ${writer}; branch ${row.branch}, owner ${row.owner}`);
  say(`#${row.id} withdrawn (${row.branch}): ${String(options.evidence).trim()}; its lander exits without the lease`);
  return {id: row.id, state: 'withdrawn', reason};
}

// The one way a person ends a row the queue will not decide: an expired holder whose process still
// runs, or a holder whose claim is contradicted by its lease. The evidence is required and logged;
// with --force the row is ended even though its pid is alive, and the holder's own token check turns
// that into a refusal to push rather than two landers.
function commandReconcile(options) {
  // Reconcile applies a recovery to the canonical checkout (a row a dead lander left behind), so it is the lane's
  // for the same reason `land` is - and there is no dry-run form to leave open.
  requireTheLane('reconcile', options);
  const {dir, db} = open(options);
  if (!options.id) throw new QueueError('reconcile needs --id <n>', 75, 'usage');
  if (!options.evidence || String(options.evidence).trim().length < 8) {
    throw new QueueError('reconcile needs --evidence describing what you checked (it is the record of why a claim ended)', 75, 'evidence_required');
  }
  const row = db.prepare('SELECT * FROM queue WHERE id=?').get(Number(options.id));
  if (!row) throw new QueueError(`no queue row #${options.id}`, 75, 'queue_row_missing');
  if (row.state !== 'granted') throw new QueueError(`#${row.id} is already ${row.state}: ${row.reason || ''}`, 75, 'not_granted');
  const sameBoot = row.boot === bootId() && row.host === hostName();
  const alive = sameBoot && process.kill && (() => { try { process.kill(row.pid, 0); return true; } catch (error) { return error.code === 'EPERM'; } })();
  if (alive && !options.force) {
    throw new QueueError(`live_owner: #${row.id} is claimed by pid ${row.pid} (${row.owner}) and that process is alive; a live owner is never reconciled without --force, and --force is an explicit decision that its landing must not push`, 75, 'live_owner');
  }
  const reason = `reconciled${alive ? ' (--force, holder pid alive)' : ''}: ${String(options.evidence).trim()}`;
  db.prepare('UPDATE queue SET state=?, reason=?, ended_at=? WHERE id=?').run('abandoned', reason, now(), row.id);
  logRow(db, row.id, 'reconciled', `${reason}; owner ${row.owner}, branch ${row.branch}, held ${age(row.started_at)}, lease ${row.lease.slice(0, 8)}`);
  const next = waitingRows(db)[0];
  say(`#${row.id} ended by reconcile: ${reason}${next ? `; next is #${next.id} ${next.owner} (${next.branch})` : '; nobody waiting'}`);
  return {id: row.id, state: 'abandoned', reason};
}

// ---- baseline -----------------------------------------------------------------------------------
//
// The recorded known-failures baseline, read or primed by a person. `land` keeps it up to date by
// itself (a measure on a pristine tree, then the measurement of every merged tree it lands); this
// command exists for the two cases the queue cannot cover: reading what the next landing will tolerate,
// and recording a measurement that was made outside the queue (a session that ran the checks on a
// pristine checkout itself). The record is keyed by the check command, this machine and main's retest
// digest, so a log recorded for a different tree is refused rather than trusted.
async function commandBaseline(options) {
  // A BASELINE MEASURED ON DEMAND IS A LANDING'S OWN MOVE (Fable 26/11): `--measure` checks the canonical checkout out
  // to main's commit, runs the check command there and puts it back (ensureBaseline), so it writes the canonical tree
  // and belongs to the lane. `--record <log>` only records a log that already exists - it moves nothing - and stays
  // open to everyone, which is why this guard sits here and not at the verb.
  if (options.measure) requireTheLane('baseline --measure', options);
  const {repo, canonical, dir, db} = open(options);
  const command = options.command || 'bash scripts/fast.sh';
  const commit = resolveCommit(repo, options.commit || 'origin/main');
  if (!commit) throw new QueueError(`baseline: cannot resolve ${options.commit || 'origin/main'} in ${repo}`, 75, 'baseline_commit_unknown');
  const digest = treeDigest(canonical, commit).retest;
  if (options.record) {
    const log = path.resolve(options.record);
    if (!fs.existsSync(log)) throw new QueueError(`baseline --record: no such log ${log}`, 75, 'baseline_log_missing');
    const text = fs.readFileSync(log, 'utf8');
    const run = parseCheckLog(text, {exitCode: options.exitCode === undefined ? null : Number(options.exitCode)});
    if (!run.named && !run.ok) {
      throw new QueueError(`baseline --record: ${log} names no failing test and does not say the checks passed, so it cannot describe a tree. Pass --exit-code <n> for a log that ended in a bare exit code, or use scripts/fast.sh's output.`,
        75, 'baseline_log_unnamed');
    }
    const record = baselineRecord({run, command: checkCommandKey(command), commit, digest, host: hostName(), source: options.source || 'recorded'});
    recordBaseline(db, {digest, command, commit, record, by: resolveOwner(options).id});
    logRow(db, 0, 'baseline', `recorded by ${resolveOwner(options).id} from ${log} for ${commit.slice(0, 12)} (check inputs ${digest.slice(0, 12)}): ${record.names.length} known failure(s)`);
    const line = `recorded ${record.names.length} known failure(s) for ${commit.slice(0, 12)} with \`${checkCommandKey(command)}\` (check inputs ${digest.slice(0, 12)})`;
    return emit({recorded: record, digest, commit, command: checkCommandKey(command)}, options, line);
  }
  const record = baselineOf(db, {digest, command});
  if (!record && options.measure) {
    // Measured on demand, by the same code a landing uses: one run of the check command on main's own
    // commit in the CANONICAL checkout, under the queue's own rule that nobody else is moving it. This
    // is the question every improvised judge asked on 11/10 - "what does main already fail here?" - and
    // until now this command could only read a record, so a session that needed the answer had to land
    // once (or improvise its own judge) to get it.
    const holder = holderOf(db, dir);
    if (holder) {
      throw new QueueError(`baseline --measure: #${holder.id} ${holder.owner} holds the queue on ${holder.branch}, so the canonical checkout is not ours to move. Nothing was measured; retry when it is free.`,
        75, 'baseline_busy');
    }
    const dirt = canonicalDirt(canonical);
    if (dirt.dirty) {
      throw new QueueError(`baseline --measure: ${canonical} is DIRTY (${dirt.count} file(s): ${describeDirt(dirt)}), and a baseline measured over somebody's uncommitted work is not main's. Nothing was measured.`,
        75, 'baseline_dirty_canonical');
    }
    // `--json` promises that stdout is the object and nothing else, so the measurement's own narration
    // is silenced there and carried in the record instead.
    const measured = await ensureBaseline({id: 0, canonical, upstream: commit, command, dir, db, by: resolveOwner(options).id,
      say: options.json ? () => {} : line => say(line.replace(/^#0 /, ''))});
    const line = `${commit.slice(0, 12)} with \`${checkCommandKey(command)}\`: ${(measured.names || []).length} known failure(s) MEASURED now`
      + `${(measured.names || []).length ? ` (${(measured.names || []).slice(0, 6).join(', ')}${measured.names.length > 6 ? ', ...' : ''})` : ''}`
      + ` (check inputs ${digest.slice(0, 12)}, source ${measured.source || 'canonical'})`;
    if (options.json) return emit({commit, digest, command: checkCommandKey(command), baseline: measured}, options, line);
    say(line);
    for (const name of measured.names || []) say(`  known: ${name}${(measured.environment_names || []).includes(name) ? '  [environment]' : ''}`);
    return measured;
  }
  if (options.json) return emit({commit, digest, command: checkCommandKey(command), baseline: record}, options);
  if (!record) { say(`no baseline recorded for ${commit.slice(0, 12)} with \`${checkCommandKey(command)}\` (check inputs ${digest.slice(0, 12)}): the next landing that needs one will measure a pristine tree once. Pass --measure to measure it now, in the canonical checkout`); return null; }
  say(`${commit.slice(0, 12)} with \`${checkCommandKey(command)}\`: ${record.names.length} known failure(s) recorded by ${record.recorded_by} (${record.source}, check inputs ${digest.slice(0, 12)}, measured on ${String(record.commit || '').slice(0, 12)})`);
  for (const name of record.names) say(`  known: ${name}${(record.environment_names || []).includes(name) ? '  [environment]' : ''}`);
  return record;
}

// ---- history ------------------------------------------------------------------------------------
// WHO PROVED, WHO APPROVED, WHO ACTED (session-control C): the one line per branch, read from the log - never a verdict.
function commandWho(options) {
  const {db} = open(options);
  if (options.branch) {
    const branch = String(options.branch).replace(/^refs\/heads\//, '').replace(/^origin\//, '');
    const who = branchWho(db, branch);
    return emit(who || {branch, line: null}, options, who ? who.line : 'no proof or act is recorded for ' + branch);
  }
  const list = recentWho(db);
  return emit(list, options, list.length ? list.map(w => w.branch + ': ' + w.line).join('\n') : 'no proof or act in 24 h');
}

// A SESSION'S ACT THROUGH THE DOOR (`wa factory land` approving or queueing a branch): one 'factory-act' row, and the
// starter of the branch's current proof is told when it is another session (noteStarter). Informative only: it
// authorises nothing and refuses nothing but its usage, and a note that is not posted never changes its exit.
function commandAct(options) {
  const verb = String(options.action || '');
  if (!options.branch || !ACT_VERBS.has(verb) || !options.by) {
    throw new QueueError('usage: act --branch <name> --action ' + [...ACT_VERBS].join('|') + ' --by <session id> [--id <request id>] [--sha <sha>]', 75, 'usage');
  }
  const {db} = open(options);
  const branch = String(options.branch).replace(/^refs\/heads\//, '').replace(/^origin\//, '');
  const by = String(options.by);
  const id = options.id ? String(options.id).replace(/^#/, '') : null;
  const before = branchWho(db, branch);
  const row = logRow(db, 0, 'factory-act', JSON.stringify({branch, by, verb, id, sha: options.sha || null, at: now()}));
  const note = noteStarter({starter: before && before.started_by, actor: by, verb, branch, id});
  const who = branchWho(db, branch);
  const noteText = noteLine(note);
  return emit({branch, row, who, note, note_line: noteText}, options, [who.line, noteText].filter(Boolean).join('\n'));
}

function commandHistory(options) {
  // THE PROOF RECORDS, AS A TABLE (job 2: "one command that prints the last N records as a table" - the existing verb,
  // not a new script). Same rows the status line counts, one proof per line, newest first.
  if (options.proves) {
    const {canonical} = open(options);
    const itemsDir = path.join(gitOk(canonical, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim(), 'wa-factory');
    reclaimProveStarts(itemsDir);
    const records = proofTableRows(proofRecords(readFileText(proofRecordsFile(itemsDir))), Number(options.limit || 10));
    if (options.json) return emit(options.doorSha ? doorProofRows(records, options.doorSha) : records, options);
    say(PROOF_TABLE_HEADER);
    for (const record of records) say(proofTableLine(record));
    if (!records.length) say('(no proof records yet)');
    return records;
  }
  const {db} = open(options);
  const limit = Number(options.limit || 40);
  const rows = db.prepare(`SELECT l.at, l.queue_id, l.action, l.detail, q.owner, q.branch
                           FROM log l LEFT JOIN queue q ON q.id = l.queue_id
                           ORDER BY l.id DESC LIMIT ?`).all(limit);
  if (options.json) return emit(rows, options);
  for (const row of rows.reverse()) {
    say(`${new Date(row.at * 1000).toISOString()} #${row.queue_id} ${row.action}: ${row.detail}`);
  }
  return rows;
}

// ---- submit: THE DOOR, in the one file everybody already calls ----------------------------------
//
// `land` runs a landing as a side effect of being called - the caller waits, and a refusal comes back as
// prose. `submit` puts the SAME request in the queue's journal and answers at once with a request id and a
// position (scripts/queue.mjs, the queue's own command line). It is idempotent on (branch, sha), so a
// session that submits twice has one request, and it NEVER lands anything itself: the runner does, in its
// own clone, one at a time.
//
// `land` is left exactly as it is in this hunk. Retiring it - and the lane token with it - is the change
// that makes submit the only door, and that is hunk 5, reviewed as its own step (Fable 27/11).
async function commandSubmit(options) {
  const branch = options.branch;
  if (!branch) throw new QueueError('submit needs --branch <name> and --commit <sha>', 75, 'usage');
  const sha = options.commit || options.sha;
  if (!sha) throw new QueueError('submit needs --commit <sha>', 75, 'usage');
  const repo = options.repo || process.cwd();
  const args = [path.join(path.dirname(fileURLToPath(import.meta.url)), 'queue.mjs'), 'submit', branch, sha, options.mission || ''];
  if (options.priority) args.push('--priority');
  if (options.note) args.push('--note', options.note);
  args.push('--repo', repo);
  if (options.json) args.push('--json');
  const out = execFileSync(process.execPath, args, {encoding: 'utf8'});
  if (options.json) return {exit: 0, output: out.trim()};
  process.stdout.write(out);
  return {exit: 0};
}

// `landing-paths`: every path whose change is a change to the landing path, one per line, and nothing else - it
// decides nothing, lands nothing and opens no database. Its one caller is the check table that has to answer to the
// same paths (scripts/lib/fast-rows.sh, wa_fast_queue_paths).
// `landing-paths --code` prints only the queue's OWN CODE (QUEUE_CODE, the derived closure): those are the files whose
// imports and spawns the check table also follows, and the rule over changed paths (LANDING_PATH) is not a reason to
// read every hub script it covers.
function commandLandingPaths(options) {
  const list = options.code ? [...QUEUE_CODE] : landingPaths(options.repo || SELF_ROOT);
  process.stdout.write(list.join('\n') + '\n');
  return {exit: 0};
}
// `seat`: HOLD a model-free owner seat (mission model-free-seat, 03/12). The orchestrator is a Claude Code session,
// not a wa session, and it owned landings by keeping a wa session's model turn asleep - a provider spent to say
// "I am here", and no owner at all once the provider is out of quota. This process IS the presence: it claims
// `orchestrator:<uuid>` in the queue's own sqlite (refused while another live process holds it), refreshes the
// heartbeat every --heartbeat seconds (default 30), and deletes its row when it ends - on SIGINT, SIGTERM,
// SIGHUP or after --hold seconds. --hold is REQUIRED and at most 7200 s: the process proves only that IT lives, not its
// orchestrator, so a seat ends by itself and the orchestrator renews it by starting another. A SIGKILL leaves the row, which the owner check then reads as ended (dead pid) or
// stale (no heartbeat), by name. It never calls a model, never reads or writes wa's memory.db.
async function commandSeat(options) {
  const seat = String(options.owner || '');
  if (!seat) throw new QueueError('seat needs --owner orchestrator:<uuid> (the seat to hold)', 75, 'usage');
  if (!ORCHESTRATOR_SEAT.test(seat)) throw seatMalformed(seat);
  const beat = options.heartbeat === undefined ? SEAT_BEAT_SECONDS : Number(options.heartbeat);
  if (!Number.isFinite(beat) || beat < 1) throw new QueueError(`seat: --heartbeat must be a number of seconds >= 1, not '${options.heartbeat}'`, 75, 'usage');
  const RENEW = `a seat proves only that its own process lives, so it ends by itself: hold it for at most ${SEAT_HOLD_MAX}s and renew it by starting another seat before then`;
  if (options.hold === undefined) throw new QueueError(`seat needs --hold <s> (1..${SEAT_HOLD_MAX}): ${RENEW}`, 75, 'usage');
  const hold = Number(options.hold);
  if (!Number.isFinite(hold) || hold < 1) throw new QueueError(`seat: --hold must be a number of seconds from 1 to ${SEAT_HOLD_MAX}, not '${options.hold}'; ${RENEW}`, 75, 'usage');
  if (hold > SEAT_HOLD_MAX) throw new QueueError(`seat_hold_too_long: --hold ${hold}s is past the maximum of ${SEAT_HOLD_MAX}s; ${RENEW}. Nothing was written.`, 75, 'seat_hold_too_long');
  const {dir, db} = open(options);
  const holdUntil = now() + hold;
  const claim = claimSeat(db, {seat, beat, holdUntil});
  say(`seat ${seat} HELD by pid ${claim.pid} on ${claim.host} (boot ${claim.boot}); heartbeat every ${beat}s in ${path.join(dir, 'queue.sqlite')}; `
    + `for ${hold}s, until ${new Date(holdUntil * 1000).toISOString()} (renew before then by starting another seat)${claim.took_over ? ` (took over a row that was ${claim.took_over})` : ''}. `
    + `land and prove accept --owner ${seat} while it runs`);
  return await new Promise(resolve => {
    let ended = false;
    const timers = [];
    const end = (why, exit = 0) => {
      if (ended) return;
      ended = true;
      timers.forEach(clearTimeout);
      let removed = false;
      try { removed = endSeat(db, seat, why); } catch (error) { say(`seat ${seat}: the row could not be removed (${error.message}); it reads as ended once this pid is gone`); }
      say(`seat ${seat} ended: ${why}${removed ? '' : ' (its row was no longer this process\'s)'}`);
      resolve({exit, seat, ended: why});
    };
    timers.push(setInterval(() => {
      try { if (!beatSeat(db, seat)) end('the seat row is no longer this process\'s (taken over or removed)', 75); }
      catch (error) { say(`seat ${seat}: a heartbeat was skipped (${error.message}); the next one retries`); }
    }, beat * 1000));
    timers.push(setTimeout(() => end(`its hold of ${hold}s is over`), hold * 1000));
    for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.once(signal, () => end(`signal ${signal}`));
  });
}

// ---- main ---------------------------------------------------------------------------------------
async function main() {
  const [command, ...argv] = process.argv.slice(2);
  const options = parseArgs(argv);
  options.verb = command;
  let result;
  if (command === 'status') result = commandStatus(options);
  else if (command === 'acquire') result = await commandAcquire(options);
  else if (command === 'pin') result = await commandPin(options);
  else if (command === 'prune-pins') result = commandPrunePins(options);
  else if (command === 'record') result = commandRecord(options);
  else if (command === 'submit') result = await commandSubmit(options);
  else if (command === 'land') {
    // A HOLDER STOPPED AT ITS BOUND RE-ENTERS BEHIND (Fable 01/12): once, at the tail, so the rows behind it are not
    // held by a run that is slower than the train; a second overrun is the refusal it reports.
    try { result = await commandLand(options); }
    catch (error) {
      if (!(error instanceof QueueError) || error.code !== 'checks_overrun' || !options.ship) throw error;
      // THROUGH THE OFF-LEASE PROOF, not at the tail for another on-lease run (Fable 01/12): an honest 717 s ship under
      // a 600 s bound would otherwise be stopped forever. Off the lease it has no bound; under the lease it then needs
      // only what moved since its proof. Three rounds at most - each one a green proof - before it says so.
      let attempt = 1, last = error;
      for (;;) {
        if (attempt > 3) throw new QueueError(`checks_overrun: stopped at the holder bound ${attempt} times even after green off-lease proofs - main moves faster than this branch's retest; ${last.message.split('\n')[0]}`, 75, 'checks_overrun');
        say(`${last.message.split('\n')[0]}\n  proving it off the lease, then re-entering the queue (round ${attempt})`);
        try { result = await commandLand({...options, checks: undefined, offLeaseForced: true}); break; }
        catch (again) { if (!(again instanceof QueueError) || again.code !== 'checks_overrun') throw again; last = again; attempt++; }
      }
    }
  }
  else if (command === 'prove') result = await commandProve(options);
  else if (command === 'preview') result = previewNext(options);
  else if (command === 'preflight') result = await commandPreflight(options);
  else if (command === 'release') result = commandRelease(options);
  else if (command === 'reconcile') result = commandReconcile(options);
  else if (command === 'withdraw') result = commandWithdraw(options);
  else if (command === 'classify') result = commandClassify(options);
  else if (command === 'baseline') result = commandBaseline(options);
  else if (command === 'history') result = commandHistory(options);
  else if (command === 'who') result = commandWho(options);
  else if (command === 'act') result = commandAct(options);
  else if (command === 'landing-paths') result = commandLandingPaths(options);
  else if (command === 'seat') result = await commandSeat(options);
  else throw new QueueError('usage: landing-queue.mjs status|acquire|pin|prune-pins|record|prove|submit|land|preflight|release|reconcile|withdraw|classify|baseline|history|who|act|landing-paths|seat [options]', 75, 'usage');
  if (result && result.exit) process.exitCode = result.exit;
  // A preflight that ran the checks and found them red is the check's own result, not a refusal: exit 1
  // so a caller can tell it from `0 recorded` and from the named refusals (75) and lane errors (76).
  if (command === 'preflight' && result && result.ok === false) process.exitCode = 1;
  // A prove that ran the checks and found them RED is the check's own result (exit 1), like a preflight: it is neither a
  // named refusal (75) nor a crash (76).
  if (command === 'prove' && result && result.ok === false) process.exitCode = result.exit || 1;
  return result;
}

main().catch(error => {
  // A busy sqlite that outlived its timeout is a named refusal (db_busy, 75), never a crash (Fable 01/12).
  if (!(error instanceof QueueError) && isBusy(error)) error = new QueueError(`db_busy: a sqlite file stayed busy past its timeout (${error.message}). Nothing was decided; run the command again.`, 75, 'db_busy');
  const detail = error instanceof QueueError ? error.message : `${error.message}\n${error.stack || ''}`;
  console.error(`landing-queue: ${error.code || 'error'}: ${detail}`);
  process.exitCode = error.exit || 76;
});
