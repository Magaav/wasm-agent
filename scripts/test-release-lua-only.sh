#!/usr/bin/env bash
# scripts/release-lua-only.sh - which step set does a release need? A decision for `wa factory release`, never a
# publisher (the cut is the one release path: scripts/test-one-release-path.sh).
#
# WHAT THIS CAN FAIL ON:
#   * a commit a published release holds completely is not answered `covered`;
#   * a one-Lua-file commit over a published host program is not answered `lua_only` (the cut then cross-builds for
#     nothing - 320-359 s measured 08/12);
#   * a change to the host program, or a moved components.lock, is answered lua_only instead of exit 3;
#   * it writes anything at all: it is a question.
#
# Hermetic: the channel is a stub directory (WA_NODE_BINARIES_URL), the repository a throwaway clone of HEAD.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-release-lua-only.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
checks=0 failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 0 ]; then :; else failed=$((failed + 1)); printf 'FAIL %s\n' "$2"; fi; }
has() { printf '%s' "$1" | grep -qF -- "$2"; }

git -C "$ROOT" rev-parse HEAD >/dev/null 2>&1 || { echo 'release lua only: SKIP (no git here)'; exit 0; }
REPO="$WORK/repo"
git clone -q --shared "$ROOT" "$REPO" 2>/dev/null || git clone -q "$ROOT" "$REPO"
git -C "$REPO" checkout -q --detach "$(git -C "$ROOT" rev-parse HEAD)"
git -C "$REPO" config user.email t@t; git -C "$REPO" config user.name t
BASE="$(git -C "$REPO" rev-parse HEAD)"
S="$ROOT/scripts"
. "$S/lib/node-binaries.sh"

CH="$WORK/channel" TAG="node-${BASE:0:12}"
mkdir -p "$CH/$TAG"
printf '%s\n' "$TAG" > "$CH/releases.txt"
key="$(wa_node_cover_key "$REPO" "$BASE")"; read -r _k BIN LUA <<<"$key"
COMP="$(wa_compiled_inputs_digest "$REPO" "$BASE")"
TREE=$(git -C "$REPO" rev-parse "$BASE^{tree}")
ORIGINAL="$CH/$TAG/$TAG.manifest"
printf 'schema=wasm-agent-node-binaries/1\nsource_commit=%s\nsource_tree=%s\ncompiled_inputs=%s\nlua_inputs=%s\nbinary_inputs=%s\n' "$BASE" "$TREE" "$COMP" "$LUA" "$BIN" > "$ORIGINAL"
export WA_NODE_BINARIES_URL="$CH" WA_RELEASE_MANIFEST_CACHE="$WORK/cache"

# Fixture for the public channel, independent of the node manifest above.
mkdir "$WORK/bin"
cat > "$WORK/bin/curl" <<'SH'
#!/usr/bin/env bash
case "${*: -1}" in
  https://api.github.com/repos/Magaav/wasm-agent/releases/latest)
    [ "${LATEST_JSON:-}" != unavailable ] || exit 22
    printf '%s\n' "$LATEST_JSON" ;;
  *) exit 1 ;;
esac
SH
# Never use the runner's GitHub login for the local Latest fixture.
printf '%s\n' '#!/bin/sh' '[ "$1" = --version ]' > "$WORK/bin/gh"
chmod +x "$WORK/bin/curl" "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"
# Use the exact checkout bytes for the release's Windows installer, not the
# LF-only git blob. No live requests: the fixture supplies GitHub's inventory.
inventory() {
  jq -cn --arg pin "sha256:$1" '{tag_name:"v0.1.24",draft:false,prerelease:false,
    assets:(["install-windows.ps1","wa-windows-x64.zip","wa-windows-x64.zip.sha256","SHA256SUMS","SHA256SUMS.sig"]
      | map({name:.,state:"uploaded",size:1,digest:$pin}))}'
}
LATEST_JSON=$(inventory "$(sha256sum "$REPO/scripts/install-windows.ps1" | cut -d' ' -f1)")
export LATEST_JSON

commit_with() {
  printf '%s\n' "$2" >> "$REPO/$1"; git -C "$REPO" add "$1"; git -C "$REPO" commit -qm "probe $1"; git -C "$REPO" rev-parse HEAD
  git -C "$REPO" checkout -q --detach "$BASE"
}
run() { bash "$S/release-lua-only.sh" --repo "$REPO" "$@" 2>&1; }
before="$(cd "$REPO" && git status --porcelain | wc -l)"

out="$(run --commit "$BASE")"; rc=$?
ok $([ $rc = 0 ] && has "$out" "covered: $TAG" && echo 0 || echo 1) "a commit the release holds completely is covered: $out"

