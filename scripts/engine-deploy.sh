#!/usr/bin/env bash
# The ENGINE HALF OF A DEPLOY (factory-ground-up item 1 (b), 10/12) - advisory until it agrees with the node path.
#
#   bash scripts/engine-deploy.sh [<lock digest>] [--activate]
#
# Run from a checkout. It takes the newest SIGNED engine release the release cut left (its `engine` step keeps the
# signed lock under <engine home>/signed/<digest>/ and the engine binary under <engine home>/bin/), verifies the
# signature with the same verifier as the node release, checks that the signed lock IS the staged folder's lock,
# installs the folder into <engine home>/preview and compares each component's pin with the LIVE components
# directory. Nothing live is written. `--activate` also moves the engine's release pointer (the deploy in law 4's
# sense: rollback is the same move to the previous folder); the components directory is not switched by it yet.
#
# Prints `engine-deploy <key> <value>` lines; a failure is one `engine_deploy_failed: <step>: <why>` line on stderr
# and a non-zero exit.
#
# Env: WA_ENGINE_HOME (default ~/.wasm-agent/engine), WA_COMPONENTS_DIR (the live components, default
# ~/.wasm-agent/components).
set -u
root="${WA_ENGINE_HOME:-$HOME/.wasm-agent/engine}"
live="${WA_COMPONENTS_DIR:-$HOME/.wasm-agent/components}"
engine="$root/bin/wa-engine"
digest=""; activate=0
for arg in "$@"; do
  case "$arg" in
    --activate) activate=1 ;;
    -*) echo "usage: scripts/engine-deploy.sh [<lock digest>] [--activate]" >&2; exit 2 ;;
    *) digest="$arg" ;;
  esac
done
ms() { echo $(( $(date +%s%N) / 1000000 )); }
fail() { echo "engine_deploy_failed: $1: $2" >&2; exit 3; }
say() { echo "engine-deploy $1 $2"; }

[ -x "$engine" ] || fail setup "no engine binary at $engine (a release cut with the engine step leaves it there)"
if [ -z "$digest" ]; then digest=$(ls -t "$root/signed" 2>/dev/null | head -n 1); fi
[ -n "$digest" ] || fail setup "no signed engine release in $root/signed"
signed="$root/signed/$digest"; folder="$root/releases/$digest"
[ -d "$signed" ] || fail setup "no signed release $digest in $root/signed"
[ -d "$folder" ] || fail setup "the signed release $digest has no staged folder in $root/releases"
say release "${digest:0:12}"

t=$(ms)
. scripts/lib/release-signing.sh || fail setup "scripts/lib/release-signing.sh could not be read (run from a checkout)"
why=$(wa_release_verify_sums "$signed" 2>&1) || fail signature "$(printf '%s' "$why" | tail -n 1 | cut -c1-200)"
cmp -s "$signed/lock.json" "$folder/lock.json" || fail lock "the signed lock is not the lock the staged folder holds"
say verify_ms $(( $(ms) - t ))

if [ "$activate" = 1 ]; then
  t=$(ms)
  previous=$("$engine" release current --releases "$root/releases" --state "$root" 2>/dev/null | tail -n 1)
  "$engine" release activate "$digest" --releases "$root/releases" --state "$root" > /dev/null 2>&1 || fail activate "the pointer did not move to $digest"
  say activate_ms $(( $(ms) - t ))
  say previous "${previous:-none}"
fi

t=$(ms)
preview="$root/preview"
rm -rf "$preview.next"
"$engine" release install "$folder" --into "$preview.next" > /dev/null 2>&1 || fail install "the staged folder did not install into a preview"
rm -rf "$preview" && mv "$preview.next" "$preview"
say install_ms $(( $(ms) - t ))

same=0; differ=0; absent=0; names=""
for pin in "$preview"/*.wasm.sha256; do
  [ -f "$pin" ] || continue
  name=$(basename "$pin" .wasm.sha256)
  if [ ! -f "$live/$name.wasm.sha256" ]; then absent=$((absent + 1)); names="$names $name(absent)"
  # The hash only: a pin file may carry the file name after it (sha256sum's format) or nothing (measured 10/12: the
  # same bytes compared as 22 differences when the whole text was compared).
  elif [ "$(grep -oE '[0-9a-f]{64}' "$pin" | head -n 1)" = "$(grep -oE '[0-9a-f]{64}' "$live/$name.wasm.sha256" | head -n 1)" ]; then same=$((same + 1))
  else differ=$((differ + 1)); names="$names $name"; fi
done
say compare "same $same, differ $differ, not live $absent${names:+ -$(printf '%s' "$names" | cut -c1-200)}"
