#!/usr/bin/env node
// THE MODULE MAP - every tracked path belongs to exactly one module (Victor 07/12).
//
// WHY. The engine that replaces the old proof path is built on bounded modules: a module is the unit of
// build, of proof and of deploy, and a change re-proves only the modules whose implementation changed
// (factory/module-map.md). None of that is possible until "which module owns this path" has ONE answer
// that a machine can read, and until an unowned path is impossible rather than unnoticed. Today a new
// file under lua/core/ or a new crate is invisible to every selection rule: the old path guessed by
// filename patterns and was measured both too wide (88 rows for a one-file change) and unsafe (a pattern
// could miss a row that reads the changed file). This file replaces the guess with a partition, and this
// check is what refuses the guess.
//
// WHAT THIS IS NOT (law 17). It does not decide what a module imports: Cargo.toml owns a crate's
// dependencies, the code owns a Lua module's requires, and a copy of either here would drift. What this
// check owns is the one fact no other file owns: the path -> module partition.
//
//   node scripts/check-module-map.mjs [--tree DIR] [--map FILE] [--list FILE] [--json] [--stats]
//
// Refusals, each named in its own line with the path or module it is about:
//   map_missing, map_bad_json, map_bad_version, module_id_malformed, module_id_duplicate,
//   module_kind_unknown, pattern_bad, path_unassigned, path_ambiguous, module_empty,
//   pattern_matches_nothing, import_unknown, import_cycle
// A pattern that matches nothing is refused on purpose: after a crate is renamed or deleted, the map
// would otherwise keep claiming a module that no longer exists, and every later digest of it is a fiction.
import {execFileSync} from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const KINDS = new Set(['native', 'wasi-component', 'plugin', 'fixture', 'lua', 'shell', 'docs', 'test',
  'evidence', 'data', 'interface', 'ui', 'prompt', 'tool']);
const arg = (name, fallback) => {
  const i = process.argv.indexOf(name);
  return i === -1 ? fallback : process.argv[i + 1];
};
const flag = (name) => process.argv.includes(name);

const tree = path.resolve(arg('--tree', process.cwd()));
const mapFile = path.resolve(arg('--map', path.join(tree, 'factory', 'module-map.json')));
const listFile = arg('--list', null);
const asJson = flag('--json');
const stats = flag('--stats');
const commits = Number(arg('--commits', '300'));

const refusals = [];
const refuse = (name, detail) => refusals.push({refusal: name, detail});

function trackedFiles() {
  if (listFile) return fs.readFileSync(path.resolve(listFile), 'utf8').split('\n').filter((line) => line.trim() !== '');
  try {
    return execFileSync('git', ['-C', tree, 'ls-files'], {encoding: 'utf8'}).split('\n').filter(Boolean);
  } catch (error) {
    // Fail closed: without a file list there is nothing to assign, and an empty list reads as
    // "the tree is empty and every module is fine".
    process.stderr.write('check-module-map: cannot list the tree at ' + tree + ' (' + error.message.split('\n')[0] + ')\n');
    process.exit(2);
  }
}

if (!fs.existsSync(mapFile)) {
  process.stderr.write('check-module-map: no map at ' + mapFile + ' - every tracked path must belong to a module\n');
  process.exit(1);
}
let map;
try {
  map = JSON.parse(fs.readFileSync(mapFile, 'utf8'));
} catch (error) {
  process.stderr.write('check-module-map: ' + mapFile + ' is not JSON (' + error.message + ')\n');
  process.exit(1);
}
if (map.version !== 1) refuse('map_bad_version', 'the map says version ' + JSON.stringify(map.version) + '; this check reads version 1');
const modules = Array.isArray(map.modules) ? map.modules : [];
if (modules.length === 0) refuse('map_empty', mapFile + ' declares no modules');

// ---- patterns: a relative path, or a trailing-/** glob, or a world directory ----------------
const SPECIAL = new Set(['.', '+', '^', '$', '{', '}', '(', ')', '|', '[', ']', String.fromCharCode(92), '?']);
const PATTERN_OK = /^(?:[A-Za-z0-9._@+-]+\/)*(?:[A-Za-z0-9._@+*-]+|\*\*)\/?$/;
function toRegex(pattern) {
  // A world is a directory: 'wit/telemetry/' means every file under it, which is what 'wit/telemetry/**' says.
  const body = pattern.endsWith('/') ? pattern + '**' : pattern;
  let source = '';
  for (let i = 0; i < body.length; i += 1) {
    const ch = body[i];
    if (ch === '*') {
      if (body[i + 1] === '*') { source += '.*'; i += 1; } else { source += '[^/]*'; }
    } else if (SPECIAL.has(ch)) { source += String.fromCharCode(92) + ch; } else { source += ch; }
  }
  return new RegExp('^' + source + '$');
}