LUAC="$(commit_with lua/core/factory_door.lua '-- probe')"
out="$(run --commit "$LUAC")"; rc=$?
ok $([ $rc = 0 ] && has "$out" "lua_only: $TAG" && has "$out" "0 component bytes" && echo 0 || echo 1) "a one-Lua-file commit over a published host program is lua_only (rc=$rc): $out"

# Give the metadata tip the next version while the earlier node manifest
# still covers the host program. Only the public channel changes per case.
sed -i 's/^M.PRODUCT_VERSION = .*/M.PRODUCT_VERSION = "0.1.25"/' "$REPO/lua/core/build_identity.lua"
git -C "$REPO" add lua/core/build_identity.lua
META="$(commit_with releases/index-linux.json '')"
out="$(LATEST_JSON="$(jq -c '.assets=[]' <<< "$LATEST_JSON")" run --commit "$META")"; rc=$?
ok $([ $rc = 3 ] && has "$out" 'GitHub Latest v0.1.24 lacks Windows client assets: install-windows.ps1 wa-windows-x64.zip wa-windows-x64.zip.sha256' && echo 0 || echo 1) "a Linux-only Latest needs a public client cut (rc=$rc): $out"
out="$(run --commit "$META")"; rc=$?
ok $([ $rc = 0 ] && has "$out" "lua_only: $TAG" && echo 0 || echo 1) "complete Latest keeps the Lua-only optimization on the metadata tip (rc=$rc): $out"
stale=$(inventory "$(printf '%064d' 0)")
for target in "$BASE" "$META"; do
  out="$(LATEST_JSON="$stale" run --commit "$target")"; rc=$?
  ok $([ $rc = 3 ] && has "$out" "installer digest differs from ${target:0:12}" && echo 0 || echo 1) "stale installer is not covered or Lua-only (rc=$rc): $out"
done
for unknown in unavailable '{"tag_name":"v0.1.24"}'; do
  out="$(LATEST_JSON="$unknown" run --commit "$META")"; rc=$?
  ok $([ $rc = 0 ] && has "$out" "lua_only: $TAG" && echo 0 || echo 1) "unknown Latest is not evidence of a gap (rc=$rc): $out"
done

# Put each script edit below the Lua tip: published host coverage can
# predate wiring already on main, even when the latest commit is pure Lua.
for path in scripts/install-windows.ps1 scripts/terminal-profile.ps1 scripts/lib/release-package.ps1 assets/terminal/profile.json scripts/lib/windows-bash.ps1 scripts/release/install.ps1 scripts/stage-windows-client.py scripts/publish-linux-channel.sh scripts/install.sh scripts/test-linux-channel.sh; do
  probe='# probe'
  [[ "$path" != *.ps1 ]] || probe=$'# probe\r'
  WIRINGC="$(commit_with "$path" "$probe")"
  git -C "$REPO" checkout -q --detach "$WIRINGC"
  TIP="$(commit_with lua/core/factory_door.lua '-- probe')"
  # Hold the public digest current to isolate the wiring comparison below.
  installer=$(git -C "$REPO" cat-file --filters "$TIP:scripts/install-windows.ps1" | sha256sum)
  out="$(LATEST_JSON="$(inventory "${installer%% *}")" run --commit "$TIP")"; rc=$?
  if [ "$path" = scripts/test-linux-channel.sh ]; then
    ok $([ $rc = 0 ] && has "$out" "lua_only: $TAG" && echo 0 || echo 1) "unrelated test keeps the Lua-only optimization (rc=$rc): $out"
  else
    ok $([ $rc = 3 ] && has "$out" "not_lua_only: public installer/release wiring" && echo 0 || echo 1) "$path needs a compiled cut (rc=$rc): $out"
  fi
done

host="$(git -C "$REPO" ls-tree -r --name-only "$BASE" -- rust/wa-host/src | grep '\.rs$' | head -1)"
RUSTC="$(commit_with "$host" '// probe')"
out="$(run --commit "$RUSTC")"; rc=$?
ok $([ $rc = 3 ] && has "$out" "not_lua_only" && echo 0 || echo 1) "a host change is not Lua-only (rc=$rc): $out"

# components.lock is itself a compiled input: it fails the compiled cover before the lock comparison - either way 3.
LOCKC="$(commit_with components.lock '# probe')"
out="$(run --commit "$LOCKC")"; rc=$?
ok $([ $rc = 3 ] && has "$out" "not_lua_only" && echo 0 || echo 1) "a moved components.lock is not Lua-only (rc=$rc): $out"

