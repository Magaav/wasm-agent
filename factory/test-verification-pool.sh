#!/usr/bin/env bash
# Offline only; no real checkout, settings, network or worker.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -B "$here/test-verification-pool.py"
