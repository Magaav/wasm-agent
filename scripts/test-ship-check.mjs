#!/usr/bin/env node
// The check for scripts/ship-check.sh, scripts/lib/ship-select.mjs and scripts/lib/rust-reach.mjs (named here by path, so
// scripts/required-rows.sh maps a change to either file to this check).
// THE SHIP CHECK (five-lanes step 1): which checks a ship runs, how a red ship check becomes the queue's verdict,
// and that a caller cannot hand a ship the full suite. Seconds, no repository and no node.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {select, checksOf, CORE, SHIP_CHECK, shipOutcome} from './lib/ship-select.mjs';
import {reach, namesOf} from './lib/rust-reach.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
let checks = 0;
const ok = (value, label, detail = '') => {
  if (!value) { console.error(`FAIL ${label}${detail ? `: ${detail}` : ''}`); process.exit(1); }
  checks += 1; console.log(`ok - ${label}`);
};

// A runner with five checks: two core-named, one pty, one deploy, one whose script names a Lua module.
const FAST = [
  '# check commented-out scripts/test-nothing.sh',
  'check prompt-docs bash scripts/sync-prompt-docs.sh --check',
  'check cli-help bash scripts/test-cli-help.sh',
  'WA_BIN="$bin" check block-resize-pty node scripts/test-block-resize-pty.mjs',
  'WA_BIN="$bin" check deploy-child bash scripts/test-deploy-child.sh',
  'check names-a-module node scripts/test-names.mjs',
].join('\n');
const SCRIPTS = {'scripts/test-names.mjs': "dofile('lua/core/remote_transfer.lua')", 'scripts/test-deploy-child.sh': 'wa-sentinel'};
const read = p => SCRIPTS[p] || '';
const pick = (changed, required = '') => select({fastText: FAST, changed, required, read}).names.sort();

ok(checksOf(FAST).size === 5, 'every check line is read, a comment is not', JSON.stringify([...checksOf(FAST).keys()]));
const commandRows = checksOf([
  "printf 'the check was not run: %s' \"$reason\"",
  'echo "example: check_alone imaginary bash scripts/not-run.sh"',
  'true # check commented bash scripts/absent.sh',
  '  VAR="two words" WA_BIN="$bin" check_alone isolated bash "scripts/first.sh"',
  'ready && check isolated node scripts/second.mjs',
  'check other bash factory/test-other.sh',
].join('\n'));
ok(JSON.stringify([...commandRows.keys()]) === '["isolated","other"]',
  'quoted diagnostics and comments are not check commands', JSON.stringify([...commandRows.keys()]));
ok([...commandRows.get('isolated')].join(',') === 'scripts/first.sh,scripts/second.mjs',
  'assignment prefixes, conditionals and quoted driver paths preserve both drivers');
ok(['if ', '! ', 'time ', '{ '].every(prefix => checksOf(`${prefix}check guarded bash scripts/run.sh`).has('guarded')),
  'command wrappers do not hide real checks');
ok(JSON.stringify(pick(['docs/x.md'])) === JSON.stringify(['cli-help', 'prompt-docs']),
  'a docs change runs only the core checks', JSON.stringify(pick(['docs/x.md'])));
ok(pick(['lua/core/remote_transfer.lua']).includes('names-a-module'), 'a check whose script names a changed path runs');
ok(!pick(['lua/core/remote_transfer.lua']).includes('block-resize-pty'), 'and a pty check that does not reach it does not');
ok(pick(['lua/core/cli_view.lua']).includes('block-resize-pty'), 'a TUI module runs the pty checks (area rule)');
ok(!pick(['lua/core/cli_help.lua']).includes('block-resize-pty'), 'help text is not the TUI: no pty checks for cli_help.lua');
ok(pick(['rust/wa-sentinel/src/main.rs']).includes('deploy-child'), 'the sentinel runs the deploy checks');
ok(pick(['rust/wa-capabilities/src/host.rs']).length === 5, 'a crate in the node binary runs every check');
ok(pick(['rust/components/codemode/src/lib.rs']).length < 5, 'a component is not the node binary');
ok(pick(['docs/x.md'], '*\n').length === 5, 'an unaccounted change (required-rows "*") runs every check');
ok(pick(['scripts/test-block-resize-pty.mjs']).includes('block-resize-pty'), 'a changed check script runs its own check');
ok(CORE.includes('prompt-docs') && CORE.includes('orphan-tests'), 'the core set holds the whole-tree contract checks');