# Cache hits must identify a single source, not just assert the requested
# digest. Mutate only the throwaway cache; keep the channel fixture intact.
cached="$WORK/cache/$TAG.manifest"
reject_cache() {
  local label=$1 target=$2 output status
  output=$(run --commit "$target"); status=$?
  ok "$([ "$status" = 3 ] && has "$output" 'not_lua_only:' && echo 0 || echo 1)" "$label (rc=$status): $output"
}
sed "s/^source_commit=.*/source_commit=$LUAC/" "$ORIGINAL" > "$cached"
reject_cache 'another source under this tag' "$LUAC"
sed "s/^source_tree=.*/source_tree=$(git -C "$REPO" rev-parse "$LUAC^{tree}")/" "$ORIGINAL" > "$cached"
reject_cache 'stale source tree on an otherwise exact hit' "$BASE"
sed '/^source_tree=/d' "$ORIGINAL" > "$cached"
reject_cache 'unknown source tree' "$LUAC"
sed 's|^schema=.*|schema=other/1|' "$ORIGINAL" > "$cached"
reject_cache 'unrecognized manifest' "$BASE"
for field in source_commit compiled_inputs binary_inputs lua_inputs; do
  cp "$ORIGINAL" "$cached"
  printf '%s=conflict\n' "$field" >> "$cached"
  reject_cache "ambiguous $field" "$LUAC"
done
# Correct source, wrong recorded inputs: these claims would otherwise skip
# the host build or misreport the published Lua tree.
changed_host=$(wa_compiled_inputs_digest "$REPO" "$RUSTC")
sed "s/^compiled_inputs=.*/compiled_inputs=$changed_host/" "$ORIGINAL" > "$cached"
reject_cache 'source does not build the requested host' "$RUSTC"
read -r _ changed_bin changed_lua <<< "$(wa_node_cover_key "$REPO" "$LUAC")"
sed "s/^binary_inputs=.*/binary_inputs=$changed_bin/;s/^lua_inputs=.*/lua_inputs=$changed_lua/" "$ORIGINAL" > "$cached"
reject_cache 'source does not embed the requested Lua' "$LUAC"
# Older manifests can prove the host without claiming embedded coverage.
sed '/^binary_inputs=/d; /^lua_inputs=/d' "$ORIGINAL" > "$cached"
out=$(run --commit "$LUAC"); rc=$?
ok "$([ "$rc" = 0 ] && has "$out" "lua_only: $TAG" && echo 0 || echo 1)" "legacy compiled-only evidence still works: $out"
sed '/^binary_inputs=/d' "$ORIGINAL" > "$cached"
reject_cache 'partial embedded key' "$LUAC"
sed 's/^binary_inputs=.*/binary_inputs=invalid=key/' "$ORIGINAL" > "$cached"
reject_cache 'malformed embedded key' "$LUAC"
sed "s/^binary_inputs=.*/binary_inputs=$changed_bin/" "$ORIGINAL" > "$cached"
reject_cache 'contradictory embedded fields on a staged match' "$LUAC"
# An unusable newest entry must not hide an older valid host.
printf 'node-%s\n%s\n' "${LUAC:0:12}" "$TAG" > "$CH/releases.txt"
cp "$cached" "$WORK/cache/node-${LUAC:0:12}.manifest"
cp "$ORIGINAL" "$cached"
out=$(run --commit "$LUAC"); rc=$?
ok "$([ "$rc" = 0 ] && has "$out" "lua_only: $TAG" && echo 0 || echo 1)" "scan past a mismatched tag: $out"
printf '%s\n' "$TAG" > "$CH/releases.txt"
cp "$ORIGINAL" "$cached"

after="$(cd "$REPO" && git status --porcelain | wc -l)"
ok $([ "$before" = "$after" ] && [ ! -e "$REPO/.git/wa-factory/artifacts.tsv" ] && echo 0 || echo 1) "it is a question: nothing is written in the repository"

# The cut is the one release path. Ignore the git diff pathspec continuations:
# those are filenames to compare, not commands to run.
ok $(grep -vE '^[[:space:]]*#|^[[:space:]]+scripts/.*\\$' "$S/release-lua-only.sh" | grep -qE 'publish-(lua-tree|node-binaries|artifacts-branch|linux-channel)\.sh|release-linux\.sh|gh release' && echo 1 || echo 0) "it runs no publisher and no gh release"

if [ "$failed" -gt 0 ]; then printf 'release lua only: %s of %s checks FAILED\n' "$failed" "$checks"; exit 1; fi
printf 'release lua only ok (%s checks)\n' "$checks"
