#!/usr/bin/env bash
# The MODULE release beside the node release (factory-ground-up item 1, 10/12): run from a tree, it writes the
# engine's lock for that tree, publishes only the artifacts the channel lacks, stages the release folder and
# verifies it with the modules' own fixtures, in-process. `wa factory release` runs it as its advisory `engine` step
# (lua/core/land.lua impl.engine), which then signs <out>/SHA256SUMS with the release key - the same signer and
# the same verifier as the node release, so there is no second signing scheme.
#
#   bash scripts/engine-release.sh <out-dir>
#
# Prints `engine-release <key> <value>` lines on stdout (timings in ms, the lock digest, the staged folder); a
# failure is one `engine_release_failed: <step>: <why>` line on stderr and a non-zero exit. Nothing here touches
# the live components directory: components are built into <out>/components (lesson les-402b99452d8a).
#
# WHY THE COMPONENT BUILD IS CONDITIONAL. Measured 10/12 on main aa4efb5c0: the 37 components took 305 s to build
# cold, while lock + publish + stage + verify took under 1 s. The store is keyed by impl digest, so publish is
# asked first with an empty source; only when it refuses for an artifact nobody built are the components built.
#
# Env: WA_ENGINE_HOME (default ~/.wasm-agent/engine: channel/ and releases/ live there).
#      WA_ENGINE_STORE (default: the engine's own, ~/.wasm-agent/factory/store) - a test points it at a scratch store.
#      WA_COMPONENTS_DIR_LIVE (default ~/.wasm-agent/components) - where pinned bytes are taken from.
set -u
out="${1:-}"
[ -n "$out" ] || { echo 'usage: scripts/engine-release.sh <out-dir>' >&2; exit 2; }
mkdir -p "$out" || { echo "engine_release_failed: setup: cannot create $out" >&2; exit 3; }
out=$(cd "$out" && pwd)
root="${WA_ENGINE_HOME:-$HOME/.wasm-agent/engine}"
mkdir -p "$root/channel" "$root/releases" "$out/components"
store=(); [ -n "${WA_ENGINE_STORE:-}" ] && store=(--store "$WA_ENGINE_STORE")
ms() { echo $(( $(date +%s%N) / 1000000 )); }
fail() { echo "engine_release_failed: $1: $2" >&2; exit 3; }
say() { echo "engine-release $1 $2"; }

[ -f rust/wa-engine/Cargo.toml ] || fail setup "no rust/wa-engine in $(pwd)"
. scripts/lib/build-target.sh || fail setup "scripts/lib/build-target.sh could not be read"

