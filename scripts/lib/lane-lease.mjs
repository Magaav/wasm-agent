// THE LAND LANE'S OWNER: a lease the operator grants to one wa session (Victor 04/12, change/wa-owns-the-lane).
//
// Ownership and execution are two different things, and only the first moves into a session:
//   * OWNERSHIP - which session decides what lands and in what order - is this lease. Only the operator grants it
//     (scripts/lane-owner.mjs grant refuses inside a session, by the same rule landing-queue uses), it names one
//     session, and it ends at its expiry or on revoke. No model can grant itself the lane.
//   * EXECUTION - the merge and the push - stays in the lane's own unit (scripts/q-runner.mjs --lander landing-queue,
//     a systemd user unit outside every wa process tree), which holds land.token. The 26/11 guard is untouched: no
//     session ever merges, pushes or reads the token.
//
// THE STOP: a rejection that may have left something wrong writes STOPPED, and the runner takes nothing until the
// operator clears it. A lane that keeps going after a red landing is how one bad change becomes three - but a red
// found BEFORE the push (own_rows_red, a conflict, a stale proof) pushed nothing: main is what it was, and the next
// request re-runs its own rows, so stopping for it only parks every other session behind one branch (15/12: #213's
// own red stopped the lane for 24 min with #214 proven and waiting). rejectionStopsTheLane says which is which.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {DatabaseSync} from 'node:sqlite';
import {openRequests, lastState, recordApproval, transition, verdict as writeVerdict} from './queue/journal.mjs';
import {loadPolicy, policyHash, policyPath, evaluate} from './queue/policy.mjs';

export const MAX_HOURS = 72;
export const DEFAULT_HOURS = 24;

export function laneDir(home = os.homedir()) { return path.join(home, '.wasm-agent', 'lane'); }
export function leasePath(home = os.homedir()) { return path.join(laneDir(home), 'land.lease'); }
export function stoppedPath(home = os.homedir()) { return path.join(laneDir(home), 'land.STOPPED'); }
export function auditPath(home = os.homedir()) { return path.join(laneDir(home), 'land-lane.log'); }
export function holdPath(home = os.homedir()) { return path.join(laneDir(home), 'land.HOLD'); }

function writePrivate(file, body) {
  fs.mkdirSync(path.dirname(file), {recursive: true, mode: 0o700});
  const temp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(temp, body, {mode: 0o600});
  fs.renameSync(temp, file);
}

/// One line per decision, append-only, so what the lane did can be read after the fact (who owned it, which
/// proof, why it refused). Never a secret: the lease holds no token and the lines hold no file contents.
export function audit(home, event) {
  const line = JSON.stringify({at: new Date().toISOString().replace(/\.\d+Z$/, 'Z'), ...event});
  fs.mkdirSync(laneDir(home), {recursive: true, mode: 0o700});
  fs.appendFileSync(auditPath(home), `${line}\n`, {mode: 0o600});
  return line;
}

export function readLease(home = os.homedir()) {
  try { return JSON.parse(fs.readFileSync(leasePath(home), 'utf8')); } catch { return null; }
}

/// {ok, lease, why}. A lease file that is not 0600, unreadable, expired or malformed is NOT a lease.
export function leaseActive({home = os.homedir(), now = Date.now() / 1000} = {}) {
  let stat = null;
  try { stat = fs.lstatSync(leasePath(home)); } catch { return {ok: false, lease: null, why: 'no lease: the operator has not granted the land lane to any session (lane-owner.mjs grant)'}; }
  if (!stat.isFile()) return {ok: false, lease: null, why: `${leasePath(home)} is not a regular file`};
  if ((stat.mode & 0o077) !== 0) return {ok: false, lease: null, why: `${leasePath(home)} is mode 0${(stat.mode & 0o777).toString(8)} - 0600 or stricter`};
  const lease = readLease(home);
  if (!lease || typeof lease.session !== 'string' || !lease.session || !Number.isFinite(lease.expires_at)) return {ok: false, lease, why: 'the lease file is malformed'};
  if (now >= lease.expires_at) return {ok: false, lease, why: `the lease of session ${lease.session} expired at ${new Date(lease.expires_at * 1000).toISOString()}`};
  return {ok: true, lease, why: null};
}

