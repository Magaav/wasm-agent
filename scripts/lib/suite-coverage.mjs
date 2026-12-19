// Static test inventory, NOT a verdict, cache key, or reason to drop a row.
import {execFileSync} from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import {isDeepStrictEqual} from 'node:util';
import {catalog} from '../gate-checks.mjs';
import {checksOf, toRegExp} from './ship-select.mjs';

const root = path.resolve(import.meta.dirname, '../..');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const lines = text => text.split(/\r?\n/).filter(Boolean);
const run = (cmd, args) => execFileSync(cmd, args, {cwd: root, encoding: 'utf8', maxBuffer: 8 << 20});
const minus = (a, b) => [...a].filter(x => !b.has(x)).sort();
const testFile = /^scripts\/test-[^/]+\.(?:lua|mjs|js|cjs|py|sh|ps1)$/;

// File granularity, not invocations: a different flag, OS or core does not make a second file.
// Expand the gate's own loops, including its exclusions. Never source or run the gate.
function fullFiles(tracked) {
  const files = new Set();
  const text = read('scripts/test.sh');
  const gate = lines(text).filter(l => !/^\s*(?:#|--|echo |if \[ -f |case )/.test(l));
  for (const line of gate) {
    for (const m of line.matchAll(/(?:^|[\s"'=]|\$[\w]+\/)((?:[\w.-]+\/)*scripts\/(?:test|check|bench)-[\w.-]+\.(?:lua|mjs|js|cjs|py|sh|ps1)|tests\/[\w.-]+\.(?:lua|mjs))\b/g)) files.add(m[1]);
    if (line.includes('gate-check.mjs run ui-js')) {
      for (const c of catalog(root)) if (c.id.startsWith('js:')) files.add(c.command[1]);
    }
  }
  const waves = text.match(/^for wave_spec in (.+); do$/m);
  if (waves && text.includes('wave_fixture="scripts/test-wave-$1.$2"')) {
    for (const [, name, ext] of waves[1].matchAll(/'([\w-]+) (\w+) [^']+'/g)) files.add(`scripts/test-wave-${name}.${ext}`);
  }
  const fixtures = text.match(/^for fixture in (.+); do\s+WA_SCRIPT="scripts\/test-\$fixture.lua"/m);
  if (fixtures) for (const name of fixtures[1].split(/\s+/)) files.add(`scripts/test-${name}.lua`);
  if (text.includes('for t in tests/*.lua; do')) {
    const skip = new Set(text.match(/case "\$t" in ([^)]*)\) continue/)[1].split('|'));
    for (const f of tracked) if (/^tests\/[^/]+\.lua$/.test(f) && !skip.has(f)) files.add(f);
  }
  // New dynamic forms need explicit discovery, not a silent omission from the count.
  for (const line of gate.filter(l => /scripts\/test-[\w.-]*\$/.test(l))) {
    if (waves && line.includes('wave_fixture="scripts/test-wave-$1.$2"')) continue;
    if (fixtures && line.includes('WA_SCRIPT="scripts/test-$fixture.lua"')) continue;
    throw Error(`unexpanded full test driver: ${line}`);
  }
  return files;
}

// Evidence, not inferred equivalence. A direct assertion on a single Lua module is worth
// reviewing, but its imports can still do I/O. Never infer purity from a test name.
function classify(file) {
  if (file.endsWith('.lua')) {
    const code = read(file).replace(/^\s*--.*$/gm, '');
    const target = code.match(/dofile\(['"](lua\/core\/[\w-]+\.lua)['"]\)/);
    if (target && code.split('dofile').length === 2 && /\bassert\(/.test(code) &&
        !/\b(host|io|os|require|load|memory|tools|package|debug|_G|agent|setup|db|write|read)\b/.test(code)) {
      return {kind: 'behavioral-candidate', evidence: `single module and assertions: ${target[1]}; inspect dependencies`};
    }
  } else if (file.endsWith('.sh')) {
    // Both wrappers run the node twice. The refusal may be checked in Lua or on stderr,
    // not necessarily by grepping stdout. This describes the driver, never a run's verdict.
    const code = read(file).replace(/^\s*#.*$/gm, '');
    const phases = new Set(Array.from(code.matchAll(/^(?:code=\$\()?run (?:"\$)?(with|without)\b/gm), m => m[1]));
    if (phases.size === 2 && code.includes('"$bin" --db') && code.includes('_component_absent')) {
      return {kind: 'integration', evidence: 'checks the real node with a component withheld'};
    }
  }
  return {kind: 'unreviewed'};
}

function fixtureShape(data) {
  return typeof data?.name === 'string' && data.name.trim() && typeof data.tool === 'string' &&
    data.tool.trim() && Object.hasOwn(data, 'expect');
}

export function inventory(modules) {
  const tracked = new Set(run('git', ['ls-files', '-z']).split('\0').filter(Boolean));
  const rows = [], errors = [], gaps = {};
  const shell = fn => lines(run('bash', ['-ec', `. scripts/lib/fast-rows.sh; ${fn}`]));
  const lua = shell('wa_fast_row_candidates');
  const excluded = shell('wa_fast_row_skips').map(line => line.split('\t')[0]);
  const partition = new Set([...lua, ...excluded]);
  const luaFiles = new Set([...tracked].filter(f => testFile.test(f) && f.endsWith('.lua')));
  for (const f of minus(luaFiles, partition)) errors.push(`missing Lua inventory: ${f}`);
  for (const f of minus(partition, luaFiles)) errors.push(`untracked Lua inventory: ${f}`);
  if (partition.size !== lua.length + excluded.length) errors.push('duplicate or overlapping Lua inventories');

  // Keep a stricter list of direct runner commands to cross-check the selector,
  // which also recognizes wrapped commands. Report differences in selectorOnly.
  const fast = read('scripts/fast.sh');
  const commands = lines(fast).filter(l => /^\s*(?:\w+=\S+\s+)*check(?:_alone)?\s+/.test(l));
  const checks = checksOf(commands.join('\n'));
  const commandNames = new Set();
  for (const line of commands) {
    const name = line.match(/\bcheck(?:_alone)?\s+(\S+)/)[1];
    commandNames.add(name);
    for (const m of line.matchAll(/\b(factory\/test-[\w.-]+\.sh)\b/g)) checks.get(name)?.add(m[1]);
  }
  gaps.selectorOnly = minus(checksOf(fast).keys(), checks);
  const wholeNode = new Set(lines(read('factory/whole-node-rows.txt')).filter(l => !l.startsWith('#')));
  for (const name of minus(wholeNode, checks)) errors.push(`unknown whole-node check: ${name}`);
  const named = new Set(modules.flatMap(m => m.checks ?? []));
  gaps.notNamedByMap = minus([...lua, ...checks.keys()], named);
  gaps.mapPathsNotFastRows = minus([...named].filter(n => n.startsWith('scripts/')), new Set(lua));
  const full = fullFiles(tracked);
  const fastFiles = new Set(lua);
  for (const file of lua) rows.push({id: `lua:${file}`, files: [file], ...classify(file)});
  for (const [name, drivers] of checks) {
    const files = [...drivers].sort();
    if (!files.length) errors.push(`no driver: ${name}`);
    for (const file of files) fastFiles.add(file);
    const role = wholeNode.has(name) ? {kind: 'integration', evidence: 'factory/whole-node-rows.txt'} :
      files.length === 1 ? classify(files[0]) : {kind: 'unreviewed'};
    rows.push({id: `check:${name}`, files, ...role});
  }
  for (const file of minus(fastFiles, tracked)) errors.push(`missing fast driver: ${file}`);
  gaps.missingFullFiles = minus(full, tracked);
  gaps.noDirectDriver = [...tracked].filter(f => testFile.test(f) && !fastFiles.has(f) && !full.has(f));
  for (const file of minus(full, fastFiles)) {
    if (tracked.has(file)) rows.push({id: `full-only:${file}`, files: [file], ...classify(file)});
  }

  // The module's tests claim, not ownership of fixtures/, is what prove.rs loads.
  const claimed = new Set(), engineIds = new Set();
  gaps.componentsWithoutFixtures = [];
  for (const mod of modules) {
    const patterns = (mod.tests ?? []).map(toRegExp);
    const fixtures = patterns.length ? [...tracked].filter(f => f.endsWith('.json') && patterns.some(re => re.test(f))) : [];
    if (patterns.length && !fixtures.length) errors.push(`no engine fixtures: ${mod.id}`);
    if (mod.kind === 'wasi-component' && !fixtures.length) gaps.componentsWithoutFixtures.push(mod.id);
    for (const file of fixtures) {
      const data = JSON.parse(read(file));
      if (!fixtureShape(data)) errors.push(`invalid engine fixture: ${mod.id}: ${file}`);
      claimed.add(file);
      engineIds.add(`engine:${mod.id}:${file}`);
      rows.push({id: `engine:${mod.id}:${file}`, files: [file], kind: 'behavioral-fixture', tool: data.tool, name: data.name});
    }
  }
  gaps.unclaimedFixtureCandidates = [...tracked].filter(f => f.startsWith('fixtures/') && f.endsWith('.json') &&
    !claimed.has(f) && fixtureShape(JSON.parse(read(f))));
  // Account for every source identity exactly once, even in the default (no snapshot) check.
  const expected = [
    ...minus(luaFiles, new Set(excluded)).map(f => `lua:${f}`),
    ...[...commandNames].map(name => `check:${name}`),
    ...minus(full, fastFiles).filter(f => tracked.has(f)).map(f => `full-only:${f}`),
    ...engineIds,
  ];
  errors.push(...reconcile(expected, rows));
  const shared = [...full].filter(f => fastFiles.has(f)).sort();
  const counts = {excludedLua: excluded.length, checkCommands: commands.length, fullReferences: full.size,
    sharedFiles: shared.length, fixtureModules: modules.filter(m => m.tests?.length).length};
  for (const row of rows) {
    for (const key of [row.id.split(':')[0], row.kind]) counts[key] = (counts[key] ?? 0) + 1;
  }
  for (const group of ['lua', 'check', 'full-only', 'engine']) if (!counts[group]) errors.push(`empty inventory: ${group}`);
  return {counts, rows, shared, excluded, gaps, errors};
}

// Compare identities AND evidence. A stale count or a duplicate cannot mask a dropped row.
export function reconcile(expected, actual) {
  const errors = [];
  const remaining = new Map(expected.map(row => typeof row === 'string' ? [row, null] : [row.id, row]));
  for (const row of actual) {
    if (!remaining.has(row.id)) errors.push(`unexpected or duplicate: ${row.id}`);
    else if (remaining.get(row.id) && !isDeepStrictEqual(remaining.get(row.id), row)) errors.push(`changed: ${row.id}`);
    remaining.delete(row.id);
  }
  for (const id of remaining.keys()) errors.push(`missing: ${id}`);
  return errors;
}
