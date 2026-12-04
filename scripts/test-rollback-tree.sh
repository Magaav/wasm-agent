#!/usr/bin/env bash
# A TREE DEPLOY CAN BE ROLLED BACK, AND THE ROLLBACK SAYS SO (03/12).
#
#   bash scripts/test-rollback-tree.sh
#
# WHAT WAS MEASURED (avell update rehearsal, _queue/rehearsal-7507789.md RED 2): rollback-node.sh restored
# the binary, the sentinel and lua-core correctly and then ended `rollback_lua_unverified` (exit 5) after
# EVERY tree deploy, because it read a manifest spelling the deploy never wrote. The fix is one owner of
# that format (scripts/lib/lua-tree.sh); this row is the deploy-and-roll-back pair that proves it, built the
# way a deploy builds it and rolled back by the script that ships.
#
# Hermetic: a scratch install directory in TMPDIR, hardlinks to the node binary (never a copy of the real
# install), --no-restart so no unit is touched, no network, no build.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
. scripts/lib/lua-tree.sh

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-rollback-tree-XXXXXX")" || { echo "test-rollback-tree: no scratch directory" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

checks=0
fail() { echo "FAIL test-rollback-tree: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }

# The node binary this row borrows: it answers --build-info and --version, which the rollback asks of the
# binary it restores. Never the real install's file, only a link into the scratch install.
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

CAP="$(printf 'c%.0s' $(seq 1 64))"
OLD_COMMIT="1111111111111111111111111111111111111111"
NEW_COMMIT="2222222222222222222222222222222222222222"

fixture_tree() { # <dir> <marker>
  local dir="$1" marker="$2" doc
  mkdir -p "$dir/lua/core" "$dir/lua/vendor"
  printf 'module %s\n' "$marker" > "$dir/lua/core/agent.lua"
  printf 'vendor\n' > "$dir/lua/vendor/json.lua"
  for doc in AGENTS.orchestrator.md AGENTS.subagents.md AGENTS.omarchy.md AGENTS.sandbox.md; do printf 'doc\n' > "$dir/$doc"; done
}

stage_tree() { # <root> <dest> <commit> : the deploy's own steps, through the library
  local root="$1" dest="$2" commit="$3" f inputs
  rm -rf "$dest" && mkdir -p "$dest" || return 1
  {
    wa_lua_tree_manifest_header "$commit" "$CAP"
    wa_lua_tree_files "$root" | while read -r f; do
      mkdir -p "$dest/$(dirname "$f")" && cp "$root/$f" "$dest/$f" || exit 1
      printf '%s  %s\n' "$(sha256sum < "$root/$f" | awk '{print $1}')" "$f"
    done
  } > "$dest/manifest.txt" || return 2
  inputs="$(wa_lua_tree_digest_from_manifest "$dest/manifest.txt")" || return 3
  wa_lua_tree_manifest_identity "$dest/manifest.txt" "$commit" "$inputs" || return 4
  printf '%s' "$inputs"
}

fixture_tree "$WORK/old" "old"
fixture_tree "$WORK/new" "new"

# make_install <dir> : the install a tree deploy leaves - the pair it replaced in rollback/, the tree it
# installed in lua-core/, the scripts beside the binary, and the record. Sets OLD_INPUTS (the older tree's
# digest) for the assertions below.
OLD_INPUTS=""
make_install() {
  local ins="$1"
  mkdir -p "$ins/rollback" "$ins/scripts" || return 1
  cp -a "$ROOT_DIR/scripts/." "$ins/scripts/" || return 1
  ln "$BIN" "$ins/wa" 2>/dev/null || cp "$BIN" "$ins/wa" || return 1
  ln "$SENTINEL_BIN" "$ins/wa-sentinel" 2>/dev/null || cp "$SENTINEL_BIN" "$ins/wa-sentinel" || return 1
  ln "$BIN" "$ins/rollback/wa" 2>/dev/null || cp "$BIN" "$ins/rollback/wa" || return 1
  ln "$SENTINEL_BIN" "$ins/rollback/wa-sentinel" 2>/dev/null || cp "$SENTINEL_BIN" "$ins/rollback/wa-sentinel" || return 1
  OLD_INPUTS="$(stage_tree "$WORK/old" "$ins/rollback/lua-core" "$OLD_COMMIT")" || return 1
  stage_tree "$WORK/new" "$ins/lua-core" "$NEW_COMMIT" >/dev/null || return 1
  # The record a DEPLOY writes also names the release and the Lua tree, and `wa --version` prints them. That
  # is what made the old `restored:` line name the pair the rollback rolled away from (03/12 rehearsal), so
  # the fixture carries them.
  {
    printf 'commit=%s\n' "$OLD_COMMIT"
    printf 'via=deploy.sh\nbinary_release=node-oldoldoldold
lua_tree=%s\n' "${OLD_COMMIT:0:12}"
  } > "$ins/rollback/installed.txt"
  {
    printf 'commit=%s\n' "$NEW_COMMIT"
    printf 'via=deploy.sh\nbinary_release=node-newnewnewnew
lua_tree=%s\n' "${NEW_COMMIT:0:12}"
  } > "$ins/installed.txt"
}

INS="$WORK/install"
make_install "$INS" || fail "could not build the scratch install the deploy would leave"

# ---- the rollback ---------------------------------------------------------------------------------
OUT="$(bash "$INS/scripts/rollback-node.sh" --install "$INS" --no-restart 2>&1)"; RC=$?
echo "$OUT" | sed 's/^/  | /'
[ "$RC" = 0 ] || fail "the rollback of a tree deploy ended rc=$RC (5 is rollback_lua_unverified - the defect this row exists for)"
ok
echo "$OUT" | grep -q "the Lua tree is the restored one (source_commit $OLD_COMMIT / lua_inputs $OLD_INPUTS)" \
  || fail "the rollback did not report the tree it restored as verified with its own identity"
ok
echo "$OUT" | grep -q 'rollback_lua_unverified' && fail "the rollback still reports the tree as unverified"
ok
[ "$(wa_lua_tree_identity "$INS/lua-core")" = "$OLD_COMMIT|$OLD_INPUTS" ] \
  || fail "the installed tree is not the restored one: $(wa_lua_tree_identity "$INS/lua-core")"
ok
ls -d "$INS"/lua-core.rolled-back-* >/dev/null 2>&1 \
  || fail "the tree that was replaced was not kept aside (an operator could not roll forward)"
ok

# THE LINE THE OPERATOR READS NAMES THE RESTORED BUILD, NOT THE ONE THAT WAS ROLLED AWAY (03/12).
# `restored:` is composed by `wa --version` from the binary and the record beside it, so a line captured
# before the record was rewritten printed the replaced install's release and tree.
RESTORED_LINE="$(echo "$OUT" | grep '^rollback-node: restored:' || true)"
[ -n "$RESTORED_LINE" ] || fail "the rollback printed no 'restored:' line"
ok
echo "$RESTORED_LINE" | grep -q 'newnewnewnew' \
  && fail "restored: names the release of the pair that was REPLACED: $RESTORED_LINE"
ok
echo "$RESTORED_LINE" | grep -q "tree ${NEW_COMMIT:0:12}" \
  && fail "restored: names the Lua tree of the pair that was REPLACED: $RESTORED_LINE"
ok
echo "$RESTORED_LINE" | grep -q 'oldoldoldold' \
  || fail "restored: does not name the restored pair's own release: $RESTORED_LINE"
ok

# The record is the RESTORED BINARY'S own answer, not a copy of the older claim.
SAID="$("$INS/wa" --build-info 2>/dev/null | sed -n 's/^commit=//p' | head -1)"
RECORDED="$(sed -n 's/^commit=//p' "$INS/installed.txt" | head -1)"
[ "$RECORDED" = "${SAID:-$RECORDED}" ] || fail "installed.txt names commit=$RECORDED but the restored binary says $SAID"
ok

# ---- the same script refuses a tree it cannot identify ---------------------------------------
# (nothing is written into the manifest by hand here: the row removes the identity rows and expects the
# named refusal, so "cannot prove" is never a silent pass.)
INS2="$WORK/install2"
make_install "$INS2" || fail "could not build the second scratch install for the refusal case"
# BOTH trees lose the identity rows: the one the rollback restores FROM, and the one it restores OVER.
for tree in "$INS2/lua-core" "$INS2/rollback/lua-core"; do
  [ -f "$tree/manifest.txt" ] || continue
  grep -v '^source_commit=\|^lua_inputs=' "$tree/manifest.txt" > "$tree/manifest.stripped"
  mv "$tree/manifest.stripped" "$tree/manifest.txt"
done
OUT2="$(bash "$INS2/scripts/rollback-node.sh" --install "$INS2" --no-restart 2>&1)"; RC2=$?
[ "$RC2" = 5 ] || fail "a tree with no identity was rolled back with rc=$RC2 - unknown must not pass as ok"
ok
echo "$OUT2" | grep -q 'rollback_lua_unverified' || fail "the refusal does not name rollback_lua_unverified"
ok

echo "rollback of a tree deploy ok: $checks checks"
