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
const real = checksOf(fs.readFileSync(path.join(ROOT, 'scripts/fast.sh'), 'utf8'));
ok(real.size > 100, `the real runner's checks are read (${real.size})`);
ok(CORE.every(name => real.has(name)), 'every core check exists in scripts/fast.sh', CORE.filter(n => !real.has(n)).join(', '));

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
