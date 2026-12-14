#!/usr/bin/env node
// What N nodes buy the landing lane, priced with this repository's own measured numbers.
//
//   node scripts/fleet-sim.mjs [--json] [--params <file.json>]
//
// A discrete-event simulation of the lane that lands branches on main. It runs the SAME decisions the prototype
// lane runs (scripts/lib/spec-train.mjs) on a virtual clock, so a policy's throughput and latency can be compared on
// 1, 2, 4, 8 nodes without owning 8 nodes. Every input below is a measurement on this repository (where it was
// measured is beside it); every output is a projection and says so.
//
// Policies:
//   serial      one branch proved on main, then the next (the shape of the last 300 landings: 1 of 299 gaps < 60 s)
//   train       today's golden-path train on one node: up to 6 riders proved once; red -> eject the suspect, re-run
//   spec        speculative candidates on N nodes (best first, spec-train.mjs plan), one node per candidate
//   spec+shard  the same, each candidate's rows split across S nodes (LPT on measured row times)
//
// The model, stated so it can be argued with: a branch is green or red on its own (no interaction reds); a proof's
// time depends only on whether a candidate holds a compiled change (it then needs a build, once per distinct set of
// compiled changes when builds are shared, and the binary checks); nodes are equal; a flaky red is a red.
import fs from 'node:fs';
import {plan, linearPlan, resolve, rebase, candidateKey, prefixPlan, resolvePrefix} from './lib/spec-train.mjs';

const args = process.argv.slice(2);
const flag = n => args.includes(n);
const opt = (n, d) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : d; };

const DEFAULTS = {
  // 14/12 on a 4-core box (scripts/fleet-measure.mjs over one real fast.sh run): whole-suite proof shape (every
  // Lua row + the 9 core checks) 320 s wall, 1087 s summed; the 74 checks that start wa 431 s wall, 1084 s summed;
  // incremental build in a warm lane tree 219 s (12/12); cold 643 s (14/12).
  rows_s: 320, binary_checks_s: 431, build_s: 219,
  // per shard: fast.sh's own start (7 s, measured twice), a warm tree's checkout (0.1-1 s), a shared build's unpack
  // (0.8 s for 33 MB) and the fetch, rounded up.
  shard_overhead_s: 10,
  // rows time when split over S shards: the LPT makespan of the measured times. It stops falling at 3 shards because
  // one item bounds it (test-sqlite-busy.lua 125 s; esc-stops-pty 202 s for the binary checks).
  rows_by_shards: {1: 320, 2: 170, 3: 135, 4: 135, 6: 135, 8: 135},
  binary_by_shards: {1: 431, 2: 226, 3: 212, 4: 212, 6: 212, 8: 212},
  // 280 landings 30/11-14/12: 24% changed rust/.
  p_compiled: 0.24,
  // 13/12: 26 refusals in 82 landing attempts (32% red at the lane, before the worker hand-off check).
  p_red: 0.32,
  hours: 24, backlog: 3000, seed: 7,
  merge_push_s: 5,
};
const P = {...DEFAULTS, ...(opt('--params') ? JSON.parse(fs.readFileSync(opt('--params'), 'utf8')) : {})};

function rng(seed) { let s = seed >>> 0; return () => { s = (s * 1664525 + 1013904223) >>> 0; return s / 2 ** 32; }; }

function byShards(table, s) {
  const ks = Object.keys(table).map(Number).sort((a, b) => a - b);
  let best = table[ks[0]];
  for (const k of ks) if (k <= s) best = table[k];
  return best;
}

