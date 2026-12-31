#!/bin/bash
# Two overlapping proofs: same row names, same clock, interleaved comparisons.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-ledger-misses.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
node --input-type=module - "$work" <<'JS'
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {execFile} from 'node:child_process';
import {writeFileSync} from 'node:fs';
import {promisify} from 'node:util';
import {buildResult} from './scripts/fast-result.mjs';

const dir = process.argv[2];
const cli = 'factory/ledger-misses.mjs';
const save = (name, body) => {
  const path = `${dir}/${name}`;
  writeFileSync(path, body);
  return path;
};
const run = async (...args) => {
  const {stdout, stderr} = await promisify(execFile)(process.execPath, [cli, ...args]);
  assert.doesNotMatch(stdout + stderr, /PRIVATE/);
  return JSON.parse(stdout);
};
const lua = 'scripts/test-shared.lua';
const result = (rows, seconds) => buildResult({
  env: 'root\tPRIVATE', skips: 'inside\tPRIVATE', summary: `elapsed_seconds\t${seconds}`,
  results: rows.map(([name, ms, status = 'pass', source = '']) =>
    [status, name === lua ? 'lua' : 'checks', name, 0, ms, 0, 'PRIVATE', 123, source].join('\t')
  ).join('\n') + '\nskip\trust\toutside\t0\t99999',
});
function fixture(id, fast) {
  const bytes = JSON.stringify(fast);
  const result_sha256 = createHash('sha256').update(bytes).digest('hex');
  return {args: [id, save(id, bytes)], evidence: (row, facts) => ({proof_id: id, result_sha256, row, ...facts})};
}
const many = Array.from({length: 574}, (_, i) => [`extra-${i}`, 1]);
const fast = result([[lua, 1300], ['cold', 1200], ['same', 10], ['unseen', 10, 'fail'],
  ['shared', 0, 'pass', 'hit'], ['skip', 6, 'skip'], ...many], 2);
const a = fixture('synthetic-a', fast);
const b = fixture('synthetic-b', result([[lua, 500], ['shared', 0, 'pass', 'hit'],
  ['cold', 0, 'pass', 'hit'], ['skip', 0, 'skip'], ['second', 0, 'skip']], 1));
const keys = ['X:runner', 'X:env', 'X:artifact-mode', 'X:artifact-sources', 'X:artifact-non-lua-embeds',
  'X:bin', 'X:row', 'X:embedded', 'X:PRIVATE', 'T0:PRIVATE', 'T0:second', 'T1:PRIVATE',
  'W:PRIVATE', 'A:PRIVATE', 'Q:PRIVATE', 'G:rust'];
const prior = Object.fromEntries(keys.map(key => [key, 'PRIVATE-old']));
const current = Object.fromEntries(keys.map(key => [key, 'PRIVATE-new']));
const row = `lua:${lua}`;
const first = a.evidence(row, {baseline: 'base-a', prior, current});
const mixed = [first,
  // Identical result bytes aren't a substitute for the proof ID.
  {...first, proof_id: b.args[0]}, b.evidence(row, {no_prior: true}), a.evidence('check:cold', {no_prior: true}),
  // Another attempt on the same proof label cannot supply our missing evidence.
  {...b.evidence('check:unseen', {no_prior: true}), proof_id: a.args[0]},
  a.evidence('check:same', {baseline: 'base-a', prior: {'X:bin': 'same', 'W:PRIVATE': 'f:?'},
    current: {'X:bin': 'same', 'X:runner': 'new', 'W:PRIVATE': 'f:new'}})];
const lines = facts => facts.map(x => JSON.stringify(x)).join('\n') + '\n';
const file = save('mixed.jsonl', lines(mixed));
const [one, two] = await Promise.all([run(...a.args, file), run(...b.args, file)]);
assert.deepEqual(one.counts, {total: 580, fresh: 578, reused: 1, skipped: 1});
assert.deepEqual(two.counts, {total: 5, fresh: 1, reused: 2, skipped: 2});
assert.deepEqual(one.fresh_reasons, {changed: 1, no_prior: 1, unknown: 576});
assert.deepEqual(two.fresh_reasons, {changed: 0, no_prior: 1, unknown: 0});
assert.deepEqual(one.baselines, {'base-a': 2});
assert.deepEqual(two.baselines, {});
assert.equal(one.named_skips, 1);
assert.equal(one.worker_ms, 3100);
assert.equal(one.wall_ms, 2000);
assert.equal(two.worker_ms, 500);
assert.equal(two.wall_ms, 1000);
assert.deepEqual(one.changed_rows_by_category, {runner: 1, env: 1, 'artifact-mode': 1, 'artifact-sources': 1,
  'artifact-non-lua-embeds': 1, bin: 1, row: 1, embedded: 1, declared_other: 1, tree: 1, listing: 1,
  worktree_git: 1, external: 1, git_query: 1, rust: 1});
assert.deepEqual(two.changed_rows_by_category, {});
assert.equal(one.rows.find(r => r.row === row).baseline, 'base-a');
assert.deepEqual(one.rows.find(r => r.row === row).changed, Object.keys(one.changed_rows_by_category).sort());
assert.deepEqual(one.rows.find(r => r.row === 'check:same').unknown, [
  'artifact-mode', 'artifact-non-lua-embeds', 'artifact-sources', 'env', 'row', 'runner', 'worktree_git']);
assert.equal(one.rows.find(r => r.row === 'check:unseen').reason, 'unknown');
for (const [report, id] of [[one, 'synthetic-a'], [two, 'synthetic-b']]) {
  assert.equal(report.proof_id, id);
  const {counts, fresh_reasons, rows, wall_ms, worker_ms} = report;
  assert.equal(rows.length, counts.total);
  assert.equal(Object.values(fresh_reasons).reduce((a,b) => a+b), counts.fresh);
  console.log(id, JSON.stringify({counts, fresh_reasons, wall_ms, worker_ms}));
}
// Legacy result alone: never turn missing data into a cold start or a measured zero.
const legacy = await run(...fixture('legacy', result([[lua, null]], '')).args);
assert.equal(legacy.fresh_reasons.unknown, 1);
assert.equal(legacy.worker_ms, null);
assert.equal(legacy.wall_ms, null);
assert.equal(legacy.rows[0].baseline, null);
assert.equal(legacy.proof_id_source, 'caller');
const equal = await run(...a.args, save('equal', lines([{...first, current: prior}])));
assert.equal(equal.fresh_reasons.unknown, 578);
assert.deepEqual(equal.counts, one.counts);
assert.deepEqual(equal.changed_rows_by_category, {});
const refused = (...args) => assert.rejects(run(...args), e => e.code === 2 && !e.stdout && !/PRIVATE/.test(e.stderr));
await refused(...a.args, save('hit', lines([{...first, row: 'check:shared'}])));
await refused(...a.args, save('skip', lines([{...first, row: 'check:skip'}])));
await refused(...a.args, save('duplicate', lines([first, first])));
await refused(...a.args, save('bad', '{PRIVATE'));
await refused(...a.args, save('contradiction', lines([{...first, no_prior: true}])));
await refused(...fixture('truncated', {...fast, checks: []}).args);
await refused(...fixture('wrong', {...fast, proof_id: 'someone-else'}).args);
await refused(...fixture('repeated', result([[lua, 1], [lua, 1]], 0)).args);
console.log('ledger-misses: concurrent proofs, unknowns, redaction and refusals ok');
JS
