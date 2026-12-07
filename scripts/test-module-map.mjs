#!/usr/bin/env node
// THE MODULE MAP ROW - the partition check must be able to fail (ARCHITECTURE.md section 4: a check that
// cannot fail is not a check).
//
// Every refusal in scripts/check-module-map.mjs is proven here against a synthetic tree, and the last two
// checks run it against THIS tree: the real map must pass, and a path nobody mapped must be refused. The
// second is the one that matters after today - a new crate or a new file under lua/core/ lands without
// anyone editing the map, and this row is what turns that into a named failure instead of a silent hole in
// every later selection.
//
//   node scripts/test-module-map.mjs
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '..');
const check = path.join(here, 'check-module-map.mjs');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'module-map-row-'));
let failed = 0;
let checks = 0;

function run({map, files, tree = null}) {
  const mapFile = path.join(tmp, 'map-' + Math.random().toString(36).slice(2) + '.json');
  const listFile = path.join(tmp, 'files-' + Math.random().toString(36).slice(2) + '.txt');
  if (map !== null) fs.writeFileSync(mapFile, typeof map === 'string' ? map : JSON.stringify(map, null, 2));
  fs.writeFileSync(listFile, files.join('\n') + '\n');
  const result = spawnSync(process.execPath, [check, '--map', mapFile, '--list', listFile], {encoding: 'utf8'});
  return {code: result.status, out: (result.stdout || '') + (result.stderr || '')};
}

function expect(name, {map, files}, want) {
  checks += 1;
  const {code, out} = run({map, files});
  const ok = want.code === code && want.has.every((needle) => out.includes(needle));
  if (!ok) {
    failed += 1;
    console.error('NOT ok - ' + name + ': wanted exit ' + want.code + ' with ' + JSON.stringify(want.has) + ', got exit ' + code);
    console.error(out.split('\n').slice(0, 6).map((l) => '    ' + l).join('\n'));
  } else {
    console.log('ok - ' + name);
  }
}

const MOD = (id, kind, paths) => ({id, kind, paths});
const good = {version: 1, modules: [MOD('lua-core', 'lua', ['lua/core/**']), MOD('docs', 'docs', ['docs/**'])]};
const goodFiles = ['lua/core/init.lua', 'lua/core/chat.lua', 'docs/FACTORY.md'];

expect('a complete map passes and says how much it assigned', {map: good, files: goodFiles},
  {code: 0, has: ['module-map ok', '2 modules', '3 paths assigned']});
expect('a path nobody owns is refused by name', {map: good, files: [...goodFiles, 'rust/wa-new/src/lib.rs']},
  {code: 1, has: ['path_unassigned', 'rust/wa-new/src/lib.rs']});
expect('a path two modules claim is refused', {map: {version: 1, modules: [MOD('lua-core', 'lua', ['lua/core/**']), MOD('lua-deep', 'lua', ['lua/core/chat*'])]}, files: goodFiles},
  {code: 1, has: ['path_ambiguous', 'lua/core/chat.lua']});
expect('a pattern that matches nothing is refused as a stale map', {map: {version: 1, modules: [...good.modules, MOD('gone', 'native', ['rust/gone/**'])]}, files: goodFiles},
  {code: 1, has: ['pattern_matches_nothing', 'rust/gone/**']});
expect('a module with no paths is refused', {map: {version: 1, modules: [...good.modules, MOD('nothing', 'native', [])]}, files: goodFiles},
  {code: 1, has: ['module_empty', 'nothing']});
expect('an absolute or parent pattern is refused', {map: {version: 1, modules: [MOD('lua-core', 'lua', ['/lua/core/**']), MOD('docs', 'docs', ['../docs/**']), MOD('x', 'data', ['lua/core/**'])]}, files: goodFiles},
  {code: 1, has: ['pattern_bad', '/lua/core/**', '../docs/**']});
expect('two modules with one id are refused', {map: {version: 1, modules: [MOD('lua-core', 'lua', ['lua/core/**']), MOD('lua-core', 'docs', ['docs/**'])]}, files: goodFiles},
  {code: 1, has: ['module_id_duplicate', 'lua-core']});
expect('a module of an unknown kind is refused', {map: {version: 1, modules: [MOD('lua-core', 'monolith', ['lua/core/**']), MOD('docs', 'docs', ['docs/**'])]}, files: goodFiles},
  {code: 1, has: ['module_kind_unknown', 'monolith']});
expect('a missing map is refused, not treated as an empty tree', {map: null, files: goodFiles},
  {code: 1, has: ['no map at']});
expect('a map of another version is refused', {map: {version: 2, modules: good.modules}, files: goodFiles},
  {code: 1, has: ['map_bad_version']});
expect('an import of a module that is not in the map is refused', {map: {version: 1, modules: [{id: 'lua-core', kind: 'lua', paths: ['lua/core/**'], imports: ['ghost']}, MOD('docs', 'docs', ['docs/**'])]}, files: goodFiles},
  {code: 1, has: ['import_unknown', 'ghost']});
expect('a cycle in declared imports is refused', {map: {version: 1, modules: [{id: 'a', kind: 'native', paths: ['lua/core/**'], imports: ['b']}, {id: 'b', kind: 'docs', paths: ['docs/**'], imports: ['a']}]}, files: goodFiles},
  {code: 1, has: ['import_cycle', 'a -> b -> a']});

// ---- and against this tree -------------------------------------------------------------------
checks += 1;
const real = spawnSync(process.execPath, [check], {cwd: repo, encoding: 'utf8'});
if (real.status === 0 && (real.stdout || '').includes('module-map ok')) {
  console.log('ok - this tree: every tracked path belongs to exactly one module');
} else {
  failed += 1;
  console.error('NOT ok - this tree: ' + ((real.stdout || '') + (real.stderr || '')).split('\n').slice(0, 8).join(' | '));
}

checks += 1;
const extra = path.join(tmp, 'files-real.txt');
const listed = spawnSync('git', ['-C', repo, 'ls-files'], {encoding: 'utf8'}).stdout.split('\n').filter(Boolean);
fs.writeFileSync(extra, [...listed, 'rust/wa-unmapped/src/lib.rs'].join('\n') + '\n');
const broke = spawnSync(process.execPath, [check, '--list', extra], {cwd: repo, encoding: 'utf8'});
if (broke.status === 1 && ((broke.stdout || '') + (broke.stderr || '')).includes('rust/wa-unmapped/src/lib.rs')) {
  console.log('ok - this tree: a path nobody mapped is refused');
} else {
  failed += 1;
  console.error('NOT ok - this tree: an unmapped path was not refused');
}

fs.rmSync(tmp, {recursive: true, force: true});
if (failed) {
  console.error('module-map test: ' + failed + ' of ' + checks + ' failed');
  process.exit(1);
}
console.log('module-map test ok (' + checks + ' checks, 0 failed)');
