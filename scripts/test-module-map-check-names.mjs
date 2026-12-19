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

import {inventory, reconcile} from './lib/suite-coverage.mjs';

const ROOT = path.join(import.meta.dirname, '..');
const map = JSON.parse(fs.readFileSync(path.join(ROOT, 'factory', 'module-map.json'), 'utf8'));
const report = inventory(map.modules);
const {counts, rows, gaps, errors} = report;
const defined = new Set(rows.filter(r => r.id.startsWith('check:')).map(r => r.id.slice(6)));
const fast = fs.readFileSync(path.join(ROOT, 'scripts', 'fast.sh'), 'utf8');
for (const line of fast.split('\n')) {
  if (/^\s*#/.test(line)) continue;
  for (const m of line.matchAll(/FAIL ([A-Za-z0-9_.-]+) \(exit/g)) defined.add(m[1]);
}
if (defined.size <= 50) errors.push(`too few fast checks: ${defined.size}`);
for (const mod of map.modules) {
  for (const name of mod.checks || []) {
    if (name.startsWith('scripts/')) {
      if (!fs.existsSync(path.join(ROOT, name))) errors.push(`${name} (module ${mod.id}: no such file)`);
    } else if (!defined.has(name)) errors.push(`${name} (module ${mod.id}: no such fast check)`);
  }
}

// Prove that losing a row of ANY kind is detected, without a golden inventory to refresh.
for (const group of ['lua', 'check', 'full-only', 'engine']) {
  const sample = rows.find(r => r.id.startsWith(group + ':'));
  if (!sample) continue; // empty group is already a refusal
  const missing = reconcile(rows, rows.filter(r => r !== sample));
  if (missing.length !== 1 || missing[0] !== `missing: ${sample.id}`) errors.push(`negative control failed: ${sample.id}`);
}
const [mode, file, extra] = process.argv.slice(2);
if (mode === '--reconcile' && file && !extra) {
  const saved = JSON.parse(fs.readFileSync(file, 'utf8'));
  errors.push(...reconcile(rows, saved.rows));
} else if (mode && (mode !== '--json' || file)) {
  throw Error('usage: node scripts/test-module-map-check-names.mjs [--json | --reconcile FILE]');
}
if (mode === '--json') console.log(JSON.stringify(report, null, 2));
else {
  console.log('suite inventory (not execution):', JSON.stringify(counts));
  console.log('advisory gaps:', Object.entries(gaps).map(([k, v]) => `${k}=${v.length}`).join(' '), '(--json for names)');
  for (const error of errors) console.error('NOT ok - ' + error);
  console.log(errors.length ? 'module-map-check-names FAILED' : 'module-map-check-names ok');
}
process.exitCode = errors.length ? 1 : 0;