const owners = new Map();
const matchers = [];
for (const module of modules) {
  if (typeof module.id !== 'string' || !/^[a-z0-9][a-z0-9._-]*$/.test(module.id)) {
    refuse('module_id_malformed', JSON.stringify(module.id) + ' is not a module id (lowercase, digits, . _ -)');
    continue;
  }
  if (!KINDS.has(module.kind)) refuse('module_kind_unknown', module.id + ' has kind ' + JSON.stringify(module.kind));
  // A module may declare the TESTS that prove it (its fixtures, a row set). Tests are a separate claim from path
  // ownership: fixtures/ belongs to one module in the map, while fixtures/outbox/ is what proves outbox. The claim is
  // validated like a pattern (it must name something that exists) and never counts as an owner.
  for (const pattern of module.tests || []) {
    if (typeof pattern !== "string" || pattern.startsWith("/") || pattern.includes("..") || !PATTERN_OK.test(pattern)) {
      refuse("pattern_bad", module.id + ": tests " + JSON.stringify(pattern) + " is not a relative path or a trailing-** glob");
    }
  }
  const patterns = [...(module.paths || []), ...(module.wit || [])];
  if (patterns.length === 0) refuse('module_empty', module.id + ' claims no path and no wit world, so nothing is ever built for it');
  for (const pattern of patterns) {
    if (typeof pattern !== 'string' || pattern.startsWith('/') || pattern.includes('..') || !PATTERN_OK.test(pattern)) {
      refuse('pattern_bad', module.id + ': ' + JSON.stringify(pattern) + ' is not a relative path or a trailing-** glob');
      continue;
    }
    const ids = owners.get(pattern) || [];
    if (ids.includes(module.id)) refuse('module_id_duplicate', module.id + ' declares ' + pattern + ' twice');
    owners.set(pattern, [...ids, module.id]);
    matchers.push({module: module.id, pattern, re: toRegex(pattern)});
  }
}
const seenIds = new Set();
for (const module of modules) {
  if (seenIds.has(module.id)) refuse('module_id_duplicate', module.id + ' is declared by two modules');
  seenIds.add(module.id);
}
// An import is only a claim the map may make about modules it names; the code owns the real edges.
for (const module of modules) {
  for (const dep of module.imports || []) {
    if (!seenIds.has(dep)) refuse('import_unknown', module.id + ' imports ' + dep + ', which is not a module');
  }
}
// A cycle in the declared imports is refused here; the engine refuses a cyclic WIT graph separately.
const WHITE = 0, GREY = 1, BLACK = 2;
const colour = new Map(modules.map((m) => [m.id, WHITE]));
const visit = (id, trail) => {
  if (colour.get(id) === BLACK) return;
  if (colour.get(id) === GREY) { refuse('import_cycle', trail.slice(trail.indexOf(id)).concat(id).join(' -> ')); return; }
  colour.set(id, GREY);
  const found = modules.find((m) => m.id === id);
  for (const dep of (found && found.imports) || []) visit(dep, [...trail, id]);
  colour.set(id, BLACK);
};
for (const module of modules) visit(module.id, []);

// ---- the assignment -------------------------------------------------------------------------
const files = trackedFiles();
const assigned = new Map();
const unassigned = [];
const ambiguous = [];
for (const file of files) {
  const hits = [...new Set(matchers.filter((m) => m.re.test(file)).map((m) => m.module))];
  if (hits.length === 0) unassigned.push(file);
  else if (hits.length > 1) ambiguous.push(file + ' -> ' + hits.join(', '));
  else assigned.set(hits[0], (assigned.get(hits[0]) || 0) + 1);
}
if (unassigned.length) {
  refuse('path_unassigned', unassigned.length + ' tracked path(s) belong to no module: ' + unassigned.slice(0, 12).join(', ')
    + (unassigned.length > 12 ? ' ... (' + (unassigned.length - 12) + ' more)' : ''));
}
if (ambiguous.length) {
  refuse('path_ambiguous', ambiguous.length + ' path(s) belong to more than one module: ' + ambiguous.slice(0, 8).join(' | ')
    + (ambiguous.length > 8 ? ' ... (' + (ambiguous.length - 8) + ' more)' : ''));
}
for (const [pattern, ids] of owners) {
  if (ids.length < 2) continue;
  if (files.some((file) => toRegex(pattern).test(file))) refuse('path_ambiguous', 'pattern ' + pattern + ' is declared by ' + ids.join(' and '));
}
for (const module of modules) {
  for (const pattern of module.tests || []) {
    if (!files.some((file) => toRegex(pattern).test(file))) {
      refuse("pattern_matches_nothing", module.id + " declares tests " + pattern + ", which matches no tracked path (stale claim)");
    }
  }
}
for (const matcher of matchers) {
  if (!files.some((file) => matcher.re.test(file))) {
    refuse('pattern_matches_nothing', matcher.module + ' declares ' + matcher.pattern + ', which matches no tracked path (stale map)');
  }
}
for (const module of modules) {
  if ((module.paths || []).length + (module.wit || []).length > 0 && !assigned.get(module.id)) {
    refuse('module_empty', module.id + ' owns no tracked path');
  }
}

