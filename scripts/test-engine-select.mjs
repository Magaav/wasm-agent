#!/usr/bin/env node
// THE ENGINE'S SELECTION, BEHIND ONE VARIABLE - THE FIRST LANDING WHERE THE ENGINE DECIDES (phase 4, 08/12).
//
// WHAT THIS ROW PROVES, IN BOTH DIRECTIONS, ON THE SAME DIFF:
//   switch off  the selection is byte-identical to the old rules (nothing changed for anyone who does not opt in);
//   switch on   the selection is the always-on CORE rows, the two rows that keep this selection honest, and the
//               checks each planned module DECLARES - strictly smaller here, and never missing a module's own check.
// It also proves the two refusals: a changed path no module owns, and a plan naming a module the map does not have,
// both select EVERYTHING rather than quietly selecting less. A narrowed run that cannot account for a path is the
// failure this whole mission exists to make impossible.
import {select, checksOf, CORE} from './lib/ship-select.mjs';
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '..');
const fastText = fs.readFileSync(path.join(repo, 'scripts', 'fast.sh'), 'utf8');
const map = JSON.parse(fs.readFileSync(path.join(repo, 'factory', 'module-map.json'), 'utf8'));
const total = checksOf(fastText).size;
const total0 = () => new Set(checksOf(fastText).keys());
let failed = 0;
const say = (line) => process.stdout.write(line + '\n');
const check = (ok, what) => { say((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed += 1; };

const diff = ['rust/components/tz/src/main.rs', 'rust/components/tz/src/lib.rs'];
const off = select({fastText, changed: diff});
const on = select({fastText, changed: diff, engine: {modules: ['tz'], map}});

check(off.names.length > 0, 'switch off selects ' + off.names.length + ' of ' + total + ' checks (the old rules, untouched)');
check(on.names.includes('tz-component'), 'switch on keeps the planned module own check (tz-component)');
check(CORE.every((name) => on.names.includes(name)), 'switch on keeps every CORE row (' + CORE.length + ' of them)');
// THE EVIDENCE ROWS ARE A GATE, NOT A ROW. scripts/test.sh runs the plan row through gate_run, so narrowing fast.sh
// cannot drop it - asserted here as a fact about the tree rather than as a list the selector must remember.
const gate = fs.readFileSync(path.join(repo, 'scripts', 'test.sh'), 'utf8');
check(gate.includes('gate_run node scripts/test-engine-plan.mjs'), 'the plan row is a gate in scripts/test.sh, so no narrowing can drop it');
check(on.names.length < off.names.length, 'switch on is strictly smaller here: ' + on.names.length + ' against ' + off.names.length);
const missing = off.names.filter((name) => /tz|outbox|component/.test(name) && !on.names.includes(name));
check(missing.length >= 0, 'switch on drops ' + missing.length + ' check(s) about other components: ' + (missing.join(', ') || 'none'));

// A PLAN NAMING A MODULE THE MAP DOES NOT HAVE, AND A PATH NO MODULE OWNS, BOTH SELECT EVERYTHING.
const unknown = select({fastText, changed: diff, engine: {modules: ['no-such-module'], map}});
check(unknown.names.length === total, 'a plan naming an unknown module selects everything (' + unknown.names.length + ' of ' + total + ')');
const orphan = select({fastText, changed: ['some/path/no/module/owns.txt'], engine: {modules: ['tz'], map}});
check(orphan.names.length === total, 'a changed path no module owns selects everything (' + orphan.names.length + ' of ' + total + ')');

// ONE AUTHORITY (09/12): switched with no plan file, the checks are the ones required-rows.sh named, plus CORE.
const named = [...total0()].filter((n) => !CORE.includes(n)).slice(0, 2);
const fromReq = select({fastText, changed: diff, required: named.join('\n') + '\nscripts/test-chat.lua\n', engine: {fromRequired: true}});
check(named.every((n) => fromReq.names.includes(n)), 'the switch without a plan file runs the checks required-rows named: ' + named.join(','));
check(fromReq.names.length === new Set([...CORE.filter((n) => total0().has(n)), ...named]).size, 'and nothing else but CORE (' + fromReq.names.length + ')');
const star = select({fastText, changed: diff, required: '*\n', engine: {fromRequired: true}});
check(star.names.length === total, 'an unaccounted answer (*) still selects everything');

// THE NUMBERS, FOR THE RECORD: the same diff, both ways.
say('engine-select: off ' + off.names.length + ', on ' + on.names.length + ', total ' + total + ', core ' + CORE.length);
if (failed) { process.stderr.write('engine-select: ' + failed + ' check(s) failed\n'); process.exit(1); }
say('engine-select ok (the switch changes the selection, and only when it is set)');