// One run of one policy. Returns {landed, red, perHour, latency_p50_min, latency_p90_min, nodeBusy}.
function simulate({policy, nodes, shards = 1, pRed = P.p_red, pBelief = 1 - pRed, arrivalsPerHour = null,
  shareBuilds = true, binaryChecks = true, seed = P.seed, group = 0, classAgeS = 1800}) {
  const rand = rng(seed);
  const horizon = P.hours * 3600;
  // branches: id, arrives, green (truth), compiled
  const branches = [];
  if (arrivalsPerHour) {
    let t = 0; let i = 0;
    while (t < horizon) { t += -Math.log(1 - rand()) * 3600 / arrivalsPerHour; branches.push({id: `b${i++}`, arrives: t}); }
  } else {
    for (let i = 0; i < P.backlog; i++) branches.push({id: `b${i}`, arrives: 0});
  }
  for (const b of branches) { b.green = rand() >= pRed; b.compiled = rand() < P.p_compiled; }
  const byId = new Map(branches.map(b => [b.id, b]));

  let clock = 0;
  let state = {queue: [], known: new Map(), inflight: new Set()};
  let next = 0; // next branch to arrive
  const free = () => nodes - busy;
  let busy = 0; let busySeconds = 0;
  const events = []; // {t, key}
  const builds = new Set(); // compiled sets already built (shared cache)
  let landed = 0; let red = 0; let landedCompiled = 0; const lat = [];
  const trainState = {running: false};
  const landedAll = [];

  const proofSeconds = included => {
    const comp = included.filter(id => byId.get(id).compiled);
    let s = byShards(P.rows_by_shards, shards) + (shards > 1 ? P.shard_overhead_s : 0) + P.merge_push_s;
    if (comp.length) {
      const key = comp.slice().sort().join(',');
      if (!shareBuilds || !builds.has(key)) { s += P.build_s; if (shareBuilds) builds.add(key); }
      if (binaryChecks) s += byShards(P.binary_by_shards, shards);
    }
    return s;
  };
  const truth = included => included.every(id => byId.get(id).green) ? 'green' : 'red';

  const start = cands => {
    for (const c of cands) {
      const key = candidateKey(c.included);
      const dur = proofSeconds(c.included);
      state.inflight.add(key);
      busy += shards; busySeconds += dur * shards;
      // the event carries the ABSOLUTE tree (everything landed so far + the candidate), because main moves while it runs
      events.push({t: clock + dur, abs: [...landedAll, ...c.included]});
    }
  };

  const settle = () => {
    for (let guard = 0; guard < 100; guard++) { if (!settleOnce()) return; }
  };
  const settleOnce = () => {
    const r = policy.startsWith('batch') ? resolvePrefix(state) : resolve(state);
    if (!r.decided) return false;
    for (const id of r.landed) { if (byId.get(id).compiled) landedCompiled++; landed++; lat.push(clock - byId.get(id).arrives); landedAll.push(id); }
    red += r.red.length;
    state = rebase(state, r.landed, r.red);
    return true;
  };

  const schedule = () => {
    if (policy === 'train') {
      // one node, one train at a time: up to 6 riders; green lands all; red ejects the first red rider and re-runs.
      if (trainState.running || !state.queue.length) return;
      const riders = state.queue.slice(0, 6).map(b => b.id);
      trainState.running = true;
      const dur = proofSeconds(riders);
      busy += 1; busySeconds += dur;
      events.push({t: clock + dur, train: riders});
      return;
    }
    const width = Math.floor(free() / shards);
    if (width <= 0 || !state.queue.length) return;
    if (policy === 'serial' && state.inflight.size) return;
    // batch-class: the lane may choose the order (it only has to be ONE order): branches with no compiled change go
    // first, so a Lua train never waits for a build and the binary checks; a compiled branch that waited past
    // classAgeS goes first anyway, so nothing starves. The order is decided at plan time and only for branches not
    // yet in a known or running candidate, so results already in stay valid.
    if (policy === 'batch-class') {
      const fixed = new Set();
      for (const k of [...state.known.keys(), ...state.inflight]) for (const id of k.split('+')) fixed.add(id);
      const head = []; const tail = [];
      let i = 0;
      while (i < state.queue.length && fixed.has(state.queue[i].id)) head.push(state.queue[i++]);
      for (; i < state.queue.length; i++) tail.push(state.queue[i]);
      const rank = b => { const x = byId.get(b.id); return x.compiled && clock - x.arrives < classAgeS ? 1 : 0; };
      tail.sort((a, b) => rank(a) - rank(b) || byId.get(a.id).arrives - byId.get(b.id).arrives || (+a.id.slice(1)) - (+b.id.slice(1)));
      state.queue = [...head, ...tail];
    }
    const queue = state.queue.map(b => ({id: b.id, p: pBelief}));
    const cands = policy === 'serial'
      ? linearPlan({queue: queue.slice(0, 1), known: state.known, inflight: state.inflight, width: 1})
      : policy.startsWith('batch') ? prefixPlan({queue, known: state.known, inflight: state.inflight, width, group: group || null})
      : plan({queue, known: state.known, inflight: state.inflight, width});
    start(cands);
  };

  for (;;) {
    while (next < branches.length && branches[next].arrives <= clock) state.queue.push({id: branches[next++].id});
    schedule();
    events.sort((a, b) => a.t - b.t);
    const nextArrival = next < branches.length ? branches[next].arrives : Infinity;
    const ev = events[0];
    const t = Math.min(ev ? ev.t : Infinity, nextArrival);
    if (!isFinite(t) || t > horizon) break;
    clock = t;
    if (ev && ev.t === t) {
      events.shift();
      if (ev.train) {
        busy -= 1; trainState.running = false;
        if (ev.train.every(id => byId.get(id).green)) {
          for (const id of ev.train) { if (byId.get(id).compiled) landedCompiled++; landed++; lat.push(clock - byId.get(id).arrives); }
          state.queue = state.queue.filter(b => !ev.train.includes(b.id));
        } else {
          // the suspect is the first red rider (trainSuspect by reach; assumed always right here: optimistic)
          const bad = ev.train.find(id => !byId.get(id).green);
          red++; state.queue = state.queue.filter(b => b.id !== bad);
        }
      } else {
        busy -= shards;
        // relative to today's main: a candidate planned before a landing is still the right tree when it starts
        // with everything that landed since; otherwise its main is gone and the result is dropped.
        const prefixOk = landedAll.every((id, i) => ev.abs[i] === id);
        if (prefixOk && ev.abs.length > landedAll.length) {
          const rel = ev.abs.slice(landedAll.length);
          state.inflight.delete(candidateKey(rel));
          state.known.set(candidateKey(rel), truth(ev.abs));
          settle();
        }
      }
    }
  }
  lat.sort((a, b) => a - b);
  const q = f => lat.length ? Math.round(lat[Math.min(lat.length - 1, Math.floor(f * lat.length))] / 60) : null;
  return {policy, nodes, shards, landed, red, compiledShare: landed ? +(landedCompiled / landed).toFixed(2) : 0, perHour: +(landed / P.hours).toFixed(1),
    latency_p50_min: q(0.5), latency_p90_min: q(0.9), nodeBusy: +(busySeconds / (nodes * horizon)).toFixed(2)};
}