export function grant({home = os.homedir(), session, hours = DEFAULT_HOURS, now = Date.now() / 1000, by = os.userInfo().username}) {
  if (!session || !/^[A-Za-z0-9._:-]{4,128}$/.test(session)) throw new Error('grant needs --session <id> (letters, digits, . _ : -)');
  const h = Number(hours);
  if (!Number.isFinite(h) || h <= 0 || h > MAX_HOURS) throw new Error(`--hours must be more than 0 and at most ${MAX_HOURS}`);
  const lease = {v: 1, session, granted_by: by, granted_at: Math.floor(now), expires_at: Math.floor(now + h * 3600)};
  writePrivate(leasePath(home), `${JSON.stringify(lease, null, 2)}\n`);
  audit(home, {event: 'granted', session, hours: h, by});
  return lease;
}

export function revoke({home = os.homedir(), why = 'revoked'} = {}) {
  const lease = readLease(home);
  try { fs.unlinkSync(leasePath(home)); } catch { /* nothing to revoke */ }
  audit(home, {event: 'revoked', session: lease ? lease.session : null, why});
  return lease;
}

export function stopped(home = os.homedir()) {
  try { return JSON.parse(fs.readFileSync(stoppedPath(home), 'utf8')); } catch { return null; }
}

export function stop(home, {why, request = null}) {
  const body = {at: new Date().toISOString().replace(/\.\d+Z$/, 'Z'), why, request};
  writePrivate(stoppedPath(home), `${JSON.stringify(body)}\n`);
  audit(home, {event: 'stopped', why, request});
  return body;
}

export function clearStop(home = os.homedir()) {
  const was = stopped(home);
  try { fs.unlinkSync(stoppedPath(home)); } catch { /* not stopped */ }
  audit(home, {event: 'cleared', was});
  return was;
}

// THE HOLD (land-free, Victor 15/12). The lease used to be the lane's precondition: one session at a time could land,
// and a second proven branch was refused "the lane is leased to <someone else>" until an operator moved the lease.
// Admission is now per request (authority, below); what an operator keeps is the power to PAUSE admission. A held
// lane admits nothing and lands nothing; every request keeps its place and is taken when the hold is released. It is
// never a precondition to land, and it is the operator's (lane-owner.mjs hold|release-hold).
export function held(home = os.homedir()) {
  try { return JSON.parse(fs.readFileSync(holdPath(home), 'utf8')); } catch { return null; }
}

export function hold(home, {why, by = os.userInfo().username} = {}) {
  if (!why || String(why).trim().length < 4) throw new Error('hold needs --why <reason>: the reason is the record');
  const body = {at: new Date().toISOString().replace(/\.\d+Z$/, 'Z'), why: String(why).slice(0, 300), by};
  writePrivate(holdPath(home), `${JSON.stringify(body)}\n`);
  audit(home, {event: 'held', why: body.why, by});
  return body;
}

export function releaseHold(home = os.homedir(), {by = os.userInfo().username} = {}) {
  const was = held(home);
  try { fs.unlinkSync(holdPath(home)); } catch { /* not held */ }
  audit(home, {event: 'hold_released', was, by});
  return was;
}

/// WHO HAS WORK IN THE LANE (land-free): every open request, grouped by the session that asked. Read-only; `status`
/// prints it, so "which sessions are landing right now" is one line each and never a database query by hand.
export function inFlight(db) {
  const bySession = new Map();
  for (const row of openRequests(db)) {
    const owner = ownerOf(row.note) || '(no owner)';
    if (!bySession.has(owner)) bySession.set(owner, []);
    bySession.get(owner).push({id: row.id, branch: row.branch, sha: row.sha.slice(0, 12), state: lastState(db, row.id)});
  }
  return [...bySession].map(([session, requests]) => ({session, requests}));
}

/// The owner a request was submitted for: the journal note carries `owner:<session>`.
export function ownerOf(note) {
  const m = /(?:^|\s)owner:([A-Za-z0-9._:-]+)/.exec(String(note || ''));
  return m ? m[1] : null;
}

