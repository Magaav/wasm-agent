#!/usr/bin/env node
// THE ENGINE'S PLAN, PRINTED BESIDE THE OLD SELECTION - ADVISORY ONLY (phase 3, 08/12).
//
// WHY ADVISORY. The brief is explicit: the engine runs beside the old proof until it has AGREED with health on every
// landing for a stated number of landings; only then does it decide. So this row changes nothing about what runs. What it
// does is make the two selections comparable on real landings, in one line each, so the agreement is a record rather than
// an impression:
//
//   <utc>  <commit>  engine: N module(s) [ids]  old: M check(s)  rows: K
//
// It REFUSES on the only thing an advisory row may refuse: the engine itself failing, or answering an empty plan for a
// diff that is not empty. A planner that goes quiet is worse than one that is wrong, because silence reads as agreement.
//
//   node scripts/test-engine-plan.mjs [--tree DIR] [--base origin/main] [--record FILE]
import {execFileSync} from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '..');
const arg = (name, fallback) => {
  const at = process.argv.indexOf(name);
  return at === -1 ? fallback : process.argv[at + 1];
};
const tree = path.resolve(arg('--tree', repo));
const base = arg('--base', 'origin/main');
// THE RECORD LIVES OUTSIDE THE TREE. A row that writes into the repository dirties the tree it is proving (measured:
// the proof refuses a dirty tree), so the record goes beside the factory state, keyed by nothing but the day.
const stateDir = (() => {
  try { return execFileSync('git', ['-C', tree, 'rev-parse', '--path-format=absolute', '--git-common-dir'], {encoding: 'utf8'}).trim(); }
  catch { return path.join(tree, '.git'); }
})();
const record = path.resolve(arg('--record', path.join(stateDir, 'wa-factory', 'engine-plan.tsv')));
const say = (line) => process.stdout.write(line + '\n');
const fail = (why) => { process.stderr.write('engine-plan: ' + why + '\n'); process.exit(1); };

let head = '';
try { head = execFileSync('git', ['-C', tree, 'rev-parse', '--short', 'HEAD'], {encoding: 'utf8'}).trim(); } catch { fail('cannot read HEAD'); }

// 1a. THE BASE IS A TREE, NOT A REV. The engine digests a tree (its interface digests read a module's worlds from
// disk), so the base rev is materialised once in a detached worktree the row owns and removes: a rev name handed to
// --base made the engine answer "origin/main is not a git tree" (measured 08/12).
const baseTree = path.join(stateDir, 'wa-factory', 'base-tree');
let baseReady = false;
try {
  execFileSync('git', ['-C', tree, 'worktree', 'remove', '--force', baseTree], {stdio: 'ignore'});
} catch { /* nothing to remove */ }
try {
  fs.rmSync(baseTree, {recursive: true, force: true});
  execFileSync('git', ['-C', tree, 'worktree', 'add', '--detach', baseTree, base], {stdio: 'ignore'});
  baseReady = true;
} catch (error) {
  fail('cannot materialise the base ' + base + ' as a tree: ' + String(error.message).split('\n')[0]);
}

// 1b. THE ENGINE'S ANSWER: which modules this branch changes, from digests alone.
let plan = null;
try {
  const raw = execFileSync('cargo', ['run', '--quiet', '--offline', '-p', 'wa-engine', '--', 'plan',
    '--base', baseTree, '--tree', tree, '--map', path.join(tree, 'factory', 'module-map.json'),
    '--toolchain', process.env.WA_COMPONENT_TOOLCHAIN || 'node-default', '--json'],
    {cwd: path.join(tree, 'rust'), encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 32 * 1024 * 1024});
  plan = JSON.parse(raw);
} catch (error) {
  fail('the engine could not answer a plan for this tree (' + String(error.message).split('\n')[0] + ') - an advisory row that cannot measure must say so');
}
if (!plan || !Array.isArray(plan.prove)) fail('the engine answered no plan');

// 2. THE OLD SELECTION: the check names the same diff selects today (never used to decide anything here).
let old = [];
try {
  const raw = execFileSync('node', [path.join(tree, 'scripts', 'lib', 'ship-select.mjs'), '--fast',
    path.join(tree, 'scripts', 'fast.sh'), '--base', base], {cwd: tree, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024});
  old = raw.split('\n').map((line) => line.trim()).filter((line) => line && !line.startsWith('#'));
} catch {
  old = []; // a selector that cannot answer is itself reported by its own rows; here it would only hide the engine's line
}

// 3. A DIFF THAT IS EMPTY IS ALLOWED TO PLAN NOTHING; A DIFF THAT IS NOT, IS NOT.
let changed = 0;
try {
  const raw = execFileSync('git', ['-C', tree, 'diff', '--name-only', base + '...HEAD'], {encoding: 'utf8'});
  changed = raw.split('\n').filter(Boolean).length;
} catch { /* a base that is not there is the caller's problem, named below */ }
if (changed > 0 && plan.prove.length === 0) {
  fail('the tree changes ' + changed + ' path(s) but the engine plans nothing - a silent planner reads as agreement');
}

// 4. THE PLAN MUST COVER ITS OWN DIFF. Stronger than comparing to the old selection (which answers "every check runs"
// whenever it cannot account for a path): for every path this branch changes, the module that owns it must be IN the
// plan. A changed path whose module is missing is a hole in the plan - the engine auditing itself, per landing, with
// nothing decided about what runs.
const map = JSON.parse(fs.readFileSync(path.join(tree, "factory", "module-map.json"), "utf8"));
const toRegex = (pattern) => {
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
const owners = map.modules.map((module) => ({ id: module.id, patterns: [...(module.paths || []), ...(module.wit || []), ...(module.tests || [])].map(toRegex) }));
const changedPaths = (() => {
  try {
    return execFileSync("git", ["-C", tree, "diff", "--name-only", base + "...HEAD"], {encoding: "utf8"}).split(String.fromCharCode(10)).filter(Boolean);
  } catch { return []; }
})();
const planned = new Set(plan.prove.map((entry) => entry.id));
const uncovered = [];
for (const file of changedPaths) {
  const owners_of = owners.filter((owner) => owner.patterns.some((re) => re.test(file))).map((owner) => owner.id);
  if (owners_of.length === 0) { uncovered.push(file + " (no module)"); continue; }
  if (!owners_of.some((id) => planned.has(id))) uncovered.push(file + " (" + owners_of.join("/") + ")");
}
if (uncovered.length) {
  fail("the plan does not cover its own diff: " + uncovered.slice(0, 6).join(", ") + (uncovered.length > 6 ? " and " + (uncovered.length - 6) + " more" : ""));
}
const modules = plan.prove.map((entry) => entry.id + ':' + entry.why);
const line = [new Date().toISOString(), head, 'engine: ' + plan.prove.length + ' module(s) [' + modules.join(', ') + ']',
  'old: ' + old.length + ' check(s)', 'paths: ' + changed].join('\t');
try {
  fs.mkdirSync(path.dirname(record), {recursive: true});
  fs.appendFileSync(record, line + '\n');
} catch (error) {
  fail('cannot write the record ' + record + ': ' + error.message);
}
say('engine plan: ' + plan.prove.length + ' module(s), old selection: ' + old.length + ' check(s), ' + changed + ' path(s) changed, all covered');
try {
  execFileSync('git', ['-C', tree, 'worktree', 'remove', '--force', baseTree], {stdio: 'ignore'});
} catch { /* the next run removes it */ }

say('engine-plan ok (advisory: it records what each selection would do, and decides nothing)');
