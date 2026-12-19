#!/usr/bin/env bash
# ONE OWNER OF DELETION, AND A HELD DIR IS NOT A CANDIDATE (mission health-verdict-has-one-owner, 02/12;
# per-holder holds and the cap's own line: amendment 02/12 12:46Z).
#
# MEASURED 02/12: the cap evicted the health tree's build dir as "the oldest build output" while a suite was running
# its binary from there (511 of 659 rows then failed). The tree's build LOCK was free - fast.sh compiles at the start
# and runs rows for twenty minutes - so a build lock could never have saved it. Every suite run now writes its OWN
# hold entry (`<dir>/.wa-build.hold.d/<pid>`, with the pid's start time so a recycled pid is stale), every deleter
# asks wa_build_held, and the hand's verb (`build-target.sh --path <dir>`) refuses a dir a live process holds.
#
# THREE THINGS THIS ROW KEEPS HONEST: two holders of one dir where the FIRST leaves (the second is still protected -
# one file with one pid lost exactly that); the cap when EVERY candidate is held (one line, build goes on, exit 0);
# and the older layout (<checkout>/target/<child>) under the same verb.
#
# Scratch node root: nothing here touches the operator's build space.
#
#   bash scripts/test-onebuild-hold.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
lib=$ROOT/scripts/lib/build-target.sh
[ -f "$lib" ] || { echo "FAIL no scripts/lib/build-target.sh in this tree"; exit 1; }
command -v flock >/dev/null 2>&1 || { echo "SKIP test-onebuild-hold: no flock"; exit 0; }
# THE ENCLOSING RUN'S ENVIRONMENT IS NOT PART OF THIS FIXTURE (measured 02/12, stack-3b tip daca54b8c: this row was
# red on the tip that landed it and green alone). A landing runs a check with WA_FAST_CHECKS / WA_FAST_RESULT / WA_BIN
# EXPORTED (scripts/fast.sh reads them, and a prefix assignment stays in the environment of every child), so a fixture
# that branches on WA_FAST_CHECKS behaved as an alone run inside its own full run - 0 checks, "green". Same family as
# scripts/test-main-health.sh's note about WA_BIN. Cleared here; the values a fixture needs are set by its own calls.
unset WA_FAST_CHECKS WA_FAST_ROWS WA_FAST_RESULT WA_FAST_ALONE WA_FAST_JOBS WA_FAST_KEEP_LOGS \
      WA_FAST_ALLOW_STALE_BINARY WA_FAST_SKIP_BUILD WA_FAST_CHECK_SELECTION WA_FAST_IN_DOCKER \
      WA_BIN WA_TEST_ROOT GATE_ROOT