// The real runner: every check name the selector can return is a check fast.sh really has.
const fastText = fs.readFileSync(path.join(ROOT, 'scripts/fast.sh'), 'utf8');
const real = checksOf(fastText);
for (const bridge of ['i', 'w']) {
  const names = select({fastText, changed: [bridge]}).names;
  ok(names.includes('install-front-door') && names.length < real.size,
    `the installer bridge ${bridge} runs the front-door check without selecting everything`);
}
ok(real.size > 100, `the real runner's checks are read (${real.size})`);
ok(CORE.every(name => real.has(name)), 'every core check exists in scripts/fast.sh', CORE.filter(n => !real.has(n)).join(', '));

// These split queue checks drive the real queue in a private repository. The checkout's
// runner is not the fixture's runner. Delta and deploy also inspect this tree directly.
const isolated = ['lane', 'recovery', 'ship', 'train', 'prove', 'seat'].map(n => `landing-queue-${n}`);
const queuePlan = (changed, engine = null, required = '') =>
  select({fastText, changed, engine, required}).names.filter(n => isolated.includes(n));
const engine = {fromRequired: true};
const expanded = isolated.join('\n');
const selector = 'scripts/lib/fast-' + 'rows.sh';
ok(!queuePlan([selector]).length, 'a selector-only change does not drive the isolated queue fixtures');
ok(!queuePlan([selector], engine, expanded).length, 'an expanded engine plan applies the same queue fixture rule up front');
for (const input of ['scripts/lib/landing-' + 'queue-fixture.mjs', 'scripts/lib/module-map-' + 'merge.mjs']) {
  ok(queuePlan([selector, input], engine, expanded).length === isolated.length, `the merged diff still reaches every fixture through ${input}`);
}
const laneScript = 'scripts/test-landing-' + 'queue-lane.mjs';
ok(queuePlan([laneScript]).join() === 'landing-queue-lane', 'one changed fixture script runs only its own isolated check');
ok(queuePlan(['scripts/q-' + 'runner.mjs']).join() === 'landing-queue-train', 'a dynamic import reaches just the train check');
ok(queuePlan([selector], engine, '*\n').length === isolated.length, 'an unknown input overrides the fixture rule');
const kept = ['landing-queue-deploy', 'landing-queue-delta', 'windows-compile'];
const projected = select({fastText, changed: [selector], engine, required: kept.join('\n')});
ok(kept.every(n => projected.names.includes(n)), 'the engine keeps tree readers and checks whose raw Rust paths may be projected away');

// Node Rust becomes the Lua it reaches (rust-reach.mjs), so a host-function change is not the whole suite.
const HUNK = '@@ -1 +1 @@\n+    "read_range" => read_range(args),\n+fn append_bytes(p: &Path) {}\n-    let dir = "dir";\n';
const named = namesOf(HUNK);
ok(named.has('read_range') && named.has('append_bytes') && !named.has('dir'), 'a hunk names what it defines, never a bare word', JSON.stringify([...named]));
const LUA = [{path: 'lua/core/remote_transfer.lua', text: 'local b = host.read_range(p, 0, 9)'},
  {path: 'lua/core/tools.lua', text: "schema('append_bytes', ...)"}, {path: 'lua/core/chat.lua', text: 'local dir = 1'}];
