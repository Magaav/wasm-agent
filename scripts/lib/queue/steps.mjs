#!/usr/bin/env node
// The four steps a landing is made of, each calling the mechanics that already exist.
//
// WHAT THIS FILE IS NOT: a second landing script. `~/Work/missions/land-quick.sh` already merges, regenerates,
// runs a branch's own rows and pushes last, and `land-one2.sh` already parks a compiled branch and times the
// phases. This module is the ADAPTER: it runs them, hands back a machine-readable result, and names every
// wait's cap (law 15) so the runner can turn a timeout into a verdict instead of a hang.
//
// Each step returns {ok, cause, detail} - cause is one of the queue's own words (conflict, own_rows_red,
// policy_refused, stale_sha, other), never prose, so a rejection is actionable without reading a log.
import {execFile} from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import {landCap, capDetail, lastCapSeconds, proofRecordsOf} from './land-cap.mjs';
import {lastRequeueOf} from './journal.mjs';

// The caps. Every one of them turns into `rejected` with the cap named - a wait with no end is the failure law 15
// describes, and the one this file exists not to reproduce. merge and push are git calls (seconds); the LANDING's cap
// is measured from the ledger per plan, not fixed here (./land-cap.mjs, land-free-fleet item 1).
export const CAPS = {merge: 120_000, push: 120_000};

/// The cap of one landing of `request` and how it was reached: the plan's measured time in `repo`'s proof records, a
/// train's two runs, and - after a re-queue that hit a cap - never that same cap again.
export function capFor({repo, request, db = null, train = false}) {
  let lastCapS = 0;
  try { lastCapS = db && request && request.id ? lastCapSeconds(lastRequeueOf(db, request.id)) : 0; } catch { lastCapS = 0; }
  return landCap({records: proofRecordsOf(repo), branch: request.branch, train, lastCapS});
}

// A CHILD GETS A GIT WITHOUT A WORKSPACE. `land-quick.sh` exports GIT_DIR/GIT_WORK_TREE for its own tree,
// and `git -C <dir>` does NOT override them: a runner started from such a shell would answer every
// question about the wrong repository (this is what turned the queue-pin row red inside the queue at q#42
// while it was green by hand). The three variables are removed here, once, for every child.
// Computed per call, not once at load: a caller may set a variable (a fixture does) after this module is
// imported, and a snapshot taken at load time would silently drop it.
function cleanGitEnv() {
  const env = {...process.env};
  for (const key of ['GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES']) delete env[key];
  return env;
}

function run(cmd, args, {timeoutMs, env = {}, cwd = undefined} = {}) {
  return new Promise((resolve) => {
    const child = execFile(cmd, args, {timeout: timeoutMs, cwd, env: {...cleanGitEnv(), ...env}, maxBuffer: 8 * 1024 * 1024},
      (error, stdout, stderr) => {
        const timedOut = Boolean(error && error.killed);
        resolve({code: error ? (error.code ?? 1) : 0, stdout: stdout ?? '', stderr: stderr ?? '', timedOut});
      });
    child.on('error', () => resolve({code: 1, stdout: '', stderr: 'spawn failed', timedOut: false}));
  });
}


/// THE SHA THAT WAS READ IS THE SHA THAT LANDS (Fable 27/11, and v0 hit it today: serve branch was
/// rewritten between the tip check and the merge, so the lander merged bytes nobody submitted).
///
/// `land-quick.sh` takes a branch NAME. This function pins the request sha at a ref of its own and hands the
/// lander THAT ref - so a branch that moves after submit either lands the sha the queue read, or the lander
/// refuses (its own tip check fails) and the request is rejected stale_sha. Never the moved tip.
/// THE PIN KEEPS THE BRANCH FAMILY (Fable 27/11, after v0 stopped q#23 as a foreign commit): land-quick
/// compares the FIRST TWO dash-words of the branch name with the Agent: trailer of each non-merge commit,
/// so a pin named `change/q<id>-<leaf>` reads as family `q<id>-<leaf>` and every landing stops foreign.
/// The id goes on the END: `change/<leaf>-q<id>` keeps the family, and is still unique per request.
export function pinRefName({id, branch}) {
  const leaf = String(branch || "branch").split("/").pop();
  return `change/${leaf}-q${id}`;
}

