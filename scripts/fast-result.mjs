#!/usr/bin/env node
// The fast path's machine-readable result: one JSON object naming every check the run made, its
// verdict, the first error line it printed, and the environment the verdict belongs to.
//
//   node scripts/fast-result.mjs --results <rows.tsv> --env <env.tsv> [--skips <skips.tsv>]
//                                [--summary <summary.tsv>] --out <file> [--title <text>]
//
// Why this exists (11/12): on a machine whose main is red, four sessions each paid an extra full fast
// run to prove that a failing row was main's own failure and not their change. Nothing recorded WHICH
// checks failed - the log carried `FAIL lua <script> (exit 1): <last line>` and no machine could read
// it back, and the runner could not say which node, cargo or wasi-sdk produced the verdict. So a
// reader had to re-run the suite by hand to separate "the tree broke this" from "this machine fails
// this row already". The landing queue's baseline (scripts/lib/landing-baseline.mjs) reads the LOG by
// name; this file is the same facts in a shape a script can consume without parsing prose, and the
// environment header travels with them so a failure can be attributed to a machine.
//
// The row format is scripts/fast.sh's own, tab-separated, one row per check:
//    status  section  name  exit  ms  environment  first_error
// `status` is pass, fail or skip. For a skip, `first_error` carries the reason the check did not run
// (a skip is never a pass). `environment` is 1 when the row failed because the machine could not
// start a process (scripts/lib/fast-environment.sh), which the landing queue treats as retry-later
// rather than as a verdict on the tree.
//
// The env file is key/value per line, as the runner measured it: node, node_sqlite, cargo, wasi_sdk,
// lua, root, commit, branch, bin, bin_sha256. An absent tool is the string "absent", never an empty
// value: "" and "not installed" must not look the same to a reader.
import {createHash} from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import {isMain} from './lib/main-module.mjs';

export const SCHEMA = 1;

function rows(text) {
  return String(text ?? '')
    .split(/\r?\n/)
    .filter(line => line.trim() !== '')
    .map(line => line.split('\t'));
}

// Only the final verdict table is authoritative. Never infer a pass from a store,
// shared journal, zero duration, missing row or another worker's ledger hit.
// The tenth TSV field is scratch-only. Bind a prediction to exactly one final
// attempt; missing or malformed evidence is not an explicit unknown decision.
const luaScript = /^scripts\/test-[\w.-]{1,140}\.lua$/;
const predictions = ['reuse', 'linked', 'changed', 'unknown'];
function predictionFor(dir, name, attempt, comparisons) {
  if (!attempt) return;
  const prefix = `lua_${name.replace('/', '_')}.`;
  if (!attempt.startsWith(prefix) || !/^\d+\.\d+$/.test(attempt.slice(prefix.length))) return;
  try {
    const file = path.join(dir, attempt);
    const stat = fs.lstatSync(file);
    if (!stat.isFile() || stat.size > 256 * 1024) return;
    const text = readIfPresent(file);
    if (!text.endsWith('\n')) return;
    const [header, ...pairs] = rows(text);
    const [reason, baseline] = header;
    if (!predictions.includes(reason)) return;
    if (header.length === 1 && !pairs.length) return reason;
    if (header.length !== 2 || !/^\d{20}-[0-9a-f]{16}$/.test(baseline)) return;
    const prior = {}, current = {};
    for (const pair of pairs) {
      const [key, before, after] = pair;
      if (pair.length !== 3 || Object.hasOwn(prior, key)
          || !/^(X:(artifact-mode|artifact-sources|artifact-non-lua-embeds|bin|runner|row|env)|(A|T0|T1):[a-f0-9]{64})$/.test(key)
          || ![before, after].every(s => /^(\?|[a-f0-9]{64})$/.test(s))) return;
      prior[key] = before;
      current[key] = after;
    }
    if (!prior['X:env'] || !prior['X:bin']) return;
    comparisons?.push({row: `lua:${name}`, baseline, prior, current});
    // A detailed record must not turn an unresolved input into a reuse vote.
    if (pairs.some(([, before, after]) => before === '?' || after === '?')) return 'unknown';
    return reason;
  } catch { return; }
}

