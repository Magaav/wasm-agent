#!/usr/bin/env bash
# THE PREVIOUS RELEASE'S BINARY AND SCRIPTS ACCEPT THE NEW lua-core/manifest.txt (C1 read fix 1, Fable 03/12 14:38Z).
#
#   bash scripts/test-lua-manifest-old-binary.sh            # OLD_WA defaults to the node-ae0cd0bcf51e build on disk
#   OLD_WA=/path/to/wa OLD_COMMIT=<sha> bash scripts/test-lua-manifest-old-binary.sh
#
# WHY. C1 (8d52e7c52) appended two rows to the manifest a deploy stages - `source_commit=<sha>` and
# `lua_inputs=<sha256>` - after the `capabilities` / `commit` header and the `<sha256>  <path>` rows. A staged node
# KEEPS its binary across Lua-only updates, so the binary that reads the next manifest is an OLDER build, and so are
# the installed scripts beside it. A reader that choked on two unknown lines would make the node fall back to its
# compiled-in Lua (the binary) or refuse the part (the scripts) - silently running old code.
#
# EVERY READER of <install>/lua-core/manifest.txt (03/12, this tree):
#   rust/wa-host/src/main.rs:91-118   load_lua_tree: `capabilities `, `commit `, else a line with TWO spaces is a file
#                                     row; anything else is skipped. The new rows have no two spaces -> skipped.
#   scripts/lib/lua-part.sh:80-88     wa_lua_part_unpack: capabilities/commit/'' skipped, '*  *' a file row, '*' continue.
#   scripts/lib/lua-part.sh:98        wa_lua_part_interface: sed '^capabilities '.
#   scripts/lua-swap.sh:80,114        sed '^commit ' and grep -c '  ' (file count) - the new rows hold no two spaces.
#   scripts/fleet-install.sh:422      sed '^commit '.
#   scripts/publish-lua-tree.sh:94    sed '^commit '.
#   scripts/lua-part-build.sh:41      sed '^capabilities '.
#   scripts/upgrade.sh:269,776        presence only ([ -f ]).
#   scripts/lib/shipped-manifest.sh:291  the file's sha256 as a whole (any content).
#   scripts/lib/lua-tree.sh:128-136   wa_lua_tree_identity - the NEW reader (rollback-node.sh), and the only one of the rows.
# No Lua module reads it (rg 'manifest' lua/core: only comments, and other manifests).
#
# THE CLAIMS, run against the PREVIOUS release's own bytes (read-only):
#   1. its `wa --lua-tree` accepts the new manifest with the same commit and the same file count as the old shape;
#   2. its `wa --build-info` (installed_tree(), the path every run takes) reports the tree, not `embedded`, and prints
#      no "installed tree ignored" line;
#   3. its scripts/lib/lua-part.sh (git show <old>:...) unpacks a part carrying the new manifest and verifies its
#      interface;
#   4. a manifest with an unsafe row is still refused by that binary (the row can tell accept from ignore).
# Scratch home and scratch tree only; nothing installed, nothing under ~/.local/bin read or written.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
. scripts/lib/lua-tree.sh

OLD_WA="${OLD_WA:-/var/tmp/rehearse-7507789/run1/binsrc/wa}"
OLD_COMMIT="${OLD_COMMIT:-ae0cd0bcf51eb75e7c8502b61d7a930a24819055}"
# the x86_64 pin of node-ae0cd0bcf51e.manifest: the bytes are the release's, not a rebuild
OLD_SHA="${OLD_SHA:-acc3ef309af5ed485bdbfa3a5735e40193acb650a252ba3510ad8e675b4a1922}"

