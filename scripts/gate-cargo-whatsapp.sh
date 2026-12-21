#!/usr/bin/env bash
# Runs in rust/components/wa-whatsapp. A retained release tree must not
# retain a second debug build. A caller-supplied cache is never ours.
set -eu
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
  exec cargo test --lib --offline
fi
[ ! -L target ] || { echo 'cargo-wa-whatsapp: symlinked target directory' >&2; exit 1; }
mkdir -p target
scratch=$(mktemp -d "$PWD/target/gate.XXXXXXXX")
if CARGO_TARGET_DIR="$scratch" cargo test --lib --offline; then
  rm -rf -- "$scratch"
else
  rc=$?
  echo "cargo-wa-whatsapp: failed build kept at $scratch" >&2
  exit "$rc"
fi
