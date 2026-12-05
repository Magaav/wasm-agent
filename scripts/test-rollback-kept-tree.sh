#!/usr/bin/env bash
# THE ROLLBACK REACHES THE INSTALL IT KEPT: AN OLD-FORMAT TREE, A STALE PAIR, AND EVERY PROGRAM (03/12).
#
#   bash scripts/test-rollback-kept-tree.sh
#
# WHAT WAS MEASURED (avell update rehearsal, /var/tmp/wa-rehearse, Fable 19:42Z): scripts/rollback-node.sh
# --install <snapshot> --no-restart ended rc 5 "rollback_lua_unverified", and the pair it restored was not
# the install it was meant to undo. Three gaps, one section each, every check counted so a run on the old
# tip names all three:
#   (i)   OLD-FORMAT KEPT TREE: lua-core.prev was staged before source_commit=/lua_inputs= existed (every
#         node's first update meets this). The keeper stamps that tree's digest into kept.txt from the
#         manifest's own hash rows, and the rollback proves the restored files against the stamp: rc 0.
#   (ii)  STALE PAIR: rollback/ held vafa07cfd while v81611d2a was installed, and installed.txt named a third
#         commit. A keep replaces every member with what is installed NOW, and lua-core.prev is that install's
#         tree (its digest is the stamp).
#   (iii) wa-term and wa-operations-supervisor were not in the pair. The pair is WA_SHIPPED_PROGRAMS (the
#         one list, scripts/lib/shipped-manifest.sh), and the rollback restores all of them.
#
# Hermetic: a snapshot-shaped install in TMPDIR, shell stand-ins for the four programs, upgrade.sh's own keep
# block (between its markers) run with the environment deploy.sh gives it, --no-restart so no unit is touched,
# systemctl shimmed to fail on any call. No network, no build, no real install.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
. scripts/lib/lua-tree.sh

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-rollback-kept-tree-XXXXXX")" || { echo "test-rollback-kept-tree: no scratch directory" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

checks=0; failed=0
ok() { checks=$((checks + 1)); }
bad() { failed=$((failed + 1)); echo "FAIL test-rollback-kept-tree: $*" >&2; }
check() { if eval "$1"; then ok; else bad "$2"; fi; }

# systemctl answers nothing and records any call: --no-restart must not need it.
mkdir -p "$WORK/shim"
printf '#!/bin/sh\necho "systemctl $*" >> "%s/calls.log"\nexit 1\n' "$WORK" > "$WORK/shim/systemctl"
chmod +x "$WORK/shim/systemctl"
export PATH="$WORK/shim:$PATH"

# A stand-in program: it answers --build-info and --version the way a node binary does, and its bytes name it.
program() { # <file> <name> <commit>
  printf '#!/bin/sh\n# %s %s\ncase "$1" in\n  --build-info) printf "commit=%s\\ntree=%s\\ndirty=false\\n" ;;\n  --version) echo "wasm-agent v0.1.3 . v%s" ;;\nesac\nexit 0\n' \
    "$2" "$3" "$3" "$3" "${3:0:8}" > "$1"
  chmod 755 "$1"
}
PROGRAMS="wa wa-sentinel wa-term wa-operations-supervisor"

# An OLD-FORMAT tree: the binary's two header lines and one `<sha256>  <path>` row per file, and NO
# source_commit=/lua_inputs= rows - what avell's 42cf4aa92 / 5d7a2ec19 trees carry.
old_format_tree() { # <dir> <marker>
  local dir="$1" marker="$2" f doc
  mkdir -p "$dir/lua/core" "$dir/lua/vendor"
  printf 'module %s\n' "$marker" > "$dir/lua/core/agent.lua"
  printf 'vendor\n' > "$dir/lua/vendor/json.lua"
  for doc in AGENTS.orchestrator.md AGENTS.subagents.md AGENTS.omarchy.md AGENTS.sandbox.md; do printf 'doc %s\n' "$marker" > "$dir/$doc"; done
  {
    printf 'capabilities %s\ncommit %s\n' "$(printf 'c%.0s' $(seq 1 64))" "$marker"
    wa_lua_tree_files "$dir" | while read -r f; do
      [ -f "$dir/$f" ] && printf '%s  %s\n' "$(sha256sum < "$dir/$f" | awk '{print $1}')" "$f"
    done
  } > "$dir/manifest.txt"
}

STALE=afa07cfd4130ef2b1af7a1d329550e1699170ba1
INSTALLED=81611d2a0000000000000000000000000000beef
NEWER=058588afa171000000000000000000000000cafe
STALE_RECORD=5d7a2ec19000000000000000000000000000dead

# THE SNAPSHOT SHAPE: v81611d2a installed (all four programs), its tree in lua-core in the old format, and a
# rollback/ pair two installs old whose record names a third commit.
INS="$WORK/install"
mkdir -p "$INS/rollback" "$INS/scripts"
cp -a "$ROOT_DIR/scripts/." "$INS/scripts/"
for p in $PROGRAMS; do program "$INS/$p" "$p" "$INSTALLED"; done
printf 'commit=%s\nvia=deploy.sh\nlua_tree=42cf4aa92\n' "$INSTALLED" > "$INS/installed.txt"
old_format_tree "$INS/lua-core" 42cf4aa92
program "$INS/rollback/wa" wa "$STALE"; program "$INS/rollback/wa-sentinel" wa-sentinel "$STALE"
printf 'commit=%s\nbinary_commit=%s\n' "$STALE_RECORD" "$STALE" > "$INS/rollback/installed.txt"
printf 'kept_utc=2026-12-01T01:11:06Z\nreplaced_by=42cf4aa92\n' > "$INS/rollback/kept.txt"
mkdir -p "$WORK/before"; cp -p "$INS"/wa* "$INS/installed.txt" "$WORK/before/"
TREE_BEFORE="$(wa_lua_tree_digest "$INS/lua-core")"
grep -q '^lua_inputs=' "$INS/lua-core/manifest.txt" && bad "the fixture tree is not old-format"

# ---- THE UPDATE, the way deploy.sh and upgrade.sh do it -------------------------------------------------
# deploy.sh: the replaced tree moves to lua-core.prev and a new-format tree takes its place.
mv "$INS/lua-core" "$INS/lua-core.prev"
old_format_tree "$INS/lua-core" newer
printf 'source_commit=%s\nlua_inputs=%s\n' "$NEWER" "$(wa_lua_tree_digest_from_manifest "$INS/lua-core/manifest.txt")" >> "$INS/lua-core/manifest.txt"
# upgrade.sh: its own keep block, with the environment the live invocation in deploy.sh gives it.
BLOCK="$WORK/keep-block.sh"
awk '/# wa-upgrade-keep-pair: begin/{on=1} on{print} /# wa-upgrade-keep-pair: end/{exit}' scripts/upgrade.sh > "$BLOCK"
LIVE="$(awk '/# wa-deploy-upgrade-invocation: begin/{on=1} on{print} /# wa-deploy-upgrade-invocation: end/{exit}' scripts/deploy.sh)"
check 'printf "%s\n" "$LIVE" | grep -q "WA_UPGRADE_REPLACED_LUA_TREE="' \
  "(i) deploy.sh's upgrade.sh invocation does not name the tree it replaced (WA_UPGRADE_REPLACED_LUA_TREE)"
env INSTALL_DIR="$INS" ROOT="$WORK/none" WA_ROLLBACK_PAIR_LIB="$ROOT_DIR/scripts/lib/rollback-pair.sh" \
  WA_UPGRADE_INSTALL_COMMIT="$NEWER" WA_UPGRADE_REPLACED_LUA_TREE="$INS/lua-core.prev" \
  bash -c 'say() { echo "upgrade: $*"; }; TARGET_DIR="$INSTALL_DIR"; . "$1"' _ "$BLOCK" > "$WORK/keep.out" 2>&1
sed 's/^/  keep | /' "$WORK/keep.out"
echo "  kept.txt:"; sed 's/^/  | /' "$INS/rollback/kept.txt"
# upgrade.sh then swaps every program to the newer install.
for p in $PROGRAMS; do program "$INS/$p" "$p" "$NEWER"; done
printf 'commit=%s\nvia=deploy.sh\n' "$NEWER" > "$INS/installed.txt"

# ---- (ii) the stale pair became the install that was replaced ----------------------------------------
for p in wa wa-sentinel; do
  check 'cmp -s "$INS/rollback/$p" "$WORK/before/$p"' "(ii) rollback/$p is not the $p that was installed when the pair was kept (stale pair not replaced)"
done
check 'cmp -s "$INS/rollback/installed.txt" "$WORK/before/installed.txt"' "(ii) rollback/installed.txt is not the record of the install that was kept: $(head -1 "$INS/rollback/installed.txt")"
check '[ "$(wa_lua_tree_digest "$INS/lua-core.prev")" = "$TREE_BEFORE" ]' "(ii) lua-core.prev is not the tree of the install that was kept"
check 'grep -qx "lua_inputs=$TREE_BEFORE" "$INS/rollback/kept.txt"' "(i) kept.txt does not stamp the kept tree's digest (lua_inputs=$TREE_BEFORE)"
check 'grep -qx "replaced_by=$NEWER" "$INS/rollback/kept.txt"' "(ii) kept.txt does not name the install that replaced the pair"
# (iii) every program of the install, from the one list
for p in wa-term wa-operations-supervisor; do
  check 'cmp -s "$INS/rollback/$p" "$WORK/before/$p"' "(iii) rollback/$p was not kept with the pair"
done

# ---- the rollback the rehearsal ran ----------------------------------------------------------------------
OUT="$(bash "$INS/scripts/rollback-node.sh" --install "$INS" --no-restart 2>&1)"; RC=$?
printf '%s\n' "$OUT" | sed 's/^/  rollback | /'
echo "  rollback rc=$RC"
check '[ "$RC" = 0 ]' "(i) rollback-node.sh --install <tmp> --no-restart ended rc=$RC on an old-format kept tree"
check '! printf "%s" "$OUT" | grep -q rollback_lua_unverified' "(i) the rollback says rollback_lua_unverified for a tree we kept ourselves"
check '[ "$(wa_lua_tree_digest "$INS/lua-core")" = "$TREE_BEFORE" ]' "(i) lua-core after the rollback is not the kept tree"
for p in $PROGRAMS; do
  check 'cmp -s "$INS/$p" "$WORK/before/$p"' "(ii/iii) $p after the rollback is not the program of the install that was kept"
done
check '[ ! -s "$WORK/calls.log" ]' "--no-restart called systemctl: $(cat "$WORK/calls.log" 2>/dev/null)"

# ---- (ii) a stale pair holds NOTHING the install it is taken from does not ---------------------------------
# A member and a record from an older install, kept beside an install that holds neither: after the keep the pair is
# exactly that install, so a rollback cannot put a third install's wa-term or record back beside it.
INS4="$WORK/install4"
mkdir -p "$INS4/rollback"
program "$INS4/wa" wa "$INSTALLED"; program "$INS4/wa-sentinel" wa-sentinel "$INSTALLED"
program "$INS4/rollback/wa" wa "$STALE"; program "$INS4/rollback/wa-term" wa-term "$STALE"
printf 'commit=%s\n' "$STALE_RECORD" > "$INS4/rollback/installed.txt"
# R7 ruling 2 (Fable 03/12): an install with NO record is not a verified install, so it replaces nothing (rc 7) ...
( . "$ROOT_DIR/scripts/lib/rollback-pair.sh" && wa_rollback_pair_keep "$INS4" "$NEWER" ) >/dev/null 2>&1; RC4=$?
check '[ "$RC4" = 7 ] && [ -e "$INS4/rollback/wa-term" ] && grep -qx "commit=$STALE_RECORD" "$INS4/rollback/installed.txt"' "(R7) an install with no record replaced the kept pair (rc=$RC4, wanted 7 and the pair untouched)"
# ... and once its record names it, the stale pair becomes exactly that install.
printf 'commit=%s\n' "$INSTALLED" > "$INS4/installed.txt"
( . "$ROOT_DIR/scripts/lib/rollback-pair.sh" && wa_rollback_pair_keep "$INS4" "$NEWER" ) >/dev/null 2>&1
check 'cmp -s "$INS4/rollback/wa" "$INS4/wa" && cmp -s "$INS4/rollback/wa-sentinel" "$INS4/wa-sentinel"' "(ii) the stale pair's wa/wa-sentinel were not replaced by the installed ones"
check '[ ! -e "$INS4/rollback/wa-term" ]' "(ii) a stale rollback/wa-term stayed in a pair taken from an install that holds none"
check 'cmp -s "$INS4/rollback/installed.txt" "$INS4/installed.txt"' "(ii) a stale rollback/installed.txt (commit $STALE_RECORD) stayed beside a pair taken from an install with its own record"

# ---- a hand upgrade.sh run replaces no tree: the tree in place IS the kept one ----------------------------
INS2="$WORK/install2"
mkdir -p "$INS2/scripts"; cp -a "$ROOT_DIR/scripts/." "$INS2/scripts/"
for p in $PROGRAMS; do program "$INS2/$p" "$p" "$INSTALLED"; done
printf 'commit=%s\n' "$INSTALLED" > "$INS2/installed.txt"
old_format_tree "$INS2/lua-core" same
old_format_tree "$INS2/lua-core.prev" older-unrelated
env INSTALL_DIR="$INS2" ROOT="$WORK/none" WA_ROLLBACK_PAIR_LIB="$ROOT_DIR/scripts/lib/rollback-pair.sh" SOURCE_COMMIT="$NEWER" \
  bash -c 'say() { :; }; TARGET_DIR="$INSTALL_DIR"; . "$1"' _ "$BLOCK" >/dev/null 2>&1
for p in $PROGRAMS; do program "$INS2/$p" "$p" "$NEWER"; done
OUT2="$(bash "$INS2/scripts/rollback-node.sh" --install "$INS2" --no-restart 2>&1)"; RC2=$?
check '[ "$RC2" = 0 ]' "(i) a rollback after a binary-only install ended rc=$RC2: $(printf '%s' "$OUT2" | tail -1)"
check '[ "$(sed -n "s/^module //p" "$INS2/lua-core/lua/core/agent.lua")" = same ]' "(i) a binary-only rollback swapped in an unrelated lua-core.prev"

# ---- a stamp no tree here matches is refused with NOTHING changed ----------------------------------------
INS3="$WORK/install3"
mkdir -p "$INS3/rollback" "$INS3/scripts"; cp -a "$ROOT_DIR/scripts/." "$INS3/scripts/"
for p in $PROGRAMS; do program "$INS3/$p" "$p" "$NEWER"; program "$INS3/rollback/$p" "$p" "$INSTALLED"; done
old_format_tree "$INS3/lua-core" current
old_format_tree "$INS3/lua-core.prev" not-the-kept-one
printf 'replaced_by=x\nlua_inputs=%s\n' "$(printf '0%.0s' $(seq 1 64))" > "$INS3/rollback/kept.txt"
OUT3="$(bash "$INS3/scripts/rollback-node.sh" --install "$INS3" --no-restart 2>&1)"; RC3=$?
check '[ "$RC3" = 3 ] && printf "%s" "$OUT3" | grep -q rollback_lua_tree_missing' "(i) a kept stamp no tree matches answered rc=$RC3, not rollback_lua_tree_missing"
check 'grep -q "$NEWER" "$INS3/wa"' "(i) the refused rollback replaced the binary anyway"

# ---- a kept.txt that cannot be written is NOT a kept pair (Fable 20:10Z) --------------------------------
# The pair is already the install (every cmp matches, nothing to copy); only the record cannot be written. The
# keeper must say rc 5, and upgrade.sh's block must name it, never "kept the pair".
INS5="$WORK/install5"
mkdir -p "$INS5"
for p in $PROGRAMS; do program "$INS5/$p" "$p" "$INSTALLED"; done
printf 'commit=%s\n' "$INSTALLED" > "$INS5/installed.txt"
old_format_tree "$INS5/lua-core" ro
( . "$ROOT_DIR/scripts/lib/rollback-pair.sh" && wa_rollback_pair_keep "$INS5" "$NEWER" ) >/dev/null 2>&1
chmod 444 "$INS5/rollback/kept.txt"; chmod 555 "$INS5/rollback"
( . "$ROOT_DIR/scripts/lib/rollback-pair.sh" && wa_rollback_pair_keep "$INS5" "$NEWER" ) >/dev/null 2>&1; RC5=$?
OUT5="$(env INSTALL_DIR="$INS5" ROOT="$WORK/none" WA_ROLLBACK_PAIR_LIB="$ROOT_DIR/scripts/lib/rollback-pair.sh" SOURCE_COMMIT="$NEWER" \
  bash -c 'say() { echo "upgrade: $*"; }; TARGET_DIR="$INSTALL_DIR"; . "$1"' _ "$BLOCK" 2>&1)"
chmod 755 "$INS5/rollback"; chmod 644 "$INS5/rollback/kept.txt"
printf '%s\n' "$OUT5" | sed 's/^/  read-only keep | /'
check '[ "$RC5" = 5 ]' "a read-only rollback dir (kept.txt unwritable) answered rc=$RC5, wanted 5"
check 'printf "%s" "$OUT5" | grep -q "could not keep the pair this install replaces (rc=5)"' "upgrade.sh did not name the unkept pair: $OUT5"
check '! printf "%s" "$OUT5" | grep -q "kept the pair this install replaces in"' "upgrade.sh said the pair was kept when kept.txt could not be written"

if [ "$failed" -gt 0 ]; then
  echo "FAIL test-rollback-kept-tree: $failed of $((checks + failed)) checks failed" >&2
  exit 1
fi
echo "rollback reaches the kept install ok: $checks checks"
