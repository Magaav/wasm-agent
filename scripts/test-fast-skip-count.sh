#!/usr/bin/env bash
# A green row that printed SKIP is a SKIP, not a pass (item 10 of the node-ops round).
#
#   bash scripts/test-fast-skip-count.sh
#
# MEASURED 19/11: 52 test files print "SKIP <test>: <reason>" and exit 0 - a component this machine
# cannot build, a fixture that is not installed. scripts/fast.sh collected those lines into the skips
# table and then recorded the row as `pass`, so "fast path ok (N checks, 0 skipped)" was true of the
# count and false of the run.
#
# WHAT THIS RUNS: the check() function READ OUT OF scripts/fast.sh - not a copy of it - with stubs for
# the four things it calls (a runner, the clock, the row recorder and the counters). A copy would pass
# here while the shipped function drifted; this test fails if the shipped function changes behaviour.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
# THIS ROW OWNS A DIRECTORY THE RUNNER GAVE IT, NEVER THE ROOT ITSELF (measured 02/12, mission
# three-flakies-at-the-source). WA_TEST_ROOT is ONE directory shared by every row of a run
# (scripts/fast.sh: mkdir -p "$work/rows"; export WA_TEST_ROOT="$work/rows"), so the rm -rf of that root
# that this row used to do deleted the scratch of every row running beside it: a probe's node answered
# "lua/core/memory.lua:440: disk I/O error", a stub was gone between cp and node, and mkdtemp answered
# ENOENT on the root itself. wa_test_workdir makes THIS row's own directory under that root, and nothing
# outside it is ever removed.
. "$ROOT/scripts/lib/scratch-home.sh"
WA_ROOT="${WA_TEST_ROOT:-$(wa_scratch_root fast-skip-count)}" || exit 2
SCRATCH="$(wa_test_workdir "$WA_ROOT" fast-skip-count)" || exit 2
mkdir -p "$SCRATCH/home/.wasm-agent" "$SCRATCH/work/logs" || exit 2
cleanup() { local s=$?; set +e; rm -rf "$SCRATCH"; exit $s; }
trap cleanup EXIT
wa_scratch_home_guard "$SCRATCH/home" || exit 2
fail() { echo "FAIL test-fast-skip-count: $*" >&2; exit 1; }

# The function, from the shipped file: from 'check_now() {' to the first line that is '}' at column 0.
# 4523d264b ("fast: the check rows run in a pool") made check() the pool wrapper and moved the row itself - and its
# SKIP branch - into check_now(); this read check() and failed "does not look for a SKIP line" ever since.
check_body="$(awk '/^check_now\(\) \{/{inside=1} inside{print} inside&&/^}$/{exit}' scripts/fast.sh)"
[ -n "$check_body" ] || fail 'scripts/fast.sh has no check() function, so this test proves nothing'
case "$check_body" in *"SKIP"*) ;; *) fail 'the shipped check() does not look for a SKIP line: a green skip is counted as a pass' ;; esac

# The stubs: the runner is whatever the case needs, the clock is fixed, the recorder appends its row.
fast_now_ms() { printf '1'; }
# The real one runs the command and keeps its output in the log the caller names (scripts/fast.sh
# wa_environment_retry): the stub must do the same, or check() reads a file that was never written
# and every case looks like a silent pass - measured here before the stub was fixed.
wa_environment_retry() { local n=$1 log=$2; shift 2; "$@" > "$log" 2>&1; }
record_row() { printf '%s\t%s\n' "$1" "$7" >> "$SCRATCH/rows"; }
# The failure path also calls these three, and this test runs under set -u: an unset variable would end
# the script instead of failing a case (measured: the first failing case exited 1 with no message).
last_line_of() { tail -1 "$1" 2>/dev/null; }
first_error_of() { head -1 "$1" 2>/dev/null; }
WA_FAST_RETRY=""
work="$SCRATCH/work"
WORK="$SCRATCH/work"
# The stray-command guard check_now calls since 02/12 (Fable 16:42Z): without it every case here would print
# "wa_fast_stray_command_line: command not found" and the guard would stay inert - the same class of defect this
# very guard exists for.
stray_body="$(awk '/^wa_fast_stray_command_line\(\) \{/{inside=1} inside{print} inside&&/^}$/{exit}' scripts/fast.sh)"
[ -n "$stray_body" ] && eval "$stray_body"
type wa_fast_stray_command_line >/dev/null 2>&1 || wa_fast_stray_command_line() { :; }
eval "$check_body"
# How fast.sh calls it with one job (check(): check_jobs <= 1 -> check_now), and the evidence keeper a failing row
# calls (scripts/test-fast-failed-evidence.sh proves that one): no evidence root here.
check() { check_now "$@"; }
# Run inside fast.sh, the runner's own row filter (WA_FAST_CHECKS: the checks a ship's diff reaches) is in this
# environment, and check_now returned 0 for every case here because none is on that list - measured on #217:
# "says-skip: recorded '', expected 'skip'", red in fast and green by hand.
# WA_FAST_CHECK_SELECTION is its sibling since 02/12 (the checks that are rows, scripts/lib/fast-rows.sh): a
# selected name here would make every case return early for the same reason, so it goes with it.
unset WA_FAST_CHECKS WA_FAST_CHECK_SELECTION
declare -F wa_fast_keep_row >/dev/null || wa_fast_keep_row() { return 1; }

