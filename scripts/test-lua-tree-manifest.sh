#!/usr/bin/env bash
# ONE OWNER OF THE `<install>/lua-core/manifest.txt` FORMAT (03/12).
#
#   bash scripts/test-lua-tree-manifest.sh
#
# WHAT WAS MEASURED (avell update rehearsal, _queue/rehearsal-7507789.md RED 2): scripts/deploy.sh staged a
# Lua tree and wrote `capabilities <digest>` / `commit <sha>`; scripts/rollback-node.sh proved the tree it
# restored by `source_commit=` / `lua_inputs=`; and every tree rollback therefore ended
# `rollback_lua_unverified` (exit 5) with the tree correctly restored. Two spellings of one fact, written by
# one owner and read by another.
#
# The claims here:
#   1. the writer emits BOTH shapes, from one call, and the binary's own two header lines are unchanged;
#   2. the digest appended to the manifest is the digest wa_lua_tree_digest answers for the same tree -
#      one fact, two routes, the same 64 hex (and no second pass over the files);
#   3. the reader is in the same file as the writer, and nothing else defines it;
#   4. deploy.sh writes the manifest through the library, and rollback-node.sh sources it.
#
# Hermetic: local scratch trees and Git only. No network, signing, install or node.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
. scripts/lib/lua-tree.sh
. scripts/lib/git-env.sh || exit 1
wa_git_isolate

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-lua-manifest-XXXXXX")" || { echo "test-lua-tree-manifest: no scratch directory" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

checks=0
fail() { echo "FAIL test-lua-tree-manifest: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }

# ---- a fixture tree of the shape a deploy stages -----------------------------------------------
ROOT="$WORK/root"
mkdir -p "$ROOT/lua/core" "$ROOT/lua/vendor"
printf 'module\n' > "$ROOT/lua/core/agent.lua"
printf 'module two\n' > "$ROOT/lua/core/store.lua"
printf 'vendor\n' > "$ROOT/lua/vendor/json.lua"
for doc in AGENTS.orchestrator.md AGENTS.subagents.md AGENTS.omarchy.md AGENTS.sandbox.md; do printf 'doc\n' > "$ROOT/$doc"; done

CAP="$(printf 'c%.0s' $(seq 1 64))"
COMMIT="0123456789abcdef0123456789abcdef01234567"
MASTER_EXPECT="deploy: $CAP / $COMMIT"   # a plain expectation string; nothing below depends on it

# stage_tree <root> <dest> <commit> <capabilities> : the deploy's own three steps, through the library.
stage_tree() {
  local root="$1" dest="$2" commit="$3" capabilities="$4" f inputs
  rm -rf "$dest" && mkdir -p "$dest" || return 1
  {
    wa_lua_tree_manifest_header "$commit" "$capabilities"
    wa_lua_tree_files "$root" | while read -r f; do
      mkdir -p "$dest/$(dirname "$f")" && cp "$root/$f" "$dest/$f" || exit 1
      printf '%s  %s\n' "$(sha256sum < "$root/$f" | awk '{print $1}')" "$f"
    done
  } > "$dest/manifest.txt" || return 2
  inputs="$(wa_lua_tree_digest_from_manifest "$dest/manifest.txt")" || return 3
  [ -n "$inputs" ] || return 4
  wa_lua_tree_manifest_identity "$dest/manifest.txt" "$commit" "$inputs" || return 5
  printf '%s' "$inputs"
}

STAGE="$WORK/install/lua-core.next"
INPUTS="$(stage_tree "$ROOT" "$STAGE" "$COMMIT" "$CAP")"; rc=$?
[ "$rc" = 0 ] || fail "staging the fixture tree failed (rc=$rc: 2 header, 3 digest, 4 empty digest, 5 identity)"
ok

# ---- 1. the binary's header is what it was, and the identity is beside it -----------------------
head -1 "$STAGE/manifest.txt" | grep -qx "capabilities $CAP" || fail "the first header line is not 'capabilities <digest>' (the binary reads it)"
ok
head -2 "$STAGE/manifest.txt" | tail -1 | grep -qx "commit $COMMIT" || fail "the second header line is not 'commit <sha>' (the binary reads it)"
ok
grep -qx "source_commit=$COMMIT" "$STAGE/manifest.txt" || fail "the identity row the rollback reads is not in the manifest"
ok
grep -qx "lua_inputs=$INPUTS" "$STAGE/manifest.txt" || fail "the digest row the rollback reads does not carry the digest that was computed"
ok
case "$INPUTS" in *[!0-9a-f]*|"") fail "the identity digest is not a sha256: $INPUTS" ;; esac
[ ${#INPUTS} -eq 64 ] || fail "the identity digest is ${#INPUTS} hex, not 64"
ok

# ---- 2. one fact, two routes: the manifest's digest IS the tree's digest -----------------------
DIRECT="$(wa_lua_tree_digest "$ROOT")"
[ "$DIRECT" = "$INPUTS" ] || fail "wa_lua_tree_digest ($DIRECT) and the manifest's lua_inputs ($INPUTS) are not the same digest for the same tree"
ok

# ---- 3. the reader is the writer's file, and it is the only one -------------------------------
[ "$(wa_lua_tree_identity "$STAGE")" = "$COMMIT|$INPUTS" ] || fail "the reader does not answer 'commit|inputs' for the tree just staged"
ok
DEFINED="$(grep -rl '^wa_lua_tree_identity()' scripts/ | sort | tr '\n' ' ')"
[ "$DEFINED" = "scripts/lib/lua-tree.sh " ] || fail "wa_lua_tree_identity is not defined in exactly one file: '$DEFINED'"
ok
grep -q '^wa_lua_tree_identity()' scripts/lib/rollback-verify.sh && fail "rollback-verify.sh defines a second reader of the same format"
ok

# A tree that carries no manifest answers NOTHING (a rollback then refuses by name) - never a made-up id.
[ -z "$(wa_lua_tree_identity "$WORK/empty")" ] || fail "a directory with no manifest answered an identity"
ok
# The identity writer refuses an empty or non-hex digest instead of writing a false row (a fresh file, so a
# row found in it can only be one this test's own failed write appended).
printf 'commit %s\n' "$COMMIT" > "$WORK/m.test"
wa_lua_tree_manifest_identity "$WORK/m.test" "$COMMIT" "" 2>/dev/null && fail "an empty digest was written into a manifest"
ok
wa_lua_tree_manifest_identity "$WORK/m.test" "$COMMIT" "zz" 2>/dev/null && fail "a non-hex digest was written into a manifest"
ok
grep -q '^lua_inputs=' "$WORK/m.test" && fail "a refused identity write still appended a row"
ok

# A record for A must not change when the checkout advances to B. Compare it to the
# original schema-1 bytes (path, space, Git blob ID), not to another call to the writer.
repo="$WORK/old tree"
cp -R "$ROOT" "$repo" && mkdir -p "$repo/scripts/lib" "$repo/lua/vendor/sub" || fail 'fixture'
cp scripts/lib/{node-binaries,lua-tree}.sh "$repo/scripts/lib/" || fail 'fixture libraries'
printf 'old sql\n' > "$repo/lua/vendor/sub/old = file.sql"
printf 'ignored\n' > "$repo/lua/core/readme.md"
commit_fixture() {
  git -C "$repo" add -A && git -C "$repo" -c user.name=test -c user.email=test@example.invalid \
    -c commit.gpgsign=false commit -qm fixture && git -C "$repo" rev-parse HEAD
}
git init -q "$repo" || fail 'git init'
first=$(commit_fixture) || fail 'first commit'
expected=$({
  printf '%s\n' 'wasm-agent-lua-tree/1'
  wa_lua_tree_files "$repo" | while IFS= read -r file; do
    oid=$(git -C "$repo" rev-parse "$first:$file") || exit 1
    printf '%s %s\n' "$file" "$oid"
  done
} | wa_node_sha256_stdin) || fail 'reference digest'
[ "$(wa_lua_tree_digest "$repo" "$first")" = "$expected" ] || fail 'schema-1 digest changed'
ok
record="$WORK/record"
write_record() { bash scripts/publish-lua-tree.sh --repo "$repo" --commit "$first" --out "$record" "$@"; }
write_record > "$WORK/before" || fail 'first record'
cp "$record/node-lua-tree.manifest" "$WORK/expected" || fail 'copy reference'
verify_record() { bash scripts/publish-lua-tree.sh --repo "$repo" --verify "$repo" --out "$record"; }
verify_record > "$WORK/verified" && grep -q 'record ok: 8 file(s)' "$WORK/verified" || fail 'complete checkout did not verify'
ok
# The header alone still has the right Git digest after loss of the last row.
for damage in truncated omitted; do
  case "$damage" in
    truncated) head -c "$(( $(wc -c < "$WORK/expected") - 5 ))" "$WORK/expected" ;;
    omitted) sed '$d' "$WORK/expected" ;;
  esac > "$record/node-lua-tree.manifest" || fail 'damage fixture'
  rc=0
  verify_record > "$WORK/error" 2>&1 || rc=$?
  [ "$rc" -eq 5 ] && grep -q 'record_checksum_mismatch:' "$WORK/error" || fail "damaged record not refused: $damage"
  ok
done
cp "$WORK/expected" "$record/node-lua-tree.manifest" || fail 'restore reference'
rm "$repo/lua/vendor/sub/old = file.sql" || fail 'remove SQL'
rc=0
verify_record > "$WORK/error" 2>&1 || rc=$?
[ "$rc" -eq 5 ] && grep -qF 'lua/vendor/sub/old = file.sql' "$WORK/error" || fail 'file containing = was skipped'
ok
second=$(commit_fixture) || fail 'second commit'
[ "$(wa_lua_tree_digest "$repo" "$first")" = "$expected" ] || fail 'an old digest lost a file removed from the checkout'
ok
[ "$(wa_lua_tree_digest "$repo" "$second")" != "$expected" ] || fail 'deletion did not change the digest'
ok
printf 'untracked\n' > "$repo/lua/core/extra.lua"
printf 'different\n' > "$repo/lua/core/agent.lua"
plan=$(write_record --check) || fail 'dry run'
[[ $plan == *'over 8 file(s)'* && $plan == *"lua_inputs: $expected"* ]] || fail 'dry run did not use committed inputs'
ok
write_record > "$WORK/after" || fail 'historical record'
cmp -s "$WORK/expected" "$record/node-lua-tree.manifest" || fail 'moving the checkout changed the frozen record'
ok

# A failed Git producer can still emit bytes. Neither its partial listing
# nor the successful hash of a failed cat-file may become a release record.
mkdir "$WORK/fault" || fail 'fault fixture'
export REAL_GIT
REAL_GIT=$(command -v git) || fail 'no git'
cat > "$WORK/fault/git" <<'FAULT'
#!/usr/bin/env bash
case "$FAULT:${3:-}" in
  list:ls-tree) "$REAL_GIT" "$@"; exit 17 ;;
  truncated:ls-tree) "$REAL_GIT" "$@"; printf 'truncated'; exit 0 ;;
  blob:cat-file) printf 'partial bytes'; exit 17 ;;
