#!/usr/bin/env bash
# Local Git objects, stand-in release downloads, and an empty component cache.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/scripts/lib/scratch-home.sh"
. "$ROOT/scripts/lib/node-binaries.sh"
. "$ROOT/scripts/lib/release-completeness.sh"
. "$ROOT/scripts/lib/deploy-components.sh"
W=$(wa_test_workdir "$(wa_scratch_root wa-linux-index-gate)" run)
trap 'rm -rf -- "$W"' EXIT
export HOME="$W/home" WASM_AGENT_HOME="$W/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
repo="$W/repo"; shelf="$W/shelf"
mkdir -p "$HOME" "$repo/lua/core" "$repo/releases" "$shelf"
git -C "$repo" init -q
commit() { git -C "$repo" add -A; git -C "$repo" -c user.name=fixture -c user.email=fixture@invalid commit -qm "$1"; }
reject() {
  local reason="$1" log; shift
  if log=$("$@" 2>&1) || [[ "$log" != *"$reason"* ]]; then
    printf 'FAIL expected %s: %s\n' "$reason" "$log" >&2; exit 1
  fi
}
identity="$repo/lua/core/build_identity.lua"
printf 'M.PRODUCT_VERSION = "1.2.3"\nreturn M\n' > "$identity"
for name in alpha alpha-long; do printf '{}\n' > "$shelf/$name.json"; done
printf abc > "$shelf/alpha.wasm"
printf abcdefghijklm > "$shelf/alpha-long.wasm"
for name in alpha alpha-long; do
  printf '%s %s %s\n' "$name" "$(wa_release_sha256_stdin < "$shelf/$name.wasm")" "$(wc -c < "$shelf/$name.wasm")"
done > "$repo/components.lock"
cp "$repo/components.lock" "$shelf/"
commit source
source_sha=$(git -C "$repo" rev-parse HEAD)
expected_tag=$(wa_release_components_tag "$repo" "$source_sha")
printf '{"schema":"wasm-agent-linux-release-index","schema_version":1,"releases":[{"commit":"%s"}]}\n' "$source_sha" > "$repo/releases/index-linux.json"
printf 'M.PRODUCT_VERSION = "1.2.4"\nreturn M\n' > "$identity"
commit pure-index
index_sha=$(git -C "$repo" rev-parse HEAD)
[[ $(wa_node_index_source "$repo" "$index_sha") = "$source_sha" ]]
# Exercise resolver routing without touching GitHub; ordinary digest fallback must see the original SHA.
(
  unset WA_DEPLOY_BINARY_SOURCE
  wa_node_cache_root() { printf '%s/cache\n' "$W"; }
  wa_node_binary_download() { [[ $2 = "$source_sha" ]] || return 8; printf '%s/binaries\n' "$W"; }
  wa_node_release_digest_search() { printf 'digest fallback %s\n' "$2"; return 8; }
  out=$(wa_node_binary_source_resolve "$repo" "$index_sha" x86_64-unknown-linux-gnu)
  [[ "$out" == *"release_commit=$source_sha"* ]]
  printf '%s\n' '-- actual edit' >> "$identity"
  commit drift
  drift=$(git -C "$repo" rev-parse HEAD)
  reject '' wa_node_index_source "$repo" "$drift"
  reject "digest fallback $drift" wa_node_binary_source_resolve "$repo" "$drift" x86_64-unknown-linux-gnu
)
git -C "$repo" checkout -q --detach "$index_sha"
chmod +x "$identity"; commit mode-drift
reject '' wa_node_index_source "$repo" "$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q --detach "$index_sha"
printf 'new code\n' > "$repo/lua/core/other.lua"
commit tree-drift
reject '' wa_node_index_source "$repo" "$(git -C "$repo" rev-parse HEAD)"
printf 'ok index+version resolves; code and mode drift do not\n'
# The function copies only the names the gate asked for and can simulate an
# incomplete release even when the tool reports success for other assets.
gh() {
  [[ $1 = release && $2 = download && $3 = "$expected_tag" && $4 = --repo && $6 = --dir ]] || return 2
  local dest=$7; shift 7
  while (($#)); do
    [[ $1 = --pattern ]] || return 2
    if [[ -f "$shelf/$2" ]]; then cp "$shelf/$2" "$dest/$2" || return 2; fi
    shift 2
  done
}
check() { wa_release_verify_components "$repo" "$source_sha" example/repo; }
# A dirty publisher worktree is not the lock used by the gate.
printf 'not the release lock\n' > "$repo/components.lock"
check
mv "$shelf/alpha-long.json" "$W/descriptor"
reject 'component_release_missing:' check
mv "$W/descriptor" "$shelf/alpha-long.json"
( gh() { return 1; }; reject 'component_release_unavailable:' check )
cp "$shelf/alpha.wasm" "$W/alpha"
cp "$shelf/alpha-long.wasm" "$W/alpha-long"
cp "$W/alpha-long" "$shelf/alpha.wasm"; cp "$W/alpha" "$shelf/alpha-long.wasm"
reject 'component_size_mismatch:' check
# A 3-byte asset may not match the 13-byte pin via a suffix/prefix lookup.
cp "$W/alpha" "$shelf/alpha.wasm"
reject 'alpha-long.wasm has 3 bytes, expected 13' check
cp "$W/alpha-long" "$shelf/alpha-long.wasm"
printf abd > "$shelf/alpha.wasm"
reject 'component_hash_mismatch:' check
cp "$W/alpha" "$shelf/alpha.wasm"
check
# Real deploy component fetch with no cache; verify bytes handed to staging.
cp "$shelf/components.lock" "$repo/components.lock"
export WA_COMPONENT_RELEASE_URL="file://$shelf"
for name in alpha alpha-long; do
  dir=$(wa_component_download "$repo" "$name" "$W/empty-cache-$name")
  cmp "$dir/$name.wasm" "$shelf/$name.wasm"
  [[ -f "$dir/.complete" ]]
  WA_DEPLOY_COMPONENT_SOURCE="$dir" wa_component_stage "$repo" "$name" "$W/staged"
  WA_DEPLOY_COMPONENTS_DRY_RUN=0 wa_component_install "$W/staged" "$W/fixture-prefix" "$name"
  cmp "$W/fixture-prefix/$name.wasm" "$shelf/$name.wasm"
done
printf 'ok clean-cache component install into fixture prefix\n'