export async function pinRequest({repo, request}) {
  const ref = pinRefName({id: request.id, branch: request.branch});
  const out = await run("git", ["-C", repo, "update-ref", `refs/heads/${ref}`, request.sha], {timeoutMs: CAPS.merge});
  if (out.code !== 0) return {ok: false, ref, why: (out.stderr || out.stdout || "update-ref failed").trim()};
  const sha = await run("git", ["-C", repo, "rev-parse", `refs/heads/${ref}`], {timeoutMs: CAPS.merge});
  const got = (sha.stdout || "").trim();
  if (got !== request.sha) return {ok: false, ref, why: `the ref ${ref} is ${got}, the request read ${request.sha}`};
  return {ok: true, ref, sha: got};
}
/// The default executor: the mission tree's own lander, which merges in a worktree, runs the branch's own
/// rows, pushes last and prints its phases with `+Ns:` stamps.
/// WHERE THE PIN IS WRITTEN. `land-quick.sh` merges and pushes from ITS OWN tree (`R=$HOME/wasm-agent/checkout`,
/// line 20) by branch NAME, so a ref pinned only in the runner s clone is "no branch" for the lander - the swap
/// steps cloned `~/wasm-agent/q-clone`, which is an independent repository and shares no refs with it. The pin
/// therefore belongs in the lander s tree: `landerRepo` (default: the lander s own default), and `repo` stays the
/// runner s own clone, used only for the resume question "is this sha on main?".
export function landQuick({missionsDir, repo, landerRepo = null, dryRun = false}) {
  const pinRepo = landerRepo || path.join(process.env.HOME || "", "wasm-agent", "checkout");
  const script = path.join(missionsDir, 'land-quick.sh');
  return async ({request, db = null}) => {
    if (!fs.existsSync(script)) return {ok: false, cause: 'other', detail: `no ${script}`};
    // THE SHA THAT WAS READ IS THE SHA THAT LANDS. The lander is given a ref pinned at the request's sha,
    // never the branch name: a branch that moved after submit makes the lander refuse (stale_sha), and a
    // branch that moved and somehow still pointed here cannot make it land bytes nobody read.
    const pin = await pinRequest({repo: pinRepo, request});
    if (!pin.ok) return {ok: false, cause: 'stale_sha', detail: `could not pin ${request.sha.slice(0, 12)}: ${pin.why}`};
    const started = Date.now();
    // NO LAPTOP INSTALL BY DEFAULT (Victor 27/11): the queue pushes and publishes; an install runs only when
    // the request itself asks for one. LQ_NO_INSTALL=1 is the lander s own switch for that (22/11).
    const asksInstall = request.kind === "install" || Number(request.install || 0) === 1;
    // SPAWNED WITH THE DECISION, never inheriting it: the v0 runner exports LQ_NO_INSTALL=1 for EVERY
    // landing, so an empty env here would let that leak in and a request that NAMES an install would still
    // be told not to install (this is what made the queue-pin row red inside the queue and green by hand,
    // q#48 and q#50). Empty means allowed for the lander, which tests `${LQ_NO_INSTALL:-}` = 1.
    const env = asksInstall ? { LQ_NO_INSTALL: '' } : { LQ_NO_INSTALL: '1' };
    const cap = capFor({repo: pinRepo, request, db});
    const out = await run('bash', [script, pin.ref, ...(dryRun ? ['--dry-run'] : [])], {timeoutMs: cap.seconds * 1000, env});
    const text = `${out.stdout}${out.stderr}`;
    const base = {seconds: Math.round((Date.now() - started) / 1000), tail: text.trim().split('\n').slice(-6).join('\n'), cap};
    if (out.timedOut) return {ok: false, cause: 'other', detail: capDetail('land-quick.sh', cap), ...base};
    if (out.code === 0) return {ok: true, cause: null, detail: 'landed', installPending: false, ...base};
    // PUSHED, THEN SOMETHING FAILED AFTER IT. The landing HAPPENED (main moved) and what is left is an
    // install that did not run; calling that "rejected" would send a worker back to redo a landing that is
    // on main, which is what v0 got wrong twice on 27/11. main is the only authority: if the sha is in it,
    // the verdict is landed with install_pending, and the failure text is carried for whoever runs the
    // install.
    const landedAnyway = await mainContains(pinRepo, pin.sha);
    if (landedAnyway) return {ok: true, cause: null, detail: 'landed; install pending', installPending: true, installError: text.trim().split("\n").slice(-3).join(" "), installAsked: asksInstall, ...base};
    // A STALE PROOF IS NOT A POLICY REFUSAL. Measured 08/12: #88 landed, main moved, and #89 was rejected in the
    // SAME SECOND with 'policy_refused' - because the generic /refused/ pattern ran before any stale pattern. The
    // order below is the fix: what the request needs (a fresh proof) is decided before what the sender did wrong.
    const cause = /CONFLICT \(/.test(text) ? 'conflict'
      : /TIP MOVED|proof is for|proven on|stale/i.test(text) ? 'stale_sha'
      : /own tests are red|own rows are red|FAIL /.test(text) ? 'own_rows_red'
      : /REFUSED|refused/.test(text) ? 'policy_refused'
      : 'other';
    const files = (text.match(/CONFLICT \([^)]*\): [^\n]* in (\S+)/g) || []).map((m) => m.split(' in ').pop());
    const rows = (text.match(/own tests are red:\s*([^\n]+)/) || [])[1] || '';
    return {ok: false, cause, detail: text.trim().split('\n').slice(-8).join('\n'), files, rows, ...base};
  };
}

