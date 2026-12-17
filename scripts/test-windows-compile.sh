#!/usr/bin/env bash
# Does this tree still compile for Windows? `cargo check --target x86_64-pc-windows-gnu` for the host workspace,
# wa-sentinel and wa-window, in the image that cross-builds the Windows package (rust/wa-window/Dockerfile.windows).
#
# MEASURED 15/12: main stopped compiling for Windows twice (f2d736c0 called the Linux keyring module without its
# cfg; 3ed3efdf called libc, a unix-only dependency) and nothing noticed until a Windows guest's install did. A
# machine with no Docker prints SKIP (counted as a skip, never a pass). The target directory is shared by every
# worktree of this repository (under its git common dir), so a warm check is a minute, not a cold build.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
command -v docker >/dev/null 2>&1 || { echo "SKIP windows-compile: docker is not on PATH (the check runs cargo in rust/wa-window/Dockerfile.windows)"; exit 0; }
docker info >/dev/null 2>&1 || { echo "SKIP windows-compile: docker is installed and its daemon does not answer"; exit 0; }
docker build -q -t wa-window-build -f rust/wa-window/Dockerfile.windows rust/wa-window >/dev/null \
  || { echo "windows-compile: image_build_failed: rust/wa-window/Dockerfile.windows"; exit 1; }
common=$(cd "$(git rev-parse --path-format=absolute --git-common-dir)" && pwd) || { echo "windows-compile: not a git checkout"; exit 1; }
target="$common/windows-check-target"
mkdir -p "$target"
rc=0
for manifest in rust/Cargo.toml rust/wa-sentinel/Cargo.toml rust/wa-window/Cargo.toml; do
  docker run --rm -v "$ROOT:/source" -v "$target:/target" -w /source \
    -v wa-cargo-registry:/usr/local/cargo/registry \
    -e WA_CODEMODE_ALLOW_EMPTY=1 -e CARGO_TARGET_DIR=/target -e HOSTUID="$(id -u):$(id -g)" \
    wa-window-build bash -c 'cargo check --locked --target x86_64-pc-windows-gnu --manifest-path '"$manifest"' > /tmp/check.log 2>&1; rc=$?; grep -E -A15 "^error" /tmp/check.log | head -80; chown -R $HOSTUID /target; exit $rc' \
    || { echo "windows-compile: $manifest does not compile for x86_64-pc-windows-gnu"; rc=1; }
done
[ "$rc" = 0 ] && echo "windows-compile: ok (host workspace, wa-sentinel, wa-window)"
exit $rc
