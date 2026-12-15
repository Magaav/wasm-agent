#!/usr/bin/env node
// EVERY CHECK THE MODULE MAP NAMES IS ONE scripts/fast.sh RUNS (factory-unjam, 15/12).
//
// A proof selects its checks by name from factory/module-map.json and runs the ones scripts/fast.sh defines. A name
// fast.sh has no line for is skipped without a word: the proof is green and nothing ran. Measured 15/12: the
// pipeline-lib-prove-budget module named `prove-budget`, fast.sh had no such check (only test.sh's full gate ran
// scripts/test-prove-budget.mjs), so the row that catches a re-exec snapshot missing an import never ran in a proof -
// and three missed imports (02/12, 11/12, 15/12) were each found by a red 45-minute proof instead.
//
// A name is defined when fast.sh starts it (`check <name>` or `check_alone <name>`, with or without variables in
// front), when fast.sh writes its FAIL line itself (a built-in such as fast-row-environment), or when it is a row
// path (scripts/...) that exists in the tree.
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.join(import.meta.dirname, '..');
const fast = fs.readFileSync(path.join(ROOT, 'scripts', 'fast.sh'), 'utf8');
const code = fast.split('\n').filter(line => !/^\s*#/.test(line)).join('\n');
const defined = new Set([...code.matchAll(/(?:^|[\s;&|(])check(?:_alone)?\s+([A-Za-z0-9_.-]+)\s/gm)].map(m => m[1]));
for (const m of code.matchAll(/FAIL ([A-Za-z0-9_.-]+) \(exit/g)) defined.add(m[1]);
const map = JSON.parse(fs.readFileSync(path.join(ROOT, 'factory', 'module-map.json'), 'utf8'));
const dead = [];
for (const mod of map.modules || []) {
  for (const name of mod.checks || []) {
    if (name.startsWith('scripts/')) { if (!fs.existsSync(path.join(ROOT, name))) dead.push(name + ' (module ' + mod.id + ': no such file)'); continue; }
    if (!defined.has(name)) dead.push(name + ' (module ' + mod.id + ')');
  }
}
let failed = 0;
const ok = (what, good, detail) => { console.log((good ? 'ok - ' : 'NOT ok - ') + what + (good ? '' : ': ' + detail)); if (!good) failed++; };
ok('scripts/fast.sh defines checks to name', defined.size > 50, String(defined.size));
ok('every check the module map names is one scripts/fast.sh runs', dead.length === 0,
  [...new Set(dead)].join(', ') + ' - add its `check <name> ...` line to scripts/fast.sh, or name the check that does run it');
console.log(failed ? 'module-map-check-names FAILED' : 'module-map-check-names ok (' + defined.size + ' checks defined)');
process.exit(failed ? 1 : 0);
