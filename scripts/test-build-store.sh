#!/usr/bin/env bash
# ONE BUILD PER COMPILED-INPUT DIGEST (07/12; scripts/lib/build-target.sh, "the store").
#
# The judge of the store's key, because a wrong key is the one way this can hurt: a tree that READS a build made
# from other inputs measures another program. So:
#   1. a change nothing compiles (Lua, docs, a script) keeps the key - that is the whole saving;
#   2. a change to a compiled input changes it;
#   3. an uncommitted or an untracked compiled input means NO key (HEAD's digest is not that tree);
#   4. what the caller says the bytes depend on is part of the key;
#   5. an entry is complete or absent, a second writer does not replace the first, and old entries are pruned.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
checks=0; failed=0
ok() { checks=$((checks + 1)); }
fail() { checks=$((checks + 1)); failed=$((failed + 1)); echo "FAIL $*"; }
export WASM_AGENT_HOME="$T/home"; mkdir -p "$WASM_AGENT_HOME"
. "$ROOT/scripts/lib/node-binaries.sh"
. "$ROOT/scripts/lib/build-target.sh"

R="$T/repo"; mkdir -p "$R/rust/wa-host/src" "$R/lua/core" "$R/docs" "$R/scripts"
git init -q "$R"; git -C "$R" config user.email t@example.invalid; git -C "$R" config user.name t
printf 'fn main() {}\n' > "$R/rust/wa-host/src/main.rs"; printf -- '-- lua\n' > "$R/lua/core/a.lua"
printf 'doc\n' > "$R/docs/a.md"; printf 'echo\n' > "$R/scripts/a.sh"
git -C "$R" add -A; git -C "$R" commit -qm base

