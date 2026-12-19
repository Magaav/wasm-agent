#!/usr/bin/env node
// THE QUEUE'S SNAPSHOT CARRIES ITS WHOLE CODE, AND THAT SET IS DERIVED (law 22, 15/12).
//
// A waiter whose queue code moved on main re-executes from a snapshot of main's queue code. The snapshot's file set
// was a hand list in scripts/landing-queue.mjs, and four times a new import or a new read was not added to it
// (02/12 proof-records.mjs, 11/12 prove-budget.mjs, 15/12 proof-forgive.mjs, then node-binaries.sh read by
// lib/landing-queue.mjs): the snapshot could not start and a 20+ minute proof found it. The set is now the closure
// scripts/lib/queue-code.mjs derives from the code itself; this row judges it:
//   (a) the queue owns no hand list, every relative import of every file in the set is in the set, the reads the
//       import walk cannot see are in it, and a snapshot made of the set STARTS and derives the same set;
//   (b) a mutation on a scratch copy - a new lib file imported, which reads a file of its own - joins the set with no
//       list edit, and the mutated snapshot still starts;
//   (c) the derivation from a commit (what the re-exec snapshots) equals the derivation from the files.
// On a tree with the hand list it fails: (a)'s no-hand-list case and (b) (the new import is not in the list).
//
//   node scripts/test-queue-code-closure.mjs        (WA_QUEUE_CLOSURE_ROOT=<tree> judges another checkout)
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {pathToFileURL} from 'node:url';

const ROOT = path.resolve(process.env.WA_QUEUE_CLOSURE_ROOT || path.join(import.meta.dirname, '..'));
let checks = 0;
let failed = 0;
const ok = (name, condition, detail) => {
  checks += 1;
  if (condition) return console.log('ok - ' + name);
  failed += 1;
  console.error('NOT ok - ' + name + (detail === undefined ? '' : ': ' + detail));
};
const env = {...process.env};
delete env.WASM_AGENT_PROVENANCE; delete env.WASM_AGENT_IN_TURN;
const codeOf = root => {
  const r = spawnSync(process.execPath, [path.join(root, 'scripts', 'landing-queue.mjs'), 'landing-paths', '--code'],
    {cwd: root, encoding: 'utf8', env, timeout: 60000});
  return {status: r.status, err: String(r.stderr || ''), list: String(r.stdout || '').split('\n').map(s => s.trim()).filter(Boolean)};
};
const copyTo = (from, to, files) => {
  for (const f of files) { fs.mkdirSync(path.dirname(path.join(to, f)), {recursive: true}); fs.copyFileSync(path.join(from, f), path.join(to, f)); }
};
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'queue-code-closure-'));
const NOT_FOUND = /ERR_MODULE_NOT_FOUND|Cannot find module|ENOENT/;

