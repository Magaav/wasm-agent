#!/usr/bin/env bash
# Exercise only the cap and its hold protocol; never invoke deploy.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
export HOME=$scratch WASM_AGENT_HOME=$scratch WASM_AGENT_DATA=$scratch/.wasm-agent
export WASM_AGENT_BUILD_CAP_BYTES=1 WASM_AGENT_BUILD_GRACE=0
. "$repo/scripts/lib/build-target.sh"
target=$(wa_build_target_root)/deploy-4c68982a8865
out=$target/release/build/zstd-sys/hash/out
mkdir -p "$out"
printf 'object' > "$out/first.o"
# Model the writer only if deploy actually registers before fetching.
if sed -n '/^DEPLOY_DATA=/,/^wa_phase fetching/p' "$repo/scripts/deploy.sh" | grep -Fq 'wa_build_hold_write "$DEPLOY_BUILD_TARGET"'; then
  wa_build_hold_write "$target" deploy >/dev/null
fi
wa_build_cap_enforce '' >/dev/null
printf 'object' > "$out/next.o"
test -f "$out/first.o"
grep -Fq 'wa_build_hold_clear "$DEPLOY_BUILD_HELD"' "$repo/scripts/deploy.sh"
wa_build_hold_clear "$target"
wa_build_cap_enforce '' >/dev/null
test ! -e "$target"
echo 'deploy target survives cap while held and is reclaimable afterwards'