// Only a final executed attempt can supply evidence. Lookup files are private,
// immutable and bound to proof, row and attempt, including across flight retries.
const sha = text => createHash('sha256').update(text).digest('hex');
function lookupFor(dir, proof, row, attempt, shadow) {
  const prefix = row.replace(/[^A-Za-z0-9._-]/g, '_') + '.';
  if (!attempt?.startsWith(prefix)) return;
  const token = attempt.slice(prefix.length);
  if (!/^\d+\.\d+$/.test(token)) return;
  const key = sha(`${proof}\0${row}\0${token}`);
  try {
    const file = path.join(dir, `${key}.lookup`);
    const stat = fs.lstatSync(file);
    if (!stat.isFile() || stat.size > 256 * 1024 + 65) return;
    const text = fs.readFileSync(file, 'utf8');
    const body = text.slice(65);
    if (text.slice(0, 65) !== sha(`${key}\0${body}`) + '\n' || !body.endsWith('\n')) return;
    if (body === 'no_prior\n') return shadow ? undefined : {row, no_prior: true};
    const [baseline, ...pairs] = body.slice(0, -1).split('\n');
    if (!/^\d{20}-[0-9a-f]{16}$/.test(baseline) || !pairs.length) return;
    const prior = {}, current = {};
    for (const pair of pairs) {
      const [k, before, after, ...extra] = pair.split('\t');
      if (extra.length || Object.hasOwn(prior, k)
          || !/^(X:(artifact-mode|artifact-sources|artifact-non-lua-embeds|bin|runner|row|embedded|env)|G:rust|(A|T0|T1|W|Q|X):[a-f0-9]{64})$/.test(k)
          || ![before, after].every(v => v && /^(\?|[a-f0-9]{64})$/.test(v))) return;
      prior[k] = before;
      current[k] = after;
    }
    // F1 may have observed more paths after identity rejection. Never borrow
    // another baseline or overwrite a value the actual lookup observed.
    if (shadow?.baseline === baseline) {
      for (const k of Object.keys(shadow.prior)) {
        if (k === 'X:env' && !Object.hasOwn(prior, k)) prior[k] = shadow.prior[k];
        if (prior[k] !== shadow.prior[k]) return;
        if (current[k] && current[k] !== '?' && current[k] !== shadow.current[k]) return;
        current[k] = shadow.current[k];
      }
    }
    return {row, baseline, prior, current};
  } catch { return; }
}

function lookupFacts(dir, proof, table, result, comparisons) {
  const shadow = new Map(comparisons.map(c => [c.row, c]));
  const facts = [];
  for (const [i, check] of result.checks.entries()) {
    if (check.reused || check.status === 'skip' || check.environment || !['lua', 'checks'].includes(check.section)) continue;
    const row = `${check.section === 'lua' ? 'lua' : 'check'}:${check.name}`;
    const fact = lookupFor(dir, proof, row, table[i][9], shadow.get(row));
    if (fact) facts.push(fact);
  }
  return facts;
}

