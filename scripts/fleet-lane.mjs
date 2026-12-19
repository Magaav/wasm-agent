#!/usr/bin/env node
// THE FLEET LANE: one writer of main, many provers. The prototype of the lane that lands across nodes.
//
//   node scripts/fleet-lane.mjs --board <dir> --repo <lane clone> --mirror <bare repo provers fetch from>
//        --queue <file> [--items <tsv>] [--shards 1] [--p-green 0.9] [--policy batch|spec] [--ttl-ms 15000]
//        [--until-empty] [--log <jsonl>]
//
// What stays exactly as it is today: ONE process writes main, by fast-forward only, in one order (FACTORY.md rule 10;
// on the fleet this process runs under the landing lease, scripts/landing-queue.mjs). What changes: the lane no longer
// proves anything itself. It builds the merge commits it would push - main+B1, main+B1+B2, ... (scripts/lib/
// spec-train.mjs decides which) - publishes each as refs/spec/<id> in the mirror, and posts one job per shard of each
// candidate on the board. Any node proves any job. When the longest green prefix is known, main moves to that
// candidate's commit: the commit that was proved is the commit that lands, byte for byte, with no second run.
//
// --queue is a file of branch names in landing order, one per line, appended by whoever hands work in (the lane
// runner, a READY file, a claude/* branch the lane fetched). An optional second word is the chance the branch is green
// (0..1), e.g. 0.95 for a branch its writer already proved on a recent main.
// --items is the proof's items with their measured seconds ("name<TAB>seconds"), split across --shards by LPT.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {spawnSync} from 'node:child_process';
import {board as openBoard} from './lib/fleet-board.mjs';
import {candidateKey, prefixPlan, resolvePrefix, plan as treePlan, resolve as treeResolve, rebase, shardLPT} from './lib/spec-train.mjs';

const args = process.argv.slice(2);
const opt = (n, d) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : d; };
const flag = n => args.includes(n);
const B = openBoard(opt('--board'));
const repo = path.resolve(opt('--repo'));
const mirror = opt('--mirror');
const queueFile = opt('--queue');
const shards = Math.max(1, Number(opt('--shards', 1)));
const pDefault = Number(opt('--p-green', 0.9));
const policy = opt('--policy', 'batch');
const ttl = Number(opt('--ttl-ms', 15000));
const untilEmpty = flag('--until-empty');
const logFile = opt('--log');
const remote = opt('--remote', 'origin');
const items = opt('--items') ? fs.readFileSync(opt('--items'), 'utf8').split('\n').filter(Boolean).map(l => { const [name, s] = l.split('\t'); return {name, seconds: Number(s) || 1}; }) : [{name: 'all', seconds: 1}];
const started = Date.now();
const say = m => console.log(`lane: +${((Date.now() - started) / 1000).toFixed(1)}s ${m}`);
const log = rec => { if (logFile) fs.appendFileSync(logFile, JSON.stringify({t: (Date.now() - started) / 1000, ...rec}) + '\n'); };
const git = (...a) => spawnSync('git', ['-C', repo, ...a], {encoding: 'utf8'});
const gitOk = (...a) => { const r = git(...a); if (r.status !== 0) throw new Error(`git ${a.join(' ')}: ${r.stderr.trim()}`); return r.stdout.trim(); };

// ---- state ------------------------------------------------------------------------------------------------------------
let main = gitOk('rev-parse', `${remote}/main`);
let state = {queue: [], known: new Map(), inflight: new Set()};
const cands = new Map();   // relKey -> {abs, commit, jobs: [ids], shardsLeft, failed: []}
const commits = new Map(); // absKey -> commit (merge cache: a candidate's commit never changes)
const landedAll = [];
const pOf = new Map();
let queueLines = 0;
const absKey = rel => candidateKey([...landedAll, ...rel]);
const ident = {GIT_AUTHOR_NAME: 'wa fleet lane', GIT_AUTHOR_EMAIL: 'lane@wa.invalid', GIT_COMMITTER_NAME: 'wa fleet lane', GIT_COMMITTER_EMAIL: 'lane@wa.invalid'};

function readQueue() {
  let lines = [];
  try { lines = fs.readFileSync(queueFile, 'utf8').split('\n').filter(l => l.trim()); } catch {}
  for (const l of lines.slice(queueLines)) {
    const [b, p] = l.trim().split(/\s+/);
    const f = git('fetch', '-q', remote, `+refs/heads/${b}:refs/remotes/${remote}/${b}`);
    if (f.status !== 0) { say(`queue: ${b} has no branch on ${remote}; skipped`); log({ev: 'skip', branch: b}); continue; }
    pOf.set(b, p ? Number(p) : pDefault);
    state.queue.push({id: b});
    log({ev: 'arrive', branch: b});
  }
  queueLines = lines.length;
}

// The merge commit of a candidate, built on the commit of its parent candidate (so main+A+B is main+A, then B):
// deterministic (fixed identity, the branch tip's own date), so the same candidate is the same sha on any rebuild.
function buildCommit(abs) {
  const key = candidateKey(abs);
  if (commits.has(key)) return commits.get(key);
  const base = abs.length === landedAll.length + 1 ? main : buildCommit(abs.slice(0, -1));
  if (!base || base === 'conflict') { commits.set(key, 'conflict'); return 'conflict'; }
  const b = abs[abs.length - 1];
  const tip = `${remote}/${b}`;
  const date = gitOk('log', '-1', '--format=%cI', tip);
  const subject = gitOk('log', '-1', '--format=%s', tip);
  gitOk('checkout', '-q', '--detach', '-f', base);
  const m = spawnSync('git', ['-C', repo, 'merge', '-q', '--no-ff', '-m', `merge(${b}): ${subject}`, tip],
    {encoding: 'utf8', env: {...process.env, ...ident, GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date}});
  if (m.status !== 0) { git('merge', '--abort'); commits.set(key, 'conflict'); return 'conflict'; }
  const sha = gitOk('rev-parse', 'HEAD');
  commits.set(key, sha);
  return sha;
}