const hunks = p => (p.endsWith('host.rs') ? HUNK : '@@ -1 +1 @@\n+let x = 1;\n');
const r1 = reach({changed: ['rust/wa-capabilities/src/host.rs', 'docs/HOST.md'], hunks, lua: LUA});
ok(JSON.stringify(r1.paths) === JSON.stringify(['docs/HOST.md', 'lua/core/remote_transfer.lua', 'lua/core/tools.lua']) && !r1.whole,
  'a host function change reaches the Lua that calls it, and the Rust path is dropped', JSON.stringify(r1.paths));
const r2 = reach({changed: ['rust/wa-host-support/src/lua.rs'], hunks, lua: LUA});
ok(r2.paths.length === 0 && r2.quiet[0] === 'rust/wa-host-support/src/lua.rs', 'a hunk no Lua calls into is left to its crate\'s cargo rows');
ok(reach({changed: ['rust/Cargo.lock'], hunks, lua: LUA}).whole, 'the lockfile is still the whole suite');
ok(reach({changed: ['rust/wa-capabilities/build.rs'], hunks, lua: LUA}).whole, 'a build script is still the whole suite');
ok(reach({changed: ['rust/components/codemode/src/lib.rs'], hunks, lua: LUA}).paths[0] === 'rust/components/codemode/src/lib.rs',
  'a component is not node Rust: it passes through to the selectors unchanged');

