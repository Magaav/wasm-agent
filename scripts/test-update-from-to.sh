#!/usr/bin/env bash
# `wa update` SAYS FROM -> TO BEFORE IT DOES ANYTHING, AND /update SAYS IT IN THE SAME WORDS (C2 a, 03/12).
#
#   bash scripts/test-update-from-to.sh        # WA_BIN defaults to ~/.local/bin/wa (run read-only, this tree's Lua)
#
# STEP 0 (mission wa-update-is-as-plain-as-mise-upgrade, gap 2 and 6): `wa update` printed `checking for updates`
# and nothing about a version until its last line, and the version it updated FROM was printed nowhere. mise names
# both before it works. The claims, on a scratch node (scratch HOME under ~/.wasm-agent/tmp, a local bare origin
# one commit ahead whose lua/core/build_identity.lua says 0.1.4, a stand-in wa-sentinel, no feed, --detach):
#   1. the line after `checking for updates` is `from v0.1.3 (<old>) -> <new> (its version is read once the fetch
#      brings that commit here)` - the target commit is known (the fast path's ls-remote), its version is not, and
#      the line says why instead of inventing it;
#   2. it is printed BEFORE the request is written (the stand-in records when it was asked);
#   3. with the target's objects already on disk the line is complete: `from v0.1.3 (<old>) -> v0.1.4 (<new>)`;
#   4. a node with nothing to do prints `already up to date (...)` and no from/to line (an answer, not a plan);
#   5. the owner's words for the unknowable cases: a release node (no tree) and an offline node;
#   6. /update (lua/core/chat.lua) draws the same line through the same two calls, and no longer prints
#      "updated to" for a request that was only queued.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WA_BIN="${WA_BIN:-$HOME/.local/bin/wa}"
checks=0
fail() { echo "FAIL test-update-from-to: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }
[ -x "$WA_BIN" ] || fail "no node binary at $WA_BIN"
BASE="$HOME/.wasm-agent/tmp"; mkdir -p "$BASE" || fail "cannot create $BASE"
S="$(mktemp -d "$BASE/update-from-to-XXXXXX")" || fail "no scratch directory"
trap 'rm -rf "$S"' EXIT

ident() { printf 'local M = {}\nM.PRODUCT_VERSION = "%s"\nreturn M\n' "$1"; }
commit() { git -c user.name=t -c user.email=t@t commit -q "$@"; }
# <name> -> a scratch node: $S/<name>/{origin.git, wasm-agent (the runtime tree, at OLD), install, home}
node() {
  local n="$S/$1"
  mkdir -p "$n/home" "$n/install"
  git init -q --bare "$n/origin.git"
  git clone -q "$n/origin.git" "$n/wasm-agent" 2>/dev/null; git clone -q "$n/origin.git" "$n/other" 2>/dev/null
  ( cd "$n/wasm-agent" && mkdir -p lua/core && ident 0.1.3 > lua/core/build_identity.lua && git add -A && commit -m one && git push -q origin HEAD:main \
      && git checkout -q -B main --track origin/main ) || return 1   # a runtime tree is ON main and tracks origin/main (wa update refuses, never guesses, a branch: update.lua sync_source --no-guess)
  ( cd "$n/other" && git pull -q origin main 2>/dev/null && ident 0.1.4 > lua/core/build_identity.lua && commit -am two && git push -q origin HEAD:main ) || return 1
  printf '%s\n' "$n/wasm-agent" > "$n/install/runtime-worktree.txt"
  printf 'commit=%s\n' "$(git -C "$n/wasm-agent" rev-parse HEAD)" > "$n/install/installed.txt"
  cat > "$n/install/wa-sentinel" <<EOF
#!/bin/sh
case "\$1" in
  preflight) echo '{"schema":1,"ownership":"watcher_lifetime_lock","watcher":"running","watcher_pid":1,"capabilities":{"health_free":true,"atomic_deploy_dedupe":true},"pending_deploys":[],"inventory_verified":true}' ;;
  request) mkdir -p "$n/home/.wasm-agent/sentinel/requests"; f="$n/home/.wasm-agent/sentinel/requests/1700000000-1.json"
           printf '{"verb":"deploy"}' > "\$f"; date +%s%N > "$n/asked-at"; echo "requested deploy: \$f" ;;
  *) echo "stand-in sentinel: \$*" >&2; exit 3 ;;
esac
EOF
  chmod +x "$n/install/wa-sentinel"
}
run_wa() { # <node dir> <args...>  -> stdout+stderr of the node binary, this tree's Lua, the scratch node's paths
  local n="$1"; shift
  ( cd / && env HOME="$n/home" WASM_AGENT_HOME="$n/home" WA_INSTALL_DIR="$n/install" WASM_AGENT_LUA_ROOT="$ROOT_DIR" \
      WA_RELEASE_FEED=off WA_UPDATE_CHECK_TRANSPORT=none ${EXTRA_ENV:-} timeout 120 "$WA_BIN" "$@" 2>&1 )
}
short() { git -C "$1" rev-parse "$2" | cut -c1-8; }

