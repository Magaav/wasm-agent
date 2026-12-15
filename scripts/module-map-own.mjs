#!/usr/bin/env node
// THE MAP JUDGES A BRANCH BY ITS OWN FILES (factory-root 15/12, Law 13). A proof merges main, and main gains files
// with no module faster than anyone maps them (9 in the hours of 15/12 afternoon): the whole-tree partition check made a
// branch's door proof red for paths main added (door-proof-6a9f389fb9d8, 37 min). So: a path THIS branch adds that
// belongs to no module fails the proof; the rest of the tree's unmapped paths are REPORTED (advisory), never charged.
// On main (no branch: merge-base is HEAD) it is the report only. The full partition still runs as
// scripts/test-module-map.mjs in scripts/test.sh and in health.
import {execFileSync, spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
const git = (...a) => { try { return execFileSync('git', a, {encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore']}).trim(); } catch { return ''; } };
const base = git('merge-base', 'HEAD', process.env.WA_MAP_BASE || 'origin/main');
const added = new Set((base ? git('diff', '--name-only', '--diff-filter=AR', base, 'HEAD') : '').split('\n').filter(Boolean));
// Through a file: a 760 KB --json on a pipe can be cut when the child exits.
const tmp = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-map-own-'));
const out = path.join(tmp, 'map.json');
const fd = fs.openSync(out, 'w');
spawnSync(process.execPath, ['scripts/check-module-map.mjs', '--json'], {stdio: ['ignore', fd, 'ignore']});
fs.closeSync(fd);
let report = null;
try { report = JSON.parse(fs.readFileSync(out, 'utf8')); } catch { report = null; }
fs.rmSync(tmp, {recursive: true, force: true});
if (!report) { console.log('FAIL module-map-own: check-module-map gave no readable answer'); process.exit(1); }
const list = Array.isArray(report.unassigned) ? report.unassigned : [];
const mine = list.filter(p => added.has(p));
const others = (report.refusals || []).filter(r => r.refusal !== 'path_unassigned');
if (list.length && !mine.length) console.log(`ADVISORY module-map: ${list.length} path(s) main already has belong to no module (not this branch's): ${list.slice(0, 8).join(', ')}`);
for (const r of others) console.log(`ADVISORY module-map: ${r.refusal}: ${String(r.detail).slice(0, 200)}`);
if (mine.length) { console.log(`FAIL module-map-own: this branch adds ${mine.length} path(s) no module owns - name each in factory/module-map.json: ${mine.join(', ')}`); process.exit(1); }
console.log(`module-map-own ok (${added.size} path(s) this branch adds, all owned)`);
