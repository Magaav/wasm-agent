// ONE LINE PER PROOF (mission every-proof-leaves-a-record, 02/12).
//
// WHAT THIS FILE IS FOR. Every number the factory had about proofs was pulled by hand out of logs: fifteen on
// 01/12, eight the day after, and two proofs that died inside a worker's turn left nothing at all. The queue's
// status line said "last proof N s" and nothing else, so no proof could answer the only question a speed fix is
// measured by: what did it cost, what did it actually run, and did it end.
//
// SO A PROOF WRITES ONE LINE when it ends, in the store the factory already keeps for what a run did
// (<git dir>/wa-factory/items.tsv, the file scripts/ship-check.sh and scripts/fast.sh append their items to): a
// kind of line, not a second store. The line carries what the prover itself measured (its own clock, its own
// slot, its own load), what the runner's or the check's own artifacts say (scripts/ship-check.sh's phases, its
// WA_SHIP_FAILED names and the fast result file), and nothing it had to guess: a fact that could not be read is
// null, and a null never reads as a zero.
//
// THE VERDICT IS THREE WORDS. green (the check exited 0 and no row of this branch's own diff was waved through),
// red (the check named a failure, or a row this branch's diff touches was classified "already red on main" or
// "flaky" - Fable's rule: a row nobody judged is not a pass), died (no verdict at all: a killed process, a tree
// that moved under the run, or the check saying the machine could not run it). A proof that is stopped before it
// writes its line is recorded by the next reader that finds its started record (the prove slot file) with no end,
// with what that record proves and no more.
//
// This module is pure: it takes text and numbers and returns objects, so the parsing and the statistics are
// measured by a row (scripts/test-proof-records.mjs) and not only by a live prove.

export const PROOF_KIND = 'proof';
export const WINDOW_S = 86400;

const num = value => {
  const n = Number(value);
  return Number.isFinite(n) ? n : null;
};
const splitNames = text => String(text || '').trim().split(/\s+/).filter(Boolean);

// THE PROVER'S OWN LINE: <epoch>TABproofTAB<branch>TAB<json>TAB<sha12>, the shape every other item in items.tsv has.
export function proofRecordLine(record) {
  const at = Math.floor(Number(record && record.ended_at) || 0);
  const branch = String((record && record.branch) || '').replace(/[\t\n]/g, ' ');
  const sha = String((record && record.sha) || '').slice(0, 12);
  return [at, PROOF_KIND, branch, JSON.stringify(record), sha].join('\t') + '\n';
}

// Every proof record in a file's text, oldest first. A line that is not a proof, or whose json a reader cannot
// parse, is skipped: the record of one proof never depends on another's being well formed.
export function proofRecords(text) {
  const out = [];
  for (const line of String(text || '').split('\n')) {
    if (!line.trim()) continue;
    const fields = line.split('\t');
    if (fields.length < 4 || fields[1] !== PROOF_KIND) continue;
    let fact = null;
    // The json is one field: JSON.stringify escapes a tab, so field 3 is the whole record and field 4 its short sha.
    try { fact = JSON.parse(fields[3]); } catch { continue; }
    if (!fact || typeof fact !== 'object') continue;
    out.push({...fact, at: num(fields[0]) ?? num(fact.ended_at) ?? 0});
  }
  return out.sort((a, b) => (a.at || 0) - (b.at || 0));
}

