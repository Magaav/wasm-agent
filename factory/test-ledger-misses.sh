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

# Drive ship-check's real primary-result path, ledger checks, Lua worker,
# preload tracer and fast-result writer. Replace the suite with a tiny plan,
# and the interpreter with a dynamic executable that reads two fixture files.
if [ "$(uname -s)" != Linux ]; then echo 'SKIP ledger-misses ship: Linux tracer required'; exit 0; fi
for tool in gcc rustc timeout; do
  command -v "$tool" >/dev/null || { echo "SKIP ledger-misses ship: $tool required"; exit 0; }
done
work=$(cd "$work" && pwd -P)
export TMPDIR="$work" ROOT="$PWD" WA_LEDGER_TOOL="$work/wa-ledger" WA_LEDGER_TRACER="$work/watrace.so"
unset WA_LEDGER_SHADOW_PROOF_ID WA_TRACE_FILE WA_REDS GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
unset WA_SHIP_PHASES WA_SHIP_FAILED WA_SHIP_DIFF_BASE
rustc --edition 2021 -o "$WA_LEDGER_TOOL" scripts/ledger/src/main.rs
gcc -O2 -fPIC -shared -o "$WA_LEDGER_TRACER" scripts/ledger/trace/watrace.c -ldl
cp "$(command -v cat)" "$work/wa"
cat > "$work/worker" <<'WORKER'
set -eu
. "$ROOT/scripts/lib/fast-ledger.sh"
. "$ROOT/scripts/lib/fast-environment.sh"
. "$ROOT/scripts/lib/fast-row-exec.sh"
for fn in run_lua record_row fast_now_ms check_now first_error_of wa_fast_stray_command_line wa_fast_row_failure_line; do
  eval "$(sed -n "/^$fn() {/,/^}/p" "$ROOT/scripts/fast.sh")"
