#!/usr/bin/env node
// The landing queue's runner: ONE request at a time, restart-safe, from a journal that is the whole truth.
//
// The loop is three lines of policy and a lot of care about crashes:
//   1. take the next runnable request (priority first, then FIFO, never one waiting on review);
//   2. run the steps, writing a transition before each one;
//   3. write the verdict - landed with main's sha, or rejected with a cause and the rework to act on.
//
// RESTART SAFETY is the reason this is a journal and not a lock. An in-flight request is `merging`, `rows` or
// `pushing`; on start, each one is resolved by asking main (the only fact that cannot be stale): the sha is in
// origin/main -> `landed`, otherwise the request goes back to `queued` and runs again. Nothing is ever left
// half-applied, because the lander pushes LAST: a re-run before the push leaves no half state.
//
// NO SLEEP-SPIN. `waitForWork` blocks on the journal's own file (inotify via fs.watch, with a capped fallback
// poll) instead of `sleep 20`. A wait that wakes on the database write is the same loop with a smaller floor,
// and it cannot drift into polling the filesystem for hours.
//
// Usage: node scripts/q-runner.mjs [--repo <dir>] [--lander-repo <dir>] [--db <file>] [--missions <dir>] [--once] [--dry-run]
// Exit codes: 0 stopped cleanly (--once: nothing left to do); 1 a step failed in a way that is not a verdict.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {openJournal, nextRunnable, openRequests, transition, verdict, lastState, isOpen, backingOff, attemptsOf, nextWakeIn} from './lib/queue/journal.mjs';
import {TRAIN_MAX, TRAIN_ALONE_WHY, touchesTrainAlone, classOf, resolveCommit} from './lib/landing-queue.mjs';
import {mainContains, landQuick, landingQueueLand, noopStep, CAPS} from './lib/queue/steps.mjs';
import {admit, authority, ownerOf, stop as stopLane, audit as laneAudit, rejectionStopsTheLane, rejectionClass, ENVIRONMENT_ATTEMPTS, ENVIRONMENT_BACKOFF_S} from './lib/lane-lease.mjs';
import {spawn, spawnSync} from 'node:child_process';
import {writeRework, escalate, renderRework} from './lib/queue/rework.mjs';
import {wakeSession, notifyOwner} from './lib/queue/wake.mjs';

function defaultDb() {
  const home = process.env.WASM_AGENT_HOME || path.join(os.homedir(), '.wasm-agent');
  return path.join(home, 'lane', 'landing-queue.db');
}

// Tell only the journal's exact request owner, independently authorized by the lane.
// The terminal transition distinguishes a reopened request's next verdict. Replays
// of this one use the same key; message text is neither identity nor authority.
export function tellOwner(db, row, {home, stoppedNow = false, spawnSync} = {}) {
  const owner = ownerOf(row.note);
  const event = {event: 'owner_notified', id: row.id, owner, sha: row.sha, sent: false};
  try {
    const receipt = db.prepare(`SELECT v.verdict, v.cause, v.main_sha, t.id AS transition FROM requests r
      JOIN verdicts v ON v.req=r.id JOIN transitions t ON t.req=r.id AND t.state=v.verdict
      WHERE r.id=? AND r.branch=? AND r.sha=? AND r.note=? ORDER BY t.id DESC LIMIT 1`)
      .get(row.id, row.branch, row.sha, `owner:${owner}`);
    if (!owner || !receipt || !['landed', 'rejected'].includes(receipt.verdict)) throw new Error('no matching owned verdict');
    const who = authority({home, owner});
    if (!who.ok) throw new Error(who.cause);
    const key = `landing:${row.id}:${row.sha}:${receipt.transition}`;
    const line = `lane: #${row.id} ${row.branch}@${row.sha}`;
    const text = receipt.verdict === 'landed'
      ? `${line} landed on main${receipt.main_sha ? ` (${receipt.main_sha})` : ''}`
      : `${line} rejected (${receipt.cause}); wa factory land ${row.branch} says why`
        + (stoppedNow ? '; the lane is STOPPED and takes nothing until the operator runs node scripts/lane-owner.mjs clear' : '; the lane goes on');
    const ledger = process.env.WASM_AGENT_DB || path.join(home, '.wasm-agent', 'memory.db');
    Object.assign(event, {key, verdict: receipt.verdict, authority: who.basis}, notifyOwner({owner, text, key, ledger, spawnSync}));
  } catch (error) { event.why = error.message; }
  laneAudit(home, event);
  return event;
}

