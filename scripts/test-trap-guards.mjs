#!/usr/bin/env node
// TRAPS AN AGENT WITH AN EMPTY CONTEXT STEPS ON, AS CHECKS (Law 16, 15/12). Each rule is one a landing broke on
// that day; each failure names the fix. A core check: every proof runs it, in well under a second.
//
// 1. A SCRIPT fast.sh RUNS AS A CHECK IS NAMED test-*. required-rows' carrier walk counts any other script under
//    scripts/ as one the runner USES, so a path it names reaches "the whole suite": scripts/module-map-own.mjs named
//    factory/module-map.json and every mapped helper answered "*" (health reverted e22c1d764). The scripts that
//    predate the rule are listed below with what they name; a new one is not.
// 2. --git-common-dir IS ASKED FOR ABSOLUTE. In the canonical checkout git answers ".git", true only from that
//    directory: main-health's record generator ran elsewhere and failed (ENOTDIR), so no record was regenerated.
import {execFileSync} from 'node:child_process';
import fs from 'node:fs';
const OLD_CHECK_SCRIPTS = new Set([ // named before rule 1; each names no table of paths
  'scripts/check-deploy-shipped.mjs', 'scripts/check-features-registry.mjs', 'scripts/check-instructions.mjs',
  'scripts/lint-wit-async.mjs', 'scripts/sync-prompt-docs.sh', 'scripts/wit-lint.sh', 'scripts/ledger/test.sh',
]);
const fails = [];
const fast = fs.readFileSync(process.env.WA_TRAP_FAST || 'scripts/fast.sh', 'utf8').split('\n');
fast.forEach((line, i) => {
  const m = line.match(/^\s*(?:[A-Z_]+=\S+\s+)*check\s+[a-z0-9-]+\s+(.*)$/);
  if (!m) return;
  const script = m[1].split(/\s+/).find(w => /^scripts\//.test(w));
  if (!script || /^scripts\/(.*\/)?test-[^/]+$/.test(script) || OLD_CHECK_SCRIPTS.has(script)) return;
  fails.push(`scripts/fast.sh:${i + 1}: check runs ${script}, not named test-*: required-rows treats it as part of the runner and what it names selects the whole suite - rename it scripts/test-<name>`);
});
const tracked = execFileSync('git', ['ls-files', '--', 'scripts'], {encoding: 'utf8'}).split('\n')
  .filter(f => /\.(sh|mjs|cjs|js|lua)$/.test(f) && !/(^|\/)(test-|reproduce-)[^/]*$/.test(f) && f !== 'scripts/test-trap-guards.mjs');
for (const f of tracked) {
  let text; try { text = fs.readFileSync(f, 'utf8'); } catch { continue; }
  text.split('\n').forEach((line, i) => {
    if (!/--git-common-dir\b/.test(line) && !/'--git-common-dir'/.test(line)) return;
    if (/^\s*(#|\/\/|--)/.test(line)) return;
    if (/--path-format=absolute/.test(line) || /'--path-format=absolute'/.test(line)) return;
    fails.push(`${f}:${i + 1}: --git-common-dir without --path-format=absolute: in the canonical checkout it answers ".git", wrong from any other directory`);
  });
}
for (const f of fails) console.log('FAIL ' + f);
if (fails.length) process.exit(1);
console.log(`trap-guards ok (check scripts named test-*, --git-common-dir absolute in ${tracked.length} files)`);