# ---- 1+2. the target's commit is known, its version is not: said, before the request --------------------------
node a || fail "fixture a"
OLD=$(short "$S/a/wasm-agent" HEAD); NEW=$(short "$S/a/other" HEAD)
out="$(run_wa "$S/a" update --detach; printf 'rc=%s' $?)"
printf '%s\n' "$out" | tail -1 | grep -qx 'rc=0' || fail "wa update --detach did not end 0: $out"
ok
first="$(printf '%s\n' "$out" | sed -n 1p)"; second="$(printf '%s\n' "$out" | sed -n 2p)"
# the instant line names what this node runs before anything waits on origin (scripts/test-update-first-line.sh times it)
case "$first" in "from v0.1.3 ($OLD) -> checking for updates"*) ;; *) fail "the first line is not the instant one: $first" ;; esac
ok
want="from v0.1.3 ($OLD) -> $NEW (its version is read once the fetch brings that commit here)"
[ "$second" = "$want" ] || fail "the line before the work is not the from/to line:
  got:  $second
  want: $want"
ok
[ -f "$S/a/asked-at" ] || fail "no request reached the stand-in sentinel, so 'before the request' proves nothing"
ok
# the from/to line is line 2 and the request answer (detached) comes after it: the order IS the claim
n_ft=$(printf '%s\n' "$out" | grep -n "^from v0.1.3 ($OLD) -> $NEW" | head -1 | cut -d: -f1); n_det=$(printf '%s\n' "$out" | grep -n '^detached' | cut -d: -f1)
[ -n "$n_ft" ] && [ -n "$n_det" ] && [ "$n_ft" -lt "$n_det" ] || fail "the from/to line is not before the request's answer: $out"
ok
echo "  $second"

# ---- 3. the target's objects are on disk: the line is complete ---------------------------------------------------
node b || fail "fixture b"
git -C "$S/b/wasm-agent" fetch -q origin || fail "fixture b: fetch"
OLD=$(short "$S/b/wasm-agent" HEAD); NEW=$(short "$S/b/other" HEAD)
out="$(run_wa "$S/b" update --detach)"
second="$(printf '%s\n' "$out" | sed -n 2p)"
[ "$second" = "from v0.1.3 ($OLD) -> v0.1.4 ($NEW)" ] || fail "with the target on disk the line is not complete: $second"
ok
echo "  $second"

# ---- 4. nothing to do: an answer, not a plan -------------------------------------------------------------------
node c || fail "fixture c"
git -C "$S/c/wasm-agent" pull -q origin main 2>/dev/null || fail "fixture c: pull"
printf 'commit=%s\n' "$(git -C "$S/c/wasm-agent" rev-parse HEAD)" > "$S/c/install/installed.txt"
out="$(run_wa "$S/c" update)"
printf '%s\n' "$out" | grep -q '^already up to date (' || fail "a current node did not say so: $out"
ok
# the instant first line names what runs; a PLAN (a from line with a target) is not printed for nothing to do
printf '%s\n' "$out" | grep '^from ' | grep -vq -- '-> checking for updates  0:00$' && fail "a current node printed a from/to plan: $out"
ok

# ---- 5. the unknowable targets, in the owner's words (a Lua probe through this tree's modules) -------------------
node d || fail "fixture d"
rm -f "$S/d/install/runtime-worktree.txt"   # a release node: no tree
cat > "$S/probe.lua" <<'EOF'
local update, screen = dofile("lua/core/update.lua"), dofile("lua/core/update_screen.lua")
local mode = host.getenv("PROBE_MODE")
local ft = update.from_to(mode == "offline" and { offline = true } or {})
print(screen.from_to(ft))
print(screen.queued(ft))
EOF
out="$(EXTRA_ENV="PROBE_MODE=release WA_SCRIPT=$S/probe.lua" run_wa "$S/d" --db "$S/d/probe.db")"
printf '%s\n' "$out" | grep -qx "from v0.1.3 ($(short "$S/d/wasm-agent" HEAD)) -> the newest published bundle; the installer names it after its own check" \
  || printf '%s\n' "$out" | grep -qx "from $(short "$S/d/wasm-agent" HEAD) -> the newest published bundle; the installer names it after its own check" \
  || fail "a release node's line: $out"
ok
echo "  $(printf '%s\n' "$out" | grep '^from ')"
out="$(EXTRA_ENV="PROBE_MODE=offline WA_SCRIPT=$S/probe.lua" run_wa "$S/a" --db "$S/a/probe.db")"
printf '%s\n' "$out" | grep -q -- '-> origin/main, not asked: this node is offline$' || fail "an offline node's line: $out"
ok

# ---- 6. /update: the same calls, and no "updated to" for a queued request ----------------------------------------
# /update's lines are lua/core/update_slash.lua's (chat.lua runs it; moved there 03/12 so a row can drive it).
SLASH="$ROOT_DIR/lua/core/update_slash.lua"
grep -q 'update_slash.lua' "$ROOT_DIR/lua/core/chat.lua" || fail "chat.lua does not run lua/core/update_slash.lua for /update"
ok
grep -q 'screen.from_to(from_to)' "$SLASH" && grep -q 'updater.from_to(' "$SLASH" \
  || fail "/update does not draw the from/to line through the owner"
ok
grep -q 'screen.queued(' "$SLASH" || fail "/update does not say 'queued' for a queued request"
ok
grep -vE '^[[:space:]]*--' "$SLASH" | grep -q 'screen.updated(' && fail "/update still prints 'updated to' when the request was only queued"
ok
grep -q 'screen.from_to(updater.from_to({ quick = quick, from = from }))' "$ROOT_DIR/lua/core/init.lua" || fail "wa update does not draw the from/to line through the owner"
ok
echo "update from-to ok: $checks checks"
