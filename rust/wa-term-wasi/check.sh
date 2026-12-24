#!/usr/bin/env bash
# Build the actual artifact first. Both cargo calls honor the mission's target.
set -euo pipefail
cd "$(dirname "$0")/../.."
manifest=rust/wa-term-wasi/Cargo.toml
target=${CARGO_TARGET_DIR:-rust/wa-term-wasi/target}
args=(--manifest-path "$manifest" --locked --offline --target-dir "$target" -j 2)
cargo build "${args[@]}" --release --target wasm32-wasip2
export WA_TERM_COMPONENT="$(cd "$target" && pwd)/wasm32-wasip2/release/wa_term_wasi.wasm"
cargo test "${args[@]}" --test frames -- --nocapture