// THE WORKER'S HAND-OFF CHECK (EVOLUTION-PLAN section 4): `ship-check.sh --handoff` answers three things in seconds and
// runs nothing else - the files the branch changed PARSE, the branch merges CLEANLY onto the base, and a diff the rules
// cannot account for is the LANE's run, never a worker's. The rows themselves are measured where a tree and a binary
// exist; what must not drift is the order and the refusal, so a temporary repository states them here.
{
  const repo = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-handoff-'));
  const repoGit = (...args) => spawnSync('git', ['-C', repo, ...args], {encoding: 'utf8'});
  repoGit('init', '-q', '-b', 'main');
  repoGit('config', 'user.email', 'handoff@example.com');
  repoGit('config', 'user.name', 'handoff');
  fs.mkdirSync(path.join(repo, 'scripts', 'lib'), {recursive: true});
  for (const f of ['scripts/ship-check.sh', 'scripts/parse-check.mjs', 'scripts/lib/main-red-attribution.sh', 'scripts/lib/base-verdict.sh']) {
    fs.copyFileSync(path.join(ROOT, f), path.join(repo, f));
  }
  // A missing queue inventory runs the affected group, but that conservative run is
  // not evidence that an arbitrary file in the merged tree has a test.
  fs.writeFileSync(path.join(repo, 'scripts/fast.sh'), `check landing-queue-lane node ${laneScript}\n`);
  const unknown = spawnSync('bash', ['-c', '. "$1" && wa_fast_checks_for "$2" && wa_fast_required_rows "$2"',
    'fixture', path.join(ROOT, selector), 'unknown-input.xyz'], {cwd: repo, encoding: 'utf8'});
  ok(unknown.status === 3 && /^run\tlanding-queue-lane\t/m.test(unknown.stdout) && /^full\tunknown-input.xyz\t/m.test(unknown.stdout),
    'an unreadable queue closure cannot turn an unknown path into a narrow plan', unknown.stdout + unknown.stderr);
  fs.unlinkSync(path.join(repo, 'scripts/fast.sh'));
  fs.writeFileSync(path.join(repo, 'docs-note.md'), 'base\n');
  repoGit('add', '-A'); repoGit('commit', '-qm', 'base');
  const base = repoGit('rev-parse', 'HEAD').stdout.trim();
  const handoff = (args, env = {}) => spawnSync('bash', ['scripts/ship-check.sh', '--handoff', ...args],
    {cwd: repo, encoding: 'utf8', env: {...process.env, WA_SHIP_BASE: base, ...env}});
  const started = Date.now();
  // 1. A FILE THAT DOES NOT PARSE IS REFUSED FIRST, BY NAME: the cheapest fact is the first one, and a branch whose own
  //    code cannot load has nothing to run.
  fs.writeFileSync(path.join(repo, 'scripts', 'handoff-broken.mjs'), 'export const = ;\n');
  repoGit('add', '-A'); repoGit('commit', '-qm', 'broken file');
  const broken = spawnSync('bash', ['scripts/ship-check.sh', '--handoff', '--ref', 'HEAD'], {cwd: repo, encoding: 'utf8',
    env: {...process.env, WA_SHIP_BASE: base}});
  ok(broken.status === 1 && /handoff: does_not_parse/.test(broken.stdout + broken.stderr),
    'a hand-off refuses a file that does not parse, by name, before any row runs', broken.stdout + broken.stderr);
  repoGit('reset', '-q', '--hard', base);
  // 2. A BRANCH THAT DOES NOT MERGE IS REFUSED BY NAME, and nothing runs: the queue never resolves a conflict, so a
  //    worker learns it in seconds instead of in a proof.
  repoGit('checkout', '-q', '-b', 'change/conflicting');
  fs.writeFileSync(path.join(repo, 'docs-note.md'), 'branch\n');
  repoGit('commit', '-qam', 'branch side');
  repoGit('checkout', '-q', 'main');
  fs.writeFileSync(path.join(repo, 'docs-note.md'), 'main\n');
  repoGit('commit', '-qam', 'main side');
  const mainTip = repoGit('rev-parse', 'HEAD').stdout.trim();
  const conflicted = spawnSync('bash', ['scripts/ship-check.sh', '--handoff', '--ref', 'change/conflicting'],
    {cwd: repo, encoding: 'utf8', env: {...process.env, WA_SHIP_BASE: mainTip}});
  ok(conflicted.status === 1 && /handoff: merge_conflict/.test(conflicted.stdout + conflicted.stderr) && /docs-note\.md/.test(conflicted.stdout + conflicted.stderr),
    'a hand-off names a branch that does not merge onto the base, and runs nothing', conflicted.stdout + conflicted.stderr);
  // 3. A DIFF THE RULES CANNOT ACCOUNT FOR IS THE LANE'S RUN: the hand-off says so by name (exit 3) instead of spending
  //    a worker's minutes on the whole suite. (This repository has no module map, so every diff is unaccounted here.)
  const whole = spawnSync('bash', ['scripts/ship-check.sh', '--handoff'], {cwd: repo, encoding: 'utf8',
    env: {...process.env, WA_SHIP_BASE: mainTip}});
  ok(whole.status === 3 && /handoff: whole_suite/.test(whole.stdout + whole.stderr),
    "a diff the rules cannot account for is refused as the lane's run, by name (exit 3)", whole.stdout + whole.stderr);
  // ...and the fixed cost of all three answers - parse, merge, selection - is seconds, not a proof.
  const ms = Date.now() - started;
  ok(ms < 60000, `the hand-off's own answers cost seconds (${ms} ms for three probes), never a proof's minutes`);
  fs.rmSync(repo, {recursive: true, force: true});
}

