#!/usr/bin/env bash
# The ENGINE HALF OF A DEPLOY (factory-ground-up item 1 (b), 10/12) - advisory until it agrees with the node path.
#
#   bash scripts/engine-deploy.sh [<lock digest>] [--activate] [--apply]
#   bash scripts/engine-deploy.sh --rollback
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
digest=""; activate=0; apply=0; rollback=0
for arg in "$@"; do
  case "$arg" in
    --activate) activate=1 ;;
    --apply) apply=1; activate=1 ;;
    --rollback) rollback=1 ;;
    -*) echo "usage: scripts/engine-deploy.sh [<lock digest>] [--activate] [--apply] | --rollback" >&2; exit 2 ;;
    *) digest="$arg" ;;
  esac
done
ms() { echo $(( $(date +%s%N) / 1000000 )); }
fail() { echo "engine_deploy_failed: $1: $2" >&2; exit 3; }
say() { echo "engine-deploy $1 $2"; }

[ -x "$engine" ] || fail setup "no engine binary at $engine (a release cut with the engine step leaves it there)"

# --rollback: the bytes the last --apply replaced go back, by the same rename (law 4: rollback is the same move).
if [ "$rollback" = 1 ]; then
  back="$root/rollback/last"
  [ -d "$back" ] || fail rollback "nothing to roll back ($back is absent)"
  t=$(ms); n=0
  for wasm in "$back"/*.wasm; do
    [ -f "$wasm" ] || continue
    name=$(basename "$wasm" .wasm)
    for ext in wasm wasm.sha256 json; do
      [ -f "$back/$name.$ext" ] && cp "$back/$name.$ext" "$live/$name.$ext.next"
    done
    mv -f "$live/$name.wasm.next" "$live/$name.wasm" && mv -f "$live/$name.wasm.sha256.next" "$live/$name.wasm.sha256" \
      || fail rollback "$name could not be put back"
    [ -f "$live/$name.json.next" ] && mv -f "$live/$name.json.next" "$live/$name.json"
    n=$((n + 1))
  done
  [ -f "$back/previous" ] && "$engine" release activate "$(cat "$back/previous")" --releases "$root/releases" --state "$root" > /dev/null 2>&1
  say rollback "$n component(s) restored in $(( $(ms) - t )) ms"
  exit 0
fi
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

# --apply: THE SWITCH, PER COMPONENT AND GATED (factory-ground-up item 1 (c), 10/12). Not a link over the whole
# components directory: it also holds components and state this release does not own (25 .wasm and *.state dirs on
# avell, 10/12). A component that differs is written live only when it passes a gate - its new bytes are the ones
# components.lock pins, or its module's fixtures held in `wa-engine verify` - and is otherwise named and left alone.
# Each one: the old bytes are kept for --rollback, the new ones written beside the live file and renamed over it
# (.wasm, then its pin: the loader reads both per call, so the window is the gap between two renames).
if [ "$apply" = 1 ]; then
  t=$(ms)
  # A module counts as checked only with at least one fixture that held: `verify` also says "ok" for a module with
  # none (measured 10/12: whatsapp-index, 0 fixtures, passed this gate until it was read this way).
  verified=$("$engine" verify --tree . --folder "$folder" 2>/dev/null | awk '$1 == "ok" { for (i = 3; i <= NF; i++) if ($i ~ /^fixture/ && $(i-1) + 0 > 0) { print $2; break } }')
  back="$root/rollback/last"; rm -rf "$back.next"; mkdir -p "$back.next" || fail apply "no rollback directory"
  printf '%s\n' "${previous:-}" > "$back.next/previous"
  applied=""; skipped=""; n=0
  for pin in "$preview"/*.wasm.sha256; do
    [ -f "$pin" ] || continue
    name=$(basename "$pin" .wasm.sha256)
    new=$(grep -oE '[0-9a-f]{64}' "$pin" | head -n 1)
    old=$(grep -oE '[0-9a-f]{64}' "$live/$name.wasm.sha256" 2>/dev/null | head -n 1)
    [ "$new" = "$old" ] && continue
    locked=$(awk -v n="$name" '$1 == n {print $2}' components.lock 2>/dev/null)
    if [ -n "$locked" ] && [ "$locked" = "$new" ]; then why=pinned
    elif printf '%s\n' "$verified" | grep -qx -- "$name"; then why=fixtures
    else skipped="$skipped $name"; continue; fi
    for ext in wasm wasm.sha256 json; do [ -f "$live/$name.$ext" ] && cp "$live/$name.$ext" "$back.next/"; done
    cp "$preview/$name.wasm" "$live/$name.wasm.next" && cp "$pin" "$live/$name.wasm.sha256.next" || fail apply "$name could not be staged beside the live file"
    [ -f "$preview/$name.json" ] && cp "$preview/$name.json" "$live/$name.json.next"
    mv -f "$live/$name.wasm.next" "$live/$name.wasm" && mv -f "$live/$name.wasm.sha256.next" "$live/$name.wasm.sha256" \
      || fail apply "$name could not be renamed into place"
    [ -f "$live/$name.json.next" ] && mv -f "$live/$name.json.next" "$live/$name.json"
    applied="$applied $name($why)"; n=$((n + 1))
  done
  # An apply that changed nothing keeps the previous rollback set: replacing it with an empty one made --rollback
  # restore nothing after a second, no-op apply (measured 10/12).
  if [ "$n" -gt 0 ]; then rm -rf "$back" && mv "$back.next" "$back"; else rm -rf "$back.next"; fi
  say apply "$n component(s) in $(( $(ms) - t )) ms:${applied:- none}${skipped:+; not gated, left alone:$skipped}"
fi