// Keep only final-attempt reason codes in the published result. No scratch
// identifiers, input maps or environment are needed to replay the measurement.
// eligible = matched + absent; matched = predicted_reuse + rerun (incl unknown).
function shadowReport(checks, skips, predict) {
  const seen = new Set(), duplicates = new Set();
  for (const row of checks) if (row.section === 'lua') {
    if (seen.has(row.name)) duplicates.add(row.name);
    seen.add(row.name);
  }
  const holes = new Set(skips.map(s => s.check));
  const report = {mode: 'shadow', binary_only_rows: 0, binary_only_worker_ms: 0,
    eligible: 0, matched: 0, absent: 0, rerun: 0, predictions: {},
    predicted_reuse: 0, predicted_worker_ms: 0, agreements: 0, agreement_worker_ms: 0,
    disagreements: 0, examples: [], excluded: 0, reasons: {},
    lua_span_ms: null, critical_tail_ms: null, last_finisher: null, last_prediction: null, agreement_tail_ms: null};
  let first = Infinity, last = -Infinity, second = -Infinity, lastStart, lastPassed, complete = true;
  for (const [index, row] of checks.entries()) {
    if (row.section !== 'lua') continue;
    if (row.reused || row.status === 'skip') { report.excluded++; continue; }
    const timed = [row.started_ms, row.ms].every(n => Number.isSafeInteger(n) && n >= 0)
      && Number.isSafeInteger(row.started_ms + row.ms);
    if (timed) {
      first = Math.min(first, row.started_ms);
      const end = row.started_ms + row.ms;
      if (end > last) {
        second = last; last = end; lastStart = row.started_ms;
        lastPassed = row.status === 'pass';
        report.last_finisher = typeof row.name === 'string' && luaScript.test(row.name) ? row.name : null;
        report.last_prediction = null;
      } else second = Math.max(second, end);
    } else complete = false;
    if (typeof row.name !== 'string' || duplicates.has(row.name) || row.environment || holes.has(row.name) || !timed
        || !['pass', 'fail'].includes(row.status) || !Number.isInteger(row.exit)
        || (row.exit === 0) !== (row.status === 'pass')) { report.excluded++; continue; }
    report.eligible++;
    const reason = luaScript.test(row.name) && predict(row.name, index);
    if (!predictions.includes(reason)) { report.absent++; continue; }
    report.predictions[row.name] = reason;
    report.matched++;
    report.reasons[reason] = (report.reasons[reason] || 0) + 1;
    if (row.started_ms + row.ms === last) report.last_prediction = reason;
    // The broad binary-only observation is not the narrower reuse prediction.
    if (reason === 'linked' || reason === 'reuse') {
      report.binary_only_rows++;
      report.binary_only_worker_ms += row.ms;
    }
    if (reason !== 'reuse') { report.rerun++; continue; }
    report.predicted_reuse++;
    report.predicted_worker_ms += row.ms;
    if (row.status === 'pass') {
      report.agreements++;
      report.agreement_worker_ms += row.ms;
    } else {
      report.disagreements++;
      if (report.examples.length < 8) report.examples.push({name: row.name, exit: row.exit});
    }
  }
  // xargs exposes no predecessor chain. Measure the final worker's exclusive
  // tail at the Lua barrier, not wall savings or a simulated reschedule.
  if (complete && last >= first) {
    report.lua_span_ms = last - first;
    report.critical_tail_ms = last - Math.max(second, lastStart);
    if (last === second) report.last_finisher = report.last_prediction = null;
    report.agreement_tail_ms = lastPassed && report.last_prediction === 'reuse' ? report.critical_tail_ms : 0;
  } else report.last_finisher = report.last_prediction = null;
  return report;
}

/** Build the result object from the runner's three tab-separated tables. Optional shadow files are diagnostics only. */
export function buildResult({results = '', env = '', summary = '', skips = '', shadowDir, comparisons} = {}) {
  const environment = {};
  for (const [key, value] of rows(env)) if (key) environment[key.replace(/:$/, '')] = value ?? '';
  const totals = {};
  for (const [key, value] of rows(summary)) if (key) totals[key.replace(/:$/, '')] = value ?? '';
  const table = rows(results);
  const checks = table.map(([status, section, name, exit, ms, machine, firstError, startedMs, source] = []) => ({
    name: name ?? '',
    section: section || 'checks',
    status: status === 'pass' || status === 'skip' ? status : 'fail',
    exit: exit === undefined || exit === '' ? null : Number(exit),
    ms: ms === undefined || ms === '' ? null : Number(ms),
    // When the row STARTED, so a run's rows can be ordered by time: "what did the run spend after the first red" is a
    // question the record could not answer while it carried only durations (plan section 21).
    started_ms: startedMs === undefined || startedMs === '' ? null : Number(startedMs),
    ...(source === "hit" ? {reused: true} : {}),
    // A row the machine could not run: named, never silently a failure of the tree.
    environment: machine === '1',
    first_error: firstError || '',
  }));
  const named = rows(skips)
    .filter(([check]) => check)
    .map(([check, reason]) => ({check, reason: reason || ''}));
  const failed = checks.filter(check => check.status === 'fail').length;
  const skipped = checks.filter(check => check.status === 'skip').length;
  // `ok` needs both: no failing row, and the runner's own exit code saying 0. A runner that wrote no
  // summary at all is UNKNOWN, and unknown is not green - the same rule `parseCheckLog` applies to a
  // log with no verdict (scripts/lib/landing-baseline.mjs).
  const ok = failed === 0 && totals.ok !== '0' && String(totals.exit_code ?? '') === '0';
  return {
    schema: SCHEMA,
    runner: 'scripts/fast.sh',
    generated_at: new Date().toISOString(),
    env: environment,
    summary: {
      checks: checks.length,
      passed: checks.filter(check => check.status === 'pass').length,
      failed,
      skipped,
      ok,
      // The runner's own words ("fast: lua 173/175 passed", "1 named skip inside a passing row") and
      // its exit code, so a consumer never has to infer the verdict from the row counts alone.
      verdict: totals.verdict || '',
      exit_code: totals.exit_code === undefined || totals.exit_code === '' ? null : Number(totals.exit_code),
      elapsed_seconds: totals.elapsed_seconds === undefined || totals.elapsed_seconds === ''
        ? null : Number(totals.elapsed_seconds),
    },
    // Holes inside passing rows: a suite that could not run half of itself says so on its own stdout
    // (`SKIP <test>: <reason>`), and a green row with thirty skips is not the same fact as a green row.
    ...(shadowDir ? {ledger_shadow: shadowReport(checks, named,
      (name, i) => predictionFor(shadowDir, name, table[i][9], comparisons))} : {}),
    named_skips: named,
    checks,
  };
}

