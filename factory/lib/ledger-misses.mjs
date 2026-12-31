// Diagnostics only. Counts come from final fast-result rows, never lookups (one
// worker can miss twice, then reuse), timestamps, or a process-wide journal.
import {createHash} from 'node:crypto';

export class ReportError extends Error {}
function requireFact(ok, message) {
  if (!ok) throw new ReportError(message);
}
const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const identifier = value => typeof value === 'string' && /^[\w.-]{1,128}$/.test(value);
const measured = value => Number.isFinite(value) && value >= 0;

// The keys of scripts/ledger's `i` table. Never emit paths, Git questions,
// arbitrary declared names or values. Count a category at most once per row.
// Expect every fast-ledger.sh --input and compare-lua's env (normally
// unavailable). The embedded fingerprint binds only rows that used it.
const expected = ['artifact-mode', 'artifact-sources', 'artifact-non-lua-embeds', 'bin', 'runner', 'row', 'env'];
const declared = new Set([...expected, 'embedded']);
function category(key) {
  if (key.startsWith('X:')) return declared.has(key.slice(2)) ? key.slice(2) : 'declared_other';
  if (key.startsWith('T0:')) return 'tree';
  if (key.startsWith('T1:')) return 'listing';
  if (key.startsWith('W:')) return 'worktree_git';
  if (key.startsWith('A:')) return 'external';
  if (key.startsWith('Q:')) return 'git_query';
  if (key === 'G:rust') return 'rust';
  return 'unrecognized';
}

// As in compare-lua, a missing key or ambiguous read is not proof of change.
function known(value) {
  return typeof value === 'string' && !['', '?', '-', 'unknown', 'f:?'].includes(value)
    && !(value.startsWith('l:') && /:[?-]$/.test(value));
}
function explain(fact) {
  if (!fact) return {baseline: null, reason: 'unknown'};
  const {baseline, prior, current, no_prior} = fact;
  if (no_prior === true) {
    requireFact(baseline == null && prior == null, 'contradictory no_prior');
    return {baseline: null, reason: 'no_prior'};
  }
  requireFact(identifier(baseline) && object(prior) && object(current), 'expected baseline and both input maps');
  const changed = new Set(), unknown = new Set();
  const keys = new Set([...expected.map(k => 'X:' + k), ...Object.keys(prior), ...Object.keys(current)]);
  for (const key of keys) {
    const group = category(key);
    if (group === 'unrecognized' || !known(prior[key]) || !known(current[key])) unknown.add(group);
    else if (prior[key] !== current[key]) changed.add(group);
  }
  // Even completely equal snapshots can't explain a forced run or grant a hit.
  return {baseline, reason: changed.size ? 'changed' : 'unknown',
    changed: [...changed].sort(), unknown: [...unknown].sort()};
}

function comparisons(text, id, digest) {
  const facts = new Map();
  for (const line of text.split('\n')) {
    if (!line.trim()) continue;
    const fact = JSON.parse(line);
    requireFact(identifier(fact?.proof_id) && typeof fact.result_sha256 === 'string'
      && /^[a-f0-9]{64}$/.test(fact.result_sha256), 'unbound comparison');
    if (fact.proof_id !== id || fact.result_sha256 !== digest) continue;
    requireFact(!facts.has(fact.row), 'duplicate comparison');
    facts.set(fact.row, fact);
  }
  return facts;
}

export function ledgerReport(id, bytes, evidence = '') {
  const result = JSON.parse(bytes);
  requireFact(identifier(id) && (result?.proof_id === undefined || result.proof_id === id), 'invalid or mismatched proof ID');
  requireFact(result?.schema === 1 && result.runner === 'scripts/fast.sh' && Array.isArray(result.checks)
    && result.summary?.checks === result.checks.length, 'expected complete schema 1 fast result');
  const digest = createHash('sha256').update(bytes).digest('hex');
  const facts = comparisons(evidence, id, digest);
  const rows = [], seen = new Set();
  const counts = {total: 0, fresh: 0, reused: 0, skipped: 0};
  const reasons = {changed: 0, no_prior: 0, unknown: 0};
  const baselines = Object.create(null), categories = Object.create(null);
  let workerMs = 0, missingMs = 0;
  for (const check of result.checks) {
    const {section, name, status, reused, ms} = check;
    if (section !== 'lua' && section !== 'checks') continue;
    const row = `${section === 'lua' ? 'lua' : 'check'}:${name}`;
    requireFact(typeof name === 'string' && name && !seen.has(row), 'missing or duplicate final row');
    seen.add(row);
    requireFact(['pass', 'fail', 'skip'].includes(status) && [true, false, undefined].includes(reused)
      && (!reused || status === 'pass'), 'invalid final verdict');
    const outcome = reused ? 'reused' : status === 'skip' ? 'skipped' : 'fresh';
    counts.total++;
    counts[outcome]++;
    if (measured(ms)) workerMs += ms;
    else missingMs++;
    const detail = {row, status, outcome};
    if (outcome === 'fresh') {
      const why = explain(facts.get(row));
      facts.delete(row);
      reasons[why.reason]++;
      if (why.baseline) baselines[why.baseline] = (baselines[why.baseline] ?? 0) + 1;
      for (const group of why.changed ?? []) categories[group] = (categories[group] ?? 0) + 1;
      Object.assign(detail, why);
    }
    rows.push(detail);
  }
  requireFact(!facts.size, 'comparison not for a final fresh row');
  const wall = result.summary.elapsed_seconds;
  return {proof_id: id, proof_id_source: result.proof_id ? 'result' : 'caller', result_sha256: digest,
    counts, fresh_reasons: reasons, baselines, changed_rows_by_category: categories,
    named_skips: result.named_skips?.length ?? null, worker_ms: missingMs || !rows.length ? null : workerMs,
    missing_worker_timings: missingMs, wall_ms: measured(wall) ? wall * 1000 : null, rows};
}