// THE RESUME RULE, in one function so the row can call it without a runner: a request is only in flight if
// its last transition says so, and the only authority on "did it land" is main.
export async function resumeInFlight(db, {repo, log = () => {}, onLanded} = {}) {
  const inFlight = db.prepare(`SELECT r.* FROM requests r
      WHERE NOT EXISTS (SELECT 1 FROM verdicts v WHERE v.req = r.id)
        AND (SELECT t.state FROM transitions t WHERE t.req = r.id ORDER BY t.id DESC LIMIT 1)
            IN ('merging', 'rows', 'pushing')`).all();
  const resolved = [];
  for (const row of inFlight) {
    const landed = await mainContains(repo, row.sha);
    if (landed) {
      verdict(db, row.id, {verdict: 'landed', cause: 'already_on_main', mainSha: row.sha.slice(0, 12)});
      resolved.push({id: row.id, outcome: 'landed'});
      onLanded?.(row, {outcome: 'landed', mainSha: row.sha.slice(0, 12)});
      log(`resume: #${row.id} ${row.branch} is on main - closed as landed`);
    } else {
      transition(db, row.id, 'queued', 'resumed', `restarted with no half state: ${row.sha.slice(0, 12)} is not on main`);
      resolved.push({id: row.id, outcome: 'queued'});
      log(`resume: #${row.id} ${row.branch} was in flight and is not on main - back in the queue`);
    }
  }
  return resolved;
}

/// DELIVERING A REJECTION, in one place (hunk 5). A rejected landing is rework: a file the mission owns, a
/// wake that reaches the session even if its turn has ended, and - at the third rejection for a mission - a
/// line in the orchestrator's ATTENTION. All three are best-effort and each says what it did, because a
/// runner that dies delivering a message has turned a rejected landing into a stuck queue.
export function deliverRejection(db, row, payload, opts = {}) {
  const missionsDir = opts.missionsDir;
  const out = {file: null, woke: false, escalated: null};
  if (!missionsDir) return out;
  const written = writeRework({missionsDir, mission: row.mission, id: row.id, payload, fsImpl: opts.fsImpl});
  out.file = written.written ? written.file : null;
  if (written.written) {
    const woke = wakeSession({missionsDir, mission: row.mission, file: written.file, id: row.id, spawn: opts.spawn, dryRun: Boolean(opts.dryRunWake)});
    out.woke = Boolean(woke.started);
    out.wake = woke;
  }
  const count = db.prepare(`SELECT COUNT(*) AS n FROM verdicts v JOIN requests r ON r.id = v.req
                             WHERE r.mission = ? AND v.verdict = 'rejected'`).get(row.mission || '').n;
  out.escalated = escalate({missionsDir, mission: row.mission, id: row.id, cause: payload.cause, count, fsImpl: opts.fsImpl});
  return out;
}

/// THE ONE WAY A STEP'S FAILURE ENDS (land-free): its class decides. `environment` puts the SAME sha back in the queue
/// with backoff (attempt n of ENVIRONMENT_ATTEMPTS, logged, no verdict, nothing delivered); `branch` - or an environment
/// whose attempts are spent - is the rejection, with its class in the payload.
export function failStep(db, row, payload, opts = {}) {
  const {log = () => {}} = opts;
  const now = opts.now ?? Date.now() / 1000;
  const klass = rejectionClass(payload);
  const full = {...payload, class: klass.klass, kind: klass.kind};
  if (klass.klass === 'environment') {
    const attempt = attemptsOf(db, row.id) + 1;
    if (attempt <= ENVIRONMENT_ATTEMPTS) {
      const wait = ENVIRONMENT_BACKOFF_S[Math.min(attempt, ENVIRONMENT_BACKOFF_S.length) - 1];
      const cause = `re-queued: ${payload.cause} (${klass.kind}), attempt ${attempt}/${ENVIRONMENT_ATTEMPTS}`;
      transition(db, row.id, 'queued', cause, JSON.stringify({class: 'environment', kind: klass.kind, attempt, of: ENVIRONMENT_ATTEMPTS,
        not_before: Math.round(now + wait), detail: String(payload.detail ?? '').slice(0, 400)}));
      log(`#${row.id} ${row.branch}@${row.sha.slice(0, 12)}: ${cause}; the same sha runs again in ${wait}s`);
      return {outcome: 'requeued', cause: payload.cause, attempt, of: ENVIRONMENT_ATTEMPTS, wait, payload: full};
    }
    full.detail = `${payload.detail ?? ''} [environment: ${ENVIRONMENT_ATTEMPTS} attempts spent; its owner may ask again]`.trim();
  }
  verdict(db, row.id, {verdict: 'rejected', cause: full.cause, payload: full});
  const delivered = deliverRejection(db, row, full, opts);
  return {outcome: 'rejected', cause: full.cause, delivered, payload: full};
}

