#!/bin/sh
# wa-omni-installer: GitHub short URL for POSIX shells. The published updater
# remains scripts/install.sh. Fetch it completely before running any of it.
set -eu
(
  file=$(mktemp) || exit 1
  trap 'rm -f "$file"' EXIT
  curl -fsSL --proto '=https' https://raw.githubusercontent.com/Magaav/wasm-agent/main/scripts/install.sh -o "$file"
  sh "$file" "$@"
)
