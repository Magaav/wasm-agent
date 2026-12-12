#!/usr/bin/env bash
# A FAILED ROW KEEPS ITS EVIDENCE, BY ROW (Fable 30/11).
#
#   bash scripts/test-fast-failed-evidence.sh
#
# The esc hunt: the stop record that named the race lived in the row's scratch home, which fast.sh deleted on exit,
# and it took six fast runs to catch one by hand. The rule: a row that FAILS keeps its log, its scratch home's records
# and the binary sha under wa-factory/failed/<row>-<sha12>-<n> (newest 20), and the FAIL line names that path.
#
# WHAT THIS RUNS: check_now, wa_fast_keep_row and wa_fast_failed_root READ OUT OF scripts/fast.sh (not copies), with
# stubs for the runner, the clock and the recorder - the same method as scripts/test-fast-skip-count.sh.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/wa-test-failed-evidence.XXXXXX")" || exit 2
cleanup() { local s=$?; set +e; rm -rf "$SCRATCH"; exit $s; }
trap cleanup EXIT
n=0
fail() { echo "FAIL test-fast-failed-evidence: $*" >&2; exit 1; }
ok() { n=$((n + 1)); }
function_body() { awk -v want="$1() {" 'index($0, want) == 1 {inside=1} inside{print} inside && $0 == "}" {exit}' scripts/fast.sh; }
for f in check_now wa_fast_keep_row wa_fast_failed_root wa_fast_row_failure_line; do
  body="$(function_body "$f")"
  [ -n "$body" ] || fail "scripts/fast.sh has no $f(), so a failed row keeps nothing of its own"
  eval "$body"
done
ok

# Stubs: the row writes a log and a record into ITS home, then fails; the clock is fixed; the recorder appends.
fast_now_ms() { printf '1'; }
wa_environment_retry() { local nm=$1 log=$2; shift 2; "$@" > "$log" 2>&1; }
record_row() { printf '%s\t%s\n' "$1" "$3" >> "$SCRATCH/rows"; }
last_line_of() { tail -1 "$1" 2>/dev/null; }
first_error_of() { head -1 "$1" 2>/dev/null; }
WA_FAST_RETRY=""; WA_FAST_CHECKS=""; ran=0; fails=0; skipped=0; failed_rows=''
work="$SCRATCH/work"; mkdir -p "$work/homes" || exit 2
bin=/opt/fixture/wa; bin_sha=0123456789abcdef
WA_FAST_FAILED_DIR="$SCRATCH/failed"; WA_FAST_REAL_STATE="$SCRATCH/real"; mkdir -p "$WA_FAST_REAL_STATE/components"
export WA_FAST_FAILED_DIR
unset WASM_AGENT_HOME
failing_row() {
  mkdir -p "$WASM_AGENT_HOME/.wasm-agent/codemode-pending"
  printf '{"note":"stopped, not confirmed"}\n' > "$WASM_AGENT_HOME/.wasm-agent/codemode-pending/scope.json"
  mkdir -p "$SCRATCH/kept-by-row"; printf 'pty frames\n' > "$SCRATCH/kept-by-row/frames.txt"
  echo "esc-stops: scratch kept (ESC_KEEP): $SCRATCH/kept-by-row"
  echo "FAIL - bash: the node's own record says how the group ended"
  return 1
}
out="$(check_now esc-row failing_row 2>&1)"
sha12="$(git rev-parse HEAD | cut -c1-12)"
dir="$SCRATCH/failed/esc-row-$sha12-1"
[ -d "$dir" ] || fail "no evidence directory <row>-<sha12>-<n> was made: $(ls "$SCRATCH/failed" 2>&1)"
ok
case "$out" in *"(evidence: $dir)"*) ;; *) fail "the FAIL line does not name the evidence path: $out" ;; esac
ok
grep -q "the node's own record" "$dir/row.log" 2>/dev/null || fail "the row's log was not kept"
[ -f "$dir/home/.wasm-agent/codemode-pending/scope.json" ] || fail "the row's scratch home records were not kept"
[ -e "$dir/home/.wasm-agent/components" ] && fail "the components link was copied into the evidence (it is the operator's, not the row's)"
[ -f "$dir/kept-kept-by-row/frames.txt" ] || fail "the directory the row kept for diagnosis was not copied: $(ls "$dir")"
ok
grep -qx "bin_sha256	0123456789abcdef" "$dir/binary.tsv" && grep -qx "bin	/opt/fixture/wa" "$dir/binary.tsv" \
  || fail "the binary and its sha are not recorded: $(cat "$dir/binary.tsv" 2>&1)"
grep -q "^commit	$(git rev-parse HEAD)$" "$dir/binary.tsv" || fail "the commit is not recorded"
ok

# The second failure of the same row at the same commit is <n>=2, and the root is bounded (newest N).
check_now esc-row failing_row >/dev/null 2>&1
[ -d "$SCRATCH/failed/esc-row-$sha12-2" ] || fail "a second failure did not get its own <n>"
ok
WA_FAST_FAILED_KEEP=3
for i in 1 2 3 4; do sleep 0.01; check_now "scripts/test-row-$i.lua" failing_row >/dev/null 2>&1; done
count=$(ls -1d "$SCRATCH/failed"/*/ | wc -l)
[ "$count" = 3 ] || fail "the evidence root is not bounded to WA_FAST_FAILED_KEEP=3: $count kept"
[ -d "$SCRATCH/failed/test-row-4.lua-$sha12-1" ] || fail "the newest failure was pruned, or a Lua row's name was not made a slug: $(ls "$SCRATCH/failed")"
ok
# A green row keeps nothing.
WA_FAST_FAILED_KEEP=20; rm -rf "$SCRATCH/failed"
check_now green-row true >/dev/null 2>&1
[ ! -d "$SCRATCH/failed" ] || [ -z "$(ls -A "$SCRATCH/failed")" ] || fail "a green row left evidence"
ok
# A caller's own WASM_AGENT_HOME is never copied (golden path 12/12: 8 GB a failing row): named in home.txt only.
mkdir -p "$SCRATCH/operator/.wasm-agent/build"; printf 'big\n' > "$SCRATCH/operator/.wasm-agent/build/target.bin"
outside_row() { echo "FAIL - outside home"; return 1; }
WASM_AGENT_HOME="$SCRATCH/operator" check_now outside-row outside_row >/dev/null 2>&1
odir="$SCRATCH/failed/outside-row-$sha12-1"
[ -d "$odir" ] || fail "a row run with the caller's home kept no evidence at all"
[ ! -e "$odir/home/.wasm-agent/build/target.bin" ] || fail "the caller's own home was copied into the evidence"
grep -q "$SCRATCH/operator" "$odir/home.txt" 2>/dev/null || fail "the home that was not copied is not named"
ok
# The Lua rows' failure report keeps theirs too, and names it.
grep -q 'evidence=$(wa_fast_keep_row "$failed_row" "$log") && echo "fast:     evidence: $evidence"' scripts/fast.sh \
  || fail "a failed Lua row's report does not keep and name its evidence"
ok
echo "fast failed evidence ok ($n checks)"