/// One request, end to end. `steps` is injected so a row can drive the state machine without pushing
/// anything: production passes the lander's steps, the rows pass a scripted sequence.
export async function runRequest(db, row, opts = {}) {
  const {repo, steps, log = () => {}} = opts;
  const branch = row.branch;
  transition(db, row.id, 'merging', 'runner took it');
  log(`#${row.id} ${branch}@${row.sha.slice(0, 12)}: merging`);

  const merge = await steps.merge({request: row, db, train: opts.train ?? null});
  if (!merge.ok) {
    const payload = {cause: merge.cause || 'other', branch, sha: row.sha.slice(0, 12), detail: merge.detail ?? null, files: merge.files ?? [], rows: merge.rows ?? ''};
    return {...failStep(db, row, payload, opts), train: merge.train ?? null};
  }
  transition(db, row.id, 'rows', 'merged onto the tip', merge.detail ?? null);

  const rows = await steps.rows({request: row, db});
  if (!rows.ok) {
    const payload = {cause: rows.cause || 'own_rows_red', branch, sha: row.sha.slice(0, 12), detail: rows.detail ?? null, files: rows.files ?? [], rows: rows.rows ?? ''};
    return failStep(db, row, payload, opts);
  }
  transition(db, row.id, 'pushing', 'own rows green', rows.detail ?? null);

  const push = await steps.push({request: row, db});
  if (!push.ok) {
    const payload = {cause: push.cause || 'stale_sha', branch, sha: row.sha.slice(0, 12), detail: push.detail ?? null, files: push.files ?? [], rows: push.rows ?? ''};
    return failStep(db, row, payload, opts);
  }
  verdict(db, row.id, {verdict: 'landed', cause: null, mainSha: push.mainSha ?? null});
  return {outcome: 'landed', mainSha: push.mainSha ?? null, train: merge.train ?? null};
}

/// Take one request if there is one. Returns null when the queue is empty or everything open is waiting on a
/// person, so the caller decides whether to block.
export async function runOnce(db, opts = {}) {
  const {repo, steps, log = () => {}} = opts;
  const row = nextRunnable(db, opts.now ?? Date.now() / 1000);
  if (!row) return null;
  if (!isOpen(db, row.id)) return null;
  // THE OWNED LANE (change/wa-owns-the-lane): with a gate, nothing reaches the lander unless the lease names this
  // request's owner, the lane is not STOPPED, the tip is the sha read and a green proof of that sha exists. A lane
  // with no owner or a STOPPED lane WAITS (the request stays queued); a request that fails a rule is rejected.
  if (opts.gate) {
    const verdict0 = await opts.gate(row);
    if (!verdict0.ok && verdict0.wait) return {id: row.id, outcome: 'waiting', cause: verdict0.cause, why: verdict0.why};
    if (!verdict0.ok) {
      const payload = {cause: verdict0.cause, branch: row.branch, sha: row.sha.slice(0, 12), detail: verdict0.why, files: [], rows: ''};
      verdict(db, row.id, {verdict: 'rejected', cause: payload.cause, payload});
      if (opts.onRejected) opts.onRejected(row, payload);
      return {id: row.id, outcome: 'rejected', cause: payload.cause};
    }
  }
  const done = await runRequest(db, row, {repo, steps, log, ...opts});
  if (done.outcome === 'rejected' && opts.onRejected) opts.onRejected(row, done.payload || {cause: done.cause});
  if (done.outcome === 'landed' && opts.onLanded) opts.onLanded(row, done);
  return {id: row.id, ...done};
}

