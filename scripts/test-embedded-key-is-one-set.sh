#!/usr/bin/env bash
# ONE KEY DECIDES COVER, SKIP AND INSTALL (mission embedded-key-is-one-set, 03/12).
#
# MEASURED on health-green 7507789: the release lane wrote "covered: node-ae0cd0bcf51e covers the compiled
# inputs of 7507789279a6" - and ae0cd0bc..7507789 changes four EMBEDDED lua files (conform/land/mission/
# spend.lua), so that release would have shipped v0.1.4 named for 7507789 carrying ae0cd0bc's program. The
# cause is a decision keyed on wa_compiled_inputs_digest, which cannot see anything the binary embeds.
#
# This row holds the three facts the fix rests on, against real commits of this repository:
#   1. a Lua-only commit has the SAME compiled-inputs digest (the old rule's blindness) and a DIFFERENT
#      binary-inputs digest (the one key: not covered, so it builds);
#   2. a docs-only commit has the same binary-inputs digest (covered);
#   3. the release manifest records binary_inputs= as its own row - and a manifest without it cannot serve a
#      cover, because the row is what the search compares.
# Hermetic: git and a temp dir only; no cargo, no network, no release.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/lib/node-binaries.sh"
. "$ROOT/scripts/lib/lua-tree.sh"
. "$ROOT/scripts/lib/git-env.sh" >/dev/null 2>&1 || true
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 1 ]; then printf '  ok   %s\n' "$2"; else failed=$((failed + 1)); printf '  FAIL %s%s\n' "$2" "${3:-}"; fi; }

W="$(mktemp -d "${TMPDIR:-/tmp}/embedded-key-XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT INT TERM
R="$W/repo"
git init -q "$R" && git -C "$R" config user.email t@t && git -C "$R" config user.name t || exit 2
mkdir -p "$R/rust/wa-host" "$R/lua/core" "$R/lua/vendor" "$R/docs" "$R/scripts/lib"
cp "$ROOT/scripts/lib/node-binaries.sh" "$R/scripts/lib/node-binaries.sh"
# the build that decides what is embedded, with the roots this repository really uses
cat > "$R/rust/wa-host/build.rs" <<'RS'
fn generate_embedded() {
    let root = std::path::PathBuf::from("x");
    let _a = root.join("lua/core");
    let _b = root.join("lua/vendor");
    let _c = root.join("AGENTS.orchestrator.md");
}
RS
printf -- '-- core\n' > "$R/lua/core/agent.lua"
printf 'note\n' > "$R/AGENTS.orchestrator.md"
printf 'docs\n' > "$R/docs/one.md"
git -C "$R" add -A && git -C "$R" commit -qm base
BASE=$(git -C "$R" rev-parse HEAD)

# 1. A LUA-ONLY COMMIT after the base: the old key is blind, the one key is not.
printf -- '-- core, edited\n' > "$R/lua/core/agent.lua"
git -C "$R" commit -qam 'lua only'
LUA_ONLY=$(git -C "$R" rev-parse HEAD)
if [ "$(wa_compiled_inputs_digest "$R" "$BASE")" = "$(wa_compiled_inputs_digest "$R" "$LUA_ONLY")" ]; then
  ok 1 "a Lua-only commit has the SAME compiled-inputs digest as its parent (the old key cannot see it)"
else
  ok 0 "a Lua-only commit has the same compiled-inputs digest as its parent"
fi
if [ "$(wa_binary_inputs_digest "$R" "$BASE")" != "$(wa_binary_inputs_digest "$R" "$LUA_ONLY")" ]; then
  ok 1 "and a DIFFERENT binary-inputs digest: the one key says NOT covered, so it builds"
else
  ok 0 "and a different binary-inputs digest" "the two are equal"
fi

# ...and a NOTES-only commit is the same fact (the notes are model-facing text the binary embeds).
printf 'note, edited\n' > "$R/AGENTS.orchestrator.md"
git -C "$R" commit -qam 'notes only'
NOTES_ONLY=$(git -C "$R" rev-parse HEAD)
if [ "$(wa_binary_inputs_digest "$R" "$LUA_ONLY")" != "$(wa_binary_inputs_digest "$R" "$NOTES_ONLY")" ]; then
  ok 1 "a NOTES-only commit changes the one key too"
