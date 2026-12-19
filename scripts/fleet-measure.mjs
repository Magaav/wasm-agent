#!/usr/bin/env node
// From one real run to the numbers the fleet plan rests on.
//
//   node scripts/fleet-measure.mjs --rows <fast result json> --rows-wall <s> [--bin <fast result json> --bin-wall <s>]
//        [--overhead <s>] [--items-out <tsv>] [--params-out <json>]
//
// Reads scripts/fast.sh's own result records (scripts/fast-result.mjs: one entry per row or check with its ms) and
// prints what a proof would take if its items were split across 1..8 nodes like this one (LPT, scripts/lib/
// spec-train.mjs). A node runs its share with the same pool it had here, so a shard's time is its items' summed
// seconds divided by the parallelism this run actually reached (summed row seconds / wall), never less than its
// longest item, plus the per-shard overhead. Output: a table, the items file the lane splits by, and a params file
// scripts/fleet-sim.mjs reads.
import fs from 'node:fs';
import {shardLPT} from './lib/spec-train.mjs';

const args = process.argv.slice(2);
const opt = (n, d) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : d; };
const overhead = Number(opt('--overhead', 0));

function load(file, wall) {
  const d = JSON.parse(fs.readFileSync(file, 'utf8'));
  const items = d.checks.filter(c => c.status !== 'skip' && c.ms > 0).map(c => ({name: c.section === 'lua' ? c.name.replace(/^scripts\//, '') : `check:${c.name}`, seconds: c.ms / 1000, status: c.status}));
  const sum = items.reduce((a, b) => a + b.seconds, 0);
  const longest = items.reduce((a, b) => (b.seconds > a.seconds ? b : a), {seconds: 0});
  return {items, sum, wall, par: sum / wall, longest, skipped: d.checks.filter(c => c.status === 'skip').length, failed: items.filter(i => i.status === 'fail').length};
}
function table(label, m) {
  const out = {};
  console.log(`\n${label}: ${m.items.length} items ran (${m.failed} red, ${m.skipped} skipped), summed ${m.sum.toFixed(0)} s, wall ${m.wall} s here -> parallelism ${m.par.toFixed(2)}; longest ${m.longest.name} ${m.longest.seconds.toFixed(0)} s`);
  console.log('  nodes  makespan s  (longest shard)   vs one node');
  for (const n of [1, 2, 3, 4, 6, 8]) {
    const lpt = shardLPT(m.items, n);
    const shardTime = s => Math.max(s.seconds / m.par, s.items.length ? Math.max(...s.items.map(name => m.items.find(i => i.name === name).seconds)) : 0);
    const mk = (n === 1 ? m.wall : Math.max(...lpt.shards.map(shardTime))) + (n === 1 ? 0 : overhead);
    out[n] = Math.round(mk);
    console.log(`  ${String(n).padStart(5)} ${String(Math.round(mk)).padStart(11)} ${' '.repeat(17)} ${(m.wall / mk).toFixed(2)}x`);
  }
  return out;
}

const rows = load(opt('--rows'), Number(opt('--rows-wall')));
const rowsBy = table('whole-suite proof (every Lua row + the core checks)', rows);
let binBy = null; let bin = null;
if (opt('--bin')) { bin = load(opt('--bin'), Number(opt('--bin-wall'))); binBy = table('the checks that start wa (a compiled change)', bin); }
if (opt('--items-out')) fs.writeFileSync(opt('--items-out'), [...rows.items, ...(bin ? bin.items : [])].map(i => `${i.name}\t${i.seconds.toFixed(2)}`).join('\n') + '\n');
if (opt('--params-out')) {
  const params = {rows_s: rows.wall, rows_by_shards: rowsBy, shard_overhead_s: 0}; // the overhead is already inside each table entry
  if (binBy) Object.assign(params, {binary_checks_s: bin.wall, binary_by_shards: binBy});
  fs.writeFileSync(opt('--params-out'), JSON.stringify(params, null, 2));
}
