#!/usr/bin/env bash
# scripts/main-health.sh, judged on a fixture repository whose fast path is a script this row decides.
#
# WHY A ROW FOR THIS. "Main is green" became a recorded fact on 21/11 because it was not one: main was red from
# bfad4f8f for six landings and nothing said so, and the next innocent mission paid for it twice. The record is
# only worth having if it is honest, so this row proves the three answers it must give:
#
#   * GREEN: the suite's own result file says ok -> {ok:true}, exit 0, the worktree removed afterwards;
#   * RED: a failed row -> {ok:false} naming that row and its first line, exit 1;
#   * REFUSED: no result file at all -> exit 2 and a JSON that says ok:false WITH a named why, because a run
#     that judged nothing must never be written down as green (unknown is not yes).
#
# What is real: the script, the git worktree of main's tip it builds, the suite lock, the JSON it writes.
# What is scripted: the fast path (a fixture `scripts/fast.sh` that writes the result file this row decides -
# no test may run the whole suite to test the recorder).
#
#   bash scripts/test-main-health.sh
# ONE OWNER for "run git where this row means, not where the caller redirects git" (27/11): a suite started from a git
# hook exports GIT_DIR/GIT_INDEX_FILE/GIT_WORK_TREE, and a bare `git init`/`git config` then writes into the shared
# repository instead of this row’s fixture. scripts/lib/git-env.sh is the one place that clears them.
. "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/git-env.sh"
git() { wa_git "$@"; }
set -uo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
script=$root/scripts/main-health.sh
# On a tree that does not have the script there is nothing to judge, and that is a SKIP the row names - not a
# pass and not a failure (scripts/test-discriminates.sh reads it that way): measured, an exit 2 here was
# `unclassified` and blocked the landing's discrimination check.
[ -f "$script" ] || { echo "SKIP test-main-health: this tree has no scripts/main-health.sh (nothing to judge)"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "SKIP test-main-health: git is not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP test-main-health: jq is not on PATH"; exit 0; }

