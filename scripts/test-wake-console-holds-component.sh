#!/usr/bin/env bash
# THE CONSOLE HOLD ON THE COMPONENT PATH IS REQUIRED, NOT SKIPPED (console-stream, second reader 13/12, finding 10).
#
#   WA_BIN=<wa> bash scripts/test-wake-console-holds-component.sh
#
# scripts/test-wake-console-holds.lua runs its component half only when the process can reach the selfloop component,
# and that is resolved from WA_SELFLOOP_COMPONENT_WASM in the PROCESS environment - which no fast-path row sets, so in
# the gate that half (the console hold through the component's plan, and the plan == selfloop.dispatchable parity) was a
# SKIP. This wrapper hands it the artifact the fast path builds (selfloop is in FAST_COMPONENT_NAMES), runs it in a
# scratch home, and fails when the component half did not run. Same artifact lookup as scripts/test-tz-component.sh.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
bin=${WA_BIN:-$ROOT/rust/target/release/wa}
dir=${WA_COMPONENTS_DIR:-${FAST_COMPONENT_SOURCE:-$HOME/.wasm-agent/components}}
wasm=${WA_SELFLOOP_COMPONENT_WASM:-$dir/selfloop.wasm}
[ -x "$bin" ] || { echo "wake-console-holds-component: no wa at $bin (set WA_BIN)"; exit 1; }
[ -f "$wasm" ] || { echo "wake-console-holds-component: no selfloop.wasm at $wasm (run bash scripts/build-components.sh selfloop)"; exit 1; }
home=$(mktemp -d "${TMPDIR:-/tmp}/wa-console-holds-XXXXXX") || exit 1
trap 'rm -rf "$home"' EXIT
out=$(env WASM_AGENT_LUA_ROOT="$ROOT" WASM_AGENT_HOME="$home" WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= WASM_AGENT_MANAGED=0 \
  WA_SELFLOOP_COMPONENT_WASM="$wasm" WA_SCRIPT=scripts/test-wake-console-holds.lua timeout 300 "$bin" --db "$home/t.db" 2>&1)
status=$?
printf '%s\n' "$out"
[ "$status" = 0 ] || { echo "FAIL wake-console-holds-component (exit $status)"; exit "$status"; }
# A diagnostic can mention both paths even when the component was skipped.
printf '%s\n' "$out" | awk '
  /^wake console holds ok:/ { summaries++ }
  /^wake console holds ok: [1-9][0-9]* checks, native \+ component\r?$/ { complete++ }
  END { exit !(summaries == 1 && complete == 1) }
' || { echo "FAIL the component half did not run against $bin with $wasm"; exit 1; }
echo "wake-console-holds-component ok"