work=$(TMPDIR=/tmp mktemp -d) || { echo "SKIP test-onebuild-hold: mktemp failed"; exit 0; }
trap 'kill %1 %2 %3 2>/dev/null; rm -rf "$work"' EXIT
export HOME=$work/home WASM_AGENT_HOME=$work/node
mkdir -p "$HOME" "$WASM_AGENT_HOME"
unset WA_BUILD_THIS_TREE WASM_AGENT_BUILD_CAP_BYTES
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- err"; tail -12 "$work/err" 2>/dev/null; exit 1; fi; }
target=$WASM_AGENT_HOME/.wasm-agent/build/target
mkdir -p "$target/tree-held/release" "$target/tree-free/release"
echo artifact > "$target/tree-held/release/wa"; echo artifact > "$target/tree-free/release/wa"
. "$lib"
# TWO HOLDERS OF ONE DIR, as health and a prove on the same tip would be: this shell, and a background holder.
( wa_build_hold_write "$target/tree-held" "second holder" >/dev/null; sleep 300 ) & h2=$!
wa_build_hold_write "$target/tree-held" "fixture run (this test)" >/dev/null
for _ in $(seq 50); do [ "$(ls "$target/tree-held/.wa-build.hold.d" 2>/dev/null | wc -l)" -ge 2 ] && break; sleep 0.1; done
cd "$work" || exit 1
ok 'bash "$lib" held "$target/tree-held" 2>/dev/null | grep -qx held' 'a held dir is named held'
ok '! bash "$lib" held "$target/tree-free" >/dev/null 2>&1' 'a free dir is not'
ok '[ "$(ls "$target/tree-held/.wa-build.hold.d" 2>/dev/null | wc -l)" -ge 2 ]' 'it carries one entry PER HOLDER, not one file with one pid'
# THE HAND'S VERB REFUSES IT.
bash "$lib" --path "$target/tree-held" > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 3 ] && grep -q "refused(held)" "$work/err"' "--path refuses a held dir and says why (rc $rc)"
ok '[ -d "$target/tree-held" ]' 'and the held dir is still there'
# THE FIRST HOLDER LEAVES: the second is still protected (this is what a single hold file could not do).
wa_build_hold_clear "$target/tree-held"
ok 'bash "$lib" held "$target/tree-held" 2>/dev/null | grep -qx held' 'one holder leaving does not unpin the dir for the other'
bash "$lib" --path "$target/tree-held" > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 3 ]' 'so --path still refuses it'
# THE CAP WHEN EVERY CANDIDATE IS HELD: one line, nothing deleted, and the build goes on (exit 0).
( wa_build_hold_write "$target/tree-free" "second free holder" >/dev/null; sleep 300 ) & h3=$!
for _ in $(seq 50); do [ -d "$target/tree-free/.wa-build.hold.d" ] && break; sleep 0.1; done
WASM_AGENT_BUILD_CAP_BYTES=1 bash "$lib" capenforce - > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 0 ]' "the cap does not fail the build when it can evict nothing (rc $rc)"
ok 'grep -qE "over the .* cap by .*, [0-9]+ build dir" "$work/err"' 'it says it is over the cap, by how much, and how many dirs are held'
ok 'grep -q "held:" "$work/err" && grep -q "this build goes on" "$work/err"' 'and names the holders, and that the build goes on'
ok '[ -d "$target/tree-held" ] && [ -d "$target/tree-free" ]' 'and it deletes nothing a live process holds'
kill "$h3" 2>/dev/null; wait "$h3" 2>/dev/null; sleep 0.2
# The cap still DOES its job on a free dir, so the row shows a choice and not a refusal to delete anything.
WASM_AGENT_BUILD_CAP_BYTES=1 bash "$lib" capenforce - > "$work/out" 2> "$work/err"
ok '[ -d "$target/tree-held" ] && [ ! -d "$target/tree-free" ]' 'with a free dir available again the cap takes that one, not the held one'
# A HOLD WHOSE PID IS GONE IS STALE: it pins nothing.
kill "$h2" 2>/dev/null; wait "$h2" 2>/dev/null; sleep 0.2
bash "$lib" --path "$target/tree-held" > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 0 ] && grep -q "deleted" "$work/out"' "a hold whose holder is gone does not block the hand's delete (rc $rc)"
ok '[ ! -d "$target/tree-held" ]' 'and the dir is gone'
# THE OLDER LAYOUT IS THE SAME OWNER: <checkout>/target/<child> (this node's ~/wasm-agent/target, one dir per
# mission). The sweep never touches it - a live mission may be building there - and a HAND that names it gets the
# same answer, including the hold.
co=$work/checkout; mkdir -p "$co/rust/wa-host-support" "$co/target/m-fixture/release"
echo x > "$co/rust/wa-host-support/Cargo.toml"
( wa_build_hold_write "$co/target/m-fixture" "a third holder" >/dev/null; sleep 300 ) & h4=$!
for _ in $(seq 50); do [ -d "$co/target/m-fixture/.wa-build.hold.d" ] && break; sleep 0.1; done
bash "$lib" --path "$co/target/m-fixture" > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 3 ] && [ -d "$co/target/m-fixture" ]' "a held dir under the older layout is refused too (rc $rc)"
kill "$h4" 2>/dev/null; wait "$h4" 2>/dev/null; sleep 0.2
bash "$lib" --path "$co/target/m-fixture" > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 0 ] && [ ! -d "$co/target/m-fixture" ]' 'and the same verb deletes it once nothing holds it'
# AND ONLY BUILD OUTPUT GOES: a directory this owner does not keep is refused by name.
mkdir -p "$work/not-build"
ok '! bash "$lib" --path "$work/not-build" >/dev/null 2>&1' 'a directory that is not build output is refused'
ok '[ -d "$work/not-build" ]' 'and is left alone'
# A COLD DIR IS HELD (10/12): a named target that does not exist yet (the release cut's, after the cap evicted it
# while idle) is created by the hold and protected from the cap from the first byte on.
( wa_build_hold_write "$target/release-cold" "cold publish" >/dev/null; sleep 300 ) & h5=$!
for _ in $(seq 50); do [ -d "$target/release-cold/.wa-build.hold.d" ] && break; sleep 0.1; done
ok 'bash "$lib" held "$target/release-cold" 2>/dev/null | grep -qx held' 'a hold on a dir that does not exist yet creates it and holds it'
WASM_AGENT_BUILD_CAP_BYTES=1 WASM_AGENT_BUILD_GRACE=0 bash "$lib" capenforce - > "$work/out" 2> "$work/err"
ok '[ -d "$target/release-cold" ]' 'and the cap leaves it alone'
kill "$h5" 2>/dev/null; wait "$h5" 2>/dev/null
# The actual fast.sh writer, not just the library: a hold captured via command substitution names
# a dead subshell. The cap must still see the suite process after the writer has returned.
[ "$(wa_build_target_root)" = "$target" ] || { echo 'FAIL not the scratch build root'; exit 1; }
fast_build_target=$target/fast-0123456789ab
mkdir -p "$fast_build_target/release"; echo keep > "$fast_build_target/release/artifact"
awk '/^  # wa-fast-build-hold: begin$/{on=1} on{print} /^  # wa-fast-build-hold: end$/{exit}' \
  "$ROOT/scripts/fast.sh" > "$work/fast-hold.sh"
(
  . "$work/fast-hold.sh"
  WASM_AGENT_BUILD_CAP_BYTES=1 WASM_AGENT_BUILD_GRACE=0 bash "$lib" capenforce - > "$work/out" 2> "$work/err" || exit 1
  [ -f "$fast_build_target/release/artifact" ] && wa_build_held "$fast_build_target"
); rc=$?
ok '[ "$rc" = 0 ]' 'fast.sh registers a live holder through the checks, not the command substitution PID'
ok '! wa_build_held "$fast_build_target"' 'a stopped suite does not protect a stale target'
( wa_build_hold_write() { return 1; }; . "$work/fast-hold.sh" ) > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 3 ] && grep -q "cannot hold build target" "$work/err"' 'a failed hold refuses the run as an environment error'
echo "onebuild hold: $n checks passed"