// Exercise the ship -> runner boundary without starting a proof. The stand-in selector
// needs the raw crate diff and the switch; the runner uses the real merge and core rules.
{
  const repo = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-ship-selector-'));
  const env = {PATH: process.env.PATH, TMPDIR: os.tmpdir(), HOME: repo, GIT_CONFIG_NOSYSTEM: '1'};
  const put = (file, text) => {
    fs.mkdirSync(path.dirname(path.join(repo, file)), {recursive: true});
    fs.writeFileSync(path.join(repo, file), text);
  };
  const git = (...args) => {
    const r = spawnSync('git', args, {cwd: repo, encoding: 'utf8', env});
    if (r.status !== 0) throw Error(r.stderr);
    return r.stdout.trim();
  };
  const commit = name => {
    git('add', '.'); git('-c', 'user.name=test', '-c', 'user.email=test@example.org', 'commit', '-qm', name);
    return git('rev-parse', 'HEAD');
  };
  git('init', '-q', '-b', 'main');
  for (const f of ['ship-check.sh', 'lib/fast-rows.sh', 'lib/main-red-attribution.sh', 'lib/base-verdict.sh',
    'lib/ship-select.mjs', 'lib/rust-reach.mjs']) put(`scripts/${f}`, fs.readFileSync(path.join(ROOT, 'scripts', f)));
  put('scripts/no-progress-watchdog.sh', 'shift 3; exec "$@"\n');
  put('factory/engine-selects', '1\n');
  put('lua/core/build_identity.lua', 'return 1\n');
  put('scripts/fast-path.exclude', '');
  for (const name of ['fast-row-environment', 'selected', 'extra', 'unrelated']) put(`scripts/test-${name}.lua`, '');
  put('scripts/required-rows.sh', `
    . scripts/lib/fast-rows.sh
    paths=$(wa_fast_changed_paths "$1") || exit 4
    echo "selector $WA_ENGINE_SELECTS $(head -1 <<< "$paths")" >> .git/calls
    if [[ $WA_ENGINE_SELECTS != 1 || $paths == *unknown.xyz* || $paths != *vault.rs* ]]; then echo '*'; exit 3; fi
    echo cli-help
    echo scripts/test-selected.lua
    if [ -f .git/widen ]; then echo scripts/test-extra.lua; fi
  `);
  put('scripts/fast.sh', `
    set -e
    . scripts/lib/fast-rows.sh
    if [ -z "$WA_FAST_ROWS" ]; then echo full; else
      touch .git/widen
      wa_fast_required_or_alone "$PWD" .git/required .git/why || { echo widened-to-full; exit 1; }
      wa_fast_row_merge "$WA_FAST_ROWS" .git/required > .git/merged
      wa_fast_row_candidates > .git/candidates
      wa_fast_row_filter .git/candidates .git/merged
    fi
    if env | grep -E '^WA_(ENGINE_SELECTS|FAST_ENGINE_SELECTS|FAST_BASE)='; then exit 1; fi
    exit 0
    check cli-help bash scripts/test-cli-help.sh
  `);
  const first = commit('first base');
  git('tag', 'first', first);
  put('lua/core/build_identity.lua', 'return 2\n');
  const second = commit('second base');
  put('rust/wa-vault/src/vault.rs', 'fn new_method() {}\n');
  commit('candidate'); // main is now HEAD: inferring the base would see no changes.
  const run = (base, engine) => {
    put('.git/calls', '');
    fs.rmSync(path.join(repo, '.git/widen'), {force: true});
    const r = spawnSync('bash', ['scripts/ship-check.sh'], {cwd: repo, encoding: 'utf8', env: {...env,
      WA_SHIP_BASE: second, WA_SHIP_DIFF_BASE: base, WA_ENGINE_SELECTS: engine, WA_FAST_BASE: 'HEAD',
      WA_FAST_ROWS: 'none', WA_FAST_ALONE: '1'}});
    return {status: r.status, output: r.stdout + r.stderr, calls: fs.readFileSync(path.join(repo, '.git/calls'), 'utf8')};
  };
  for (const [base, engine] of [[first, undefined], [second, '1']]) {
    const r = run(base === first ? 'first' : base, engine);
    ok(r.status === 0 && r.calls === `selector 1 # base ${base}\n`.repeat(2)
      && /^scripts\/test-fast-row-environment.lua$/m.test(r.output) && /^scripts\/test-selected.lua$/m.test(r.output)
      && /^scripts\/test-extra.lua$/m.test(r.output) && !r.output.includes('unrelated'),
      'ship and recheck use one base and engine, keep core and late requirements, and isolate fixtures', r.calls + r.output);
  }
  const bad = run('missing-base', '1');
  ok(bad.status === 0 && /^full$/m.test(bad.output) && !bad.calls, 'an unreadable base cannot narrow', bad.output);
  for (const engine of ['0', '1']) {
    if (engine === '1') put('unknown.xyz', 'untracked\n');
    const r = run(first, engine);
    ok(r.status === 0 && /^full$/m.test(r.output), `engine ${engine}: uncovered paths run the full set`, r.calls + r.output);
  }
  fs.rmSync(repo, {recursive: true, force: true});
}