else
  ok 0 "a notes-only commit changes the one key"
fi

# 2. A DOCS-ONLY COMMIT on top: covered.
printf 'docs, edited\n' > "$R/docs/one.md"
git -C "$R" commit -qam 'docs only'
DOCS_ONLY=$(git -C "$R" rev-parse HEAD)
if [ "$(wa_binary_inputs_digest "$R" "$NOTES_ONLY")" = "$(wa_binary_inputs_digest "$R" "$DOCS_ONLY")" ]; then
  ok 1 "a docs-only commit has the SAME binary-inputs digest: it IS covered by the build before it"
else
  ok 0 "a docs-only commit has the same binary-inputs digest"
fi

# 3. the manifest records the row, and a manifest without it cannot cover.
manifest="$W/node-$DOCS_ONLY.manifest"
{
  echo 'schema=wasm-agent-node-binaries/1'
  echo "source_commit=$DOCS_ONLY"
  echo "compiled_inputs=$(wa_compiled_inputs_digest "$R" "$DOCS_ONLY")"
  echo "lua_inputs=$(wa_lua_tree_digest "$R" "$DOCS_ONLY")"
  echo "binary_inputs=$(wa_binary_inputs_digest "$R" "$DOCS_ONLY")"
} > "$manifest"
if [ "$(wa_node_manifest_value "$manifest" lua_inputs)" = "$(wa_lua_tree_digest "$R" "$DOCS_ONLY")" ]; then
  ok 1 "the manifest lua_inputs= row is the commit Lua tree (the half a tree-less door reads)"
else
  ok 0 "the manifest lua_inputs= row is the commit Lua tree"
fi
if [ "$(wa_node_manifest_value "$manifest" binary_inputs)" = "$(wa_binary_inputs_digest "$R" "$DOCS_ONLY")" ]; then
  ok 1 "the manifest binary_inputs= row is the commit's one key"
else
  ok 0 "the manifest binary_inputs= row is the commit's one key"
fi
grep -q 'echo "binary_inputs=' "$ROOT/scripts/publish-node-binaries.sh" \
  && ok 1 "and the publisher writes that row" || ok 0 "the publisher writes that row"
# The cover has ONE owner since 03/12 (wa_node_manifest_covers): an embedded node compares binary_inputs= (and
# lua_inputs=); a staged-tree node compares compiled_inputs= alone on purpose (its Lua comes from the staged tree).
grep -q 'wa_node_manifest_value "$manifest" binary_inputs' "$ROOT/scripts/lib/node-binaries.sh" \
  && ok 1 "the cover compares that row for an embedded node (not compiled_inputs alone)" || ok 0 "the cover compares that row"
# THE RECORD CARRIES BOTH ROWS, EACH FROM ITS OWN FUNCTION (2026-12-03), and rule 1 reads the one its node
# kind means. Asserting only that some full digest is written was the weaker claim that let the two names
# drift apart in the first place, so this checks both rows and the reader that picks between them.
_deploy="$ROOT/scripts/deploy.sh"
_rows=0
grep -q 'compiled_inputs) _want="$(wa_compiled_inputs_digest' "$_deploy" && _rows=$((_rows + 1))
grep -q 'binary_inputs) _want="$(wa_binary_inputs_digest' "$_deploy" && _rows=$((_rows + 1))
if [ "$_rows" = 2 ] && grep -q 'wa_node_installed_row "$install" "$row"' "$ROOT/scripts/lib/node-binaries.sh"; then
  ok 1 "the install record writes compiled_inputs= and binary_inputs=, each from its own function, and rule 1 reads the row its kind means"
else
  ok 0 "the install record writes both rows from their own functions" "rows found: $_rows"
fi

printf 'embedded key is one set: %d checks, %d failed\n' "$checks" "$failed"
[ "$failed" = 0 ] || exit 1
exit 0
