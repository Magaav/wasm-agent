#!/usr/bin/env bash
# Exercise fast's actual check worker and recorder, without starting fast.sh.
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P) || exit 1
fail() { printf 'FAIL fast-ledger-retry: %s\n' "$*" >&2; exit 1; }
for tool in gcc rustc node; do
  command -v "$tool" >/dev/null || { echo "SKIP fast-ledger-retry: $tool not on PATH"; exit 0; }
done
# /tmp is invisible to the tracer. Keep the fixture and store private.
mkdir -p "$HOME/.wasm-agent/tmp" || exit 1
scratch=$(mktemp -d "$HOME/.wasm-agent/tmp/fast-ledger-retry.XXXXXX") || exit 1
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/tree" "$scratch/history" || exit 1
export WA_LEDGER_STORE="$scratch/store" WA_LEDGER_TREE="$scratch/tree"
export WA_LEDGER_TOOL="$scratch/wa-ledger" WA_LEDGER_TRACER="$scratch/watrace.so"
gcc -O2 -fPIC -shared -o "$WA_LEDGER_TRACER" "$ROOT/scripts/ledger/trace/watrace.c" -ldl &&
  rustc -O --edition 2021 -o "$WA_LEDGER_TOOL" "$ROOT/scripts/ledger/src/main.rs" || fail 'cannot build instruments'
# Supply stable fixture keys, not keys from an outer fast run.
WA_LEDGER_BIN_SHA=fixture WA_LEDGER_EMBEDDED_SHA=fixture WA_LEDGER_RUNNER_SHA=fixture
WA_LEDGER_ROW_KEYS=/dev/null WA_LEDGER_IGNORES='' WA_LEDGER_LUA_COPY=''
unset WA_FAST_CHECKS WA_FAST_CHECK_SELECTION WA_LEDGER_NEVER WA_TEST_ROOT WASM_AGENT_HOME
WA_FAST_REAL_STATE="$scratch/no-installed-state"
. "$ROOT/scripts/lib/fast-ledger.sh"
. "$ROOT/scripts/lib/fast-environment.sh"
. "$ROOT/scripts/lib/fast-row-exec.sh"
for fn in check_now record_row first_error_of fast_now_ms wa_fast_row_failure_line wa_fast_stray_command_line; do
  body=$(awk -v start="$fn() {" 'index($0,start)==1 {inside=1} inside {print} inside && /^}$/ {exit}' "$ROOT/scripts/fast.sh")
  [ -n "$body" ] && eval "$body" || fail "missing runner function: $fn"
done
# Evidence retention has its own regression; never write to the shared factory.
wa_fast_keep_row() { return 1; }
cd "$WA_LEDGER_TREE" || exit 1
printf '%s\n' before > dependency
printf '%s\n' steady > independent
cat > reads.sh <<'ROW'
actual=$(cat "$1") || exit 99
if [ "$actual" != "$2" ]; then
  echo "FAIL $1: assertion failed: expected $2, got $actual"
  exit 17
fi
ROW
run_attempt() (
  local phase=$1
  export WA_LEDGER=$2
  work="$scratch/$phase"
  export RESULT_ROWS="$work/result" WA_LEDGER_TRACES="$work/trace"
  mkdir -p "$RESULT_ROWS" "$WA_LEDGER_TRACES" || exit 1
  : > "$work/lua.list"
  wa_retry_prepare "$scratch/$3" "$work" "$work/lua.list" || exit 1
  ran=0 fails=0 skipped=0 envfails=0 failed_rows=''
  if [[ $phase == flight-* ]]; then
    check_now concurrent bash slow.sh independent steady
  else
    check_now repaired bash reads.sh dependency after
    check_now affected bash reads.sh dependency before
    check_now independent bash reads.sh independent steady
  fi
  cat "$RESULT_ROWS"/*.row > "$work/results.tsv" || exit 1
  node "$ROOT/scripts/fast-result.mjs" --results "$work/results.tsv" --out "$work/result.json"
)

# Separate attempts share only the ledger and source inputs. A cold race must
# record one execution and one verified hit, not two independently green runs.
if command -v flock >/dev/null; then
  { echo 'sleep 0.6'; cat reads.sh; } > slow.sh
  run_attempt flight-a 1 a > "$scratch/a.log" 2>&1 & a=$!
  run_attempt flight-b 1 b > "$scratch/b.log" 2>&1 & b=$!
  wait "$a" && wait "$b" || fail "concurrent checks failed"
  node - "$scratch" <<'NODE' || fail 'cold race'
const assert = require('node:assert/strict');
const rows = ['a','b'].map(id => require(`${process.argv[2]}/flight-${id}/result.json`).checks[0]);
assert.ok(rows.every(r => r.name === 'concurrent' && r.status === 'pass'));
assert.equal(rows.filter(r => r.reused).length, 1);
console.log('fast-ledger-retry: concurrent cold checks ran once');
NODE
fi
run_attempt cold 1 history > "$scratch/cold.log" 2>&1 || fail "cold: $(cat "$scratch/cold.log")"
printf '%s\n' after > dependency
run_attempt retry 1 history > "$scratch/retry.log" 2>&1 || fail "retry: $(cat "$scratch/retry.log")"
run_attempt uncached 0 fresh-history > "$scratch/uncached.log" 2>&1 || fail "uncached: $(cat "$scratch/uncached.log")"
node --input-type=module - "$scratch" <<'JS'
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
const root = process.argv[2];
function read(phase) {
  const {checks} = JSON.parse(readFileSync(`${root}/${phase}/result.json`, 'utf8'));
  return checks.map(({name, section, status, exit, environment, first_error, reused}) =>
    [name, section, status, exit, environment, first_error, reused ?? false]);
}
const pass = (name, reused = false) => [name, 'checks', 'pass', 0, false, '', reused];
const red = (name, expected, actual) =>
  [name, 'checks', 'fail', 17, false, `FAIL dependency: assertion failed: expected ${expected}, got ${actual}`, false];
assert.deepEqual(read('cold'), [pass('affected'), pass('independent'), red('repaired', 'after', 'before')], 'cold verdicts');
const retry = read('retry');
assert.deepEqual(retry, [red('affected', 'before', 'after'), pass('independent', true), pass('repaired')], 'retry verdicts and reuse');
assert.deepEqual(read('uncached'), retry.map(row => [...row.slice(0, -1), false]), 'uncached verdicts match retry with no reuse');
console.log('fast-ledger-retry: ok (cold red, affected green invalidated, independent green reused, uncached verdicts match)');
JS