/// The newest GREEN proof of exactly this commit, or null. Records are landing-queue's proof records
/// (history --proves --json): a red, a died or a proof of another commit never counts.
export function greenProof(records, sha) {
  for (const record of Array.isArray(records) ? records : []) {
    if (!record || record.verdict !== 'green') continue;
    if (typeof record.sha === 'string' && sha && record.sha === sha) return record;
  }
  return null;
}

/// The size gate: a diff this large waits for a REVIEW even with an owner and a green proof - an independent machine
/// review satisfies it (land-free, below), a person is needed only for the lane-policy guard.
export const REVIEW_LINES = 400;

// THE MACHINE REVIEWER (land-free, Victor 15/12). Measured: #205 `needs_review ... 2053 changed lines > 400: a person
// reads a diff this size`, and nobody but Victor could end it. Now every needs_review that is NOT the lane-policy guard
// (policies/landing-policy.json `person`) is satisfied by an INDEPENDENT machine review: a read-only reviewer (the
// second-reader pattern) reads the exact proven diff and records APPROVE / APPROVE_WITH_FIXES / REJECT with findings.
// INDEPENDENT means, read from the node's ledger and never from the request: the reviewer is not the owner and not a
// descendant of it, and the session RECORDING the verdict is the reviewer itself or the session that started it -
// never the owner or one of its children (an author cannot type its own approval under another name).
// APPROVE puts the request back in the queue with `review: machine <reviewer> APPROVE <sha12>` (and the approval row
// for exactly this branch, sha and policy hash); anything else returns it to the owner as a `branch` rejection.
export const REVIEW_VERDICTS = ['APPROVE', 'APPROVE_WITH_FIXES', 'REJECT'];

function ledgerReader(home) {
  const file = process.env.WASM_AGENT_DB || path.join(home, '.wasm-agent', 'memory.db');
  if (!fs.existsSync(file)) return null;
  try { return new DatabaseSync(file, {readOnly: true}); } catch { return null; }
}
/// The session and every ancestor above it, nearest first ([] when the ledger does not know it).
export function lineageOf(db, id) {
  const out = [];
  let at = id;
  for (let hops = 0; at && hops < 32; hops += 1) {
    const row = db.prepare('SELECT id, parent_session_id FROM sessions WHERE id = ?').get(at);
    if (!row) break;
    out.push(row.id);
    at = row.parent_session_id;
  }
  return out;
}

/// {ok, why, state}. `db` is the queue journal; `repo` the tree whose policy file decides.
export function recordMachineReview(db, {home = os.homedir(), id, sha, reviewer, recorder, verdict: word, findings = '', repo, ledger = null}) {
  const refuse = (why) => ({ok: false, why});
  const n = Number(id);
  const row = Number.isInteger(n) ? db.prepare('SELECT * FROM requests WHERE id = ?').get(n) : null;
  if (!row) return refuse(`no request #${id}`);
  if (lastState(db, n) !== 'needs_review') return refuse(`#${n} is ${lastState(db, n) || 'unknown'}, not waiting on review: nothing to record`);
  if (!sha || sha !== row.sha) return refuse(`the review names ${String(sha || '(none)').slice(0, 12)}, the request is ${row.sha.slice(0, 12)}: a review is of the exact proven sha`);
  if (!REVIEW_VERDICTS.includes(word)) return refuse(`--verdict is one of ${REVIEW_VERDICTS.join(', ')}`);
  if (!String(findings || '').trim() && word !== 'APPROVE') return refuse('a verdict other than APPROVE carries its findings (--findings)');
  const file = policyPath(repo);
  if (!fs.existsSync(file)) return refuse(`no ${file}: nothing to review against`);
  const policy = loadPolicy(file);
  const answer = evaluate(policy, String(row.files || '').split(' ').filter(Boolean));
  if (answer.needsPerson) {
    return refuse(`the lane-policy guard needs the operator or a top-level session's own self-review, never a machine review: ${answer.person.map((p) => p.file).join(', ')} (policies/landing-policy.json person). Approve it: node scripts/queue.mjs approve ${row.branch} ${row.sha}`);
  }
  const owner = ownerOf(row.note);
  const open = ledger || ledgerReader(home);
  if (!open) return refuse('no node ledger to read the reviewer from: independence is the ledger\'s answer, never the caller\'s claim');
  try {
    const revLine = lineageOf(open, reviewer);
    if (!revLine.length) return refuse(`reviewer ${reviewer || '(none)'} is not a session in the node ledger`);
    if (owner && revLine.includes(owner)) return refuse(`reviewer ${reviewer} is ${reviewer === owner ? 'the owner' : 'a descendant of the owner ' + owner}: not independent`);
    const recLine = lineageOf(open, recorder);
    if (!recLine.length) return refuse(`the recording session ${recorder || '(unknown)'} is not a session in the node ledger`);
    if (owner && recLine.includes(owner)) return refuse(`the recording session ${recorder} is ${recorder === owner ? 'the owner' : 'a descendant of the owner'}: an author does not record its own review`);
    if (recorder !== reviewer && revLine[1] !== recorder) return refuse(`the recording session ${recorder} is neither the reviewer ${reviewer} nor the session that started it`);
  } finally { if (!ledger) { try { open.close(); } catch {} } }
  const mark = `review: machine ${reviewer} ${word} ${row.sha.slice(0, 12)}`;
  const text = String(findings || '').slice(0, 2000);
  if (word === 'APPROVE') {
    recordApproval(db, {branch: row.branch, sha: row.sha, policyHash: policyHash(file), by: mark});
    transition(db, n, 'queued', mark, text || null);
  } else {
    writeVerdict(db, n, {verdict: 'rejected', cause: 'review_changes', payload: {cause: 'review_changes', class: 'branch', kind: 'review', branch: row.branch, sha: row.sha.slice(0, 12), review: mark, detail: text}});
  }
  audit(home, {event: 'machine_review', id: n, branch: row.branch, sha: row.sha, reviewer, recorder, verdict: word});
  return {ok: true, why: null, mark, state: word === 'APPROVE' ? 'queued' : 'rejected', owner};
}

