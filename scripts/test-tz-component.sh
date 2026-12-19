#!/usr/bin/env bash
# The node's zone is answered by the `tz` COMPONENT, and by nothing left in the host binary.
#
# WHY THIS ROW EXISTS. `rust/wa-local-tz` used to be linked into `wa`, so `host.local_tz` could be answered
# without any component at all and a change to how the OS zone is read rebuilt the node
# (everything-is-a-component, first move). A row that only runs `scripts/test-local-tz.lua` would stay
# green with the old code back in the binary, because the native path answers the same values. So this row
# asserts the two things that are only true after the move:
#
#   1. WITH the tz component installed, the Lua core running inside the agent-core component gets the zone
#      from it and `scripts/test-local-tz.lua` passes (`node local time zone ok`).
#   2. WITHOUT it, the same run exits 1 at the Lua assertion naming `zone_source=tz_component_absent`.
#      If the host still carried the library it would answer a zone here instead - this is the assertion
#      that the host no longer links `wa-local-tz`.
#
# Inputs, all optional and defaulted: WA_BIN (the node built from this tree), WA_CORE (agent-core.wasm),
# WA_TZ (tz.wasm). Built by `cargo build --release -p wa-host` and `bash scripts/build-agent-core.sh` /
# `bash scripts/build-components.sh tz`.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
bin=${WA_BIN:-$ROOT/rust/target/release/wa}
core=${WA_CORE:-$ROOT/rust/components/agent-core/target/wasm32-wasip2/release/agent_core.wasm}
# The artifact: an explicit WA_TZ, else the directory the FACTORY builds into (fast.sh sets
# WA_COMPONENTS_DIR/FAST_COMPONENT_SOURCE), else the node's own component directory.
tz_dir=${WA_COMPONENTS_DIR:-${FAST_COMPONENT_SOURCE:-$HOME/.wasm-agent/components}}
tz=${WA_TZ:-$tz_dir/tz.wasm}
fail=0
say() { printf '%s\n' "$*"; }
[ -x "$bin" ] || { say "tz-component: no wa at $bin (set WA_BIN)"; exit 1; }
# A FRESH TREE HAS NO agent-core (measured 29/11: every fast run on a new worktree went red here, and nothing in
# fast.sh builds it). The row builds it itself - 7 s warm - and a machine that cannot is a named SKIP, never a pass.
if [ ! -f "$core" ] && [ -z "${WA_CORE:-}" ]; then
  if ! bash scripts/build-agent-core.sh >"${TMPDIR:-/tmp}/tz-component-agent-core.$$.log" 2>&1; then
    say "SKIP test-tz-component: agent-core could not be built here ($(tail -1 "${TMPDIR:-/tmp}/tz-component-agent-core.$$.log" 2>/dev/null))"
    exit 0
  fi
fi
[ -f "$core" ] || { say "tz-component: no agent-core at $core (run bash scripts/build-agent-core.sh)"; exit 1; }
[ -f "$tz" ] || { say "tz-component: no tz.wasm at $tz (run bash scripts/build-components.sh tz)"; exit 1; }
# The core component refuses a home that is not under the node's own scratch root, so the scratch lives
# there - the same rule scripts/test-core-parity.sh obeys.
mkdir -p "$HOME/.wasm-agent/tmp" || exit 1
root=$(mktemp -d "$HOME/.wasm-agent/tmp/tz-component.XXXXXXXX") || exit 1
# STOP WHAT THIS ROW STARTS (orchestrator, 28/11: 388 orphaned wa-operations-supervisor processes came from a
# worker's test runs). A node with no rendezvous spawns a supervisor of its own per home, and that supervisor
# outlives the node by design - it is a service. A row that makes homes must therefore take their supervisors
# with them, or every run leaves a process behind for ever.
reap() {
  for pid in $(ps -eo pid,cmd 2>/dev/null | grep 'wa-operations-supervisor' | grep -F -- "--rendezvous $root/" \
      | grep -v grep | awk '{print $1}'); do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$root"
}
trap reap EXIT
run() { # run <home>, returning the actual exit status (including timeout)
  WASM_AGENT_LUA_ROOT="$ROOT" WASM_AGENT_HOME="$1" WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= WASM_AGENT_MANAGED=0 \
    env -u WA_COMPONENTS_DIR -u FAST_COMPONENT_SOURCE timeout 300 "$bin" --db "$1/t.db" --core-component "$core" "$ROOT/scripts/test-local-tz.lua" >"$1.out" 2>"$1.err"
}
passed='node local time zone ok'
# Lua abbreviates the source path; match the complete assertion without pinning its location.
absent='lua error: .*:[0-9]+: the host must name the zone or say it cannot: zone_source=tz_component_absent'

with=$root/with
components=$with/.wasm-agent/components
# The pin and the manifest are what the loader checks before it will run a component at all.
if ! mkdir -p "$components" || ! cp "$tz" "$components/tz.wasm" ||
   ! sha256sum "$components/tz.wasm" | awk '{print $1}' > "$components/tz.wasm.sha256" ||
   ! cp "$ROOT/rust/components/tz/manifest.json" "$components/tz.json"; then
  say "FAIL - could not install the tz component into the scratch home"
  exit 1
fi
code=0
run "$with" || code=$?
if [ "$code" = 0 ] && grep -Fqx "$passed" "$with.out" && ! grep -Eqx "$absent" "$with.err"; then
  say "ok - with the tz component, the guest's host.local_tz is answered by it (test-local-tz green)"
else
  say "FAIL - the guest could not get its zone from the tz component (exit $code):"
  sed -e 's/^/     /' "$with.out" "$with.err" | head -8
  fail=1
fi

without=$root/without
mkdir -p "$without" || exit 1
code=0
run "$without" || code=$?
if [ "$code" = 1 ] && grep -Eqx "$absent" "$without.err" && ! grep -Fqx "$passed" "$without.out"; then
  say "ok - without the component the node says tz_component_absent: nothing in the host answers it"
else
  say "FAIL - expected the missing-tz Lua assertion and exit 1 (got exit $code):"
  sed -e 's/^/     /' "$without.out" "$without.err" | head -8
  fail=1
fi
[ "$fail" = 0 ] && say "tz component: 2 checks, 0 failed"
exit "$fail"
