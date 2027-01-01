#!/usr/bin/env node
// A PROVER: one node's half of the fleet lane. It takes proof jobs off the board, proves exactly the commit the lane
// built (never a tip, never its own merge), and posts the verdict once.
//
//   node scripts/fleet-prove.mjs --board <dir> --node <name> --mirror <git url> --tree <dir> --cmd '<proof command>'
//        [--ttl-ms 15000] [--beat-ms 2000] [--idle-exit-s 0] [--env-fingerprint <words>]
//
// --tree is this node's ONE fixed proof worktree: it stays warm (its build target and scratch survive between jobs),
// which is the measured reason the golden path keeps one lane tree (12/12: a fresh tree rebuilt wasmtime and
// cranelift every time). The proof command runs in it with:
//   WA_FLEET_ITEMS   a file with this shard's rows and checks, one per line (what WA_FAST_ROWS takes)
//   WA_FLEET_FAILED  where the command writes the names that failed, one per line (what WA_SHIP_FAILED takes)
//   WA_FLEET_SHARD   "<i>/<n>"
// and its exit code is the verdict: 0 green, anything else red. A node whose environment cannot prove a job (no
// wasi-sdk, another OS) refuses it by fingerprint instead of proving it red: --env-fingerprint lists the words it has,
// a job's `needs` lists the words it requires.
// --verification-state DIR instead of --tree: opt-in private slots on this worker.
// --mirror must then be an absolute node-local repository with the published refs.
import {fileURLToPath} from 'node:url';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawn, spawnSync} from 'node:child_process';
import {board as openBoard} from './lib/fleet-board.mjs';

const args = process.argv.slice(2);
const opt = (n, d) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : d; };
const B = openBoard(opt('--board'));
const node = opt('--node', os.hostname());
const mirror = opt('--mirror');
const state = opt('--verification-state');
if (args.includes('--verification-state') && (!state || !path.isAbsolute(state))) throw Error('expected absolute pool state');
const pool = state && [fileURLToPath(new URL('../factory/verification-pool.py', import.meta.url)), '--state', state];
if (pool && !path.isAbsolute(mirror)) throw Error('the pool needs a node-local mirror');
const tree = pool ? null : path.resolve(opt('--tree'));
const cmd = opt('--cmd');
const ttl = Number(opt('--ttl-ms', 15000));
const beatMs = Number(opt('--beat-ms', 2000));
const idleExit = Number(opt('--idle-exit-s', 0));
const have = new Set(String(opt('--env-fingerprint', '')).split(/[ ,]+/).filter(Boolean));
const say = m => console.log(`prove[${node}]: ${m}`);
const git = (...a) => spawnSync('git', ['-C', tree, ...a], {encoding: 'utf8'});

if (!pool && !fs.existsSync(path.join(tree, '.git'))) {
  const r = spawnSync('git', ['clone', '-q', '--no-checkout', mirror, tree], {encoding: 'utf8'});
  if (r.status !== 0) { say(`cannot clone ${mirror}: ${r.stderr.trim()}`); process.exit(2); }
}
let retryAt = 0;
const accepts = job => Date.now() >= retryAt && (job.needs || []).every(w => have.has(w));
const announce = busy => B.announce(node, {cores: os.cpus().length, busy, fingerprint: [...have]});

let idleSince = Date.now();
announce(null);
const beat = setInterval(() => announce(current ? current.job.id : null), beatMs);
let current = null;