function readIfPresent(file) {
  if (!file) return '';
  try { return fs.readFileSync(file, 'utf8'); } catch { return ''; }
}

function main(argv) {
  // node scripts/fast-result.mjs --shadow-report RESULT.json (read only)
  if (argv.includes('--shadow-report')) {
    if (argv[0] !== '--shadow-report' || argv.length !== 2) throw new Error('expected one saved fast result');
    const result = JSON.parse(fs.readFileSync(argv[1], 'utf8'));
    const evidence = result.ledger_shadow?.predictions;
    if (result.schema !== SCHEMA || result.runner !== 'scripts/fast.sh' || !Array.isArray(result.checks)
        || result.summary?.checks !== result.checks.length || !Array.isArray(result.named_skips)
        || !evidence || typeof evidence !== 'object' || Array.isArray(evidence)) {
      throw new Error('expected a complete fast result with per-row shadow evidence');
    }
    const report = shadowReport(result.checks, result.named_skips, name => evidence[name]);
    process.stdout.write(`${JSON.stringify(report, null, 2)}\n`);
    return;
  }
  const options = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (!arg.startsWith('--')) throw new Error(`unexpected argument '${arg}'`);
    options[arg.slice(2)] = argv[++i];
  }
  if (!options.out) throw new Error('usage: fast-result.mjs --results <tsv> --env <tsv> [--skips <tsv>] [--summary <tsv>] --out <file>');
  const lookupDir = options['ledger-lookups'];
  const proof = (lookupDir || options['ledger-shadow']) && process.env.WA_LEDGER_SHADOW_PROOF_ID;
  const comparisons = proof && /^[\w.-]{1,128}$/.test(proof) ? [] : null;
  const results = readIfPresent(options.results);
  const result = buildResult({
    comparisons, results,
    env: readIfPresent(options.env),
    skips: readIfPresent(options.skips),
    shadowDir: options['ledger-shadow'],
    summary: readIfPresent(options.summary),
  });
  fs.mkdirSync(path.dirname(path.resolve(options.out)), {recursive: true});
  if (comparisons) result.proof_id = proof;
  const bytes = `${JSON.stringify(result, null, 2)}\n`;
  fs.writeFileSync(options.out, bytes, 'utf8');
  // Opt in with a unique WA_LEDGER_SHADOW_PROOF_ID and WA_FAST_RESULT per run.
  // node factory/ledger-misses.mjs ID RESULT RESULT.ledger.jsonl
  if (comparisons) {
    const result_sha256 = createHash('sha256').update(bytes).digest('hex');
    try {
      const facts = lookupDir ? lookupFacts(lookupDir, proof, rows(results), result, comparisons) : comparisons;
      const lines = facts.map(c => JSON.stringify({proof_id: proof, result_sha256, ...c}));
      fs.writeFileSync(`${options.out}.ledger.jsonl`, lines.join('\n') + '\n', {flag: 'wx', mode: 0o600});
    } catch { console.error('fast-result: comparison file NOT written (use a unique result path)'); }
  }
  // One line on stdout, so a caller that only reads the log knows where the artifact is.
  process.stdout.write(`fast result ${result.summary.ok ? 'ok' : 'FAILED'} (${result.summary.checks} checks, `
    + `${result.summary.failed} failed, ${result.summary.skipped} skipped): ${options.out}\n`);
  return result;
}

// Importable (the test does) and runnable (the runner does).
if (isMain(import.meta.url)) {
  try { main(process.argv.slice(2)); } catch (error) {
    console.error(`fast-result: ${error.message}`);
    process.exitCode = 2;
  }
}