esac
exec "$REAL_GIT" "$@"
FAULT
chmod +x "$WORK/fault/git" || fail 'fault shim'
cp "$record/SHA256SUMS" "$WORK/expected.sums" || fail 'save sums'
for fault in list truncated blob; do
  rc=0
  PATH="$WORK/fault:$PATH" FAULT=$fault write_record > "$WORK/error" 2>&1 || rc=$?
  case "$fault" in
    blob) [ "$rc" -eq 5 ] && grep -q 'blob_unreadable:' "$WORK/error" || fail 'failed blob read not refused' ;;
    *) [ "$rc" -eq 2 ] && grep -q 'lua_inputs_unavailable:' "$WORK/error" || fail "bad listing not refused: $fault" ;;
  esac
  cmp -s "$WORK/expected" "$record/node-lua-tree.manifest" && cmp -s "$WORK/expected.sums" "$record/SHA256SUMS" || fail "damaged previous record: $fault"
  ok
done

# ---- 4. the two callers use the library, not their own copy of the format ----------------------
grep -q 'wa_lua_tree_stage "\$ROOT" "\$LUA_STAGE" "\$COMMIT" "\$NEW_DIGEST"' scripts/deploy.sh || fail "deploy.sh does not stage its Lua tree through the library's one stager (wa_lua_tree_stage)"
ok
grep -q 'wa_lua_tree_stage "\$ROOT" "\$dir/lua-core" "\$commit" "\$caps"' scripts/lib/fast-binary.sh || fail "a proof does not stage through the same stager as the deploy"
ok
# THE STAGER WRITES ALL THREE PARTS ITSELF (07/12): the header the binary parses, one row per shipped file, and the
# identity rows the rollback reads - with the SAME digest wa_lua_tree_digest answers for the tree on disk.
STAGED="$WORK/staged-tree"
wa_lua_tree_stage "$PWD" "$STAGED" "$COMMIT" "$(printf 'a%.0s' $(seq 64))" || fail "wa_lua_tree_stage refused this tree"
ok
[ "$(sed -n 1p "$STAGED/manifest.txt")" = "capabilities $(printf 'a%.0s' $(seq 64))" ] && [ "$(sed -n 2p "$STAGED/manifest.txt")" = "commit $COMMIT" ] || fail "the staged manifest does not start with the header the binary parses"
ok
[ "$(grep -cE '^[0-9a-f]{64}  ' "$STAGED/manifest.txt")" = "$(wa_lua_tree_files "$PWD" | wc -l | tr -d ' ')" ] || fail "the staged manifest does not carry one row per shipped file"
ok
[ "$(wa_lua_tree_identity "$STAGED")" = "$COMMIT|$(wa_lua_tree_digest "$PWD")" ] || fail "the staged tree's identity is not the tree's own digest: $(wa_lua_tree_identity "$STAGED")"
ok
wa_lua_tree_stage "$PWD" "$WORK/no-digest" "$COMMIT" "not-a-digest" 2>/dev/null && fail "a tree was staged with a capability digest that is not a sha256"
ok
grep -q 'lib/lua-tree.sh' scripts/rollback-node.sh || fail "rollback-node.sh does not source the library that owns the format"
ok
grep -q 'wa_lua_tree_identity "\$LUA_PREV"' scripts/rollback-node.sh || fail "rollback-node.sh no longer reads the identity of the tree it restores"
ok

echo "lua tree manifest ok: $checks checks"