# THE EVIDENCE A FAILING ROW LEAVES BEHIND (23/11). Two /undo pty rows failed in every fast.sh run and
# passed when run by hand; the run reported "ok - /help lists /undo ... 16 ok, 1 failed" - the failing
# assertion was three lines above the tail it kept, and the directory the row kept "for diagnosis" was
# deleted with the run's scratch. So the shipped check() must print the row's OWN failure line and name
# its log, and the shipped keeper must copy a `check-<name>.log` row (a pty row's log is not under logs/)
# together with the directory that row kept. Both are read out of scripts/fast.sh, as check() itself is.
function_body() { # <name> -> the shipped function, or nothing
  # A prefix, not the whole line: a shipped function may carry a comment after its brace
  # (`wa_fast_rows_logged() { # every log a row wrote`), and an exact match found nothing.
  awk -v want="$1() {" 'index($0, want) == 1 {inside=1} inside{print} inside && $0 == "}" {exit}' scripts/fast.sh
}
failure_line_body="$(function_body wa_fast_row_failure_line)"
# A base with no such helper gets a no-op: the case below then fails on WHAT WAS PRINTED, which is the
# behaviour this test is about, instead of dying on a missing function before it asserts anything.
[ -n "$failure_line_body" ] || failure_line_body='wa_fast_row_failure_line() { :; }'
eval "$failure_line_body"
# The keepers, or - on a base that has none of them - the shape it DID have, so the case below fails on
# what was kept rather than on a missing function (a missing symbol is evidence of nothing).
# wa_fast_row_failure_lines: the keeper writes EVERY failing line into failures.txt with it since 22ff92f85
# (refusals-that-help (g)); without it here, failures.txt held only each log's last line.
for keeper in wa_fast_evidence_dir wa_fast_row_logs wa_fast_keep_failed_logs wa_fast_row_failure_lines; do
  body="$(function_body "$keeper")"
  [ -n "$body" ] && eval "$body"
done
# The base's own shape: no evidence-dir helper, and only `logs/*.log` collected.
type wa_fast_evidence_dir >/dev/null 2>&1 || eval 'wa_fast_evidence_dir() { printf "%s" "${WA_FAST_KEEP_LOGS:-}"; }'
type wa_fast_row_logs >/dev/null 2>&1 || eval 'wa_fast_row_logs() { :; }'

run_case() { # <name> <expected status> <expected skipped delta> <command...>
  local name=$1 want=$2 want_skip=$3; shift 3
  : > "$SCRATCH/rows"
  ran=0; fails=0; envfails=0; skipped=0; failed_rows=''
  check "$name" "$@" > "$SCRATCH/out" 2>&1 || true
  local got got_skip
  got="$(cut -f1 "$SCRATCH/rows" | head -1)"
  got_skip="$skipped"
  [ "$got" = "$want" ] || fail "$name: recorded '$got', expected '$want' ($(cat "$SCRATCH/out"))"
  [ "$got_skip" = "$want_skip" ] || fail "$name: counted $got_skip skips, expected $want_skip ($(cat "$SCRATCH/out"))"
}

# A row that says it skipped, and exits 0: the status is skip, the count moves, and the reason travels.
run_case says-skip skip 1 bash -c 'echo "SKIP says-skip: no component here"; exit 0'
case "$(cat "$SCRATCH/rows")" in *'no component here'*) ;; *) fail 'the skip reason did not reach the recorded row' ;; esac
# A row that passed silently is still a pass, and no skip is counted.
run_case clean-pass pass 0 bash -c 'echo "all good"; exit 0'
# A row that failed is a failure, and its SKIP line does not launder it into a skip.
run_case failed fail 0 bash -c 'echo "SKIP failed: pretending"; exit 1'
# The line the runner prints says SKIPPED, so a reader of the run is not told 'ok'.
run_case says-skip skip 1 bash -c 'echo "SKIP says-skip: no component here"; exit 0'
case "$(cat "$SCRATCH/out")" in *"SKIPPED"*) ;; *) fail "the runner printed no SKIPPED line: $(cat "$SCRATCH/out")" ;; esac

# THE FAILING LINE IS THE ROW'S OWN, NOT THE TAIL (23/11). A row whose failing assertion is followed by
# three more lines: on the base the runner reported only those three (all green) and the summary, which is
# exactly how "16 ok, 1 failed" arrived with nothing saying what failed.
run_case three-lines-kept fail 0 bash -c 'printf "ok - one\nFAIL - it names the version the file now holds\nok - two\nok - three\nundo pty: 16 ok, 1 failed\n"; exit 1'
grep -q 'FAIL - it names the version the file now holds' "$SCRATCH/out" || fail "the runner did not print the failing line: $(cat "$SCRATCH/out")"
grep -q 'check-three-lines-kept.log' "$SCRATCH/out" || fail "the runner did not name the row's whole log: $(cat "$SCRATCH/out")"