/// IS THIS OWNER A TOP-LEVEL SESSION? {top_level, why}. The lane's authority is the ROLE (Victor 06/12: "fix it so
/// it does not depend on me any more"), read from the node's own ledger: a session with no parent and no
/// subagent/remote objective lands; a worker - a child task - does not, ever. The lease stays as a narrower
/// grant an operator may still use, and it is still what a seat (\`orchestrator:*\`) proves itself by.
///
/// WHY THE LEDGER AND NOT THE REQUEST: the note says \`owner:<id>\`, which any process can type. The role is the
/// ledger's answer about that id, not the requester's claim.
function sessionRole({home = os.homedir(), owner, db = null}) {
  if (!owner) return {top_level: false, why: 'the request names no owner'};
  let open = db;
  if (!open) {
    const file = process.env.WASM_AGENT_DB || path.join(home, '.wasm-agent', 'memory.db');
    if (!fs.existsSync(file)) return {top_level: false, why: 'no node ledger to read the role from (' + file + ')'};
    try { open = new DatabaseSync(file, {readOnly: true}); }
    catch (error) { return {top_level: false, why: 'the node ledger cannot be opened: ' + error.message}; }
  }
  try {
    const row = open.prepare('SELECT parent_session_id, objective FROM sessions WHERE id = ?').get(owner);
    if (!row) return {top_level: false, why: `session ${owner} is not in the node ledger`};
    const objective = String(row.objective || '');
    if (row.parent_session_id) return {top_level: false, why: `session ${owner} is a child of ${row.parent_session_id}`};
    if (objective === 'subagent' || objective === 'remote') return {top_level: false, why: `session ${owner} is a ${objective} task`};
    return {top_level: true, why: null};
  } catch (error) {
    return {top_level: false, why: `the node ledger could not be read: ${error.message}`};
  } finally { if (!db) { try { open.close(); } catch {} } }
}

export {sessionRole};