t=$(ms)
# Each cut uses a fresh checkout. Retain the engine's Cargo fingerprints across
# cuts on this node and snapshot the executable before releasing the lock.
engine="$out/wa-engine"
(
  target="${CARGO_TARGET_DIR:-$(wa_build_target_root)/release-engine}"
  case "$target" in /*|[A-Za-z]:[\/]*) ;; *) target="$PWD/$target" ;; esac
  if ! command -v flock >/dev/null 2>&1; then target="$(wa_build_target "$PWD")"; fi
  wa_build_hold_write "$target" engine-release >/dev/null || exit 1
  trap 'wa_build_hold_clear "$target"' EXIT
  if command -v flock >/dev/null 2>&1; then
    exec 8>>"$target/.engine-release.lock" || exit 1
    flock -w "${WA_BUILD_LOCK_WAIT:-1800}" 8 || exit 1
  fi
  CARGO_TARGET_DIR="$target" wa_build_run "$PWD" cargo build --quiet --release --offline --locked --manifest-path rust/Cargo.toml -p wa-engine || exit 1
  cp "$target/release/wa-engine" "$engine.tmp" && mv -f "$engine.tmp" "$engine"
) > "$out/engine-build.log" 2>&1 \
  || fail engine-build "cargo build -p wa-engine failed: $(tail -n 3 "$out/engine-build.log" | tr '\n' ' ' | cut -c1-200)"
[ -x "$engine" ] || fail engine-build "no engine binary at $engine"
say engine_build_ms $(( $(ms) - t ))

t=$(ms)
"$engine" lock --tree . --toolchain "${WA_COMPONENT_TOOLCHAIN:-node-default}" --out "$out/lock.json" > "$out/lock.txt" 2>&1 || fail lock "$(tail -n 2 "$out/lock.txt" | tr '\n' ' ')"
say lock_ms $(( $(ms) - t ))
say lock_digest "$(awk -F'\t' '/lock written/{print $2}' "$out/lock.txt")"

# PINNED BYTES WIN (10/12). A component with a line in components.lock is installed by the node's deploy as exactly
# those bytes, and a component with a path dependency does not rebuild to them in another checkout path (Cargo's
# `-C metadata` hashes the absolute path - components.lock and docs/COMPONENTS.md, "Reproducible builds"). Measured
# 10/12: the engine's own build matched the live bytes for 21 of 22 components and differed for whatsapp-index. So
# for every pinned component the bytes the engine publishes are the pinned ones, taken from the live components dir
# ONLY when their sha256 is the lock's line - never a guess, and a mismatch is left to the build.
live="${WA_COMPONENTS_DIR_LIVE:-$HOME/.wasm-agent/components}"
overlay_pinned() {
  local name sha size f n=0
  while read -r name sha size; do
    case "$name" in ''|'#'*) continue ;; esac
    f="$live/$name.wasm"
    [ -f "$f" ] || continue
    [ "$(sha256sum < "$f" | cut -c1-64)" = "$sha" ] || continue
    cp "$f" "$out/components/$name.wasm" && printf '%s\n' "$sha" > "$out/components/$name.wasm.sha256" || return 1
    [ -f "$live/$name.json" ] && cp "$live/$name.json" "$out/components/$name.json"
    n=$((n + 1))
  done < components.lock
  say pinned_from_lock "$n"
}
overlay_pinned || fail pinned "the pinned bytes could not be copied"

publish() { "$engine" publish "${store[@]}" --tree . --lock "$out/lock.json" --channel "$root/channel" --source "$out/components" --missing-out "$out/missing-components" > "$out/publish.txt" 2>&1; }
t=$(ms)
if ! publish; then
  say publish_needs_build "$(tail -n 1 "$out/publish.txt" | cut -c1-160)"
  # Only a missing artifact calls for compilation. Never pass an empty list
  # to build-components.sh, where no arguments means every component.
  [ -s "$out/missing-components" ] || fail publish "$(tail -1 "$out/publish.txt")"
  components=()
  while IFS= read -r name; do
    [[ "$name" =~ ^[a-zA-Z0-9_-]+$ && -f "rust/components/$name/Cargo.toml" ]] || fail component "invalid component $name"
    components+=("$name")
  done < "$out/missing-components"
  [ "${#components[@]}" -gt 0 ] || fail component "empty component selection"
  say build_components "${components[*]}"
  b=$(ms)
  WA_COMPONENTS_DIR="$out/components" bash scripts/build-components.sh "${components[@]}" > "$out/build-components.log" 2>&1 \
    || fail components-build "$(tail -n 2 "$out/build-components.log" | tr '\n' ' ' | cut -c1-200)"
  say components_build_ms $(( $(ms) - b ))
  overlay_pinned || fail pinned "the pinned bytes could not be copied over the build"
  t=$(ms)
  publish || fail publish "$(tail -n 2 "$out/publish.txt" | tr '\n' ' ' | cut -c1-200)"
fi
say publish_ms $(( $(ms) - t ))
say publish "$(grep -m1 '^publish' "$out/publish.txt" | tr '\t' ' ')"

t=$(ms)
"$engine" release stage --tree . --lock "$out/lock.json" --channel "$root/channel" --releases "$root/releases" > "$out/stage.txt" 2>&1 \
  || fail stage "$(tail -n 2 "$out/stage.txt" | tr '\n' ' ')"
folder=$(awk -F'\t' '/release staged/{print $2}' "$out/stage.txt")
[ -n "$folder" ] || fail stage "the engine named no staged folder"
say stage_ms $(( $(ms) - t ))
say folder "$folder"

t=$(ms)
if "$engine" verify "${store[@]}" --tree . --folder "$folder" > "$out/verify.txt" 2>&1; then verdict=green; else verdict=red; fi
say verify_ms $(( $(ms) - t ))
say verify "$verdict $(grep -m1 '^release verify' "$out/verify.txt" | tr '\t' ' ' | cut -c1-120)"
[ "$verdict" = green ] || fail verify "$(grep -m3 'RED' "$out/verify.txt" | tr '\n' ' ' | cut -c1-200)"

# The engine binary a deploy uses (an installed node ships none): copied, then renamed, so a reader never sees half.
mkdir -p "$root/bin" && cp "$engine" "$root/bin/wa-engine.next" && mv -f "$root/bin/wa-engine.next" "$root/bin/wa-engine" \
  || fail keep "the engine binary could not be kept in $root/bin"

# What the release key signs: the lock (and through its digests, every staged artifact).
(cd "$out" && sha256sum lock.json > SHA256SUMS) || fail sums "sha256sum failed"
say sums "$out/SHA256SUMS"