/// THE TRAIN IS HANDED OVER, NOT FOUND (13/12: #177 and #178, both proven, queued 1 s apart and landed one at a time -
/// 23 s, then 13 min more). landing-queue takes riders only from rows 'waiting' in its own table, and the owned lane used
/// to start ONE land at a time, so the second request was never waiting there when the first merged. Now the head
/// request is started together with every admitted request that can ride with it - the same class, neither touching the
/// landing path (TRAIN_ALONE), TRAIN_MAX in all: the rule landing-queue takes riders by, from the same module - and each
/// is told the others (--train-with), so whichever holds the lease waits for them and runs the checks ONCE on the merged
/// tree. A request that cannot ride keeps its place and lands in its own turn. Every decision is logged by request.
export async function runTrain(db, opts = {}) {
  const {canonical, log = () => {}} = opts;
  const trainMax = opts.trainMax ?? TRAIN_MAX;
  const open = openRequests(db).filter((r) => lastState(db, r.id) !== 'needs_review' && !backingOff(db, r.id, opts.now ?? Date.now() / 1000));
  if (!open.length) return null;
  const head = open[0];
  const gateOf = async (row) => (opts.gate ? opts.gate(row) : {ok: true});
  const first = await gateOf(head);
  if (!first.ok && first.wait) return {id: head.id, outcome: 'waiting', cause: first.cause, why: first.why};
  if (!first.ok) {
    const payload = {cause: first.cause, branch: head.branch, sha: head.sha.slice(0, 12), detail: first.why, files: [], rows: ''};
    verdict(db, head.id, {verdict: 'rejected', cause: payload.cause, payload});
    if (opts.onRejected) opts.onRejected(head, payload);
    return {id: head.id, outcome: 'rejected', cause: payload.cause};
  }
  const upstream = canonical ? resolveCommit(canonical, 'origin/main') : '';
  const aloneWhy = (row) => (!upstream ? 'no canonical origin/main to read its paths against'
    : touchesTrainAlone(canonical, upstream, row.branch) ? TRAIN_ALONE_WHY : '');
  const klass = (row) => classOf({branch: row.branch});
  const riders = [];
  const headAlone = trainMax > 1 ? aloneWhy(head) : `TRAIN_MAX is ${trainMax}`;
  if (headAlone) {
    log(`#${head.id} ${head.branch}: handed over alone: ${headAlone}`);
  } else {
    for (const row of open.slice(1)) {
      if (riders.length >= trainMax - 1) { log(`#${row.id} ${row.branch}: not with #${head.id}: the train is full (TRAIN_MAX ${trainMax}); it keeps its place`); break; }
      if (klass(row) !== klass(head)) { log(`#${row.id} ${row.branch}: not with #${head.id}: class ${klass(row)}, the head is ${klass(head)}`); continue; }
      const why = aloneWhy(row);
      if (why) { log(`#${row.id} ${row.branch}: not with #${head.id}: ${why}; it lands alone in its turn`); continue; }
      const admitted = await gateOf(row);
      if (!admitted.ok) { log(`#${row.id} ${row.branch}: not with #${head.id}: ${admitted.why || admitted.cause}; it is judged in its own turn`); continue; }
      riders.push(row);
    }
    log(riders.length ? `#${head.id} ${head.branch}: handed over with ${riders.map((r) => `#${r.id} ${r.branch}`).join(', ')} - one train, the checks once`
      : `#${head.id} ${head.branch}: handed over alone: no other admitted request can ride`);
  }
  const handoffAt = Math.floor(Date.now() / 1000);
  const members = [head, ...riders];
  const branches = members.map((r) => r.branch);
  const staggerMs = opts.staggerMs ?? 200;
  // A request can arrive after this handoff. Observe the journal while the real lander is
  // busy. Preview only the first eligible successor, behind these exact admitted tips.
  let timer, looking = false, finished = false, attempted = null;
  async function lookAhead() {
    if (looking || finished) return;
    looking = true;
    try {
      const next = openRequests(db).find(row => !members.some(member => member.id === row.id)
        && lastState(db, row.id) === 'queued' && !backingOff(db, row.id, Date.now() / 1000));
      if (!next || attempted === next.id) return;
      const approval = await opts.previewGate(next);
      if (!approval.ok || finished) return;
      // A previous train's preview can outlive its handoff. Busy is not an
      // attempt: retry on the next tick after re-reading eligibility and gate.
      const started = opts.preview({base: upstream, predecessors: members.map(member => member.sha), next});
      if (started !== false) attempted = next.id;
    } catch (error) { log('queue preview unavailable: ' + error.message); }
    finally { looking = false; }
  }
  if (opts.preview && upstream) {
    timer = setInterval(lookAhead, opts.previewPollMs ?? 5000);
    timer.unref();
    void lookAhead();
  }
  try {
    const results = await Promise.all(members.map(async (row, i) => {
      // The head starts first, so it is normally the one granted; the train forms whichever of them is.
      if (i) await new Promise((r) => setTimeout(r, i * staggerMs));
      const train = members.length > 1 ? {head: head.id, handoffAt, with: branches.filter((b) => b !== row.branch)} : null;
      const done = await runRequest(db, row, {...opts, train});
      if (done.outcome === 'rejected' && opts.onRejected) opts.onRejected(row, done.payload || {cause: done.cause});
      if (done.outcome === 'landed' && opts.onLanded) opts.onLanded(row, done);
      return {id: row.id, branch: row.branch, ...done};
    }));
    return {...results[0], members: results};
  } finally { finished = true; clearInterval(timer); }
}