/// MAY THIS SESSION ASK THE LANE? {ok, basis: 'lease'|'role', lease, cause, why, wait}. ONE OWNER (07/12, law 17):
/// the runner (admit, below) and the door a session asks at (lane-owner.mjs request) both call it. Before this the
/// door had its own, stricter copy - "an active lease, and yours" - while the runner admitted a top-level session by
/// its ROLE with no lease at all: a top-level session with no lease was refused at the door for a request the lane
/// would have landed, and asked the operator for a grant nobody needed.
//
// ADMISSION IS PER REQUEST, NOT PER LEASE (land-free, Victor 15/12). Measured on avell: two GREEN branches were refused
// "the request names owner be99c6e8..., the lane is leased to orchestrator:224075fa...", and only an operator verb
// moved it. Any TOP-LEVEL session (the ledger's role, sessionRole) asks for its own proven tip, in parallel with every
// other one; the runner serializes only the merge (the train batches it). A lease excludes nobody: it is still how a
// seat (orchestrator:*), which is not a ledger session, is admitted - and only that. A worker is refused by name.
export function authority({home = os.homedir(), owner, now = Date.now() / 1000}) {
  const lease = leaseActive({home, now});
  if (lease.ok && owner && owner === lease.lease.session) return {ok: true, basis: 'lease', lease: lease.lease, cause: null, why: null};
  const role = sessionRole({home, owner});
  if (!role.top_level) return {ok: false, cause: 'not_top_level', why: `only a top-level session lands its own work: ${role.why}`};
  return {ok: true, basis: 'role', lease: null, cause: null, why: null};
}

/// Everything the runner checks before it lets the lander touch a request. {ok, cause, why}.
/// `proofs` is landing-queue's proof records; `tip` the branch's current commit in the lander's repo.
export function admit({home = os.homedir(), request, proofs, tip, now = Date.now() / 1000}) {
  const stop0 = stopped(home);
  if (stop0) return {ok: false, wait: true, cause: 'lane_stopped', why: `the lane is STOPPED since ${stop0.at} (${stop0.why}); the operator clears it with lane-owner.mjs clear`};
  const hold0 = held(home);
  if (hold0) return {ok: false, wait: true, cause: 'lane_held', why: `the lane is HELD since ${hold0.at} by ${hold0.by} (${hold0.why}); every request keeps its place until lane-owner.mjs release-hold`};
  // AUTHORITY: a TOP-LEVEL SESSION lands by its role, whoever else is asking or holds a lease; a seat by its lease. A
  // worker (a child or a subagent objective) is refused by name, and so is a request whose owner the ledger cannot place.
  const owner = ownerOf(request.note);
  const who = authority({home, owner, now});
  if (!who.ok) return {ok: false, ...(who.wait ? {wait: true} : {}), cause: who.cause, why: who.why};
  const basis = who.basis;
  if (tip && tip !== request.sha) return {ok: false, cause: 'stale_sha', why: `the branch moved: its tip is ${tip.slice(0, 12)}, the request read ${request.sha.slice(0, 12)}; land the new tip with \`wa factory land <branch>\` (it proves only what moved)`};
  const proof = greenProof(proofs, request.sha);
  if (!proof) return {ok: false, cause: 'policy_refused', why: `no green proof of ${request.sha.slice(0, 12)} (landing-queue prove it first)`};
  return {ok: true, cause: null, why: null, proof, lease: who.lease, basis, owner};
}

// THE REOPEN (04/12, change/lane-reopen): a request the LANE rejected because of a lane or owner bug (the old
// `owner_required` landing, before aacefefd) can be put back in the queue. Only for those causes, and only by the
// operator (lane-owner.mjs reopen, which refuses inside a session). Any other rejection stays closed: a reviewed
// rejection is an answer, and reopening it would be a way to land it anyway.
export const LANE_BUG_CAUSES = ['owner_required', 'owner_stale', 'owner_ended', 'owner_unknown', 'owner_unverifiable', 'owner_not_a_session_id'];

