// THE LAND CAP IS MEASURED, NOT FIXED (land-free-fleet item 1, Victor 15/12).
//
// MEASURED 15/12: the land step had one fixed cap, 30 min (60 min when it waited for a train), and it threw away whole
// landings: #212 and item 17 capped at 30:00, the PQ branch (6a3f93cd, #220) capped three times at 60:00 and was
// rejected, and every re-queue repeated the same timeout - because the land step re-proves its plan at the door when
// main moved, and a whole-suite proof on that laptop has a p90 of 1895 s (80 green full-plan records), past 30 min.
//
// SO THE CAP IS DERIVED FROM THE LEDGER: the proof records every proof already writes (<git dir>/wa-factory/items.tsv,
// scripts/lib/proof-records.mjs) say how long the request's PLAN takes here. The cap is that plan's p90 times a
// margin, held between a floor and a ceiling; a train covers two runs (the train's, and its own if it is ejected);
// a re-queue after a cap is never given the cap it already hit. Every number is named HERE and nowhere else, and every
// cap says how it was reached, so a capped landing's rejection reads as the arithmetic that produced it.
//
// A plan with too few records falls back to the fixed cap it replaces - by name (`fallback_s`), never silently.
import fs from 'node:fs';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {proofRecords} from '../proof-records.mjs';

export const LAND_CAP = {
  fallback_s: 1800,     // the fixed cap this replaces: a plan with no measurement still gets the old 30 min
  floor_s: 1200,        // no measured plan is capped below 20 min: the land step also waits for the lease and pushes
  ceiling_s: 4 * 3600,  // nothing waits longer than 4 h: past that it is a hang, whatever the ledger says
  margin: 2,            // p90 x 2: the door's re-proof, plus the lease wait and the push
  quantile: 0.9,
  sample: 40,           // the newest 40 records of the plan: the machine as it is now, not as it was last month
  min_records: 5,       // fewer than this is no measurement
  train_runs: 2,        // a request started with others covers the train's run and its own, if it is ejected
  requeue_growth: 1.5,  // a re-queue after a cap gets at least 1.5x the cap it hit, so it never repeats that timeout
};

// The plan a record measured: `full` (every row and check) or `narrow` (the landing plan narrowed it). A record that
// says neither (a died proof, an old record) measured no plan.
export function planOf(record) {
  if (!record || typeof record !== 'object') return null;
  if (record.narrowed === false) return 'full';
  if (record.narrowed === true) return 'narrow';
  return null;
}

function quantile(values, q) {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))];
}

/// The proof records of a checkout, oldest first: WA_PROOF_RECORDS (the same switch landing-queue.mjs writes by),
/// else <git common dir>/wa-factory/items.tsv. An unreadable file is no records - and so the fallback cap, by name.
export function proofRecordsOf(repo) {
  let file = process.env.WA_PROOF_RECORDS || '';
  if (!file) {
    const r = spawnSync('git', ['-C', repo, 'rev-parse', '--path-format=absolute', '--git-common-dir'], {encoding: 'utf8'});
    if (r.status !== 0) return [];
    file = path.join(r.stdout.trim(), 'wa-factory', 'items.tsv');
  }
  try { return proofRecords(fs.readFileSync(file, 'utf8')); } catch { return []; }
}

/// {seconds, why, plan, p90, n, basis}. `records` oldest first (proofRecordsOf); `branch` is the request's; `train`
/// is true when the request was started with others; `lastCapS` is the cap its previous attempt hit, if it was capped.
export function landCap({records = [], branch = '', train = false, lastCapS = 0} = {}) {
  const C = LAND_CAP;
  // The request's plan: what the newest record of this branch that measured a plan measured.
  let plan = null;
  for (let i = records.length - 1; i >= 0; i -= 1) {
    if (records[i].branch === branch && planOf(records[i])) { plan = planOf(records[i]); break; }
  }
  // That plan's measured time: the newest `sample` green or red records of it (a died proof measured no plan's end).
  const seconds = [];
  if (plan) {
    for (let i = records.length - 1; i >= 0 && seconds.length < C.sample; i -= 1) {
      const r = records[i];
      if (planOf(r) === plan && (r.verdict === 'green' || r.verdict === 'red') && Number(r.seconds) > 0) seconds.push(Number(r.seconds));
    }
  }
  let base;
  let why;
  let p90 = null;
  let basis;
  if (!plan) {
    base = C.fallback_s; basis = 'fallback';
    why = `no proof record of ${branch || 'this branch'} names its plan: the fixed fallback cap (LAND_CAP.fallback_s ${C.fallback_s} s)`;
  } else if (seconds.length < C.min_records) {
    base = C.fallback_s; basis = 'fallback';
    why = `plan ${plan} has ${seconds.length} measured record(s), fewer than ${C.min_records}: the fixed fallback cap (LAND_CAP.fallback_s ${C.fallback_s} s)`;
  } else {
    p90 = quantile(seconds, C.quantile);
    const raw = Math.round(p90 * C.margin);
    base = Math.max(C.floor_s, Math.min(C.ceiling_s, raw)); basis = 'ledger';
    why = `plan ${plan}: p${Math.round(C.quantile * 100)} ${p90} s of the newest ${seconds.length} records x ${C.margin}`
      + (raw < C.floor_s ? `, raised to the floor ${C.floor_s} s` : raw > C.ceiling_s ? `, held at the ceiling ${C.ceiling_s} s` : '');
  }
  let total = base;
  if (train) { total = base * C.train_runs; why += `; x ${C.train_runs} for a train (its run and its own if ejected)`; }
  if (Number(lastCapS) > 0 && total < Math.round(lastCapS * C.requeue_growth)) {
    total = Math.round(lastCapS * C.requeue_growth);
    why += `; re-queued after hitting ${Math.round(lastCapS / 60)} min: at least ${C.requeue_growth}x that`;
  }
  if (total > C.ceiling_s * C.train_runs) { total = C.ceiling_s * C.train_runs; why += `; held at ${C.train_runs} x the ceiling`; }
  return {seconds: total, why, plan, p90, n: seconds.length, basis};
}

/// The rejection a cap writes. It keeps the words lane-lease's rejectionClass reads as an environment cap
/// ("hit its N min cap") and adds how the cap was reached.
export function capDetail(who, cap) {
  return `${who} hit its ${Math.round(cap.seconds / 60)} min cap (${cap.why})`;
}

/// The cap the previous attempt hit, read from that re-queue's own detail ("hit its N min cap"), in seconds; 0 when
/// the last re-queue was not a cap or there was none.
export function lastCapSeconds(requeue) {
  if (!requeue || requeue.kind !== 'cap') return 0;
  const m = /hit its (\d+) min cap/.exec(String(requeue.detail || ''));
  return m ? Number(m[1]) * 60 : 0;
}