try {
  const own = codeOf(ROOT);
  const set = new Set(own.list);
  ok('the queue names its code (landing-paths --code)', own.status === 0 && set.has('scripts/landing-queue.mjs'), own.err);

  // (a) DERIVED, NOT KEPT: no array literal of paths stands behind QUEUE_CODE any more, and no second list beside it.
  const entry = fs.readFileSync(path.join(ROOT, 'scripts', 'landing-queue.mjs'), 'utf8');
  ok('(a) QUEUE_CODE is derived: the queue keeps no hand list of its files',
    !/\bQUEUE_CODE(_EXTRA)?\s*=\s*\[/.test(entry) && /QUEUE_CODE\s*=\s*codeClosure\(/.test(entry),
    'scripts/landing-queue.mjs still assigns QUEUE_CODE (or QUEUE_CODE_EXTRA) an array literal');

  // (a) every relative import of every file in the set is in the set - an import walk written independently of the
  // derivation (its own regex), so a gap in one is not hidden by the same gap in the other.
  const missing = [];
  for (const file of set) {
    if (!/\.m?js$/.test(file) || !fs.existsSync(path.join(ROOT, file))) continue;
    const src = fs.readFileSync(path.join(ROOT, file), 'utf8').split('\n').filter(l => !/^\s*\/\//.test(l)).join('\n');
    for (const m of src.matchAll(/(?:\bfrom\s+|\bimport\s*\(\s*|new URL\(\s*)['"](\.{1,2}\/[^'"]+)['"]/g)) {
      const target = path.posix.normalize(path.posix.join(path.posix.dirname(file), m[1]));
      if (fs.existsSync(path.join(ROOT, target)) && fs.statSync(path.join(ROOT, target)).isFile() && !set.has(target)) missing.push(`${target} (named by ${file})`);
    }
  }
  ok('(a) every relative import and new URL(..., import.meta.url) of the set is in the set', missing.length === 0, missing.join(', '));

  // (a) the reads an import walk cannot see: files the queue RUNS or READS from its own location. Each is asked only
  // when the file that names it is in this tree, so the row judges the rule, not a frozen copy of today's tree.
  const reads = [
    ['scripts/landing-queue.mjs', /new URL\('\.\/gate-lane\.mjs', import\.meta\.url\)/, 'scripts/gate-lane.mjs', 'new URL beside the file'],
    ['scripts/landing-queue.mjs', /path\.dirname\(fileURLToPath\(import\.meta\.url\)\), 'queue\.mjs'\)/, 'scripts/queue.mjs', 'path.join(dirname(import.meta.url), literal)'],
    ['scripts/landing-queue.mjs', /path\.join\(SELF_ROOT, 'scripts', 'no-progress-watchdog\.sh'\)/, 'scripts/no-progress-watchdog.sh', 'path.join(SELF_ROOT, literal...)'],
    ['scripts/lib/merge-drivers.mjs', /path\.join\(here, 'module-map-merge\.mjs'\)/, 'scripts/lib/module-map-merge.mjs', 'path.join(here, literal), here = the file directory'],
    ['scripts/lib/proof-forgive.mjs', /path\.join\(scriptsRoot, 'scripts', 'lib', 'health-row\.sh'\)/, 'scripts/lib/health-row.sh', 'a root handed by property ({scriptsRoot: SELF_ROOT})'],
    ['scripts/lib/landing-queue.mjs', /new URL\('\.\/node-binaries\.sh', import\.meta\.url\)/, 'scripts/lib/node-binaries.sh', 'a file READ by new URL (compiledInput)'],
  ];
  for (const [namer, form, target, how] of reads) {
    const text = fs.existsSync(path.join(ROOT, namer)) ? fs.readFileSync(path.join(ROOT, namer), 'utf8') : '';
    if (!set.has(namer) || !form.test(text)) { console.log(`skip - ${target}: ${namer} does not name it that way in this tree`); continue; }
    ok(`(a) a read the import walk cannot see is in the set: ${target} (${how})`, set.has(target), `${namer} names it, the set does not carry it`);
  }

  // (a) THE SNAPSHOT STARTS: a tree holding exactly the set runs the queue and derives the same set from itself (no
  // file it names is missing there); the scripts it spawns from beside itself load their imports too.
  const snap = path.join(work, 'snap');
  copyTo(ROOT, snap, [...set].filter(f => fs.existsSync(path.join(ROOT, f))));
  const inSnap = codeOf(snap);
  ok('(a) a snapshot of exactly the set starts', inSnap.status === 0 && !NOT_FOUND.test(inSnap.err), inSnap.err.slice(0, 400));
  ok('(a) ...and derives the same set from itself (the set is closed)', JSON.stringify(inSnap.list) === JSON.stringify(own.list),
    `in the snapshot: ${inSnap.list.length}, here: ${own.list.length}`);
  for (const spawned of ['scripts/queue.mjs', 'scripts/gate-lane.mjs']) {
    if (!set.has(spawned)) continue;
    const r = spawnSync(process.execPath, [path.join(snap, spawned), 'zz-no-such-verb'], {cwd: work, encoding: 'utf8', env, timeout: 30000});
    ok(`(a) ...a script it spawns from beside itself loads there: ${spawned}`, !/ERR_MODULE_NOT_FOUND|Cannot find module/.test(String(r.stderr)), String(r.stderr).slice(0, 400));
  }

  // (b) THE MUTATION: on a scratch copy, a lib file of the queue imports a NEW lib file, which reads a file of its own
  // by new URL and runs another by path.join(<its directory>, ...). No list is edited; the set has to carry all three.
  const scratch = path.join(work, 'scratch');
  copyTo(ROOT, scratch, [...set].filter(f => fs.existsSync(path.join(ROOT, f))));
  fs.appendFileSync(path.join(scratch, 'scripts/lib/landing-queue.mjs'), "\nimport {PROBE} from './zz-closure-probe.mjs';\nexport const ZZ_PROBE = PROBE;\n");
  fs.writeFileSync(path.join(scratch, 'scripts/lib/zz-closure-probe.mjs'), [
    "import fs from 'node:fs';", "import path from 'node:path';", "import {fileURLToPath} from 'node:url';",
    'const HERE = path.dirname(fileURLToPath(import.meta.url));',
    "export const PROBE = () => [fs.readFileSync(new URL('./zz-closure-probe.txt', import.meta.url), 'utf8'), path.join(HERE, 'zz-closure-run.sh')];",
    "fs.readFileSync(new URL('./zz-closure-probe.txt', import.meta.url));", ''].join('\n'));
  fs.writeFileSync(path.join(scratch, 'scripts/lib/zz-closure-probe.txt'), 'probe\n');
  fs.writeFileSync(path.join(scratch, 'scripts/lib/zz-closure-run.sh'), 'echo run\n');
  const mutated = codeOf(scratch);
  const probes = ['scripts/lib/zz-closure-probe.mjs', 'scripts/lib/zz-closure-probe.txt', 'scripts/lib/zz-closure-run.sh'];
  ok('(b) a new import, and the files it reads and runs, join the set with no list edit',
    probes.every(p => mutated.list.includes(p)), `missing: ${probes.filter(p => !mutated.list.includes(p)).join(', ')} ${mutated.err.slice(0, 300)}`);
  const snap2 = path.join(work, 'snap2');
  copyTo(scratch, snap2, mutated.list.filter(f => fs.existsSync(path.join(scratch, f))));
  const inSnap2 = codeOf(snap2);
  ok('(b) ...and the mutated snapshot starts (the probe reads its file at load)', inSnap2.status === 0 && !NOT_FOUND.test(inSnap2.err), inSnap2.err.slice(0, 400));

  // (c) THE RE-EXEC READS MAIN'S COMMIT, not the files: the same derivation through git equals the one over files.
  let lib = null;
  try { lib = await import(pathToFileURL(path.join(ROOT, 'scripts/lib/queue-code.mjs')).href); } catch {}
  ok('(c) the derivation has one owner (scripts/lib/queue-code.mjs)', Boolean(lib && lib.codeClosure && lib.commitReader));
  if (lib && lib.codeClosure) {
    const g = (...a) => spawnSync('git', ['-C', scratch, ...a], {encoding: 'utf8'});
    g('init', '-q'); g('add', '-A');
    g('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', 'scratch');
    const fromCommit = lib.codeClosure(lib.QUEUE_ROOTS, lib.commitReader(scratch, 'HEAD'));
    ok('(c) the closure read from a commit equals the closure read from its files', JSON.stringify(fromCommit) === JSON.stringify(mutated.list),
      `commit ${fromCommit.length}, files ${mutated.list.length}`);
  }
} finally {
  fs.rmSync(work, {recursive: true, force: true});
}
console.log(failed ? `queue-code-closure FAILED (${failed} of ${checks})` : `queue-code-closure ok (${checks} checks)`);
process.exit(failed ? 1 : 0);
