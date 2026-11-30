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
//   * CORE checks run always: cheap contract checks over the whole tree.
//
//   node scripts/lib/ship-select.mjs --fast scripts/fast.sh --paths <changed path>...   -> one check name per line
//   node scripts/lib/ship-select.mjs --fast scripts/fast.sh --base origin/main          -> the same, from git
// The first stderr line says how many were selected and why; exit 0, or 2 on a usage error.
import fs from 'node:fs';
import path from 'node:path';
import {execFileSync} from 'node:child_process';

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

export const CORE = ['prompt-docs', 'instructions', 'features-registry', 'orphan-tests', 'cli-help', 'fast-result'];

// [pattern over a changed path, pattern over a check NAME it selects]
export const AREAS = [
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
    if (line.trim().startsWith('#')) continue;
    const m = /(?:^|[\s;&|(])(?:check|check_alone) ([A-Za-z0-9._-]+) (.*)$/.exec(line);
    if (!m) continue;
    const scripts = [...m[2].matchAll(/scripts\/[A-Za-z0-9._\/-]+\.(?:sh|mjs|js|lua|py|cjs)/g)].map(x => x[0]);
    const entry = out.get(m[1]) || new Set();
    for (const s of scripts) entry.add(s);
    out.set(m[1], entry);
  }
  return out;
}

// Rust crates whose code is NOT the node binary every check runs: a component is its own wasm, judged by the
// checks that name it, and the sentinel is the deploy area's.
const NOT_THE_NODE = /^rust\/(components\/|wa-sentinel\/|browser-html\/|ui-wasm\/|vision-ocr\/)/;

export function select({fastText, changed, required = '', root = '.', read = p => fs.readFileSync(path.join(root, p), 'utf8')}) {
  const checks = checksOf(fastText);
  const all = [...checks.keys()];
  const why = new Map();
  const mark = (name, reason) => { if (checks.has(name) && !why.has(name)) why.set(name, reason); };
  if (/^\*$/m.test(required)) { for (const n of all) mark(n, 'unaccounted change: everything'); return {names: all, why}; }
  const binary = changed.find(p => /^rust\/[^/]+\//.test(p) && !NOT_THE_NODE.test(p) && !/\.md$/.test(p));
  if (binary) { for (const n of all) mark(n, `${binary} changes the node binary every check runs`); return {names: all, why}; }
  for (const n of CORE) mark(n, 'core');
  const texts = new Map();
  const textOf = s => { if (!texts.has(s)) { try { texts.set(s, read(s)); } catch { texts.set(s, ''); } } return texts.get(s); };
  for (const [name, scripts] of checks) {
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
  let fast = 'scripts/fast.sh', base = null, paths = null, required = '';
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--fast') fast = args[++i];
    else if (args[i] === '--base') base = args[++i];
    else if (args[i] === '--required') required = fs.readFileSync(args[++i], 'utf8');
    else if (args[i] === '--paths') { paths = args.slice(i + 1); break; }
    else { console.error(`ship-select: unknown argument ${args[i]}`); process.exit(2); }
  }
  if (!paths && !base) { console.error('usage: ship-select.mjs [--fast f] [--required file] (--base <rev> | --paths p...)'); process.exit(2); }
  const changed = paths || changedFrom(base);
  const {names, why} = select({fastText: fs.readFileSync(fast, 'utf8'), changed, required});
  console.error(`ship-select: ${names.length} of ${checksOf(fs.readFileSync(fast, 'utf8')).size} checks for ${changed.length} changed path(s)`);
  for (const n of names) console.error(`ship-select:   ${n}: ${why.get(n)}`);
  console.log(names.join('\n'));
}