// EVERY REJECTION HAS A CLASS (land-free, Victor 15/12). Measured: #199 `landing-queue land hit its 30 min cap` and #206 a
// GitHub outage (`git ls-remote` silent for 20 s) were both `rejected other`, then "was rejected and stays closed" -
// the only way back was a new commit and a new proof, for a branch nothing was wrong with.
//   * `branch`: something the BRANCH did or lacks - a red row it adds, a conflict, a moved tip, a refused policy, a
//     worker asking, a review that did not approve. It closes the SHA: the owner fixes it and asks with a new commit.
//   * `environment`: something the MACHINE did - the lander's cap, the network or the remote, the disk, a busy
//     database, a runner that died, the lane's own bug. The runner re-queues the SAME SHA by itself, with backoff,
//     at most ENVIRONMENT_ATTEMPTS times, each one logged; only then is it rejected (and the owner may ask again).
// An unknown cause is `branch`: a re-queue is spent only on a cause this list names.
export const ENVIRONMENT_ATTEMPTS = 3;
export const ENVIRONMENT_BACKOFF_S = [60, 300, 900];
const ENVIRONMENT_CAUSES = [
  [/hit its \d+ min cap/i, 'cap'],
  [/remote_unreachable|could not resolve host|unable to access '|connection (?:timed out|refused|reset)|network is unreachable|remote end hung up|early eof|returned error: 5\d\d|origin\/main moved to {2}/i, 'network'],
  [/enospc|no space left on device|disk_full/i, 'disk'],
  [/db_busy|database is locked/i, 'db_busy'],
  [/runner died|lander died|killed by signal|SIGKILL/i, 'runner died'],
  [/component_gate_unknown|cargo_missing|canonical_unreadable|baseline_unavailable/, 'lane'],
];
const BRANCH_CAUSES = ['own_rows_red', 'conflict', 'stale_sha', 'not_top_level', 'review_changes'];
export function rejectionClass(payload = {}) {
  const text = `${payload.cause || ''} ${typeof payload.detail === 'string' ? payload.detail : JSON.stringify(payload.detail ?? '')}`;
  if (String(payload.class || '') === 'environment') return {klass: 'environment', kind: payload.kind || 'environment', why: 'recorded as environment'};
  // A CAUSE THE STEP ALREADY NAMED AS THE BRANCH'S IS NEVER RE-READ FROM ITS LOG: a red row's detail is the tail of the
  // row's own output, and a row about killing processes or a locked database prints exactly the words the patterns
  // below look for ("killed by signal", "SIGKILL", "database is locked"). Read as environment, a real red branch was
  // re-queued three times and never stopped the lane.
  if (BRANCH_CAUSES.includes(String(payload.cause || ''))) return {klass: 'branch', kind: String(payload.cause), why: 'the branch: it closes this sha'};
  for (const [re, kind] of ENVIRONMENT_CAUSES) if (re.test(text)) return {klass: 'environment', kind, why: `the machine, not the branch: ${kind}`};
  const laneBug = LANE_BUG_CAUSES.find(c => text.includes(c));
  if (laneBug) return {klass: 'environment', kind: 'lane bug', why: `the lane's own owner check: ${laneBug}`};
  return {klass: 'branch', kind: String(payload.cause || 'other'), why: 'the branch: it closes this sha'};
}

/// DOES THIS REJECTION STOP THE LANE? {stop, lane_bug}. The stop exists for a red landing - a change that would
/// break main. A rejection the lane made for one of its own named bugs merged nothing and judged nothing about
/// the change (06/12: owner_ended on a working session stopped the lane twice in an afternoon, each time until
/// the operator cleared it), so it is written down and the lane keeps going.
export function rejectionStopsTheLane(payload = {}) {
  const text = `${payload.cause || ''} ${payload.detail || ''}`;
  const laneBug = LANE_BUG_CAUSES.find(c => text.includes(c)) || null;
  // A WORKER ASKED (land-free): refused by name, nothing merged, and the lane keeps serving every other session.
  if (String(payload.cause || '') === 'not_top_level') return {stop: false, lane_bug: null, why: 'a worker asked the lane; nothing was merged'};
  // THE MACHINE IS NOT A RED LANDING (land-free): an environment rejection merged nothing onto main and judged nothing
  // about the change; it is re-queued (or, its attempts spent, closed for its owner to ask again), never a stop.
  const klass = rejectionClass(payload);
  if (klass.klass === 'environment' && !laneBug) return {stop: false, lane_bug: null, why: `environment (${klass.kind}): the machine, not the change`};
  if (laneBug) return {stop: false, lane_bug: laneBug, why: 'the lane refused its own owner check; nothing was merged'};
  // A CONFLICT MERGES NOTHING (06/12): the branch cannot be applied to main, main is untouched, and the only work
  // left is a rebase - by the owner, not by a person clearing a stop. Measured the same afternoon: one conflict
  // stopped the lane and waited for the operator.
  if (String(payload.cause || '') === 'conflict' || /\bconflict\b/.test(text)) {
    return {stop: false, lane_bug: null, why: 'the branch does not apply to main; its owner rebases it and asks again'};
  }
  // A STALE PROOF IS THE LANE WORKING, NOT FAILING (08/12): one landing moves main, and every other queued
  // request was proved against the main that just moved. Rejecting it is right; stopping the lane for it is not -
  // that turned one landing into forty minutes of idle lane and discarded the requests behind it. The owner
  // re-requests and the door re-proves; the lane keeps serving.
  if (String(payload.cause || '') === 'stale_sha' || /TIP MOVED|proof is for|proven on/i.test(text)) {
    return {stop: false, lane_bug: null, why: 'the proof was for an older main: its owner re-requests and it is re-proved' };
  }
  // A BRANCH'S OWN RED IS ITS OWNER'S (factory-root 15/12): the rows ran on the candidate, before any push, so main
  // never saw it. The request is closed for its owner (who is told), and the lane serves the next one.
  if (['own_rows_red', 'rows_red'].includes(String(payload.cause || ''))) {
    return {stop: false, lane_bug: null, why: 'the branch\'s own rows were red before any push: main is untouched; its owner fixes it and asks again'};
  }
  // THE DEPLOY GATE IS BEFORE THE PUSH (15/12, #230): it judges the pinned candidate - lockfiles, components, the
  // two compiled-input classifiers - and a refusal there merged nothing onto main. #230's classifiers disagreed
  // about a new crate; that is the branch's to fix, and the lane stopped for it with three requests waiting.
  if (/deploy gate REFUSED/.test(text)) {
    return {stop: false, lane_bug: null, why: 'the deploy gate refused the candidate before any push: main is untouched; its owner fixes it and asks again'};
  }
  return {stop: true, lane_bug: null, why: null};
}

/// {ok, why, id}. `db` is the queue's journal (lib/queue/journal.mjs openJournal).
export function reopenRejected(db, id, {why, home = os.homedir(), by = 'the operator', at = new Date().toISOString().replace(/\.\d+Z$/, 'Z')} = {}) {
  const n = Number(id);
  if (!Number.isInteger(n) || n <= 0) return {ok: false, why: 'reopen needs a request id'};
  if (!why || String(why).trim().length < 8) return {ok: false, why: 'reopen needs --why <reason> (at least 8 characters): the reason is the record'};
  const row = db.prepare('SELECT verdict, cause, payload FROM verdicts WHERE req = ?').get(n);
  if (!row) return {ok: false, why: `request ${n} has no verdict: it is not closed, so there is nothing to reopen`};
  if (row.verdict !== 'rejected') return {ok: false, why: `request ${n} was ${row.verdict}, not rejected: only a rejection is reopened`};
  const text = `${row.cause || ''} ${row.payload || ''}`;
  // A LANE BUG OR AN ENVIRONMENT CLASS REOPENS (land-free): either one judged nothing about the change.
  let recorded = {};
  try { recorded = JSON.parse(row.payload || '{}') || {}; } catch { recorded = {}; }
  const klass = rejectionClass({cause: row.cause, detail: text, class: recorded.class});
  const laneBug = LANE_BUG_CAUSES.find(c => text.includes(c)) || (klass.klass === 'environment' ? `environment:${klass.kind}` : null);
  if (!laneBug) return {ok: false, why: `request ${n} was rejected for ${row.cause || 'an unknown cause'} (class branch), not a lane bug (${LANE_BUG_CAUSES.join(', ')}) or the environment: it stays closed`};
  db.exec('BEGIN IMMEDIATE');
  try {
    db.prepare('DELETE FROM verdicts WHERE req = ?').run(n);
    db.prepare('INSERT INTO transitions(req, at, state, cause, evidence) VALUES(?, ?, ?, ?, ?)')
      .run(n, new Date().toISOString(), 'queued', `reopened by ${by}`, `lane bug ${laneBug}: ${String(why).slice(0, 300)}`);
    db.exec('COMMIT');
  } catch (error) { try { db.exec('ROLLBACK'); } catch {} throw error; }
  audit(home, {event: 'reopened', id: n, by, cause: row.cause, lane_bug: laneBug, why: String(why).slice(0, 300)});
  return {ok: true, why: null, id: n, lane_bug: laneBug};
}
