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
const tree = path.resolve(opt('--tree'));
const cmd = opt('--cmd');
const ttl = Number(opt('--ttl-ms', 15000));
const beatMs = Number(opt('--beat-ms', 2000));
const idleExit = Number(opt('--idle-exit-s', 0));
const have = new Set(String(opt('--env-fingerprint', '')).split(/[ ,]+/).filter(Boolean));
const say = m => console.log(`prove[${node}]: ${m}`);
const git = (...a) => spawnSync('git', ['-C', tree, ...a], {encoding: 'utf8'});

if (!fs.existsSync(path.join(tree, '.git'))) {
  const r = spawnSync('git', ['clone', '-q', '--no-checkout', mirror, tree], {encoding: 'utf8'});
  if (r.status !== 0) { say(`cannot clone ${mirror}: ${r.stderr.trim()}`); process.exit(2); }
}
const accepts = job => (job.needs || []).every(w => have.has(w));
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
  // fetch exactly the commit the lane built, by the ref the lane published for it
  let r = git('fetch', '-q', mirror, `+${job.ref}:${job.ref}`);
  if (r.status === 0) r = git('checkout', '-q', '--detach', '-f', job.commit);
  if (r.status === 0) git('clean', '-fdq', '-e', '.wa-fleet');
  if (r.status !== 0) {
    clearInterval(hb); current = null;
    // not a verdict on the code: put it back for another node
    say(`could not materialise ${job.commit.slice(0, 12)}: ${String(r.stderr).trim().split('\n').pop()}; putting it back`);
    try { fs.renameSync(claim, path.join(B.dir, 'jobs', `${job.id}.json`)); } catch {}
    return;
  }
  const work = path.join(tree, '.wa-fleet'); fs.mkdirSync(work, {recursive: true});
  const items = path.join(work, `items-${job.id}`); const failed = path.join(work, `failed-${job.id}`);
  fs.writeFileSync(items, job.items.join('\n') + '\n'); fs.rmSync(failed, {force: true});
  const child = spawn('bash', ['-c', cmd], {cwd: tree, stdio: ['ignore', 'pipe', 'pipe'], detached: true,
    env: {...process.env, WA_FLEET_ITEMS: items, WA_FLEET_FAILED: failed, WA_FLEET_SHARD: `${job.shard}/${job.shards}`, WA_FLEET_JOB: job.id}});
  let tail = '';
  const keep = d => { tail = (tail + d).slice(-4000); };
  child.stdout.on('data', keep); child.stderr.on('data', keep);
  const watch = setInterval(() => { if (B.cancelled(job.id)) { try { process.kill(-child.pid, 'SIGTERM'); } catch {} } }, 500);
  const code = await new Promise(res => child.on('close', c => res(c)));
  clearInterval(watch); clearInterval(hb);
  const cancelled = B.cancelled(job.id);
  let names = [];
  try { names = fs.readFileSync(failed, 'utf8').split('\n').filter(Boolean); } catch {}
  const res = {id: job.id, candidate: job.candidate, commit: job.commit, node, shard: job.shard,
    verdict: cancelled ? 'cancelled' : code === 0 ? 'green' : 'red', failed: names, seconds: (Date.now() - started) / 1000,
    tail: code === 0 ? '' : tail.split('\n').slice(-6).join('\n')};
  const won = B.result(claim, res);
  say(`${job.id}: ${res.verdict} in ${res.seconds.toFixed(1)} s${names.length ? ` (${names.join(', ')})` : ''}${won ? '' : ' - a result was already in; this one is dropped'}`);
  current = null; idleSince = Date.now();
}

for (;;) {
  const taken = B.take(node, accepts);
  if (taken) { await proveOne(taken); continue; }
  if (idleExit && Date.now() - idleSince > idleExit * 1000) break;
  await new Promise(r => setTimeout(r, 200));
}
clearInterval(beat);
say('idle; exiting');