checks=0
fail() { echo "FAIL test-lua-manifest-old-binary: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }

[ -x "$OLD_WA" ] || fail "old_binary_missing: $OLD_WA (set OLD_WA to the previous release's wa)"
got="$(sha256sum < "$OLD_WA" | awk '{print $1}')"
[ "$got" = "$OLD_SHA" ] || fail "old_binary_not_the_release: $OLD_WA is $got, node-${OLD_COMMIT:0:12} pins $OLD_SHA"
ok
git cat-file -e "${OLD_COMMIT}^{commit}" 2>/dev/null || fail "old_commit_unknown: $OLD_COMMIT is not in this repository"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-old-manifest-XXXXXX")" || fail "no scratch directory"
trap 'rm -rf "$WORK"' EXIT
export WASM_AGENT_HOME="$WORK/home" HOME="$WORK/home" WA_INSTALL_DIR="$WORK/install" WASM_AGENT_LUA_ROOT=''
mkdir -p "$WASM_AGENT_HOME" "$WA_INSTALL_DIR"

CAP="$("$OLD_WA" --capability-digest 2>/dev/null | tr -d '[:space:]')"
printf '%s' "$CAP" | grep -qE '^[0-9a-f]{64}$' || fail "the old binary states no capability digest ($CAP)"
ok

# The OLD release's own Lua tree, staged the way deploy.sh stage_lua_tree does it (header, rows, then identity).
SRC="$WORK/src"
mkdir -p "$SRC"
git archive "$OLD_COMMIT" lua/core lua/vendor AGENTS.orchestrator.md AGENTS.subagents.md AGENTS.omarchy.md AGENTS.sandbox.md \
  | tar -x -C "$SRC" || fail "cannot read the old tree out of git"
stage() { # <dest> <with identity: yes|no>
  local dest="$1" f inputs
  rm -rf "$dest" && mkdir -p "$dest" || return 1
  {
    wa_lua_tree_manifest_header "$OLD_COMMIT" "$CAP"
    wa_lua_tree_files "$SRC" | while read -r f; do
      [ -f "$SRC/$f" ] || continue
      mkdir -p "$dest/$(dirname "$f")" && cp "$SRC/$f" "$dest/$f" || exit 1
      printf '%s  %s\n' "$(sha256sum < "$SRC/$f" | awk '{print $1}')" "$f"
    done
  } > "$dest/manifest.txt" || return 2
  [ "$2" = yes ] || return 0
  inputs="$(wa_lua_tree_digest_from_manifest "$dest/manifest.txt")" || return 3
  wa_lua_tree_manifest_identity "$dest/manifest.txt" "$OLD_COMMIT" "$inputs" || return 4
}
stage "$WORK/old-shape" no || fail "staging the old-shape tree failed"
stage "$WA_INSTALL_DIR/lua-core" yes || fail "staging the new-shape tree failed"
NEW_TREE="$WA_INSTALL_DIR/lua-core"
grep -q '^source_commit=' "$NEW_TREE/manifest.txt" && grep -q '^lua_inputs=' "$NEW_TREE/manifest.txt" \
  || fail "the staged manifest does not carry the new rows, so this row proves nothing"
ok

# ---- 1. --lua-tree: same answer for both shapes -------------------------------------------------
old_answer="$(WA_LUA_TREE="$WORK/old-shape" "$OLD_WA" --lua-tree 2>&1)" || fail "old binary refused the OLD-shape tree: $old_answer"
new_answer="$(WA_LUA_TREE="$NEW_TREE" "$OLD_WA" --lua-tree 2>&1)" || fail "old binary refused the NEW manifest: $new_answer"
case "$new_answer" in "installed lua tree: commit $OLD_COMMIT ("*) ;; *) fail "old binary, new manifest: $new_answer" ;; esac
ok
n_old="$(printf '%s' "$old_answer" | sed -n 's/.*(\([0-9]*\) files).*/\1/p')"
n_new="$(printf '%s' "$new_answer" | sed -n 's/.*(\([0-9]*\) files).*/\1/p')"
[ -n "$n_new" ] && [ "$n_old" = "$n_new" ] || fail "file count differs: old shape $n_old, new shape $n_new"
ok
echo "  old binary node-${OLD_COMMIT:0:12}, NEW manifest: $new_answer"

# ---- 2. --build-info: the tree every run loads ----------------------------------------------------
info="$(WA_LUA_TREE="$NEW_TREE" "$OLD_WA" --build-info 2>&1)" || fail "--build-info failed: $info"
printf '%s\n' "$info" | grep -q "^lua_tree=$OLD_COMMIT$" || fail "the old binary did not load the new-manifest tree: $(printf '%s' "$info" | grep -E '^lua_tree|ignored')"
ok
printf '%s' "$info" | grep -q 'installed tree ignored' && fail "the old binary ignored the tree: $info"
ok
echo "  $(printf '%s\n' "$info" | grep '^lua_tree=') $(printf '%s\n' "$info" | grep '^lua_tree_digest=' | cut -c1-32)..."

# ---- 3. the OLD scripts: lua-part.sh at the old commit -------------------------------------------
git show "$OLD_COMMIT:scripts/lib/lua-part.sh" > "$WORK/old-lua-part.sh" || fail "no lua-part.sh at $OLD_COMMIT"
PART="$WORK/lua-core-part.tar.gz"
( cd "$NEW_TREE" && tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -czf "$PART" manifest.txt lua AGENTS.*.md ) \
  || fail "cannot pack the part"
printf 'lua-core %s %s interface=%s\n' "$(sha256sum < "$PART" | awk '{print $1}')" "$(wc -c < "$PART" | tr -d '[:space:]')" "$CAP" > "$WORK/components.lock"
out="$(bash -c '. "$1"; wa_lua_part_unpack "$2" "$3" "$4" && wa_lua_part_interface "$4" "$5"' _ \
  "$WORK/old-lua-part.sh" "$PART" "$WORK/components.lock" "$WORK/unpacked" "$CAP" 2>&1)" \
  || fail "the old lua-part.sh refused a part with the new manifest: $out"
ok
[ -f "$WORK/unpacked/lua/core/init.lua" ] || fail "the old lua-part.sh unpacked nothing"
ok
echo "  old scripts/lib/lua-part.sh: unpack + interface accept the new manifest"

# ---- 4. the binary still refuses what it must (accept is not ignore) -----------------------------
cp -a "$NEW_TREE" "$WORK/bad"
printf '%s  %s\n' "$(printf '%064d' 0)" "../escape.lua" >> "$WORK/bad/manifest.txt"
# --lua-tree exits 0 either way and says which copy it would run: a refused tree is "compiled-in lua core (<why>)".
bad="$(WA_LUA_TREE="$WORK/bad" "$OLD_WA" --lua-tree 2>&1)"
case "$bad" in *"unsafe path ../escape.lua"*) ;; *) fail "old binary did not refuse an unsafe row: $bad" ;; esac
ok

echo "test-lua-manifest-old-binary: ok ($checks checks; node-${OLD_COMMIT:0:12} reads the manifest with source_commit=/lua_inputs= - no sibling identity.txt needed)"
