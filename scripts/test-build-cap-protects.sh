#!/usr/bin/env bash
# THE BUILD CAP KEEPS WHAT THE NODE WILL BUILD AGAIN (mission the-build-cap-keeps-mains-tree, 03/12).
#
# MEASURED 03/12, twice: (1) a worker's scripts/fast.sh on the default cap evicted tree-9ca72adbbaff - main's tree,
# the one health and ship-check reuse - as "the oldest build output", because between runs nothing held it; (2) a
# fast.sh in a new worktree deleted wt-8143287e432d (3.1G), the build output of a worktree that still existed.
# The housekeeping (the cap and the sweep) now asks ONE function, wa_build_protected (scripts/lib/build-target.sh),
# and it has four no's. This row keeps each of them, the sentence the cap says instead of evicting a protected
# tree, and that a tree which stops being protected (main moved, a worktree untouched for a day) is an ordinary
# candidate again - with the reason it could go printed beside the deletion.
#
# Scratch node root and scratch git repository: nothing here touches the operator's build space.
#
#   bash scripts/test-build-cap-protects.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
lib=$ROOT/scripts/lib/build-target.sh
[ -f "$lib" ] || { echo "FAIL no scripts/lib/build-target.sh in this tree"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "SKIP test-build-cap-protects: no git"; exit 0; }
# The enclosing run's environment is not part of this fixture (scripts/test-onebuild-hold.sh has the measurement).
unset WA_FAST_CHECKS WA_FAST_ROWS WA_FAST_RESULT WA_FAST_ALONE WA_FAST_JOBS WA_FAST_KEEP_LOGS \
      WA_FAST_ALLOW_STALE_BINARY WA_FAST_SKIP_BUILD WA_FAST_CHECK_SELECTION WA_FAST_IN_DOCKER \
      WA_BIN WA_TEST_ROOT GATE_ROOT GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE WA_MAIN_HEALTH_ROOT \
      WA_BUILD_THIS_TREE WASM_AGENT_BUILD_CAP_BYTES WASM_AGENT_BUILD_CAP_GB WASM_AGENT_BUILD_RECENT_HOURS
work=$(TMPDIR=/tmp mktemp -d) || { echo "SKIP test-build-cap-protects: mktemp failed"; exit 0; }
holder=''
trap '[ -n "$holder" ] && kill "$holder" 2>/dev/null; rm -rf "$work"' EXIT
export HOME=$work/home WASM_AGENT_HOME=$work/node
mkdir -p "$HOME" "$WASM_AGENT_HOME"
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- err"; tail -20 "$work/err" 2>/dev/null; exit 1; fi; }
g() { git -c init.defaultBranch=main "$@" >/dev/null 2>&1; }

# A repository with an origin, so origin/main is a real ref: c0 (old), c1 (main today).
g init --bare "$work/origin.git"
g init "$work/repo"
mkdir -p "$work/repo/rust/wa-host-support"; echo x > "$work/repo/rust/wa-host-support/Cargo.toml"
g -C "$work/repo" add -A; g -C "$work/repo" commit -m c0; c0=$(git -C "$work/repo" rev-parse HEAD)
echo 1 > "$work/repo/f"; g -C "$work/repo" add -A; g -C "$work/repo" commit -m c1
g -C "$work/repo" remote add origin "$work/origin.git"; g -C "$work/repo" push origin HEAD:main; g -C "$work/repo" fetch origin
c1=$(git -C "$work/repo" rev-parse origin/main)
ok '[ -n "$c1" ] && [ "$c1" != "$c0" ]' 'the fixture has an origin/main'

. "$lib"
target=$(wa_build_target_root)
health_tree=$HOME/.wasm-agent/main-health/tree
mkdir -p "$(dirname "$health_tree")"
g -C "$work/repo" worktree add --detach "$work/main-wt" "$c1"      # origin/main's tree
g -C "$work/repo" worktree add --detach "$health_tree" "$c0"       # health's tree, at an OLDER commit: kept by name
g -C "$work/repo" worktree add --detach "$work/recent-wt" "$c0"    # a live worktree, used now
g -C "$work/repo" worktree add --detach "$work/stale-wt" "$c0"     # a worktree nobody used for three days
g -C "$work/repo" worktree add --detach "$work/new-wt" "$c0"       # the tree about to build
# One build dir per tree, each 1 MB, ages chosen so the PROTECTED ones are the OLDEST (the 03/12 shape).
mk() { # <tree> <age> -> prints the build dir
  local dir; dir=$target/$(wa_build_tree_name "$1")
  mkdir -p "$dir/release"; head -c 1000000 /dev/zero > "$dir/release/blob"; printf '%s' "$1" > "$dir/tree"
  touch -d "$2" "$dir/release/blob" "$dir/release" "$dir"; printf '%s' "$dir"
}
old_git() { # <worktree> <age>: its index and HEAD untouched since then
  touch -d "$2" "$(git -C "$1" rev-parse --path-format=absolute --git-path index)" "$(git -C "$1" rev-parse --path-format=absolute --git-path HEAD)"
}
d_main=$(mk "$work/main-wt" '10 days ago');     old_git "$work/main-wt" '10 days ago'
d_health=$(mk "$health_tree" '9 days ago');      old_git "$health_tree" '9 days ago'
d_held=$target/held-aaaaaaaaaaaa; mkdir -p "$d_held/release"; head -c 1000000 /dev/zero > "$d_held/release/blob"; touch -d '8 days ago' "$d_held"
d_recent=$(mk "$work/recent-wt" '7 days ago')  # its build dir is old, its worktree's index is from now: used recently
d_stale=$(mk "$work/stale-wt" '3 days ago');    old_git "$work/stale-wt" '3 days ago'
d_gone=$(mk "$work/gone-wt" '2 days ago')        # its tree never existed: an ordinary candidate
d_keep=$(mk "$work/new-wt" 'now')
( wa_build_hold_write "$d_held" "fixture holder" >/dev/null; sleep 300 ) & holder=$!
for _ in $(seq 50); do [ -d "$d_held/.wa-build.hold.d" ] && break; sleep 0.1; done

