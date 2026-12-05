#!/usr/bin/env bash
# A STRAY LINE OF PROSE IS A RED ROW, NOT A WARNING (Fable 02/12 16:42Z).
#
#   bash scripts/test-fast-stray-command.sh
#
# MEASURED: two comment lines of scripts/ship-check.sh lost their "# " (02/12) and bash ran them as commands on every
# proof - "scripts/ship-check.sh: line 39: is: command not found". The check row still exited 0, so the proof printed
# the line and nothing went red; bash -n cannot see it (valid syntax) and the exit code hides it.
#
# WHAT THIS RUNS: wa_fast_stray_command_line() and check_now() READ OUT OF scripts/fast.sh - not a copy - with stubs for
# the runner, the clock, the row recorder and the environment helpers. Rows: a script of ours with a prose line goes
# RED and names file:line; a row that provokes a missing command inside a captured sub-shell is unaffected; and the
# helper ignores a /tmp path, a different message shape and a path that does not exist.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
# THIS ROW OWNS A DIRECTORY THE RUNNER GAVE IT, NEVER THE ROOT ITSELF (Fable 02/12 17:06Z, the same rule every row
# follows since three-flakies-at-the-source): WA_TEST_ROOT is ONE directory shared by every row of a run, so removing that
# root deletes the scratch of the rows running beside this one - which scripts/test-tmp-cleanliness.mjs forbids by name.
. "$ROOT/scripts/lib/scratch-home.sh"
WA_ROOT="${WA_TEST_ROOT:-$(wa_scratch_root fast-stray-command)}" || exit 2
SCRATCH="$(wa_test_workdir "$WA_ROOT" fast-stray-command)" || exit 2
mkdir -p "$SCRATCH/work" "$SCRATCH/home/.wasm-agent" || exit 2
cleanup() { local s=$?; set +e; rm -rf "$SCRATCH"; exit $s; }
trap cleanup EXIT
wa_scratch_home_guard "$SCRATCH/home" || exit 2
# THE NESTED check_now() CALLS BELOW ARE THIS ROW'S TOO (scripts/fast.sh: row_rows="${WA_TEST_ROOT:-$work/rows}/$name"):
# without this they would make one directory per case directly in the runner's SHARED root, which belongs to the run and
# not to this row. Pointed at this row's own scratch, the cleanup above removes them.
export WA_TEST_ROOT="$SCRATCH/row-roots"
mkdir -p "$WA_TEST_ROOT" || exit 2
fail() { echo "FAIL test-fast-stray-command: $*" >&2; exit 1; }

function_body() { # <name> -> the shipped function
  awk -v want="$1() {" 'index($0, want) == 1 {inside=1} inside{print} inside && $0 == "}" {exit}' scripts/fast.sh
}

helper_body="$(function_body wa_fast_stray_command_line)"
[ -n "$helper_body" ] || fail 'scripts/fast.sh has no wa_fast_stray_command_line(): a stray command line is not guarded'
case "$helper_body" in
  *'command not found$'*) ;;
  *) fail 'the guard pattern is not anchored on "command not found$": the pattern is not to be widened' ;;
esac
eval "$helper_body"

check_body="$(function_body check_now)"
[ -n "$check_body" ] || fail 'scripts/fast.sh has no check_now(), so this test proves nothing'
case "$check_body" in
  *wa_fast_stray_command_line*) ;;
  *) fail 'the shipped check_now() does not call the stray-command guard: a check that ran a command it does not have is still green' ;;
esac
eval "$check_body"

# The stubs: the runner writes the row's log, the clock is fixed, the recorder appends its row.
fast_now_ms() { printf '1'; }
wa_environment_retry() { local n=$1 log=$2; shift 2; "$@" > "$log" 2>&1; }
record_row() { printf '%s\t%s\t%s\n' "$1" "$2" "$7" >> "$SCRATCH/rows"; }
last_line_of() { tail -1 "$1" 2>/dev/null; }
first_error_of() { head -1 "$1" 2>/dev/null; }
wa_row_unset_flags() { :; }
wa_fast_keep_row() { return 1; }
wa_fast_row_failure_line() { head -1 "$1" 2>/dev/null; }
WA_FAST_RETRY=""
work="$SCRATCH/work"
unset WA_FAST_CHECKS WA_FAST_CHECK_SELECTION WASM_AGENT_HOME

checks=0
ok() { checks=$((checks + 1)); echo "ok - $1"; }

