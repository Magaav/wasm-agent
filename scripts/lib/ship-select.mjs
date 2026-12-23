#!/usr/bin/env node
// WHICH CHECKS A SHIP RUNS (five-lanes step 1, 30/11). scripts/fast.sh runs ~160 named checks (pty rows, deploy
// rows, install rows...) on top of its Lua rows, and until today every one of them ran on every landing whatever
// the diff touched: a 3-file JS change paid deploy-alive-hold (153 s), sentinel-home (52 s) and a dozen 30-48 s
// pty rows, 11.4 min in all (#178), and most of the day's noise refusals came from those same rows.
//
// A ship runs the checks its diff can reach; the rest run beside the train (main-health) and a red there is
// reverted. The selection is DERIVED from the tree, never a hand list of names:
//   * a check runs when the diff changes one of its own scripts, or a path its scripts name;
//   * AREA rules, for code every check drives through the binary: the TUI selects the pty checks, the deploy
//     and install path selects theirs, the queue and the runner select the landing checks;
//   * a Rust crate compiled into the node changes the binary every check runs: all checks;
//   * an unaccounted change (required-rows.sh answered '*') runs all checks;
//   * a check that became a ROW is selected by THE RUNNER'S OWN RULE, not by this file: `checkRules` below asks
//     scripts/lib/fast-rows.sh (`wa_fast_core_checks`, `wa_fast_check_map`) which checks this diff reaches, so
//     the selector and scripts/fast.sh cannot disagree about it (mission contract-checks-are-rows, 02/12: a ship
//     that changed one Lua path ran `landing-queue` - 530-657 s, a whole landing - because its test file
//     MENTIONS that path, a dependency on a string and not on the code);
//   * CORE checks run always: cheap contract checks over the whole tree - the runner's list, read from the same
//     table (`wa_fast_core_checks`), so there is one core and not two.
//
//   node scripts/lib/ship-select.mjs --fast scripts/fast.sh --paths <changed path>...   -> one check name per line
//   node scripts/lib/ship-select.mjs --fast scripts/fast.sh --base origin/main          -> the same, from git
// The first stderr line says how many were selected and why; exit 0, or 2 on a usage error.
import fs from 'node:fs';
import path from 'node:path';
import {execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';

// The tree this selector ships FROM (scripts/lib/ship-select.mjs -> the root): the one that holds the check rules.
const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');

/** <paths> -> {ruled, reached, fixtureSkips}: every check scripts/lib/fast-rows.sh has a ROW for, and the reason a check this
 *  diff reaches was reached (a `<decision> <check> <why>` line, wa_fast_checks_for). null when the rules cannot
 *  be read - an old checkout, a machine without bash - and `select` then runs EVERY check: a selector that
 *  narrowed on a table it could not read would narrow to nothing. */
export function checkRules(paths) {
  try {
    const out = execFileSync('bash', ['-c', '. scripts/lib/fast-rows.sh >/dev/null 2>&1 || exit 3; wa_fast_checks_for "$@"',
      'fast-rows', ...paths], {cwd: REPO, encoding: 'utf8', timeout: 300000, maxBuffer: 8 << 20});
    const ruled = new Set(), reached = new Map(), fixtureSkips = new Set();
    for (const line of String(out).split('\n')) {
      const [decision, name, why, scope] = line.split('\t');
      if (!name) continue;
      ruled.add(name);
      if (decision === 'run') reached.set(name, why || 'reached by this diff');
      if (decision === 'skip' && scope === 'fixture') fixtureSkips.add(name);
    }
    return {ruled, reached, fixtureSkips};
  } catch { return null; }
}

/** The runner's never-dropped core (scripts/lib/fast-rows.sh, wa_fast_core_checks): ONE list, read here rather
 *  than kept beside it. A tree that cannot answer gives none, and `select`'s own fallback runs every check. */
export const CORE = (() => {
  try {
    return execFileSync('bash', ['-c', '. scripts/lib/fast-rows.sh >/dev/null 2>&1 || exit 3; wa_fast_core_checks'],
      {cwd: REPO, encoding: 'utf8', timeout: 60000}).split('\n').map(s => s.trim()).filter(Boolean);
  } catch { return []; }
})();

// The one check command a ship runs (scripts/landing-queue.mjs land).
export const SHIP_CHECK = 'bash scripts/ship-check.sh';
// The verdict of a RED ship check (scripts/ship-check.sh): exit 3 is the machine, anything else names the
// failures the branch adds - its "FAIL <name>" lines, already compared with main by name.
export function shipOutcome(captured, run) {
  // EXIT 0 IS A PASS, whatever fast.sh printed on the way: the ship check already re-ran its reds alone and on main
  // and charged none (a flaky row is recorded, not charged). Measured 30/11: #201's ship check said "flaky, not
  // charged: mission-amend ... green in 688s" and exited 0, the queue's log parser saw fast.sh's two "FAIL
  // mission-amend" lines, and this function charged them to the branch as "2 failure(s) this branch adds".
  if (Number(captured.code) === 0) return {verdict: 'pass', why: 'the ship check passed (its reds, if any, were not this branch\'s: flaky or main\'s own)'};
  if (Number(captured.code) === 3) return {verdict: 'environment', why: 'the ship check could not run (exit 3)'};
    // Only the ship check's OWN verdict lines: fast.sh's "FAIL lua scripts/x.lua (exit 1)" lines precede them and
  // their first word is a section, not a name (#181 charged "lua").
  const names = [...String(captured.output || '').matchAll(/^SHIP-FAIL (\S+)/gm)].map(m => m[1]);
  const listed = names.length ? [...new Set(names)] : (run.failures || []).map(f => f.name);
  return {verdict: 'worse', new_failures: listed,
    why: `${listed.length} failure(s) this branch adds (red here, green on main): ${listed.join(', ') || 'unnamed - see the log'}`};
}

// [pattern over a changed path, pattern over a check NAME it selects]
export const AREAS = [
  [/^[iw]$/, /^install-front-door$/], // Root installer scripts have no slash for the script-text rule.
  [/^(lua\/core\/(cli_view|cli_input|cli_render|cli_screen|chat|local_views|views?|term|keymap|status_line|session_view|copy|links|run_block|markdown)[a-z_]*\.lua|rust\/wa-term\/)/, /-pty$/],
  [/^(rust\/wa-sentinel\/|lua\/core\/(deploy|update|install|upgrade|release|health|sentinel|remote_update|wave)[a-z_]*\.lua|scripts\/(deploy|upgrade|install|release)[a-z0-9._-]*)/,
    /^(deploy-|sentinel-|health-|install-|fresh-install|ledger-upgrade|release-|linux-channel|version-once|one-turn|main-health|publish-|prune-|node-binaries)/],
  [/^(scripts\/(landing-queue|fast|required-rows|ship-check|rows-cost)[a-z0-9._-]*|scripts\/lib\/(landing|fast|ship|onebuild|build|deploy-gate|sqlite-lease)[a-z0-9._-]*)/,
    /^(landing-|queue-|fast-|discrimination|onebuild|build-|orphan-tests|slow-rows|gate-cargo|deploy-pin|reclaim-|session-liveness|scratch-home|tmp-cleanliness)/],
];

// Every `check <name> ...` line of the runner, with the scripts it names.
export function checksOf(fastText) {
  const out = new Map();
  for (const line of fastText.split('\n')) {
    // Keep the runner's command prefixes (including conditionals and env assignments),
    // but not quoted prose like printf 'the check was not run'. Mask at equal width
    // so the original arguments still give us quoted driver paths.
    const code = line.replace(/'[^']*'|"(?:\\.|[^"\\])*"|\\.|(?:^|\s)#.*/g,
      token => '@'.repeat(token.length));
    const m = /(?:^|[\s;&|(])check(?:_alone)?\s+([\w.-]+)\s+/.exec(code);
    if (!m) continue;
    const args = line.slice(m.index + m[0].length);
    const scripts = [...args.matchAll(/scripts\/[A-Za-z0-9._\/-]+\.(?:sh|mjs|js|lua|py|cjs)/g)].map(x => x[0]);
    const entry = out.get(m[1]) || new Set();
    for (const s of scripts) entry.add(s);
    out.set(m[1], entry);
  }
  return out;
}

// Rust crates whose code is NOT the node binary every check runs: a component is its own wasm, judged by the
// checks that name it, and the sentinel is the deploy area's.
const NOT_THE_NODE = /^rust\/(components\/|wa-sentinel\/|browser-html\/|ui-wasm\/|vision-ocr\/)/;

// A module-map pattern turned into a matcher. The same three rules the map itself documents: a trailing ** matches
// anything under a directory, a single * stays inside one path segment, and everything else is literal.
export const toRegExp = (pattern) => {
  const body = pattern.endsWith("/") ? pattern + "**" : pattern;
  let out = "";
  for (let i = 0; i < body.length; i += 1) {
    const ch = body[i];
    if (ch === "*") { if (body[i + 1] === "*") { out += ".*"; i += 1; } else { out += "[^/]*"; } }
    else if (".+^$()|[]?{}".includes(ch)) { out += String.fromCharCode(92) + ch; }
    else { out += ch; }
  }
  return new RegExp("^" + out + "$");
};

export function select({fastText, changed, required = '', root = '.', read = p => fs.readFileSync(path.join(root, p), 'utf8'), engine = null}) {
  const checks = checksOf(fastText);
  const all = [...checks.keys()];
  const why = new Map();
  const mark = (name, reason) => { if (checks.has(name) && !why.has(name)) why.set(name, reason); };
  if (/^\*$/m.test(required)) { for (const n of all) mark(n, 'unaccounted change: everything'); return {names: all, why}; }
  const binary = changed.find(p => /^rust\/[^/]+\//.test(p) && !NOT_THE_NODE.test(p) && !/\.md$/.test(p));
  if (binary) { for (const n of all) mark(n, `${binary} changes the node binary every check runs`); return {names: all, why}; }
  // THE RUNNER'S OWN TABLE FIRST (wa_fast_checks_for): a check it has a row for is decided there and by nothing
  // below. No answer at all is not "nothing reached": it is "this tree cannot say", and then every check runs.
  const rules = checkRules(changed);
  if (!rules) {
    for (const n of all) mark(n, 'scripts/lib/fast-rows.sh could not be read here: every check runs');
    return {names: all, why};
  }
  // WA_ENGINE_SELECTS=1 (phase 4): THE PLAN DECIDES. The selection is the always-on CORE rows, the two rows that
  // prove the modules, and the checks each planned module DECLARES in the map. Two refusals, both selecting
  // everything rather than less: a plan naming a module the map does not have, and a changed path no module owns.
  // A narrowed run that cannot account for a path is the failure this mission exists to prevent.
  // THE ROWS THAT PROVE THE MODULES ARE NOT THIS SELECTION TO MAKE. scripts/test-engine-plan.mjs (which proves every
  // module its plan names) is a gate_run in scripts/test.sh, and a gate is not narrowable - so a switched selection
  // narrows fast.sh rows and leaves the evidence rows untouched, by construction rather than by a list here.
  // THE SWITCH WITHOUT A PLAN FILE (09/12): required-rows.sh is the one authority. Its engine branch is what was
  // replayed and measured (the whole-node filter, the rules' Lua rows kept); this takes the checks it named, plus CORE.
  if (engine) {
    // Apply the runner's explicit fixture skips before counting checks. Don't apply every
    // skip: the ship sees Rust projected onto Lua paths, unlike the runner (windows-compile).
    const effective = () => {
      for (const n of rules.fixtureSkips) why.delete(n);
      return {names: all.filter(n => why.has(n)), why};
    };
    if (engine.fromRequired) {
      for (const n of CORE) mark(n, 'core');
      for (const line of required.split('\n')) mark(line.trim(), 'required-rows.sh (engine) selected it');
      return effective();
    }
    const modules = new Map((engine.map.modules || []).map((module) => [module.id, module]));
    const patternsOf = (module) => [...(module.paths || []), ...(module.wit || []), ...(module.tests || [])].map(toRegExp);
    let refused = "";
    for (const id of engine.modules || []) if (!modules.has(id)) refused = "a plan names the module " + id + ", which the map does not have";
    const owned = (file) => [...modules.values()].some((module) => patternsOf(module).some((re) => re.test(file)));
    const orphan = changed.find((file) => !owned(file));
    if (orphan) refused = "no module owns the changed path " + orphan;
    if (refused) { for (const n of all) mark(n, refused); return {names: all, why}; }
    for (const n of CORE) mark(n, "core");
    for (const id of engine.modules || []) for (const name of modules.get(id).checks || []) mark(name, "module " + id + " declares it");
    return effective();
  }
  for (const n of CORE) mark(n, 'core');
  for (const [name, reason] of rules.reached) mark(name, reason);
  const texts = new Map();
  const textOf = s => { if (!texts.has(s)) { try { texts.set(s, read(s)); } catch { texts.set(s, ''); } } return texts.get(s); };
  for (const [name, scripts] of checks) {
    // A ruled check answers to the runner's table, never to a mention in its own script nor to an area rule.
    if (rules.ruled.has(name)) continue;
    for (const s of scripts) {
      if (changed.includes(s)) { mark(name, `its script ${s} changed`); break; }
      const text = textOf(s);
      const hit = changed.find(p => p.includes('/') && text.includes(p));
      if (hit) { mark(name, `${s} names ${hit}`); break; }
      // A component a check exercises by name (rust/components/<x>/ -> "<x>" in the script).
      const comp = changed.map(p => /^rust\/components\/([^/]+)\//.exec(p)).find(m => m && text.includes(m[1]));
      if (comp) { mark(name, `${s} exercises component ${comp[1]}`); break; }
    }
    for (const [paths, names] of AREAS) {
      const hit = changed.find(p => paths.test(p));
      if (hit && names.test(name)) mark(name, `area of ${hit}`);
    }
  }
  return {names: all.filter(n => why.has(n)), why};
}

function changedFrom(base) {
  const diff = execFileSync('git', ['diff', '--name-only', `${base}...HEAD`], {encoding: 'utf8'});
  return diff.split('\n').filter(Boolean);
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const args = process.argv.slice(2);
  let fast = 'scripts/fast.sh', base = null, paths = null, required = '', enginePlan = null;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--fast') fast = args[++i];
    else if (args[i] === '--base') base = args[++i];
    else if (args[i] === '--required') required = fs.readFileSync(args[++i], 'utf8');
    else if (args[i] === '--engine-plan') enginePlan = args[++i];
    else if (args[i] === '--paths') { paths = args.slice(i + 1); break; }
    else { console.error(`ship-select: unknown argument ${args[i]}`); process.exit(2); }
  }
  if (!paths && !base) { console.error('usage: ship-select.mjs [--fast f] [--required file] (--base <rev> | --paths p...)'); process.exit(2); }
  const changed = paths || changedFrom(base);
  // THE SWITCH. WA_ENGINE_SELECTS=1 says the plan decides; --engine-plan names the file it decided with. Asking for the
  // switch without a plan is a REFUSAL, not a silent fallback: a caller that meant to narrow and did not must hear it.
  let engine = null;
  const asked = process.env.WA_ENGINE_SELECTS === '1';
  // Switched with no plan file: the checks come from --required, which ship-check.sh then asks in diff mode (one
  // authority). Switched with neither is still a refusal: nothing would say what the engine chose.
  if (asked && !enginePlan && !required) { console.error('ship-select: WA_ENGINE_SELECTS=1 but neither --engine-plan nor --required was given'); process.exit(2); }
  if (asked && !enginePlan) engine = {fromRequired: true};
  if (enginePlan) engine = {modules: JSON.parse(fs.readFileSync(enginePlan, 'utf8')).modules || [], map: JSON.parse(fs.readFileSync('factory/module-map.json', 'utf8'))};
  const {names, why} = select({fastText: fs.readFileSync(fast, 'utf8'), changed, required, engine});
  console.error(`ship-select: ${names.length} of ${checksOf(fs.readFileSync(fast, 'utf8')).size} checks for ${changed.length} changed path(s)`);
  for (const n of names) console.error(`ship-select:   ${n}: ${why.get(n)}`);
  console.log(names.join('\n'));
}