k0=$(wa_build_store_key "$R" components "graph hooks") || k0=''
[ ${#k0} -eq 24 ] && ok || fail "a clean tree has a 24-hex key, got '$k0'"

# 1. nothing compiled changed: the same key
printf -- '-- lua 2\n' > "$R/lua/core/a.lua"; printf 'doc 2\n' > "$R/docs/a.md"; printf 'echo 2\n' > "$R/scripts/a.sh"
git -C "$R" commit -qam 'lua, docs and a script'
k1=$(wa_build_store_key "$R" components "graph hooks") || k1=''
[ -n "$k0" ] && [ "$k1" = "$k0" ] && ok || fail "a Lua/docs/script commit keeps the key: '$k0' -> '$k1'"
# ...and uncommitted work on files nothing compiles does not take the key away
printf -- '-- lua 3\n' > "$R/lua/core/a.lua"
k1d=$(wa_build_store_key "$R" components "graph hooks") || k1d=''
[ "$k1d" = "$k0" ] && ok || fail "uncommitted Lua keeps the key: '$k1d'"
git -C "$R" checkout -q -- lua/core/a.lua

# Root installer bridges ship as scripts. Neither changes any component's bytes.
printf 'echo install\n' > "$R/i"; printf 'Write-Output install\n' > "$R/w"
git -C "$R" add i w && git -C "$R" commit -qm 'installer bridges' || exit 1
bridges=$(wa_build_store_key "$R" components "graph hooks") || bridges=''
[ "$bridges" = "$k0" ] && ok || fail "root installer bridges changed the component key: '$k0' -> '$bridges'"

# 4. what the caller names is part of the key
k4=$(wa_build_store_key "$R" components "graph hooks mesh") || k4=''
[ -n "$k4" ] && [ "$k4" != "$k0" ] && ok || fail "another component list is another key"
k4b=$(wa_build_store_key "$R" host "graph hooks") || k4b=''
[ -n "$k4b" ] && [ "$k4b" != "$k0" ] && ok || fail "another kind is another key"

# 3. an uncommitted compiled input: no key; an untracked one: no key
printf 'fn main() { }\n' > "$R/rust/wa-host/src/main.rs"
wa_build_store_key "$R" components "graph hooks" >/dev/null && fail "an uncommitted compiled input still produced a key" || ok
git -C "$R" checkout -q -- rust/wa-host/src/main.rs
printf '// new\n' > "$R/rust/wa-host/src/new.rs"
wa_build_store_key "$R" components "graph hooks" >/dev/null && fail "an untracked compiled input still produced a key" || ok

# 2. committed, it is another key
git -C "$R" add -A; git -C "$R" commit -qm rust
k2=$(wa_build_store_key "$R" components "graph hooks") || k2=''
[ -n "$k2" ] && [ "$k2" != "$k0" ] && ok || fail "a compiled-input commit changes the key: '$k0' -> '$k2'"

# 5. put / get
wa_build_store_get "$k0" components >/dev/null && fail "an entry nobody wrote was found" || ok
mkdir -p "$T/set-a" "$T/set-b"; echo first > "$T/set-a/x.wasm"; echo second > "$T/set-b/x.wasm"
wa_build_store_put "$k0" components "$T/set-a" 'first writer' && ok || fail "put refused a complete set"
d=$(wa_build_store_get "$k0" components) || d=''
[ -n "$d" ] && [ "$(cat "$d/set/x.wasm" 2>/dev/null)" = first ] && ok || fail "get does not return what put wrote: '$d'"
wa_build_store_put "$k0" components "$T/set-b" 'second writer' && ok || fail "a second put of the same key is not an error"
[ "$(cat "$d/set/x.wasm")" = first ] && ok || fail "a second writer replaced the first entry"
# Simulate a later proof after the legacy sweep grace period, in the fixture only.
(
  export WA_BUILD_THIS_TREE="$R" WA_BUILD_SWEEP=1 WASM_AGENT_BUILD_GRACE=0
  wa_build_known_trees() { printf '%s\n' "$R"; }
  mkdir -p "$(wa_build_root)/old-layout"
  wa_build_sweep --quiet >/dev/null
  test ! -e "$(wa_build_root)/old-layout" &&
    test "$(wa_build_store_get "$k0" components)" = "$d" &&
    test "$(cat "$d/set/x.wasm")" = first
) && ok || fail "sweep must remove legacy output while preserving the shared component set"
wa_build_deletable "$(wa_build_store_root)" island && fail "store allowed as a legacy island" || ok
# an entry without .complete is not an entry
mkdir -p "$(wa_build_store_root)/components/halfwritten/set"
wa_build_store_get halfwritten components >/dev/null && fail "a directory with no .complete was believed" || ok
rm -rf "$(wa_build_store_root)/components/halfwritten"
# the source must exist
wa_build_store_put deadbeef components "$T/nowhere" x 2>/dev/null && fail "put accepted a source that is not there" || ok
# pruning keeps the newest
for i in 1 2 3; do WA_BUILD_STORE_KEEP=2 wa_build_store_put "prune$i" components "$T/set-a" p; sleep 1; done
n=$(ls -1d "$(wa_build_store_root)"/components/*/ 2>/dev/null | wc -l | tr -d ' ')
[ "$n" = 2 ] && [ -f "$(wa_build_store_root)/components/prune3/.complete" ] && ok || fail "pruning kept $n entries (want the 2 newest, prune3 among them)"
ls -1d "$(wa_build_store_root)"/components/.tmp.* >/dev/null 2>&1 && fail "a temporary directory was left behind" || ok

# The SDK named by the node, the component store key and the actual compiler
# must agree even when the runner's HOME contains a different SDK.
. "$ROOT/scripts/lib/build-requirements.sh"
sdk="$T/record sdk"
other="$T/home/wasi-sdk-1"
mkdir -p "$sdk/share/wasi-sysroot" "$other/share/wasi-sysroot"
got=$(HOME="$T/home" WASI_SDK= WASI_SDK_PATH="$sdk" wa_component_sdk)
[ "$got" = "$(cd "$sdk" && pwd -P)" ] && ok || fail "recorded SDK lost: $got"
override=$(WASI_SDK="$other" WASI_SDK_PATH="$sdk" wa_component_sdk)
[ "$override" = "$(cd "$other" && pwd -P)" ] && ok || fail "SDK override lost: $override"
WASI_SDK="$T/missing" wa_component_sdk >/dev/null 2>&1 && fail 'missing sysroot accepted' || ok

# Drive the shipped prepare function against a failing builder in the fixture.
# Its exit class must survive and no row may start after the build fails.
(
  cd "$R" || exit 1
  work="$T/run"; mkdir -p "$work"
  component_sdk="$got"; FAST_COMPONENT_NAMES=graph
  unset WA_FAST_COMPONENTS_DIR WA_FAST_IN_DOCKER
  native() { printf '%s' "$1"; }
  cargo() { return 1; }
  wa_build_store_key() { printf '%s' "$4" > "$work/key"; return 1; }
  eval "$(sed -n '/^fast_components_prepare() {/,/^fast_components_prepare || exit/p' "$ROOT/scripts/fast.sh" | sed '$d')"
  cat > scripts/build-components.sh <<'BUILDER'
echo "sdk-v2:$WASI_SDK"
exit "$BUILD_EXIT"
BUILDER
  for code in 3 1; do
    export BUILD_EXIT="$code"
    rc=0
    fast_components_prepare >"$work/out" 2>&1 || rc=$?
    [ "$rc" = "$code" ] && grep -Fq 'component build failed' "$work/out" &&
      [ "$(cat "$work/key")" = "sdk-v2:$got" ] && grep -Fqx "$(cat "$work/key")" "$work/out" || exit 1
  done
  WA_FAST_IN_DOCKER=1 fast_components_prepare >"$work/out" && grep -q 'components SKIPPED' "$work/out"
) && ok || fail 'component key, failure class, diagnostic or intentional Docker skip changed'

if [ "$failed" = 0 ]; then echo "build store ok: $checks checks"; else echo "build store: $failed of $checks checks failed"; exit 1; fi