/// THE PROVEN LANDER (change/wa-owns-the-lane, 04/12): the request lands through `landing-queue.mjs land` in the
/// canonical checkout - the proof-based landing (the worker proved this tree; the landing merges and pushes, and
/// retests only what moved since the proof). It runs ONLY inside the lane's own unit: landing-queue refuses `land`
/// to any session and needs land.token, and this step adds nothing that could get round either.
/// The branch NAME is landed (the proof is keyed by branch and tip), so the tip is checked against the request sha
/// right before, and main is asked afterwards whether THIS sha arrived - a branch that moved in between is a
/// rejection, never a landing of bytes nobody proved.
// `script`, `env` and `args` exist for the row (scripts/test-landing-queue-train.mjs) that drives the lane runner against a
// fixture repository; production passes only `canonical`.
// A TRAIN IS HANDED OVER AT ONCE (13/12): `train.with` names the branches started beside this one, so whichever of them
// holds the lease waits for the others (--train-with) and takes them onto its train. A request started with others waits
// for the train before its own turn, so its cap covers two runs: the train's, and its own if it is ejected (land-cap.mjs).
export function landingQueueLand({canonical, script = null, env = {}, args = []}) {
  return async ({request, train = null, db = null}) => {
    const owner = (/(?:^|\s)owner:([A-Za-z0-9._:-]+)/.exec(String(request.note || '')) || [])[1] || '';
    if (!owner) return {ok: false, cause: 'policy_refused', detail: 'the request names no owner: the lane lands only for a leased owner', files: [], rows: ''};
    const tip = await run('git', ['-C', canonical, 'rev-parse', `refs/heads/${request.branch}^{commit}`], {timeoutMs: CAPS.merge});
    const got = (tip.stdout || '').trim();
    if (got !== request.sha) return {ok: false, cause: 'stale_sha', detail: `the branch tip is ${got.slice(0, 12) || '(none)'}, the request read ${request.sha.slice(0, 12)}`};
    const started = Date.now();
    // THE LANE LANDS ON BEHALF OF THE OWNER (04/12): the request note names the leased session (owner:<id>). landing-queue
    // refuses a land with no owner (owner_required), and the lane unit has no session in its environment, so the owner is
    // passed explicitly. The queue still checks that the owner is a live session before it lands anything.
    const others = train && Array.isArray(train.with) ? train.with.filter((b) => b && b !== request.branch) : [];
    const cap = capFor({repo: canonical, request, db, train: others.length > 0});
    const land = ['land', '--branch', request.branch, '--repo', canonical, '--owner', owner];
    // ADMITTED IS OWNED TO THE END (land-free 15/12): the lane admitted this request, so landing-queue does not ask
    // whether its owner is still alive - #205 was approved, then rejected owner_stale after 3631 s of a quiet owner.
    land.push('--lane-admitted', String(request.id));
    const out = await run(process.execPath, [script || path.join(canonical, 'scripts', 'landing-queue.mjs'), ...land,
      ...args, ...(others.length ? ['--train-with', others.join(',')] : []),
      ...(others.length && train.handoffAt ? ['--train-handoff-at', String(train.handoffAt)] : [])],
      {timeoutMs: cap.seconds * 1000, cwd: canonical, env});
    const text = `${out.stdout}${out.stderr}`;
    const base = {seconds: Math.round((Date.now() - started) / 1000), tail: text.trim().split('\n').slice(-6).join('\n'), train: trainDecision(text), cap};
    if (out.timedOut) return {ok: false, cause: 'other', detail: capDetail('landing-queue land', cap), ...base};
    const landed = await mainContains(canonical, request.sha);
    if (landed) return {ok: true, cause: null, detail: 'landed', installPending: false, ...base};
    const cause = /owner_required|owner_stale|owner_ended|owner_unknown|owner_unverifiable|owner_not_a_session_id/.test(text) ? 'policy_refused'
      : /conflict/i.test(text) ? 'conflict'
      : /checks_failed|red/i.test(text) ? 'own_rows_red'
      : /refused/i.test(text) ? 'policy_refused'
      : 'other';
    return {ok: false, cause, detail: text.trim().split('\n').slice(-8).join('\n'), files: [], rows: '', ...base};
  };
}

/// THE TRAIN DECISION OF ONE LANDING, read from what landing-queue land printed: `riding #N` when another landing's train
/// carried it, else its own last `train-decision:` line (holding ..., alone: why, off: why), else null (it never reached
/// the decision: refused at the door, say).
export function trainDecision(text) {
  const rode = /landed on train #(\d+)/.exec(String(text || ''));
  if (rode) return `riding #${rode[1]}`;
  const lines = [...String(text || '').matchAll(/train-decision: ([^\n]+)/g)];
  return lines.length ? lines[lines.length - 1][1].trim() : null;
}

/// A step that does nothing but say it ran. It exists for the rows (which must not push to a real
/// repository) and for a queue that is being brought up on a host with no lander yet.
export function noopStep(name) {
  return async () => ({ok: true, cause: null, detail: `${name}: nothing to do in this configuration`});
}

// WHERE THE BRANCH'S SHA IS. The runner's crash recovery asks main one question - is this sha in it? - and
// this is the one place that shell command lives.
export function mainContains(repo, sha) {
  return run('git', ['-C', repo, 'merge-base', '--is-ancestor', sha, 'origin/main'], {timeoutMs: CAPS.push})
    .then((out) => out.code === 0);
}