if (opt('--one')) { const [policy, nodes, shards, pRed] = opt('--one').split(','); console.log(simulate({policy, nodes: +nodes, shards: +shards, pRed: +pRed})); process.exit(0); }
const scenarios = [];
for (const pRed of [P.p_red, 0.05]) {
  const label = pRed === P.p_red ? `red ${Math.round(pRed * 100)}% at the lane (13/12)` : 'red 5% (every branch pre-proven by its own writer, projected)';
  const rows = [];
  rows.push(simulate({policy: 'serial', nodes: 1, pRed}));
  rows.push(simulate({policy: 'train', nodes: 1, pRed}));
  for (const n of [2, 4, 8]) rows.push(simulate({policy: 'spec', nodes: n, pRed}));
  for (const n of [1, 2, 4, 8]) rows.push(simulate({policy: 'batch', nodes: n, pRed}));
  for (const [n, s] of [[4, 2], [8, 2], [8, 4]]) rows.push(simulate({policy: 'batch', nodes: n, shards: s, pRed}));
  for (const [n, s] of [[4, 1], [8, 2]]) rows.push(simulate({policy: 'batch-class', nodes: n, shards: s, pRed}));
  rows.push({...simulate({policy: 'batch', nodes: 4, pRed, shareBuilds: false}), note: 'no shared builds'});
  rows.push({...simulate({policy: 'batch', nodes: 4, pRed, binaryChecks: false}), note: 'binary checks after landing (today\'s main)'});
  scenarios.push({label, capacity: rows});
  // latency at today's arrival rate (about 2 an hour at peak days) and at 6 an hour
  const lat = [];
  for (const rate of [2, 6, 12]) {
    for (const [policy, n, s] of [['serial', 1, 1], ['train', 1, 1], ['batch', 4, 1], ['batch', 8, 2], ['batch-class', 8, 2]]) {
      lat.push({rate, ...simulate({policy, nodes: n, shards: s, pRed, arrivalsPerHour: rate})});
    }
  }
  scenarios.push({label: label + ', latency at an arrival rate', latency: lat});
}

if (flag('--json')) { console.log(JSON.stringify({params: P, scenarios}, null, 2)); process.exit(0); }
console.log(`fleet-sim: ${P.hours} h, proof ${P.rows_s} s rows, +${P.build_s} s build and +${P.binary_checks_s} s binary checks for the ${Math.round(P.p_compiled * 100)}% compiled changes; every number below is projected`);
for (const s of scenarios) {
  console.log(`\n${s.label}`);
  if (s.capacity) {
    console.log('  policy       nodes shards  landed/h  red  node busy  compiled share');
    for (const r of s.capacity) console.log(`  ${r.policy.padEnd(12)} ${String(r.nodes).padStart(5)} ${String(r.shards).padStart(6)} ${String(r.perHour).padStart(9)} ${String(r.red).padStart(4)} ${String(r.nodeBusy).padStart(10)} ${String(r.compiledShare).padStart(9)}${r.note ? '  ' + r.note : ''}`);
  } else {
    console.log('  arrivals/h  policy  nodes shards  landed/h  p50 min  p90 min');
    for (const r of s.latency) console.log(`  ${String(r.rate).padStart(10)}  ${r.policy.padEnd(11)} ${String(r.nodes).padStart(5)} ${String(r.shards).padStart(6)} ${String(r.perHour).padStart(9)} ${String(r.latency_p50_min).padStart(8)} ${String(r.latency_p90_min).padStart(8)}`);
  }
}
