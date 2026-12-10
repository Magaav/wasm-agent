#!/usr/bin/env bash
# The MODULE release beside the node release (factory-ground-up item 1, 10/12): run from a tree, it writes the
# engine's lock for that tree, publishes only the artifacts the channel lacks, stages the release folder and
# verifies it with the modules' own fixtures, in-process. `wa release cut` runs it as its advisory `engine` step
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
set -u
out="${1:-}"
[ -n "$out" ] || { echo 'usage: scripts/engine-release.sh <out-dir>' >&2; exit 2; }
mkdir -p "$out" || { echo "engine_release_failed: setup: cannot create $out" >&2; exit 3; }
out=$(cd "$out" && pwd)
root="${WA_ENGINE_HOME:-$HOME/.wasm-agent/engine}"
mkdir -p "$root/channel" "$root/releases" "$out/components"
ms() { echo $(( $(date +%s%N) / 1000000 )); }
fail() { echo "engine_release_failed: $1: $2" >&2; exit 3; }
say() { echo "engine-release $1 $2"; }

[ -f rust/wa-engine/Cargo.toml ] || fail setup "no rust/wa-engine in $(pwd)"
. scripts/lib/build-target.sh || fail setup "scripts/lib/build-target.sh could not be read"

t=$(ms)
wa_build_run "$PWD" cargo build --quiet --release --offline --manifest-path rust/Cargo.toml -p wa-engine > "$out/engine-build.log" 2>&1 \
  || fail engine-build "cargo build -p wa-engine failed: $(tail -n 3 "$out/engine-build.log" | tr '\n' ' ' | cut -c1-200)"
engine="$(wa_build_target "$PWD")/release/wa-engine"
[ -x "$engine" ] || fail engine-build "no engine binary at $engine"
say engine_build_ms $(( $(ms) - t ))

t=$(ms)
"$engine" lock --tree . --toolchain "${WA_COMPONENT_TOOLCHAIN:-node-default}" --out "$out/lock.json" > "$out/lock.txt" 2>&1 || fail lock "$(tail -n 2 "$out/lock.txt" | tr '\n' ' ')"
say lock_ms $(( $(ms) - t ))
say lock_digest "$(awk -F'\t' '/lock written/{print $2}' "$out/lock.txt")"

publish() { "$engine" publish --tree . --lock "$out/lock.json" --channel "$root/channel" --source "$out/components" > "$out/publish.txt" 2>&1; }
t=$(ms)
if ! publish; then
  say publish_needs_build "$(tail -n 1 "$out/publish.txt" | cut -c1-160)"
  b=$(ms)
  WA_COMPONENTS_DIR="$out/components" bash scripts/build-components.sh > "$out/build-components.log" 2>&1 \
    || fail components-build "$(tail -n 2 "$out/build-components.log" | tr '\n' ' ' | cut -c1-200)"
  say components_build_ms $(( $(ms) - b ))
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
if "$engine" verify --tree . --folder "$folder" > "$out/verify.txt" 2>&1; then verdict=green; else verdict=red; fi
say verify_ms $(( $(ms) - t ))
say verify "$verdict $(grep -m1 '^release verify' "$out/verify.txt" | tr '\t' ' ' | cut -c1-120)"
[ "$verdict" = green ] || fail verify "$(grep -m3 'RED' "$out/verify.txt" | tr '\n' ' ' | cut -c1-200)"

# The engine binary a deploy uses (an installed node ships none): copied, then renamed, so a reader never sees half.
mkdir -p "$root/bin" && cp "$engine" "$root/bin/wa-engine.next" && mv -f "$root/bin/wa-engine.next" "$root/bin/wa-engine" \
  || fail keep "the engine binary could not be kept in $root/bin"

# What the release key signs: the lock (and through its digests, every staged artifact).
(cd "$out" && sha256sum lock.json > SHA256SUMS) || fail sums "sha256sum failed"
say sums "$out/SHA256SUMS"