// ---- what the check's own log says ------------------------------------------------------------------------------
// The prover keeps the whole run's output (its log file) and reads it back here. Every pattern below is a line
// scripts/ship-check.sh or scripts/fast.sh prints on purpose: the narrowing and its reason, the counts it selected
// from, the names it classified, the red names it charged, and the compiles it recorded.
export function parseProofLog(text) {
  const facts = {
    narrowed: null, narrow_request: '', narrow_reason: '', fallback_reason: null,
    rows_selected: null, rows_total: null, checks_selected: null, checks_total: null,
    classified_main_red: [], classified_flaky: [], red: [], environment: [],
    verdict_line: '', compiles_s: null, lua_rows: null, lua_passed: null,
  };
  const lines = String(text || '').split('\n');
  let buildBlock = false;
  let compiles = 0;
  let buildLines = 0;
  for (const raw of lines) {
    const line = raw.replace(/\r$/, '');
    let m;
    // Fast can widen the Lua scope even after ship-check announced a narrow plan.
    if ((m = /^fast: NOT NARROWED - the whole suite runs: (.*)$/.exec(line))) {
      facts.fallback_reason = m[1].trim();
      continue;
    }
    // fast.sh: "fast: narrowed by the landing plan (<request>): 12 of 140 Lua rows; the never-dropped core rows ..."
    if ((m = /^fast: narrowed by the landing plan \((.*)\): (\d+) of (\d+) Lua rows/.exec(line))) {
      facts.narrowed = true;
      facts.narrow_request = m[1];
      facts.rows_selected = num(m[2]);
      facts.rows_total = num(m[3]);
      continue;
    }
    // fast.sh: "fast: lua 463/463 passed (63 excluded: scripts/fast-path.exclude)"
    if ((m = /^fast: lua (\d+)\/(\d+) passed/.exec(line))) {
      facts.lua_passed = num(m[1]);
      facts.lua_rows = num(m[2]);
      continue;
    }
    // ship-check, when it did NOT narrow, names the path and the reason it printed: the whole suite ran.
    if ((m = /^ship-check: (an unaccounted change: every row and check runs \(.*\)|required-rows exit \d+ \(.*\): every row and check runs|ship-select failed \(.*\): every check runs)$/.exec(line))) {
      facts.narrowed = false;
      facts.narrow_reason = m[1];
      continue;
    }
    // ship-check: "ship-check: 12 Lua row(s) + core rows, 45 of 160 checks for 3 changed path(s)"
    if ((m = /^ship-check: \d+ Lua row\(s\) \+ core rows, (\d+) of (\d+) checks/.exec(line))) {
      facts.checks_selected = num(m[1]);
      facts.checks_total = num(m[2]);
      continue;
    }
    // ship-check: "already red on main, not this branch's: a b (recorded in .../items.tsv)"
    if ((m = /^ship-check: already red on main, not this branch's:(.*?) \(recorded in /.exec(line))) {
      facts.classified_main_red = splitNames(m[1]);
      continue;
    }
    // ship-check: "flaky, not charged: a b (recorded in .../items.tsv)"
    if ((m = /^ship-check: flaky, not charged:(.*?) \(recorded in /.exec(line))) {
      facts.classified_flaky = splitNames(m[1]);
      continue;
    }
    // ship-check (mission prove-environment-sees-what-health-sees): a row red in this prove and GREEN in main-health on
    // the same commit. It exits 3 - no verdict on the branch - and this line is what the record can say about it.
    if ((m = /^ship-check: environment differs from main-health: (.*)$/.exec(line))) {
      facts.environment = splitNames(m[1]);
      facts.environment_line = line.replace(/^ship-check: /, '');
      continue;
    }
    // ship-check's charged names: "SHIP-FAIL <name> (<why>)" (one per line, the first red names of this run).
    if ((m = /^SHIP-FAIL (\S+)/.exec(line))) { facts.red.push(m[1]); continue; }
    // fast.sh's compiles, by name: "fast: build times, measured in this run (14 build(s), ..." then "fast:   crate ... 12.7s".
    if (/^fast: build times: nothing was compiled in this run/.test(line)) { facts.compiles_s = 0; continue; }
    if (/^fast: build times, measured in this run/.test(line)) { buildBlock = true; continue; }
    if (buildBlock && (m = /^fast: {2,}\S+\s+\S+.*?\s+([\d.]+)s\b/.exec(line))) {
      compiles += Number(m[1]) || 0;
      buildLines += 1;
      continue;
    }
    if (buildBlock && !/^fast: {2,}/.test(line)) { buildBlock = false; }
    // fast.sh's verdict line, the last thing it prints: "fast path ok (12 checks, 0 skipped, 96s)".
    if ((m = /^fast path (.*)$/.exec(line))) { facts.verdict_line = m[1]; continue; }
  }
  if (facts.fallback_reason !== null) {
    facts.narrowed = false;
    facts.narrow_reason = facts.fallback_reason;
    facts.rows_selected = facts.rows_total = null;
  }
  if (buildLines > 0) facts.compiles_s = Math.round(compiles * 10) / 10;
  return facts;
}

// ---- what the run's own result file says ------------------------------------------------------------------------
// scripts/fast.sh writes one JSON per run (scripts/fast-result.mjs): every check with its section, verdict and
// milliseconds, and the run's wall clock. The prover keeps it (WA_SHIP_RESULT) and this is the split it exists for:
// seconds of checks against seconds of Lua rows, which no other artifact of a proof carries.
export function runSplit(result) {
  const summary = result && result.summary ? result.summary : {};
  const checks = Array.isArray(result && result.checks) ? result.checks : [];
  const ms = list => list.reduce((sum, check) => sum + (Number(check.ms) || 0), 0);
  const lua = checks.filter(check => check.section === 'lua');
  const rest = checks.filter(check => check.section !== 'lua');
  return {
    wall_s: num(summary.elapsed_seconds),
    lua_ms: checks.length ? ms(lua) : null,
    lua_rows: checks.length ? lua.length : null,
    checks_ms: checks.length ? ms(rest) : null,
    checks: checks.length ? rest.length : null,
    failed: checks.filter(check => check.status === 'fail').map(check => check.name),
    commit: String((result && result.env && result.env.commit) || '') || null,
  };
}

// ---- the proof's record ----------------------------------------------------------------------------------------
// Everything the queue already knows, plus what the log and the result file said, in the one shape the line and the
// status line read. `phases` comes from scripts/ship-check.sh's WA_SHIP_PHASES file (its own seconds per phase).
export function buildProofRecord({
  mission = '', branch = '', sha = '', base = '', diff_base = null,
  started_at = 0, ended_at = 0, verdict = 'died', why = '', slot = null, load = null,
  planned_scope = null, retest = false, retest_from = null, log = null, branch_path = '',
  own_row = [], not_judged = null, flaky_green_alone = [], forgiven = [], logFacts = null, phases = null, result = null,
} = {}) {
  const facts = logFacts || parseProofLog('');
  const split = runSplit(result);
  const seconds = Math.max(0, Math.round((Number(ended_at) || 0) - (Number(started_at) || 0)));
  const rowsSelected = facts.rows_selected !== null ? facts.rows_selected
    : facts.narrowed === false && facts.lua_rows !== null ? facts.lua_rows : null;
  const rowsTotal = facts.rows_total !== null ? facts.rows_total
    : facts.narrowed === false && facts.lua_rows !== null ? facts.lua_rows : null;
  return {
    v: 1,
    mission: mission || '',
    branch: branch || '',
    branch_path: branch_path || '',
    sha: sha || '',
    base: base || '',
    diff_base: diff_base || '',
    started_at: num(started_at) ?? 0,
    ended_at: num(ended_at) ?? 0,
    seconds,
    verdict,
    why: why || '',
    red: (facts.red || []).slice(0, 5),
    own_row: (own_row || []).slice(0, 5),
    classified: [...(facts.classified_main_red || []), ...(facts.classified_flaky || [])],
    // WHO NOBODY JUDGED, and who was judged ALONE (Fable 02/12 12:22Z): "flaky" alone is not a refusal - a row that
    // failed in the run and passed alone on this tree WAS judged (green, alone). A caller that has read the alone
    // result passes it; without one, every classified name is treated as unjudged (the safe direction: it can only
    // make a proof red, never green).
    not_judged: (not_judged === null
      ? [...(facts.classified_main_red || []), ...(facts.classified_flaky || [])]
      : (not_judged || [])).slice(0, 8),
    flaky_green_alone: (flaky_green_alone || []).slice(0, 8),
    // land-free item 5: every red row a proof forgave, by name and why (scripts/lib/proof-forgive.mjs).
    forgiven: (forgiven || []).slice(0, 8).map((f) => ({name: String(f.name || ''), why: String(f.why || '').slice(0, 240)})),
    planned_scope: planned_scope || null,
    actual_scope: facts.narrowed === true ? 'narrow' : facts.narrowed === false ? 'full' : null,
    fallback_reason: facts.fallback_reason ?? null,
    narrowed: facts.narrowed === null ? null : Boolean(facts.narrowed),
    narrow_request_or_reason: facts.narrowed ? (facts.narrow_request || '') : (facts.narrow_reason || ''),
    rows_selected: rowsSelected,
    rows_total: rowsTotal,
    checks_selected: facts.checks_selected,
    checks_total: facts.checks_total,
    phases: phases && typeof phases === 'object' ? phases : null,
    run: {
      wall_s: split.wall_s,
      lua_ms: split.lua_ms ?? null,
      lua_rows: split.lua_rows ?? facts.lua_rows,
      checks_ms: split.checks_ms ?? null,
      checks: split.checks ?? null,
      compiles_s: facts.compiles_s,
      red: split.failed.slice(0, 5),
      commit: split.commit,
      verdict_line: facts.verdict_line || '',
    },
    slot: slot === null ? null : num(slot),
    load: load === null ? null : num(load),
    retest: Boolean(retest),
    retest_from: retest_from || '',
    log: log || '',
  };
}

// FABLE'S RULE (02/12), as the prover applies it: a row this branch's own diff adds or touches that NOBODY JUDGED
// (already red on main, or flaky whose alone re-run did not pass) makes the proof not green. Returns the names, so the
// verdict can say which. The cut is `record.not_judged`, never `record.classified`: a flaky row that passed alone on
// this tree was judged and must not stop a 50-row plan on one timing flake.
export function ownRowsNotJudged(record, ownRows) {
  const own = new Set((ownRows || []).map(name => String(name)));
  const candidates = record && Array.isArray(record.not_judged) ? record.not_judged : (record && record.classified) || [];
  return candidates.filter(name => own.has(name));
}

// ---- status ---------------------------------------------------------------------------------------------------
const stats = list => {
  const seconds = list.map(record => Number(record.seconds) || 0).sort((a, b) => a - b);
  return {
    proofs: list.length,
    median_s: seconds.length ? seconds[Math.floor(seconds.length / 2)] : null,
    worst_s: seconds.length ? seconds[seconds.length - 1] : null,
    narrowed: list.filter(record => record.narrowed === true).length,
    died: list.filter(record => record.verdict === 'died').length,
    retests: list.filter(record => record.retest).length,
    own_row: list.filter(record => record.verdict === 'red' && record.why === 'own row not judged').length,
  };
};

// THE TWO WINDOWS: the last 24 h against the 24 h before it, from the same store, so "faster than yesterday" is a
// number and not a memory.
export function proofWindows(records, now = Math.floor(Date.now() / 1000), windowS = WINDOW_S) {
  const inWindow = (list, from, to) => list.filter(record => (record.at || 0) > from && (record.at || 0) <= to);
  return {
    current: stats(inWindow(records, now - windowS, now)),
    previous: stats(inWindow(records, now - 2 * windowS, now - windowS)),
  };
}

const pct = (part, whole) => (whole > 0 ? `${Math.round((part / whole) * 100)}%` : 'none');
// AGAINST THE WINDOW BEFORE, EVERY TIME (job 2): a line that hid the second window whenever the two numbers matched
// would answer "is it faster than yesterday" with a number that cannot be read that way.
const against = (now, before, suffix = '') => (now === null ? 'none' : `${now}${suffix}`);

// One line, the shape Victor asked for: "today's median proof seconds against yesterday's, the share narrowed and
// how many died".
export function proofStatusLine(windows) {
  const {current: a, previous: b} = windows;
  return `proofs (24 h): ${a.proofs} (24 h before: ${b.proofs}); median ${against(a.median_s, b.median_s, ' s')} (24 h before: ${against(b.median_s, null, ' s')});`
    + ` worst ${against(a.worst_s, b.worst_s, ' s')} (24 h before: ${against(b.worst_s, null, ' s')});`
    + ` narrowed ${pct(a.narrowed, a.proofs)} (24 h before: ${pct(b.narrowed, b.proofs)});`
    + ` died ${a.died} (24 h before: ${b.died})${a.died ? ' - RED' : ''}; retests ${a.retests} (24 h before: ${b.retests});`
    + ` red on an own unjudged row ${a.own_row} (24 h before: ${b.own_row})`;
}

// The table `landing-queue history --proves` prints: the long form of the same records, newest first.
export function proofTableRows(records, limit = 10) {
  return records.slice(-Math.max(1, Number(limit) || 10)).reverse();
}

// Door reads need the newest verdict for this commit and durations for the ETA.
// Keep the search window and order identical to history, even for repeated SHAs.
export function doorProofRows(rows, sha) {
  const match = rows.find(row => row.sha === sha);
  return rows.filter(row => row === match || row.seconds != null).map(row =>
    row === match ? row : {seconds: row.seconds});
}

export const PROOF_TABLE_HEADER =
  'at (UTC)          branch                              sha          verdict  total   narrowed rows        checks     split s (checks/lua/compiles)  slot load  retest  red / why';

const show = (value, suffix = '') => (value === null || value === undefined || value === '' ? '?' : String(value) + suffix);
const seconds = ms => (ms === null || ms === undefined ? '?' : String(Math.round(Number(ms) / 1000)));

// One record, one line: the same facts the status line aggregates, readable one proof at a time.
export function proofTableLine(record) {
  const run = record.run || {};
  const at = new Date((Number(record.ended_at) || Number(record.at) || 0) * 1000).toISOString().slice(0, 16).replace('T', ' ');
  const branch = String(record.branch || '?').slice(0, 35).padEnd(35);
  const sha = String(record.sha || '').slice(0, 12).padEnd(12) || ''.padEnd(12);
  const total = show(record.seconds).padStart(5);
  const narrowed = (record.narrowed === true ? 'yes' : record.narrowed === false ? 'no' : '?').padEnd(7);
  const rows = show(record.rows_selected) + '/' + show(record.rows_total);
  const checks = show(record.checks_selected) + '/' + show(record.checks_total);
  const split = seconds(run.checks_ms) + '/' + seconds(run.lua_ms) + '/' + show(run.compiles_s);
  const why = record.verdict === 'red' ? (record.own_row && record.own_row.length ? 'own row not judged: ' + record.own_row.join(' ')
    : (record.why || (record.red && record.red.length ? record.red.join(' ') : '?')))
    : record.verdict === 'died' ? (record.why || 'no verdict')
      : (record.red && record.red.length ? record.red.join(' ') : '');
  const fallback = record.fallback_reason ? ' [fallback from ' + (record.planned_scope || 'unknown plan') + ': ' + record.fallback_reason + ']' : '';
  return `${at}  ${branch}  ${sha}  ${String(record.verdict || '?').padEnd(7)}  ${total}s  ${narrowed}  ${rows.padEnd(11)}  ${checks.padEnd(10)}  ${split.padEnd(29)}  ${show(record.slot).padStart(4)} ${show(record.load).padStart(5)}  ${(record.retest ? 'yes' : 'no').padEnd(6)}  ${record.mission ? record.mission + ' ' : ''}${why}${fallback}`;
}
