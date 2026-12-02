#!/usr/bin/env bash
# ONE OWNER OF DELETION, AND A HELD DIR IS NOT A CANDIDATE (mission health-verdict-has-one-owner, 02/12).
#
# MEASURED 02/12: the cap evicted the health tree's build dir as "the oldest build output" while a suite was running
# its binary from there (511 of 659 rows then failed). The tree's build LOCK was free - fast.sh compiles at the start
# and runs rows for twenty minutes - so a build lock could never have saved it. A run now writes a hold
# (`<dir>/.wa-build.hold`, pid + time + what), every deleter asks wa_build_held, and the hand's own verb
# (`build-target.sh --path <dir>`) refuses a dir a live process holds.
#
# Scratch node root: nothing here touches the operator's build space.
#
#   bash scripts/test-onebuild-hold.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
lib=$ROOT/scripts/lib/build-target.sh
[ -f "$lib" ] || { echo "FAIL no scripts/lib/build-target.sh in this tree"; exit 1; }
command -v flock >/dev/null 2>&1 || { echo "SKIP test-onebuild-hold: no flock"; exit 0; }
work=$(TMPDIR=/tmp mktemp -d) || { echo "SKIP test-onebuild-hold: mktemp failed"; exit 0; }
trap 'kill %1 2>/dev/null; rm -rf "$work"' EXIT
export HOME=$work/home WASM_AGENT_HOME=$work/node
mkdir -p "$HOME" "$WASM_AGENT_HOME"
unset WA_BUILD_THIS_TREE WASM_AGENT_BUILD_CAP_BYTES
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- err"; tail -10 "$work/err" 2>/dev/null; exit 1; fi; }
target=$WASM_AGENT_HOME/.wasm-agent/build/target
mkdir -p "$target/tree-held/release" "$target/tree-free/release"
echo artifact > "$target/tree-held/release/wa"; echo artifact > "$target/tree-free/release/wa"
# A live process holds tree-held, exactly as a health run holds its own build dir.
sleep 300 & spid=$!
printf 'pid=%s\nat=2026-12-02T12:00:00Z\nwhat=fixture run\n' "$spid" > "$target/tree-held/.wa-build.hold"
cd "$work" || exit 1
ok 'bash "$lib" held "$target/tree-held" 2>/dev/null | grep -qx held' 'a held dir is named held'
ok '! bash "$lib" held "$target/tree-free" >/dev/null 2>&1' 'a free dir is not'
# THE HAND'S VERB REFUSES IT.
bash "$lib" --path "$target/tree-held" > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 3 ] && grep -q "refused(held)" "$work/err"' "--path refuses a held dir and says why (rc $rc)"
ok '[ -d "$target/tree-held" ]' 'and the held dir is still there'
# THE CAP SKIPS IT, and boots the free one out (so the test shows a choice, not a refusal to delete anything).
WASM_AGENT_BUILD_CAP_BYTES=1 bash "$lib" capenforce - > "$work/out" 2> "$work/err"
ok '[ -d "$target/tree-held" ]' 'the cap does not evict a held dir'
ok '[ ! -d "$target/tree-free" ]' 'while the free one, older than nothing, goes'
# THE SWEEP SKIPS IT.
bash "$lib" sweep > "$work/out" 2> "$work/err"
ok '[ -d "$target/tree-held" ]' 'the sweep leaves a held dir alone'
ok 'grep -q "leaving .*tree-held alone" "$work/err"' 'and says why, so nobody has to guess where it went'
# A HOLD WHOSE PID IS GONE IS STALE: it pins nothing.
kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
sleep 0.2
bash "$lib" --path "$target/tree-held" > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 0 ] && grep -q "deleted" "$work/out"' "a stale hold does not block the hand's delete (rc $rc)"
ok '[ ! -d "$target/tree-held" ]' 'and the dir is gone'
# THE OLDER LAYOUT IS THE SAME OWNER: <checkout>/target/<child> (this node's ~/wasm-agent/target, one dir per
# mission). The sweep never touches it - a live mission may be building there - and a HAND that names it gets the
# same answer, including the hold.
co=$work/checkout; mkdir -p "$co/rust/wa-host-support" "$co/target/m-fixture/release"
echo x > "$co/rust/wa-host-support/Cargo.toml"
printf 'pid=%s\nat=2026-12-02T12:00:00Z\nwhat=fixture run\n' "$spid" > "$co/target/m-fixture/.wa-build.hold"
sleep 300 & spid2=$!; printf 'pid=%s\n' "$spid2" > "$co/target/m-fixture/.wa-build.hold"
bash "$lib" --path "$co/target/m-fixture" > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 3 ] && grep -q "refused(held)" "$work/err" && [ -d "$co/target/m-fixture" ]' "a held dir under the older layout is refused too (rc $rc)"
kill "$spid2" 2>/dev/null; wait "$spid2" 2>/dev/null; sleep 0.2
bash "$lib" --path "$co/target/m-fixture" > "$work/out" 2> "$work/err"; rc=$?
ok '[ "$rc" = 0 ] && [ ! -d "$co/target/m-fixture" ]' 'and the same verb deletes it once nothing holds it'
# AND ONLY BUILD OUTPUT GOES: a directory this owner does not keep is refused by name.
mkdir -p "$work/not-build"
ok '! bash "$lib" --path "$work/not-build" >/dev/null 2>&1' 'a directory that is not build output is refused'
ok '[ -d "$work/not-build" ]' 'and is left alone'
echo "onebuild hold: $n checks passed"