# THE EVIDENCE OUTLIVES THE RUN: a check row's log (a pty row writes `check-<name>.log`, which the keeper
# used to skip), a Lua row's log, and the directory a row kept "for diagnosis" inside the scratch.
# Only this case's two logs exist, so the counts below are the keeper's own: the earlier cases left one
# `check-<name>.log` each in the same scratch.
rm -f "$work"/check-*.log
mkdir -p "$work/tmp/wa-undo-pty-KEEP/data"
printf 'alpha\nbeta\n' > "$work/tmp/wa-undo-pty-KEEP/data/demo.txt"
printf 'ok - one\nFAIL - it names the version\nok - two\nok - three\nscratch kept for diagnosis: %s/tmp/wa-undo-pty-KEEP\nundo pty: 16 ok, 1 failed\n' "$work" > "$work/check-undo-pty.log"
printf 'lua error: boom\n' > "$work/logs/test-some-row.lua.log"
printf 'all good\n' > "$work/logs/test-not-failed.lua.log"
fails=1
failed_rows='undo-pty scripts/test-some-row.lua'
WA_FAST_KEEP_LOGS="$SCRATCH/evidence" wa_fast_keep_failed_logs > "$SCRATCH/keep.out" 2>&1
[ -f "$SCRATCH/evidence/check-undo-pty.log" ] || fail "a pty row's log (check-<name>.log) was not kept: $(cat "$SCRATCH/keep.out")"
[ -f "$SCRATCH/evidence/test-some-row.lua.log" ] || fail "a Lua row's log was not kept: $(cat "$SCRATCH/keep.out")"
[ -f "$SCRATCH/evidence/wa-undo-pty-KEEP/data/demo.txt" ] || fail "the directory the row kept for diagnosis was not kept: $(cat "$SCRATCH/keep.out")"
grep -q 'FAIL - it names the version' "$SCRATCH/evidence/failures.txt" 2>/dev/null || fail "failures.txt does not name the failing line: $(cat "$SCRATCH/evidence/failures.txt" 2>/dev/null)"
grep -q 'kept 2 failed row log(s) and 1 scratch dir(s)' "$SCRATCH/keep.out" || fail "the keeper did not say what it kept: $(cat "$SCRATCH/keep.out")"
[ -f "$SCRATCH/evidence/test-not-failed.lua.log" ] && fail 'a row that passed had its log kept: a green row is not evidence'


# A FAILED LUA ROW THAT NOTHING NAMED (mission speed-board-landing-kinds, 23/11). The list the keeper is
# handed is built by check(), the SHELL row recorder, so a Lua row that failed never reached it - and
# main-health could report only the verdict line ("speed-board: 5 FAIL of 30") and nothing about the
# five, because the row log it would have read was deleted with the scratch. The runner own table
# ($work/lua.tsv) names the script, so the keeper reads it too; a row that passed is still not evidence.
rm -rf "$SCRATCH/evidence2"; rm -f "$work"/check-*.log "$work"/logs/test-not-failed.lua.log
printf 'ok - one\t\nFAIL speed-board: 5 of 30 checks failed\t\n' > "$work/logs/test-lua-only.lua.log"
printf 'all good\t\n' > "$work/logs/test-lua-passed.lua.log"
printf "0\t10\tscripts/test-lua-passed.lua\tok\tok\t\n1\t20\tscripts/test-lua-only.lua\tspeed-board: 5 FAIL of 30\tok\t\n" > "$work/lua.tsv"
fails=1; failed_rows=''
WA_FAST_KEEP_LOGS="$SCRATCH/evidence2" wa_fast_keep_failed_logs > "$SCRATCH/keep2.out" 2>&1
[ -f "$SCRATCH/evidence2/test-lua-only.lua.log" ] || fail "a failed Lua row that nothing named had its log dropped: $(cat "$SCRATCH/keep2.out")"
[ -f "$SCRATCH/evidence2/test-lua-passed.lua.log" ] && fail 'a Lua row that passed had its log kept: a green row is not evidence'
grep -q 'FAIL speed-board: 5 of 30 checks failed' "$SCRATCH/evidence2/failures.txt" 2>/dev/null || fail "failures.txt does not carry the Lua row own FAIL line: $(cat "$SCRATCH/evidence2/failures.txt" 2>/dev/null)"
rm -f "$work/lua.tsv"
echo 'test-fast-skip-count: ok (a green row that printed SKIP is recorded skip and counted, a silent green row is still a pass, a failure stays a failure, the runner prints the line that failed with the log it came from, and the logs and kept directories of failed rows survive the run)'
