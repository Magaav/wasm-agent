#!/usr/bin/env bash
# THE INSTALLED COPY OF rollback-node.sh MUST RUN WITH NO CHECKOUT ON DISK (item 5, 03/12).
#
#   bash scripts/test-rollback-installed.sh
#
# WHAT WAS MEASURED (avell update rehearsal, _wrap/rehearsal-7507789.md item 5): the installed
# ~/.local/bin/scripts/rollback-node.sh sources scripts/lib/rollback-verify.sh, and the deploy never shipped
# that lib - so the installed copy refused with `rollback_verify_lib_missing` (exit 4) on exactly the node
# class it exists for: one with no checkout, no network and possibly no healthy node.
#
# This row builds an install OUT OF WHAT THE DEPLOY SHIPS - the `ship_file` list read out of scripts/deploy.sh,
# not a copy of the checkout - and then runs that installed copy from `/` with a PATH that has no repo in it.
# A lib the deploy forgets is a refusal here, in CI, instead of on the node that needs the rollback.
#
# Hermetic: a scratch install in TMPDIR, hardlinks to the node binary, --no-restart, no network, no build.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
. scripts/lib/lua-tree.sh

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-rollback-installed-XXXXXX")" || { echo "test-rollback-installed: no scratch directory" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

checks=0
fail() { echo "FAIL test-rollback-installed: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }

BIN="${WA_BIN:-${WA_FAST_BIN:-}}"
[ -n "$BIN" ] && [ -x "$BIN" ] || BIN="$(command -v wa || true)"
[ -n "$BIN" ] && [ -x "$BIN" ] || fail "no node binary to build the scratch install from (WA_BIN/WA_FAST_BIN, or wa on PATH)"
SENTINEL_BIN="$(dirname "$BIN")/wa-sentinel"
# The rollback only copies and restores the sentinel's bytes (it never runs it under --no-restart), so a run whose
# build did not make wa-sentinel (a prove builds wa alone) gets a named stand-in instead of a red or a silent skip.
if [ ! -x "$SENTINEL_BIN" ]; then
  SENTINEL_BIN="$(mktemp -d "${TMPDIR:-/tmp}/wa-sentinel-standin.XXXXXX")/wa-sentinel"
  printf '#!/bin/sh\necho "wa-sentinel stand-in (no wa-sentinel beside %s)"\n' "$BIN" > "$SENTINEL_BIN" && chmod 755 "$SENTINEL_BIN" \
    || fail "no wa-sentinel beside $BIN and no stand-in could be written"
  echo "  note: no wa-sentinel beside $BIN; a stand-in carries its bytes"
fi

INS="$WORK/install"
mkdir -p "$INS/scripts/lib" "$INS/rollback" || fail "could not create the scratch install"

# ---- the install a deploy leaves: exactly the ship_file list ---------------------------------
SHIPPED=0
# THE DESTINATION IS THE TREE PATH: `ship_file <source> "$INSTALL_DIR/<rel>"` installs the tree's `<rel>`
# (a source given as a variable - $ROLLBACK_SRC, $LIB_SRC - still lands at its own rel), so the rel in the
# DESTINATION is what the install must hold and `$ROOT_DIR/<rel>` is the bytes to put there.
while IFS= read -r rel; do
  source="$ROOT_DIR/$rel"
  [ -f "$source" ] || continue
  mkdir -p "$INS/$(dirname "$rel")" || fail "could not create $(dirname "$rel")"
  cp -f "$source" "$INS/$rel" || fail "could not ship $rel"
  SHIPPED=$((SHIPPED + 1))
done < <(awk '/ship_file/ { while (match($0, /"\$INSTALL_DIR\/[^"]*"/)) { s=substr($0, RSTART+1, RLENGTH-2); sub(/^\$INSTALL_DIR\//,"",s); print s; $0=substr($0, RSTART+RLENGTH) } }' scripts/deploy.sh | sort -u)
[ "$SHIPPED" -gt 10 ] || fail "read only $SHIPPED shipped files out of scripts/deploy.sh - the list did not parse"
ok
[ -f "$INS/scripts/rollback-node.sh" ] || fail "the deploy's own ship list does not include scripts/rollback-node.sh"
ok

cp -a "$BIN" "$INS/wa" || fail "could not put the node binary in the scratch install"
cp -a "$SENTINEL_BIN" "$INS/wa-sentinel" || fail "could not put the sentinel in the scratch install"

# A tree the rollback restores, staged by the deploy's own manifest writer.
CAP="$(printf 'c%.0s' $(seq 1 64))"
OLD_COMMIT="3333333333333333333333333333333333333333"
NEW_COMMIT="4444444444444444444444444444444444444444"
stage_tree() { # <dest> <commit>
  local dest="$1" commit="$2" f inputs
  mkdir -p "$dest/lua/core" || return 1
  printf 'module %s\n' "$commit" > "$dest/lua/core/agent.lua"
  {
    wa_lua_tree_manifest_header "$commit" "$CAP"
    printf '%s  %s\n' "$(sha256sum < "$dest/lua/core/agent.lua" | awk '{print $1}')" lua/core/agent.lua
  } > "$dest/manifest.txt" || return 1
  inputs="$(wa_lua_tree_digest_from_manifest "$dest/manifest.txt")" || return 1
  wa_lua_tree_manifest_identity "$dest/manifest.txt" "$commit" "$inputs" || return 1
}
stage_tree "$INS/rollback/lua-core" "$OLD_COMMIT" || fail "could not stage the older tree"
stage_tree "$INS/lua-core" "$NEW_COMMIT" || fail "could not stage the installed tree"
cp -a "$BIN" "$INS/rollback/wa"; cp -a "$SENTINEL_BIN" "$INS/rollback/wa-sentinel"
printf 'commit=%s\nvia=deploy.sh\n' "$OLD_COMMIT" > "$INS/rollback/installed.txt"
printf 'commit=%s\nvia=deploy.sh\n' "$NEW_COMMIT" > "$INS/installed.txt"

# ---- run the INSTALLED copy, from / , with nothing of the checkout on PATH ---------------------
OUT="$(cd / && env -u WASM_AGENT_LUA_ROOT -u WA_SCRIPTS_DIR -u WA_SENTINEL_SCRIPTS \
  PATH=/usr/bin:/bin WA_INSTALL_DIR="$INS" \
  bash "$INS/scripts/rollback-node.sh" --install "$INS" --no-restart 2>&1)"; RC=$?
echo "$OUT" | sed 's/^/  | /'
for refusal in install_record_lib_missing rollback_verify_lib_missing lua_tree_lib_missing rollback_lib_missing; do
  echo "$OUT" | grep -q "$refusal" && fail "the installed copy cannot run on its own: $refusal (the deploy did not ship that lib)"
done
ok
[ "$RC" = 0 ] || fail "the installed copy ended rc=$RC with no checkout present"
ok
echo "$OUT" | grep -q "the Lua tree is the restored one (source_commit $OLD_COMMIT" \
  || fail "the installed copy restored the tree but did not verify it"
ok
[ "$(wa_lua_tree_identity "$INS/lua-core")" = "$OLD_COMMIT|$(wa_lua_tree_digest_from_manifest "$INS/rollback/lua-core/manifest.txt" 2>/dev/null)" ] \
  || [ "$(sed -n 's/^source_commit=//p' "$INS/lua-core/manifest.txt")" = "$OLD_COMMIT" ] \
  || fail "the installed rollback did not put the older tree in place"
ok

echo "rollback from an install with no checkout ok: $checks checks"