done
wa_fast_stopped() { [ "$f" = scripts/test-skip.lua ]; }
lua_run() { LC_ALL=C "$TMPDIR/wa" "$1" lua/PRIVATE.lua; }
FAST_WORK=$PWD RESULT_ROWS=$PWD/results WA_RETRY=$PWD/retry WA_LEDGER_TRACES=$PWD/traces
export WA_LEDGER_TRACES
unset WA_FAST_CHECKS WA_FAST_CHECK_SELECTION WA_LEDGER_NEVER WA_TEST_ROOT WASM_AGENT_HOME
work=$PWD WA_FAST_REAL_STATE=$PWD/no-install WA_LEDGER_ROW_KEYS=/dev/null
ran=0 fails=0 skipped=0 envfails=0 failed_rows=''
mkdir -p logs "$RESULT_ROWS" "$WA_RETRY" "$WA_LEDGER_TRACES" lua shadow
export WA_LEDGER=1 WA_LEDGER_TREE=$PWD WA_LEDGER_SHADOW_DIR=$PWD/shadow WA_LEDGER_BIN_MODE=tree
WA_LEDGER_LUA_COPY='' WA_LEDGER_IGNORES=$TMPDIR
digest() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
export WA_LEDGER_RUNNER_SHA=$(digest runner) WA_LEDGER_NOTES=$(digest notes)
export WA_LEDGER_SHADOW_KEY="$(digest host):$(digest env)"
keys() {
  export WA_LEDGER_COMPILED=$(digest "$1")
  export WA_LEDGER_BIN_SHA=$(printf 'compiled=%s\nnotes=%s\n' "$WA_LEDGER_COMPILED" "$WA_LEDGER_NOTES" | sha256sum | cut -d' ' -f1)
  WA_LEDGER_EMBEDDED_SHA=$WA_LEDGER_BIN_SHA
}
echo "$CASE" > lua/PRIVATE.lua
for name in shared cold steady extra; do echo "$name" > "scripts/test-$name.lua"; done
keys old
check_now contract cat lua/PRIVATE.lua
run_lua scripts/test-shared.lua
keys new
run_lua scripts/test-steady.lua
rm "$RESULT_ROWS"/*.row
bad="$WA_LEDGER_STORE/rows/$(digest check:damaged)"
mkdir -p "$bad"; echo 'i	X:bin	PRIVATE' > "$bad/broken.rec"
if [ "$CASE" = b ]; then echo changed > lua/PRIVATE.lua; fi
# Force overlap before the measured workers start.
if [ "$CASE" = a ]; then timeout 10 cat "$TMPDIR/barrier" >/dev/null
else timeout 10 bash -c 'echo ready > "$TMPDIR/barrier"'; fi
# An in-progress publish is not a confirmed empty history.
publishing="$WA_LEDGER_STORE/rows/$(digest check:publishing)"
mkdir -p "$publishing"; touch "$publishing/.pending.tmp"
start=$(fast_now_ms)
check_now contract cat lua/PRIVATE.lua
check_now new-check cat lua/PRIVATE.lua
check_now damaged cat lua/PRIVATE.lua
check_now publishing cat lua/PRIVATE.lua
for name in shared cold steady skip; do run_lua "scripts/test-$name.lua"; done
if [ "$CASE" = b ]; then run_lua scripts/test-extra.lua; fi
wall=$(( $(fast_now_ms) - start ))
cat "$RESULT_ROWS"/*.row > rows.tsv
printf 'elapsed_seconds\t%d.%03d\nexit_code\t0\n' "$((wall/1000))" "$((wall%1000))" > summary
node "$ROOT/scripts/fast-result.mjs" --results rows.tsv --summary summary --ledger-lookups "$WA_LEDGER_TRACES" --ledger-shadow "$WA_LEDGER_SHADOW_DIR" --out "$WA_FAST_RESULT"
# The same scratch with a different proof / final attempt cannot supply facts.
WA_LEDGER_SHADOW_PROOF_ID=other node "$ROOT/scripts/fast-result.mjs" --results rows.tsv --ledger-lookups "$WA_LEDGER_TRACES" --out wrong.json
sed -E 's/\.[0-9]+\.[0-9]+$/\.0.0/' rows.tsv > retry.tsv
node "$ROOT/scripts/fast-result.mjs" --results retry.tsv --ledger-lookups "$WA_LEDGER_TRACES" --out retry.json
for path in wrong retry; do [ -z "$(cat "$path.json.ledger.jsonl")" ]; done
# With prediction disabled, actual lookups still supply their own evidence.
node "$ROOT/scripts/fast-result.mjs" --results rows.tsv --summary summary --ledger-lookups "$WA_LEDGER_TRACES" --out plain.json
# A later hit supersedes the earlier miss, even though the first lookup file remains.
check_now new-check cat lua/PRIVATE.lua
node "$ROOT/scripts/fast-result.mjs" --results "$RESULT_ROWS/new-check.row" --ledger-lookups "$WA_LEDGER_TRACES" --out hit.json
[ -z "$(cat hit.json.ledger.jsonl)" ]
WORKER
ship() (
  export CASE=$1 HOME="$work/$1" WA_LEDGER_STORE="$work/$1/store" WA_SHIP_RESULT="$work/$1.json"
  export WA_SHIP_BASE=missing WA_SHIP_CHECKS_AFTER_LANDING=0
  mkdir -p "$HOME/scripts/lib"
  cd "$HOME"; git init -q
  cp "$ROOT/scripts/ship-check.sh" scripts/
  cp "$ROOT/scripts/lib/"{main-red-attribution,base-verdict}.sh scripts/lib/
  ln -s "$ROOT/factory" factory
  printf 'shift 3; exec "$@"\n' > scripts/no-progress-watchdog.sh
  cp "$work/worker" scripts/fast.sh
  bash scripts/ship-check.sh > ship.log
)
mkfifo "$work/barrier"
ship a & a=$!
ship b & b=$!
rc=0; wait "$a" || rc=1; wait "$b" || rc=1
[ "$rc" = 0 ] || { echo 'FAIL ledger-misses ship fixture'; exit 1; }
node --input-type=module - "$work" <<'JS'
import assert from 'node:assert/strict';
import {readFileSync, readdirSync, statSync} from 'node:fs';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
const root = process.argv[2];
const ids = new Set();
for (const key of ['a','b']) {
  const path = `${root}/${key}.json`;
  const result = JSON.parse(readFileSync(path));
  const evidence = `${path}.ledger.jsonl`;
  assert.ok(result.proof_id && !ids.has(result.proof_id));
  ids.add(result.proof_id);
  assert.equal(statSync(evidence).mode & 0o777, 0o600);
  const output = execFileSync(process.execPath, ['factory/ledger-misses.mjs', result.proof_id, path, evidence], {encoding:'utf8'});
  assert.doesNotMatch(output + readFileSync(evidence, 'utf8'), /PRIVATE/);
  const report = JSON.parse(output);
  assert.equal(report.proof_id_source, 'result');
  assert.equal(report.result_sha256, createHash('sha256').update(readFileSync(path)).digest('hex'));
  const other = `${root}/${key === 'a' ? 'b' : 'a'}.json.ledger.jsonl`;
  const foreign = JSON.parse(execFileSync(process.execPath, ['factory/ledger-misses.mjs', result.proof_id, path, other]));
  assert.deepEqual(foreign.counts, report.counts);
  assert.equal(foreign.fresh_reasons.unknown, report.counts.fresh);
  const fresh = key === 'a' ? 6 : 8;
  assert.deepEqual(report.counts, {total: key === 'a' ? 8 : 9, fresh, reused: key === 'a' ? 1 : 0, skipped: 1});
  assert.deepEqual(report.fresh_reasons, {changed: key === 'a' ? 2 : 3, no_prior: key === 'a' ? 2 : 3, unknown: 2});
  const find = name => report.rows.find(r => r.row === name);
  assert.equal(find('check:damaged').reason, 'unknown');
  const later = JSON.parse(readFileSync(`${root}/${key}/hit.json`));
  assert.equal(later.checks[0].reused, true);
  for (const name of readdirSync(`${root}/${key}/traces`).filter(s => s.endsWith('.lookup'))) {
    const privateFile = `${root}/${key}/traces/${name}`;
    assert.equal(statSync(privateFile).mode & 0o777, 0o600);
    assert.doesNotMatch(readFileSync(privateFile, 'utf8'), /PRIVATE|scripts\/|lua\//);
  }
  assert.equal(find('check:publishing').reason, 'unknown');
  const plain = `${root}/${key}/plain.json`;
  const unpredicted = JSON.parse(readFileSync(plain));
  assert.deepEqual(unpredicted.checks, result.checks);
  assert.deepEqual(unpredicted.summary, result.summary);
  assert.equal(unpredicted.ledger_shadow, undefined);
  const actual = JSON.parse(execFileSync(process.execPath, ['factory/ledger-misses.mjs', result.proof_id, plain, `${plain}.ledger.jsonl`]));
  assert.deepEqual(actual.fresh_reasons, report.fresh_reasons);
  assert.deepEqual(actual.rows.find(r => r.row === 'lua:scripts/test-shared.lua').changed, ['artifact-sources', 'bin']);
  assert.equal(find('check:new-check').reason, 'no_prior');
  assert.equal(find('lua:scripts/test-cold.lua').reason, 'no_prior');
  assert.deepEqual(find('check:contract').changed, ['artifact-sources', 'bin']);
  if (key === 'b') assert.deepEqual(find('lua:scripts/test-steady.lua').changed, ['tree']);
  assert.equal(report.counts.total, result.summary.checks);
  assert.equal(report.counts.skipped, result.summary.skipped);
  assert.equal(report.counts.reused, result.checks.filter(r => r.reused).length);
  assert.equal(report.worker_ms, result.checks.reduce((s,r) => s + r.ms, 0));
  assert.equal(report.wall_ms, result.summary.elapsed_seconds * 1000);
  assert.ok(report.wall_ms > 0 && report.worker_ms > 0);
  const row = report.rows.find(r => r.row === 'lua:scripts/test-shared.lua');
  assert.equal(row.row, 'lua:scripts/test-shared.lua');
  assert.deepEqual(row.changed, key === 'a' ? ['artifact-sources','bin'] : ['artifact-sources','bin','tree']);
  const hash = createHash('sha256').update(row.row).digest('hex');
  const records = readdirSync(`${root}/${key}/store/rows/${hash}`).filter(f => f.endsWith('.rec')).sort();
  assert.equal(records.length, 2);
  assert.equal(`${row.baseline}.rec`, records[0]); // not the record stored after the miss
  console.log('ship', report.proof_id, report.counts, row.baseline, row.changed, report.worker_ms, 'worker ms,', report.wall_ms, 'wall ms');
}
JS