// ---- --stats: the measurements the map's report quotes (re-derivable, never hand-copied) ----
let measurement = null;
if (stats || asJson) {
  const churn = new Map();
  try {
    const log = execFileSync('git', ['-C', tree, 'log', '-' + commits, '--name-only', '--pretty=format:'],
      {encoding: 'utf8', maxBuffer: 256 * 1024 * 1024});
    for (const line of log.split('\n')) if (line) churn.set(line, (churn.get(line) || 0) + 1);
  } catch { /* not a git tree: the counts are omitted rather than guessed */ }
  const perModule = modules.map((module) => {
    const patterns = [...(module.paths || []), ...(module.wit || [])].map(toRegex);
    const own = [...churn.entries()].filter(([file]) => patterns.some((re) => re.test(file)));
    return {id: module.id, kind: module.kind, files: assigned.get(module.id) || 0,
      changes: own.reduce((sum, [, n]) => sum + n, 0), files_changed: own.length, imports: (module.imports || [])};
  });
  // Import edges measured from the owner file, for the crates whose dependencies Cargo.toml decides.
  const edges = [];
  const ids = new Set(modules.map((m) => m.id));
  for (const module of modules) {
    // A crate's directory is its declared glob minus '/**'; the manifest beside it is the owner of its deps.
    const glob = (module.paths || []).find((p) => p.endsWith('/**'));
    if (!glob) continue;
    const cargo = glob.slice(0, -3) + '/Cargo.toml';
    if (!fs.existsSync(path.join(tree, cargo))) continue;
    let text;
    try { text = fs.readFileSync(path.join(tree, cargo), 'utf8'); } catch { continue; }
    const deps = [];
    for (const line of text.split('\n')) {
      const key = line.match(/^\s*([A-Za-z0-9_-]+)\s*=/);
      if (key && ids.has(key[1]) && key[1] !== module.id) deps.push(key[1]);
    }
    for (const dep of new Set(deps)) edges.push({from: module.id, to: dep});
  }
  measurement = {
    commits, paths: files.length, modules: perModule.length,
    kind: Object.fromEntries([...KINDS].map((k) => [k, perModule.filter((m) => m.kind === k).length])),
    by_files: [...perModule].sort((a, b) => b.files - a.files),
    by_churn: [...perModule].sort((a, b) => b.changes - a.changes),
    hot_paths: [...churn.entries()].sort((a, b) => b[1] - a[1]).slice(0, 25),
    import_edges: edges,
    boundary_none: modules.filter((m) => m.boundary === 'none')
      .map((m) => ({id: m.id, files: assigned.get(m.id) || 0, note: m.note || ''})),
  };
}

if (asJson) {
  // `unassigned` is the whole list (the refusal's detail names 12): scripts/test-module-map-own.mjs charges a branch for
  // the ones it adds and reports the rest.
  process.stdout.write(JSON.stringify({ok: refusals.length === 0, refusals, unassigned, measurement}, null, 2) + '\n');
} else if (refusals.length) {
  for (const r of refusals) process.stderr.write('check-module-map: ' + r.refusal + ': ' + r.detail + '\n');
  process.stderr.write('module-map refused (' + refusals.length + ' refusal(s), ' + files.length + ' paths, ' + modules.length + ' modules)\n');
} else {
  process.stdout.write('module-map ok (' + modules.length + ' modules, ' + files.length + ' paths assigned, 0 unassigned)\n');
  if (stats) {
    const pad = (text, n) => (text + ' '.repeat(n)).slice(0, n);
    process.stdout.write(pad('module', 26) + pad('kind', 15) + pad('files', 8) + pad('chg/' + commits, 10) + 'files changed' + '\n');
    for (const m of measurement.by_churn.filter((m) => m.changes > 0)) {
      process.stdout.write(pad(m.id, 26) + pad(m.kind, 15) + pad(String(m.files), 8) + pad(String(m.changes), 10) + m.files_changed + '\n');
    }
    process.stdout.write('\nhottest paths (' + commits + ' commits):\n');
    for (const [file, n] of measurement.hot_paths) process.stdout.write(pad(String(n), 6) + file + '\n');
    process.stdout.write('\nno boundary today:\n');
    for (const b of measurement.boundary_none) process.stdout.write(pad(b.id, 20) + pad(String(b.files), 8) + b.note + '\n');
    process.stdout.write('\nmeasured imports (Cargo.toml is the owner):\n');
    for (const e of measurement.import_edges) process.stdout.write(e.from + ' -> ' + e.to + '\n');
  }
}
process.exit(refusals.length ? 1 : 0);