run_case() { # <name> <expected status> <command...>
  local name=$1 want=$2; shift 2
  : > "$SCRATCH/rows"
  ran=0; fails=0; envfails=0; skipped=0; failed_rows=''
  check_now "$name" "$@" > "$SCRATCH/out" 2>&1 || true
  got="$(cut -f1 "$SCRATCH/rows" | head -1)"
  [ "$got" = "$want" ] || fail "$name: recorded '$got', expected '$want' ($(cat "$SCRATCH/out"))"
}

# 1. A LINE OF PROSE IN A SCRIPT OF OURS: bash reports "<file>: line N: is: command not found" and the script still
# exits 0 - the defect measured on scripts/ship-check.sh lines 39-40. The row must be RED and name file:line.
mkdir -p "$SCRATCH/ours/scripts"
{
  printf 'STRAY=true\n'
  printf 'is not the same failure, so it is not already red on main.\n'
  printf 'exit 0\n'
} > "$SCRATCH/ours/scripts/stray.sh"
chmod +x "$SCRATCH/ours/scripts/stray.sh"
ROOT_SAVED="$ROOT"; ROOT="$SCRATCH/ours"
run_case stray-prose fail bash "$SCRATCH/ours/scripts/stray.sh"
ROOT="$ROOT_SAVED"
ok 'a check whose script has a stray prose line goes red'
grep -q 'stray-prose (exit 0, a stray command)' "$SCRATCH/out" || fail "the runner did not print the FAIL line: $(cat "$SCRATCH/out")"
grep -q 'scripts/stray.sh:[0-9]' "$SCRATCH/out" || fail "the FAIL line does not name file:line: $(cat "$SCRATCH/out")"
ok '...and it names the file and the line'
case "$(cut -f3 "$SCRATCH/rows" | head -1)" in
  scripts/stray.sh:*) ;;
  *) fail "the recorded first error does not name file:line: $(cat "$SCRATCH/rows")" ;;
esac
ok '...and the recorded row carries it too'

# 2. A TEST THAT DELIBERATELY PROVOKES A MISSING COMMAND inside a captured sub-shell: its output is on its own
# stream, never the row's, so the row is green.
run_case captured-missing-command pass bash -c 'out=$(definitely-not-a-command-here 2>&1); printf "ok - captured (%s)\n" "$(printf "%s" "$out" | cut -c1-24)"'
ok 'a missing command provoked inside a captured sub-shell is unaffected'
case "$(cat "$SCRATCH/out")" in *'command not found'*) fail "the row's own output carried the message: $(cat "$SCRATCH/out")" ;; esac
ok '...and the row printed none of that text itself'

# 3. THE PATTERN, NOT WEAKENED: ours is named, a /tmp path is not, a different shape is not, and a path that does not
# exist is not ours either.
printf '%s\n' "$ROOT/scripts/ship-check.sh: line 39: is: command not found" > "$SCRATCH/log-ours"
[ "$(wa_fast_stray_command_line "$SCRATCH/log-ours" "$ROOT")" = 'scripts/ship-check.sh:39' ] \
  || fail "the guard did not name ours: $(wa_fast_stray_command_line "$SCRATCH/log-ours" "$ROOT")"
ok 'a command-not-found line from our own scripts/ is named file:line'
printf '%s\n' "/tmp/row-scratch/x.sh: line 4: nope: command not found" > "$SCRATCH/log-tmp"
[ -z "$(wa_fast_stray_command_line "$SCRATCH/log-tmp" "$ROOT")" ] || fail 'a /tmp path was treated as ours'
ok 'a stray line from a row scratch path is not ours'
printf '%s\n' "$ROOT/scripts/x.sh: line 4: nope: not found" > "$SCRATCH/log-shape"
[ -z "$(wa_fast_stray_command_line "$SCRATCH/log-shape" "$ROOT")" ] || fail 'a line that is not the anchored shape matched'
printf '%s\n' "$ROOT/scripts/x.sh: line 4: nope: command not found." >> "$SCRATCH/log-shape"
[ -z "$(wa_fast_stray_command_line "$SCRATCH/log-shape" "$ROOT")" ] || fail 'a trailing period matched: the pattern was widened'
ok 'the pattern stays anchored (no trailing text, no other message)'
printf '%s\n' "$ROOT/scripts/no-such-file-here.sh: line 4: nope: command not found" > "$SCRATCH/log-missing"
[ -z "$(wa_fast_stray_command_line "$SCRATCH/log-missing" "$ROOT")" ] || fail 'a path that does not exist was treated as ours'
ok 'a file that is not there is not ours'

echo "test-fast-stray-command: ok ($checks checks)"