# ITS OWN HOME, and it refuses the operator's (rule 2).
work=$(TMPDIR=/tmp mktemp -d) || { echo "SKIP test-main-health: mktemp failed"; exit 0; }
trap 'rm -rf "$work"' EXIT
export HOME=$work/user WASM_AGENT_HOME=$work/node TMPDIR=$work/tmp
# The one build dir the fixture's fast path writes this tree's binary into (scripts/lib/fast-binary.sh
# resolves $CARGO_TARGET_DIR first), and the file the stub board records its arguments in.
export CARGO_TARGET_DIR=$work/target MAIN_HEALTH_TEST_ARGS=$work/speed-args
# AND THE VARIABLES THAT DECIDE WHICH BINARY, cleared rather than inherited. MEASURED in this mission's own
# full-suite run: `scripts/fast.sh:489` exports WA_BIN for every row ("so a row's node is THIS tree"), the
# fixture main-health inherited it, treated it as the caller's explicit choice, and - correctly - refused it
# as a binary stamped with the SUITE's commit rather than the fixture's, so the board was handed nothing and
# this row failed inside the suite while passing alone. The switches that could make it accept a stale tree
# binary are cleared for the same reason.
unset WA_BIN WA_FAST_ALLOW_STALE_BINARY WA_FAST_SKIP_BUILD WA_HEALTH_SPEED_MODE
mkdir -p "$HOME" "$WASM_AGENT_HOME" "$TMPDIR" "$work/missions"
# THE FIXTURE'S OWN MISSIONS ROOT AND SUITE LOCK, pinned rather than inherited. MEASURED 23/11, in this
# mission's own end-to-end run: with WA_SUITE_LOCK exported by the caller, the fixture main-health this row
# starts waited for the lock its OWN PARENT suite holds (the fast path runs this row under that lock), and
# the row hung until it was killed. A row that can deadlock its own suite is not a test; these two lines
# make it independent of whatever the caller exported.
export WA_MISSIONS_ROOT=$work/missions WA_SUITE_LOCK=$work/missions/.suite.lock
operator_home=${OPERATOR_NODE_HOME:-/home/$(id -un)/.wasm-agent}
case "$work" in
  "$operator_home"|"$operator_home"/*) echo "test-main-health: refused(real_node_home): $work is the operator's node home" >&2; exit 2 ;;
esac

checks=0
ok() { checks=$((checks + 1)); }
fail() { echo "test-main-health FAILED: $*" >&2; exit 1; }
git_c() { git -c user.email=test@example.invalid -c user.name=Test -c commit.gpgsign=false "$@"; }
# The argument that follows $1 in the board's recorded argv (empty when it is not there).
arg_after() { awk -v k="$1" 'p == k { print; exit } { p = $0 }' "$2"; }

repo=$work/repo
mkdir -p "$repo/scripts"
cd "$repo" || fail "cannot enter the fixture repository"
git_c init -q -b main . || fail "git init"
# The fixture fast path: it writes the result file scripts/fast.sh writes, with the verdict this row chooses in
# $MAIN_HEALTH_FIXTURE_VERDICT, and it proves it is running on a checkout of MAIN (the whole point).
cat > scripts/fast.sh <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
test "$(git rev-parse HEAD)" = "$(git rev-parse main)" || { echo "fixture: not on main's tip" >&2; exit 3; }
# THE BINARY THE FAST PATH BUILDS is what main-health now hands the speed board: a node whose identity
# probe carries this worktree's HEAD, at the one path scripts/lib/fast-binary.sh resolves.
if [ "${MAIN_HEALTH_TEST_BUILD_BIN:-1}" = 1 ]; then
  mkdir -p "$CARGO_TARGET_DIR/release"
  {
    echo '#!/bin/sh'
    # jq writes the identity JSON so the quotes survive: written by hand in a double-quoted echo they are
    # shell quoting and the probe reads {build_source_commit:...}, which it cannot parse (measured).
    echo "printf '%s\n' '$(jq -cn --arg sha "$(git rev-parse HEAD)" '{build_source_commit:$sha,binary_sha256:"deadbeef"}')'"
    echo 'echo "quickjs=1"'
  } > "$CARGO_TARGET_DIR/release/wa"
  chmod +x "$CARGO_TARGET_DIR/release/wa"
fi
# THE ENVIRONMENT RECORD: the real fast path names the binary it ran, the commit it was built from and its
# sha256 (scripts/fast.sh:420 writes env.tsv, scripts/fast-result.mjs puts it in the result). main-health
# now takes ITS binary from there, so the fixture has to write the same three fields or this row would
# test a shape the runner never produces.
env_bin=${MAIN_HEALTH_TEST_ENV_BIN:-$CARGO_TARGET_DIR/release/wa}
env_commit=$(git rev-parse --short HEAD)
# The sha256 the record claims can be PINNED (MAIN_HEALTH_TEST_ENV_SHA): case 10 edits the file after
# the record was written, and a record that re-hashes the file at every run could never say that.
env_sha=${MAIN_HEALTH_TEST_ENV_SHA:-$(sha256sum "$env_bin" 2>/dev/null | cut -d" " -f1)}
case "${MAIN_HEALTH_FIXTURE_VERDICT:-green}" in
  green) jq -n --arg bin "$env_bin" --arg commit "$env_commit" --arg sha "$env_sha" '{schema:1, env:{bin:$bin, commit:$commit, bin_sha256:$sha}, summary:{checks:3, passed:3, failed:0, skipped:0, ok:true, exit_code:0}, checks:[{name:"alpha",status:"pass",first_error:""}]}' > "$WA_FAST_RESULT" ;;
  red)   jq -n --arg bin "$env_bin" --arg commit "$env_commit" --arg sha "$env_sha" '{schema:1, env:{bin:$bin, commit:$commit, bin_sha256:$sha}, summary:{checks:3, passed:2, failed:1, skipped:0, ok:false, exit_code:1}, checks:[{name:"alpha",status:"pass",first_error:""},{name:"test-beta",status:"fail",first_error:"beta is stale"}]}' > "$WA_FAST_RESULT"; exit 1 ;;
  none)  exit 1 ;;
esac
exit 0
STUB
chmod +x scripts/fast.sh
# THE SPEED BLOCK'S TWO DEPENDENCIES. The resolver is the REAL scripts/lib/fast-binary.sh (copied, like
# scripts/test-fast-binary.mjs does): the question this row asks is which binary main-health hands the
# board, and answering it with a rewrite of the resolver would answer a different question. The board is a
# stub because the numbers are not this row's subject - it records the arguments it was handed.
mkdir -p scripts/lib
cp "$root/scripts/lib/fast-binary.sh" scripts/lib/fast-binary.sh
cat > scripts/speed-board.sh <<'BOARD'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${MAIN_HEALTH_TEST_ARGS:-/dev/null}"
echo "speed-board: fixture-board (this row asks what it was handed, not what it measures)"
BOARD
chmod +x scripts/speed-board.sh
printf 'base\n' > a.txt
git_c add -A >/dev/null && git_c commit -q -m base || fail "the base commit"
main_sha=$(git_c rev-parse main)

# `json`, not `out`: `out=$(run ...)` captures the script's own words, and a variable named for both made this
# row read its own stdout as if it were the file (measured while writing it).
json=$work/missions/main-health.json
run() { MAIN_HEALTH_FIXTURE_VERDICT=$1 bash "$script" --repo "$repo" --out "$json"; }

# ---- 1. green: the verdict is recorded, and it names the sha it judged -------------------------------
out=$(run green); rc=$?
[ "$rc" = 0 ] || fail "a green run exited $rc: $out"
ok
[ -f "$json" ] || fail "no main-health.json was written"
ok
eq_sha=$(jq -r '.sha' "$json")
[ "$eq_sha" = "$main_sha" ] || fail "the record names $eq_sha, not main's tip $main_sha"
ok
[ "$(jq -r '.ok' "$json")" = true ] || fail "a green run is not recorded ok: $(cat "$json")"
ok
[ "$(jq -r '.counts.checks' "$json")" = 3 ] || fail "the record lost the run's own counts: $(cat "$json")"
ok
[ "$(jq -r '.seconds >= 0' "$json")" = true ] || fail "the record lost the seconds"
ok
# ONE TREE, ALWAYS THE SAME ONE (moved by "main-health: one stable worktree", 30/11 - a new path per run was a
# cold build per run). The 13/11 lesson still holds as "trees never pile up": exactly one main-health tree, at
# <root>/tree, and every later run in this file must leave it at one (checked again at the end).
[ "$(git -C "$repo" worktree list | grep -c "main-health") " = "1 " ] && git -C "$repo" worktree list | grep -q "main-health/tree " \
  || fail "the health run must keep exactly one worktree, at main-health/tree: $(git -C "$repo" worktree list)"
ok

# ---- 2. red: the row is named, with its first line, and the exit is non-zero ------------------------
out=$(run red); rc=$?
[ "$rc" = 1 ] || fail "a red run exited $rc, not 1: $out"
ok
[ "$(jq -r '.ok' "$json")" = false ] || fail "a red run is recorded green: $(cat "$json")"
ok
[ "$(jq -r '.failed[0].row' "$json")" = test-beta ] || fail "the red row is not named: $(cat "$json")"
ok
[ "$(jq -r '.failed[0].first_lines[0]' "$json")" = 'beta is stale' ] || fail "the row's first line is not kept: $(cat "$json")"
ok

# ---- 3. refused: no result file is NOT green --------------------------------------------------------
out=$(run none); rc=$?
[ "$rc" = 2 ] || fail "a run that wrote no result file exited $rc, not 2: $out"
ok
[ "$(jq -r '.ok' "$json")" = false ] || fail "a run that judged nothing is recorded green: $(cat "$json")"
ok
# THE RECORD NAMES WHY, IN THE ONE FORMAT THE GUARD AND THE STATUS LINE READ (mission
# health-verdict-has-one-owner, 02/12): verdict + reason, not a `why` nobody else writes.
[ "$(jq -r '.verdict' "$json")" = 'not judged' ] || fail "a run that judged nothing is not recorded as not judged: $(cat "$json")"
ok
[ "$(jq -r '.not_judged_because' "$json")" = no_result ] || fail "the refusal is not named: $(cat "$json")"
ok
jq -r '.reason' "$json" | grep -q 'no result file' || fail "the refusal says no result file: $(cat "$json")"
ok

# ---- 4. refused by name when it cannot even start ---------------------------------------------------
out=$(bash "$script" --repo "$work/nowhere" --out "$json" 2>&1); rc=$?
[ "$rc" = 2 ] || fail "a missing repository was not refused (exit $rc): $out"
ok
grep -qF 'refused(no_repo)' <<< "$out" || fail "the refusal does not name the cause: $out"
ok

# ---- 5. it is the caller's file, not a second opinion: it is never written when the run cannot be read -
before=$(jq -r '.sha' "$json")
out=$(bash "$script" --repo "$repo" --out "$work/never/x.json" --keep 2>&1 || true)
[ "$(jq -r '.sha' "$json" 2>/dev/null || echo bad)" = "$before" ] && ok

# ---- 6. the wiring: the driver runs it after a landing, at low priority, and --keep keeps the tree -----
# Read from the two scripts rather than from a run: this is the property that makes "main is green" true after
# every landing instead of only when someone remembers to measure.
grep -q 'main-health.sh' "$root/scripts/drive.sh" || fail "the driver does not start main-health after a landing"
ok
grep -q 'nice -n' "$root/scripts/main-health.sh" || fail "main-health does not run at a low priority"
ok
grep -q 'flock -o' "$root/scripts/main-health.sh" || fail "main-health does not take the suite lock (it would compete with a landing)"
ok

# ---- 7. THE SPEED BOARD IS HANDED A BINARY (23/11) ------------------------------------------------
# The measured failure: main-health handed the board nothing unless ~/.local/bin/installed.txt named this
# exact commit, so nearly every commit on main got four rows of 'unavailable: no binary to measure' and a
# board with no numbers read as fine. The binary it now hands is the one the fast run just built for this
# tree - and only one whose stamp is this commit.
: > "$MAIN_HEALTH_TEST_ARGS"
# `2>&1` INSIDE the substitution: the line that names the binary goes to main-health's stderr, and a
# command substitution captures stdout only (measured: the grep below read a variable without it).
out=$(run green 2>&1); rc=$?
[ "$rc" = 0 ] || fail "the green run with a board exited $rc: $out"
ok
tree_bin=$CARGO_TARGET_DIR/release/wa
[ -x "$tree_bin" ] || fail "the fixture fast path did not write this tree's binary at $tree_bin"
ok
[ "$(arg_after --bin "$MAIN_HEALTH_TEST_ARGS")" = "$tree_bin" ] || fail "--bin does not name the binary the fast run built: $(tr '\n' ' ' < "$MAIN_HEALTH_TEST_ARGS")"
ok
[ "$(arg_after --sha "$MAIN_HEALTH_TEST_ARGS")" = "$main_sha" ] || fail "--sha does not name main's tip: $(tr '\n' ' ' < "$MAIN_HEALTH_TEST_ARGS")"
ok
grep -qF "main-health: speed binary $tree_bin" <<< "$out" || fail "main-health does not name the binary it measured: $out"
ok

# ---- 8. NO BINARY OF THIS COMMIT: the board is handed none, and speed-stats makes that a RED row -------
# A --bin belonging to another commit would be a number about another commit; the honest answer is no
# number at all, which the board now reports as RED with the reason.
rm -f "$tree_bin"
: > "$MAIN_HEALTH_TEST_ARGS"
out=$(MAIN_HEALTH_TEST_BUILD_BIN=0 MAIN_HEALTH_FIXTURE_VERDICT=green bash "$script" --repo "$repo" --out "$json" 2>&1); rc=$?
[ "$rc" = 0 ] || fail "a run that found no binary of this commit exited $rc: $out"
ok
if grep -qxF -- '--bin' "$MAIN_HEALTH_TEST_ARGS"; then
  fail "the board was handed a --bin with no binary of this commit: $(tr '\n' ' ' < "$MAIN_HEALTH_TEST_ARGS")"
fi
ok
grep -qF 'main-health: speed binary (none:' <<< "$out" || fail "main-health does not say it had no binary: $out"
ok

# ---- 9. THE INSTALLED NODE, WHEN IT IS THIS COMMIT: the old rule, still the fallback -----------------
mkdir -p "$HOME/.local/bin"
printf 'commit=%s\n' "${main_sha:0:8}" > "$HOME/.local/bin/installed.txt"
install_stub=$HOME/.local/bin/wa
{
  echo '#!/bin/sh'
  # A scripted refusal of the identity probe stands for a machine that could not answer it (the
  # shape 4b314af5 failed in), so the fast path own record is the only way to the binary.
  echo 'if [ -n "${MAIN_HEALTH_TEST_PROBE_FAILS:-}" ]; then exit 1; fi'
  echo "printf '{"build_source_commit":"$main_sha","binary_sha256":"cafe"}\n'"
  echo 'echo "quickjs=1"'
} > "$install_stub"
chmod +x "$install_stub"
: > "$MAIN_HEALTH_TEST_ARGS"
out=$(MAIN_HEALTH_TEST_BUILD_BIN=0 MAIN_HEALTH_FIXTURE_VERDICT=green bash "$script" --repo "$repo" --out "$json" 2>&1); rc=$?
[ "$rc" = 0 ] || fail "a run with an installed node of this commit exited $rc: $out"
ok
[ "$(arg_after --bin "$MAIN_HEALTH_TEST_ARGS")" = "$install_stub" ] || fail "the installed node of this commit was not handed to the board: $(tr '\n' ' ' < "$MAIN_HEALTH_TEST_ARGS")"
ok


# ---- 10. FAST REUSED THE INSTALLED BINARY: its OWN record is enough -------------------------------
# MEASURED on 4b314af5 (23/11): fast.sh printed "binary /home/victor/.local/bin/wa (build 4b314af5cd56,
# tree 4b314af5cd56, fresh: built from this tree)", and the speed block - twenty minutes later, after a
# landing had replaced that file and moved installed.txt to 3655948d - found nothing and reported the four
# live rows RED. The record fast.sh writes names the binary AND its sha256, so main-health uses it while the
# bytes are the ones that run graded; a probe it cannot run is not a reason to lose a binary fast proved.
# installed.txt names ANOTHER commit here, as it did then: it is the last install that FINISHED, never this
# commit proof.
printf 'commit=deadbeef\n' > "$HOME/.local/bin/installed.txt"
: > "$MAIN_HEALTH_TEST_ARGS"
out=$(MAIN_HEALTH_TEST_BUILD_BIN=0 MAIN_HEALTH_TEST_ENV_BIN="$install_stub" MAIN_HEALTH_TEST_PROBE_FAILS=1 \
      MAIN_HEALTH_FIXTURE_VERDICT=green bash "$script" --repo "$repo" --out "$json" 2>&1); rc=$?
[ "$rc" = 0 ] || fail "the run with fast own binary exited $rc: $out"
ok
[ "$(arg_after --bin "$MAIN_HEALTH_TEST_ARGS")" = "$install_stub" ] || fail "the binary fast.sh ran was not handed to the board: $(tr '\n' ' ' < "$MAIN_HEALTH_TEST_ARGS")"
ok
grep -qF "main-health: speed binary $install_stub (source: the binary this run's fast path proved" <<< "$out" || fail "main-health does not say where the binary came from: $out"
ok
# AND A PATH WHOSE BYTES CHANGED IS NOT THIS COMMIT BINARY: the recorded sha256 no longer matches, so the
# bytes at that path belong to another build - refused BY NAME, never measured as this commit.
install_stub_sha=$(sha256sum "$install_stub" | cut -d" " -f1)
printf 'changed\n' >> "$install_stub"
: > "$MAIN_HEALTH_TEST_ARGS"
out=$(MAIN_HEALTH_TEST_BUILD_BIN=0 MAIN_HEALTH_TEST_ENV_BIN="$install_stub" MAIN_HEALTH_TEST_PROBE_FAILS=1 \
      MAIN_HEALTH_TEST_ENV_SHA="$install_stub_sha" \
      MAIN_HEALTH_FIXTURE_VERDICT=green bash "$script" --repo "$repo" --out "$json" 2>&1); rc=$?
[ "$rc" = 0 ] || fail "the run with a replaced binary exited $rc: $out"
ok
if grep -qxF -- '--bin' "$MAIN_HEALTH_TEST_ARGS"; then
  fail "a binary whose sha256 changed was handed to the board anyway: $(tr '\n' ' ' < "$MAIN_HEALTH_TEST_ARGS")"
fi
ok
grep -qF 'another build replaced it while this run measured' <<< "$out" || fail "main-health does not name why the binary was refused: $out"
ok
# An unopenable queue must never leave a green shared receipt.
mkdir "$WA_MISSIONS_ROOT/speed-jobs.sqlite3"
out=$(WA_HEALTH_SPEED_MODE=deferred MAIN_HEALTH_FIXTURE_VERDICT=green bash "$script" --repo "$repo" --out "$json" 2>&1); rc=$?
[ "$rc" = 2 ] || fail "deferred enqueue failure exited $rc: $out"
jq -e '.ok == false and .not_judged_because == "speed_enqueue" and (.performance == null)' "$json" >/dev/null || fail "enqueue failure left a receipt"
ok
rmdir "$WA_MISSIONS_ROOT/speed-jobs.sqlite3"

# Kill around the actual atomic shared receipt rename, not the enqueue CLI's stdout.
mkdir -p "$repo/scripts/speed" "$repo/lua" "$repo/ui" "$repo/skills" "$work/shims"
for dir in scripts/speed lua ui skills; do touch "$repo/$dir/.keep"; done
cp "$root/scripts/lib/speed-stats.lua" "$repo/scripts/lib/"
git_c add -A && git_c commit -qm 'speed snapshot paths' || fail 'snapshot commit'
export REAL_MV=$(command -v mv) CRASH_RECEIPT="$json"
cat > "$work/shims/mv" <<'SHIM'
#!/bin/bash
if [[ "$*" == "$CRASH_RECEIPT.tmp $CRASH_RECEIPT" ]] &&
    jq -e '.performance.state == "pending"' "$CRASH_RECEIPT.tmp" >/dev/null; then
  if [[ "$CRASH_SIDE" == after ]]; then "$REAL_MV" "$@" || exit; fi
  kill -KILL "$PPID"
  exit 99
fi
exec "$REAL_MV" "$@"
SHIM
chmod +x "$work/shims/mv"
for side in before after; do
  printf '{"sha":"previous"}\n' > "$json"
  PATH="$work/shims:$PATH" CRASH_SIDE="$side" WA_HEALTH_SPEED_MODE=deferred \
    MAIN_HEALTH_FIXTURE_VERDICT=green bash "$script" --repo "$repo" --out "$json" > "$work/crash-$side.log" 2>&1
  [ "$?" = 137 ] || fail "did not kill around receipt ($side): $(cat "$work/crash-$side.log")"
  state=$(python3 -B "$root/scripts/factory-speed.py" "$WA_MISSIONS_ROOT/speed-jobs.sqlite3" status)
  jq -e '.pending == 1 and (.jobs | length == 1)' <<< "$state" >/dev/null || fail "missing durable job ($side)"
  if [ "$side" = before ]; then
    jq -e '.sha == "previous"' "$json" >/dev/null || fail 'green visible before rename'
  else
    jq -e --arg id "$(jq -r '.jobs[0].id' <<< "$state")" \
      '.ok and .performance.job == $id and .performance.state == "pending"' "$json" >/dev/null || fail 'receipt does not identify durable job'
  fi
  ok
done

# Still one tree after every run above: reused, never piled up.
[ "$(git -C "$repo" worktree list | grep -c "main-health") " = "1 " ] || fail "health runs piled up trees: $(git -C "$repo" worktree list)"
ok
echo "test-main-health ok ($checks checks)"