// A red ship check is the queue's verdict, by name.
// THE ENGINE SWITCH IS ONE TRACKED FILE (09/12): 0 or 1, and ship-check reads it.
const sw = fs.readFileSync(path.join(ROOT, 'factory/engine-selects'), 'utf8').trim();
ok(sw === '0' || sw === '1', 'factory/engine-selects is 0 or 1 (' + sw + ')');
ok(/factory\/engine-selects/.test(fs.readFileSync(path.join(ROOT, 'scripts/ship-check.sh'), 'utf8')) && !/export WA_ENGINE_SELECTS/.test(fs.readFileSync(path.join(ROOT, 'scripts/ship-check.sh'), 'utf8')), 'ship-check reads factory/engine-selects and never exports the switch');
ok(/env -u WA_ENGINE_SELECTS bash "\$wd" --name ship-check -- bash scripts\/fast\.sh/.test(fs.readFileSync(path.join(ROOT, 'scripts/ship-check.sh'), 'utf8')), 'fast.sh runs with the switch unset, so a row sees main\'s environment');
ok(typeof shipOutcome === 'function' && SHIP_CHECK === 'bash scripts/ship-check.sh', 'the ship check command is one constant the queue imports');
const red = shipOutcome({code: 1, output: 'FAIL lua scripts/test-x.lua (exit 1): fast.sh\'s own line\nship-check: 2 failing\n'
  + 'SHIP-FAIL esc-stops-pty (red twice here, green twice on main abc1234)\nSHIP-FAIL rust-x (section rust: charged here)\n'}, {failures: []});
ok(red.verdict === 'worse' && red.new_failures.join(',') === 'esc-stops-pty,rust-x',
  'only the ship check\'s own SHIP-FAIL lines are charged, never fast.sh\'s "FAIL lua ..." (#181 charged "lua")', JSON.stringify(red));
ok(shipOutcome({code: 3, output: ''}, {}).verdict === 'environment', 'exit 3 is the machine, not the branch');
{ // #201, 30/11: exit 0 after fast.sh printed FAIL lines that the ship check then classified flaky
  const flaky = shipOutcome({code: 0, output: 'FAIL mission-amend (exit 1): ok - x\nFAIL mission-amend (exit 1): ok - x\nship-check: flaky, not charged: mission-amend\nship-check: green in 688s\n'},
    {ok: false, failures: [{name: 'mission-amend'}, {name: 'mission-amend'}]});
  ok(flaky.verdict === 'pass', 'a ship check that exits 0 is a pass, even with fast.sh FAIL lines it classified flaky: ' + JSON.stringify(flaky));
}

// --checks on a ship is refused, before anything is opened.
const env = {...process.env}; delete env.WA_LANDING_FIXTURE;
const refused = spawnSync(process.execPath, [path.join(ROOT, 'scripts/landing-queue.mjs'), 'land', '--branch', 'x', '--checks', 'bash scripts/fast.sh',
  '--repo', fs.mkdtempSync(path.join(os.tmpdir(), 'ship-check-'))], {encoding: 'utf8', env});
ok(refused.status === 75 && /ship_checks_fixed/.test(refused.stderr + refused.stdout), 'land --checks is refused on a ship (exit 75, ship_checks_fixed)',
  refused.status + ' ' + refused.stderr + refused.stdout);
console.log(`ship check: ${checks} checks passed`);