mkdir -p "$target/release-cut" "$target/release-engine" "$target/release-stale"
# OVER THE CAP (1 byte): everything unprotected goes, everything protected stays and is named, and the cap says
# one sentence instead of evicting a protected tree. The build goes on (rc 0).
(cd "$work/new-wt" && WASM_AGENT_BUILD_CAP_BYTES=1 bash "$lib" capenforce "$d_keep") > "$work/out" 2> "$work/err"; rc=$?
ok '[ -d "$target/release-cut" ] && [ -d "$target/release-engine" ]' 'the cap preserves both warm release targets'
ok '[ ! -d "$target/release-stale" ]' 'other unnamed directories remain evictable'
touch -d '3 days ago' "$target/release-cut" "$target/release-engine"
ok '[ "$rc" = 0 ]' "the cap does not fail the build (rc $rc)"
ok '[ -d "$d_main" ] && grep -qF "kept $(basename "$d_main") (origin/main'"'"'s build" "$work/err"' "origin/main's tree is kept though it is the oldest, and the cap says so"
ok '[ -d "$d_health" ] && grep -qF "kept $(basename "$d_health") (health'"'"'s tree" "$work/err"' "health's tree is kept (by name, at an older commit than main), and named"
ok '[ -d "$d_held" ] && grep -qF "kept $(basename "$d_held") (held: pid" "$work/err"' 'a dir a live run holds is kept, and named with its holder'
ok '[ -d "$d_recent" ] && grep -qF "kept $(basename "$d_recent") (live worktree $work/recent-wt" "$work/err"' 'a live worktree used recently is kept though its build dir is old, and named'
ok '[ ! -d "$d_stale" ] && grep -qF "deleted $(basename "$d_stale")" "$work/err" && grep -q "deleted $(basename "$d_stale") .*oldest build output not protected: its worktree .*last used 7[0-9]h ago" "$work/err"' 'a worktree untouched for three days is an ordinary candidate, and the deletion says why it could go'
ok '[ ! -d "$d_gone" ] && grep -q "deleted $(basename "$d_gone") .*not protected: its tree .* is gone" "$work/err"' 'a dir whose tree is gone goes, and says so'
ok 'grep -q "build dir(s) protected: .*refused to evict a protected tree.*this build goes on" "$work/err"' 'over the cap with only protected dirs left, it refuses in one sentence'
ok '[ -d "$d_keep" ]' 'the tree being built is never a candidate'

# THE SWEEP ASKS THE SAME OWNER: health removes and re-adds its worktree (scripts/main-health.sh), and in that moment
# its build dir has no live tree - the sweep must not take it.
mv "$health_tree" "$work/health-aside"
(cd "$work/new-wt" && bash "$lib" sweep) > "$work/out" 2> "$work/err"
ok '[ -d "$d_health" ]' "the sweep keeps health's build dir while health's worktree is being re-added"
mv "$work/health-aside" "$health_tree"

# MAIN MOVES: the previous main tree is an ordinary candidate (its worktree untouched for ten days).
echo 2 > "$work/repo/f"; g -C "$work/repo" commit -am c2; g -C "$work/repo" push origin HEAD:main; g -C "$work/repo" fetch origin
ok '[ "$(git -C "$work/repo" rev-parse origin/main)" != "$c1" ]' 'origin/main moved'
(cd "$work/new-wt" && WASM_AGENT_BUILD_CAP_BYTES=1 bash "$lib" capenforce "$d_keep") > "$work/out" 2> "$work/err"
ok '[ ! -d "$d_main" ] && grep -q "deleted $(basename "$d_main") .*not protected" "$work/err"' 'when main moves, the previous main tree is an ordinary candidate'
ok '[ -d "$d_health" ] && [ -d "$d_held" ] && [ -d "$d_recent" ]' 'and the protected ones are still there'
ok '[ ! -d "$target/release-cut" ] && [ ! -d "$target/release-engine" ]' 'old release caches are evictable'
echo "build cap protects: $n checks passed"