function startCandidate(rel) {
  const relK = candidateKey(rel);
  const abs = [...landedAll, ...rel];
  const commit = buildCommit(abs);
  if (commit === 'conflict') {
    state.known.set(relK, 'red');
    say(`candidate ${relK}: ${rel[rel.length - 1]} does not merge onto it - red (conflict), no proof needed`);
    log({ev: 'result', candidate: absKey(rel), verdict: 'red', why: 'conflict'});
    return;
  }
  const id = crypto.createHash('sha256').update(candidateKey(abs)).digest('hex').slice(0, 12);
  const ref = `refs/spec/${id}`;
  const p = spawnSync('git', ['-C', repo, 'push', '-q', '-f', mirror, `${commit}:${ref}`], {encoding: 'utf8'});
  if (p.status !== 0) throw new Error(`mirror push: ${p.stderr}`);
  const split = shardLPT(items, Math.min(shards, items.length));
  const jobs = [];
  split.shards.forEach((s, i) => {
    const jobId = `${id}-s${i + 1}`;
    B.post({id: jobId, candidate: candidateKey(abs), commit, ref, shard: i + 1, shards: split.shards.length, items: s.items, priority: rel.length});
    jobs.push(jobId);
  });
  cands.set(relK, {abs, commit, jobs, left: new Set(jobs), failed: []});
  state.inflight.add(relK);
  say(`candidate ${relK} at ${commit.slice(0, 12)}: ${jobs.length} job(s) posted`);
  log({ev: 'start', candidate: candidateKey(abs), commit, jobs: jobs.length});
}

function collect() {
  let changed = false;
  for (const [relK, c] of cands) {
    for (const j of [...c.left]) {
      const r = B.readResult(j);
      if (!r) continue;
      c.left.delete(j);
      if (r.verdict === 'red') c.failed.push(...(r.failed.length ? r.failed : [`${j} (exit, no names)`]));
    }
    const done = c.failed.length || !c.left.size;
    if (!done) continue;
    const verdict = c.failed.length ? 'red' : 'green';
    for (const j of c.left) B.cancel(j); // a red shard decides the candidate: stop the others
    cands.delete(relK); state.inflight.delete(relK); state.known.set(relK, verdict);
    say(`candidate ${relK}: ${verdict}${c.failed.length ? ` (${c.failed.join(', ')})` : ''}`);
    log({ev: 'result', candidate: candidateKey(c.abs), verdict, failed: c.failed});
    changed = true;
  }
  return changed;
}

function land() {
  const r = policy === 'spec' ? treeResolve(state) : resolvePrefix(state);
  if (!r.decided) return false;
  if (r.landed.length) {
    const commit = commits.get(candidateKey([...landedAll, ...r.landed]));
    const p = git('push', '-q', remote, `${commit}:refs/heads/main`); // fast-forward only: never forced
    if (p.status !== 0) throw new Error(`main did not move to ${commit}: ${p.stderr.trim()} - the lane stops; nothing else may write main`);
    main = commit;
    spawnSync('git', ['-C', repo, 'push', '-q', '-f', mirror, `${commit}:refs/heads/main`]);
    landedAll.push(...r.landed);
    say(`LANDED ${r.landed.join(', ')} -> main ${commit.slice(0, 12)}`);
    log({ev: 'land', branches: r.landed, commit});
  }
  for (const b of r.red) { say(`RED ${b}: handed back to its writer`); log({ev: 'eject', branch: b}); }
  // re-base everything on the new main; candidates that are no longer on any possible path are cancelled
  const before = new Map(cands);
  state = rebase(state, r.landed, r.red);
  cands.clear();
  const prefix = candidateKey(r.landed);
  for (const [k, c] of before) {
    const nk = !r.landed.length ? k : k.startsWith(prefix + '+') ? k.slice(prefix.length + 1) : null;
    const dead = !nk || r.red.some(b => nk.split('+').includes(b));
    if (dead) { for (const j of c.left) B.cancel(j); log({ev: 'cancel', candidate: candidateKey(c.abs)}); continue; }
    cands.set(nk, c);
  }
  state.inflight = new Set(cands.keys());
  return true;
}

function schedule() {
  const live = B.liveNodes(ttl).length;
  const busyJobs = B.pending() + B.claimedCount();
  const width = Math.floor(Math.max(0, live - busyJobs) / shards);
  if (!width || !state.queue.length) return;
  const queue = state.queue.map(b => ({id: b.id, p: pOf.get(b.id) ?? pDefault}));
  const next = policy === 'spec' ? treePlan({queue, known: state.known, inflight: state.inflight, width})
    : prefixPlan({queue, known: state.known, inflight: state.inflight, width});
  for (const c of next) startCandidate(c.included);
}

say(`main ${main.slice(0, 12)}, policy ${policy}, ${shards} shard(s) per candidate, ${items.length} proof item(s)`);
for (;;) {
  readQueue();
  for (const back of B.sweep(ttl)) { say(`job ${back.id} put back: ${back.from} stopped heartbeating`); log({ev: 'requeue', job: back.id, from: back.from}); }
  collect();
  while (land()) { /* several decisions can be ready at once */ }
  schedule();
  if (untilEmpty && !state.queue.length && !cands.size) break;
  await new Promise(r => setTimeout(r, 200));
}
say(`queue empty: landed ${landedAll.length} branch(es); main ${main.slice(0, 12)}`);
log({ev: 'done', landed: landedAll, main});