/// Block until something is queued - on the journal's own write, not on a clock. The fallback poll exists for
/// filesystems where watching a WAL file reports nothing, and it is the cap: it never becomes the loop.
export function waitForWork(db, {dbFile, timeoutMs = 3_600_000, pollMs = 250} = {}) {
  return new Promise((resolve) => {
    let done = false;
    const finish = (why) => { if (done) return; done = true; try { watcher.close(); } catch { /* already closed */ } clearInterval(timer); resolve(why); };
    let watcher = {close: () => {}};
    if (dbFile) {
      try {
        watcher = fs.watch(dbFile, {persistent: false}, () => { if (nextRunnable(db)) finish('write'); });
      } catch { /* the poll below is the fallback */ }
    }
    const timer = setInterval(() => { if (nextRunnable(db)) finish('poll'); }, pollMs);
    setTimeout(() => finish('timeout'), timeoutMs);
  });
}

function parseArgs(argv) {
  const out = {flags: {}};
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (!a.startsWith('--')) continue;
    const key = a.slice(2);
    if (key === 'once' || key === 'dry-run') { out.flags[key] = true; continue; }
    out.flags[key] = argv[i + 1]; i += 1;
  }
  return out;
}

const invokedDirectly = process.argv[1] && path.resolve(process.argv[1]) === path.resolve(new URL(import.meta.url).pathname);
if (invokedDirectly) {
  const {flags} = parseArgs(process.argv.slice(2));
  // NO ENVIRONMENT OVERRIDE (Fable 27/11): --repo or the fixed default, and nothing else. An env var that
  // can point the runner at another tree is a bypass of the one rule that keeps a landing out of the
  // canonical checkout, and it would be invisible in the unit file.
  const repo = flags.repo || path.join(os.homedir(), 'wasm-agent', 'q-clone');
  const missions = flags.missions || path.join(os.homedir(), 'Work', 'missions');
  const dbFile = flags.db || defaultDb();
  const log = (line) => process.stdout.write(`${new Date().toISOString().replace(/\.\d+Z$/, 'Z')} q: ${line}\n`);
  // NEVER THE CANONICAL CHECKOUT. The runner merges, regenerates and PUSHES; the canonical tree is what the
  // installed node serves and what deploy.sh installs from. A queue that landed in it would change the
  // running program as a side effect of somebody else's request. Its own clone or nothing.
  const canonical = path.join(os.homedir(), 'wasm-agent', 'checkout');
  if (path.resolve(repo) === path.resolve(canonical)) {
    process.stderr.write(`q-runner: refusing to run against the canonical checkout (${canonical}); give it its own clone with --repo\n`);
    process.exit(2);
  }
  const db = openJournal(dbFile);
  // The lander's tree is where the pin must live (see steps.mjs): its own default unless --lander-repo names it.
  // --lander landing-queue: the OWNED lane (change/wa-owns-the-lane). It lands only proven requests of the leased
  // owner, through landing-queue land in the canonical checkout, and stops at the first rejection.
  const owned = flags.lander === 'landing-queue';
  const step = owned ? landingQueueLand({canonical})
    : landQuick({missionsDir: missions, repo, landerRepo: flags['lander-repo'] || null, dryRun: Boolean(flags['dry-run'])});
  const home = os.homedir();
  const gate = owned ? async (row, audit = true) => {
    const tip = spawnSync('git', ['-C', canonical, 'rev-parse', `refs/heads/${row.branch}^{commit}`], {encoding: 'utf8'});
    const proofsOut = spawnSync(process.execPath, [path.join(canonical, 'scripts', 'landing-queue.mjs'), 'history', '--proves', '--json', '--limit', '400'],
      {cwd: canonical, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024});
    let proofs = [];
    try { proofs = JSON.parse(proofsOut.stdout || '[]'); } catch { proofs = []; }
    const answer = admit({home, request: row, proofs, tip: (tip.stdout || '').trim()});
    if (audit) laneAudit(home, {event: answer.ok ? 'admitted' : (answer.wait ? 'waiting' : 'refused'), id: row.id, branch: row.branch, sha: row.sha, cause: answer.cause, why: answer.why,
      owner: answer.lease ? answer.lease.session : (answer.owner || undefined), authority: answer.basis || undefined,
      proof_seconds: answer.proof ? answer.proof.seconds : undefined});
    return answer;
  } : null;
  // THE STOP IS FOR A RED LANDING, NOT FOR THE LANE'S OWN OWNER CHECK (06/12). A rejection whose cause is one the
  // lane names as its own bug (owner_ended on a session that was working, twice in one afternoon) merged nothing
  // and broke nothing, and stopping on it left the lane waiting for a person to clear a fault that was the
  // lane's. It is written down by name and the lane keeps going; the owner's next request reopens it.
  const onRejected = owned ? (row, payload) => {
    const stops = rejectionStopsTheLane(payload);
    if (!stops.stop) {
      laneAudit(home, {event: 'not_stopped', id: row.id, branch: row.branch, lane_bug: stops.lane_bug, why: stops.why});
      return false;
    }
    stopLane(home, {why: `#${row.id} ${row.branch} rejected (${payload.cause})`, request: row.id});
    return true;
  } : null;
  const onRejectedTold = onRejected ? (row, payload) => {
    tellOwner(db, row, {home, stoppedNow: onRejected(row, payload)});
  } : null;
  const onLanded = owned ? (row, done) => {
    laneAudit(home, {event: 'landed', id: row.id, branch: row.branch, sha: row.sha, main: done.mainSha || null});
    tellOwner(db, row, {home});
  } : null;
  // The lander is one program: it merges, regenerates, runs the branch's own rows and pushes last. The queue's
  // three transitions still bracket it, because the phases it reports are what a reader wants to see, and the
  // caps belong to the rows above.
  const steps = {merge: step, rows: noopStep('rows'), push: noopStep('push')};
  const resume = async () => resumeInFlight(db, {repo, log, onLanded});
  let activePreview;
  const preview = ({base, predecessors, next}) => {
    if (activePreview) return false;
    const child = spawn(process.execPath, [path.join(canonical, 'scripts', 'landing-queue.mjs'),
      'preview', '--repo', canonical, '--branch', next.branch, '--tip', next.sha, '--base', base,
      '--predecessors', predecessors.join(',')], {cwd: canonical, stdio: ['ignore', 'inherit', 'inherit']});
    activePreview = child;
    child.once('error', error => log('queue preview unavailable: ' + error.message));
    child.once('close', () => { activePreview = null; });
    log(`queue preview: #${next.id} behind ${predecessors.length} admitted tip(s)`);
    return true;
  };
  const loop = async () => {
    await resume();
    for (;;) {
      // THE OWNED LANE HANDS OVER A TRAIN (runTrain): the head and every admitted request that can ride with it, at once.
      const done = owned ? await runTrain(db, {repo, canonical, steps, log, gate, previewGate: row => gate(row, false),
        preview: process.env.WA_QUEUE_LOOKAHEAD === '0' || flags['dry-run'] ? null : preview, onRejected: onRejectedTold, onLanded})
        : await runOnce(db, {repo, steps, log, gate, onRejected: onRejectedTold, onLanded});
      // A WAITING LANE (no owner, or STOPPED) is not work: it re-asks once a minute, never a spin.
      if (done && done.outcome === 'waiting') { log(`#${done.id} waiting: ${done.why}`); if (flags.once) return; await new Promise((r) => setTimeout(r, 60_000)); continue; }
      if (done) {
        // One line per landing, with its train decision: riding #N, holding ..., alone: why, or off: why.
        for (const m of done.members || [done]) {
          log(`#${m.id} ${m.outcome}${m.cause ? ` (${m.cause})` : ''}${owned ? `; train: ${m.train || 'no decision (it never reached the merge)'}` : ''}`);
        }
        if (flags.once) return;
        continue;
      }
      if (flags.once) return;
      // A BACKOFF ENDS ON ITS OWN CLOCK (land-free): nothing writes the journal when a re-queued request becomes
      // runnable again, so the wait is capped at the earliest not_before.
      const backoff = nextWakeIn(db);
      await waitForWork(db, backoff === null ? {dbFile} : {dbFile, timeoutMs: Math.max(1000, Math.ceil(backoff * 1000))});
    }
  };
  loop().then(() => { db.close(); process.exit(0); }).catch((error) => { log(`FAILED: ${error.message}`); db.close(); process.exit(1); });
}

export {CAPS};