async function proveOne(taken) {
  const {job, claim} = taken;
  current = taken;
  const started = Date.now();
  const hb = setInterval(() => B.heartbeat(claim), beatMs);
  say(`took ${job.id} (${job.candidate}, shard ${job.shard}/${job.shards}, ${job.items.length} items) at ${job.commit.slice(0, 12)}`);
  const putBack = reason => {
    clearInterval(hb); current = null;
    say(`could not prove ${job.commit.slice(0, 12)}: ${reason}; putting it back`);
    try { fs.renameSync(claim, path.join(B.dir, 'jobs', `${job.id}.json`)); } catch {}
  };
  const env = {...process.env, WA_FLEET_SHARD: `${job.shard}/${job.shards}`, WA_FLEET_JOB: job.id};
  let child;
  if (pool) {
    child = spawn('python3', [...pool, 'run', '--repo', mirror, '--commit', job.commit, '--owner', `${node}:${job.id}`,
      '--fleet-ref', job.ref, '--', 'bash', '-c', cmd], {detached: true, env});
    child.stdin.on('error', () => {}); // early refusal closes the pipe before reading items
    child.stdin.end(job.items.join('\n') + '\n');
    child.on('error', error => say(String(error)));
  } else {
    // Legacy fixed tree, never used as a fallback for a refused slot.
    let r = git('fetch', '-q', mirror, `+${job.ref}:${job.ref}`);
    if (r.status === 0) r = git('checkout', '-q', '--detach', '-f', job.commit);
    if (r.status === 0) git('clean', '-fdq', '-e', '.wa-fleet');
    if (r.status !== 0) return putBack(String(r.stderr).trim().split('\n').pop());
    const work = path.join(tree, '.wa-fleet'); fs.mkdirSync(work, {recursive: true});
    env.WA_FLEET_ITEMS = path.join(work, `items-${job.id}`);
    env.WA_FLEET_FAILED = path.join(work, `failed-${job.id}`);
    fs.writeFileSync(env.WA_FLEET_ITEMS, job.items.join('\n') + '\n'); fs.rmSync(env.WA_FLEET_FAILED, {force: true});
    child = spawn('bash', ['-c', cmd], {cwd: tree, stdio: ['ignore', 'pipe', 'pipe'], detached: true, env});
  }
  let tail = '';
  const keep = d => { tail = (tail + d).slice(-4000); };
  let answer = '';
  child.stdout.on('data', pool ? d => { answer += d; } : keep); child.stderr.on('data', keep);
  const watch = setInterval(() => { if (B.cancelled(job.id)) { try { process.kill(-child.pid, 'SIGTERM'); } catch {} } }, 500);
  const code = await new Promise(res => child.on('close', c => res(c)));
  clearInterval(watch); clearInterval(hb);
  const cancelled = B.cancelled(job.id);
  let names = [];
  if (pool) {
    let report;
    try { report = JSON.parse(answer); } catch {}
    say(`verification: ${answer.trim() || tail}`);
    if (!cancelled && (report?.refused || !Array.isArray(report?.failed) || code === null)) {
      putBack(report?.refused || 'no slot report');
      retryAt = Date.now() + 1000;
      return;
    }
    names = report?.failed || [];
  } else {
    try { names = fs.readFileSync(env.WA_FLEET_FAILED, 'utf8').split('\n').filter(Boolean); } catch {}
  }
  const res = {id: job.id, candidate: job.candidate, commit: job.commit, node, shard: job.shard,
    verdict: cancelled ? 'cancelled' : code === 0 ? 'green' : 'red', failed: names, seconds: (Date.now() - started) / 1000,
    tail: code === 0 ? '' : tail.split('\n').slice(-6).join('\n')};
  const won = B.result(claim, res);
  say(`${job.id}: ${res.verdict} in ${res.seconds.toFixed(1)} s${names.length ? ` (${names.join(', ')})` : ''}${won ? '' : ' - a result was already in; this one is dropped'}`);
  current = null; idleSince = Date.now();
}

// Keep claim heartbeats moving even through a slow disk walk or a long proof. One pass at a time.
const reconcileMs = Number(opt('--reconcile-ms', 60000));
if (pool && (!Number.isSafeInteger(reconcileMs) || reconcileMs < 100 || reconcileMs > 2147483647)) {
  throw Error('expected --reconcile-ms between 100 and 2147483647');
}
let sweeping = false;
const sweep = pool && setInterval(() => {
  if (sweeping) return;
  sweeping = true;
  const child = spawn('python3', [...pool, 'reconcile', '--apply'], {stdio: ['ignore', 'ignore', 'pipe']});
  let output = '';
  child.stderr.on('data', chunk => { output += chunk; });
  child.on('error', error => { output += error; });
  child.on('close', code => {
    sweeping = false;
    say(`reconcile (${code}): ${output.trim()}`);
  });
}, reconcileMs);
for (;;) {
  const taken = B.take(node, accepts);
  if (taken) { await proveOne(taken); continue; }
  if (idleExit && Date.now() - idleSince > idleExit * 1000) break;
  await new Promise(r => setTimeout(r, 200));
}
clearInterval(beat);
clearInterval(sweep);
say('idle; exiting');
