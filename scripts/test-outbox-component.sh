#!/usr/bin/env bash
# The explicit-send contract is answered by the `outbox` COMPONENT, and by nothing left in the node.
#
# WHY THIS ROW EXISTS. `rust/wa-whatsapp-outbox` was linked into `wa` for the exact-JID rule, the payload,
# the dedupe key and the limits (everything-is-a-component, move 2). A row that only ran
# scripts/test-whatsapp-send.lua would stay green with the crate back in the binary, because the send path
# would answer the same words either way. So this row asserts the two facts that are only true after the
# move:
#
#   1. WITH the component installed, a send is accepted (a valid JID validates and is queued as before) and
#      a bare number is refused with the tool's own word, `whatsapp_send_bad_chat`.
#   2. WITHOUT it, the same send says `outbox_component_absent`. A node that still carried the library
#      could validate the send anyway - this is the assertion that the crate left the binary.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD
bin=${WA_BIN:-$ROOT/rust/target/release/wa}
# The artifact: an explicit WA_OUTBOX, else the directory the FACTORY builds into (fast.sh sets
# WA_COMPONENTS_DIR/FAST_COMPONENT_SOURCE), else the node's own component directory.
comp_dir=${WA_COMPONENTS_DIR:-${FAST_COMPONENT_SOURCE:-$HOME/.wasm-agent/components}}
comp=${WA_OUTBOX:-$comp_dir/outbox.wasm}
fail=0
say() { printf '%s\n' "$*"; }
[ -x "$bin" ] || { say "outbox-component: no wa at $bin (set WA_BIN)"; exit 1; }
[ -f "$comp" ] || { say "outbox-component: no outbox.wasm at $comp (run bash scripts/build-components.sh outbox)"; exit 1; }
scratch=$HOME/.wasm-agent/tmp
mkdir -p -- "$scratch" || exit 1
root=$(mktemp -d "$scratch/outbox-component.XXXXXXXX") || exit 1
trap 'rm -rf -- "$root"' EXIT

with=$root/with
without=$root/without
installed=$with/.wasm-agent/components
mkdir -p -- "$installed" "$without/.wasm-agent/components" || exit 1
staged=$installed/outbox.wasm
cp -- "$comp" "$staged" || exit 1
# Check the staged bytes, not the source pathname (which could be replaced during staging).
# The checkout pin is authoritative; a source sidecar is the pin when no checkout pin exists.
pin=
if [ -f "$ROOT/components.lock" ]; then
  pin=$(awk '$1 == "outbox" { if (++n > 1 || NF != 3 || $3 !~ /^[0-9]+$/) exit 1; print $2, $3 }' \
    "$ROOT/components.lock") || { say "FAIL - invalid outbox pin in components.lock"; exit 1; }
fi
size=
if [ -n "$pin" ]; then
  read -r sha size <<< "$pin"
else
  sha=$(awk 'NR == 1 {print $1}' "$comp.sha256") || {
    say "FAIL - no checkout pin or readable outbox pin at $comp.sha256"
    exit 1
  }
fi
actual=$(sha256sum < "$staged") && bytes=$(wc -c < "$staged") || exit 1
if [[ ! $sha =~ ^[0-9a-f]{64}$ || ${actual%% *} != "$sha" ]] ||
    { [ -n "$size" ] && [ "$bytes" -ne "$size" ]; }; then
  say "FAIL - outbox.wasm pin mismatch: $comp (sha256 ${actual%% *}, bytes $bytes; expected $sha${size:+, bytes $size})"
  exit 1
fi
printf '%s\n' "$sha" > "$staged.sha256" || exit 1
cp -- "$ROOT/rust/components/outbox/manifest.json" "$installed/outbox.json" || exit 1

script=$root/probe.lua
cat > "$script" <<'LUA' || exit 1
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua"); memory.setup()
local tools = dofile("lua/core/tools.lua")
local ctx = { user_id = "master", role = "master", codemode_nested = true }
local function call(args) return tools.dispatch(memory, "mcp_whatsapp_send", args, "master", ctx) end
-- No worker is installed in either home. A valid JID should queue locally but never send.
-- wait_s = 0 observes acceptance without waiting out the tool's 60 s default.
local good = call({ chat = "5511999999999@lid", text = "hello", wait_s = 0 })
print("good=" .. json.encode(good))
local bad = call({ chat = "5511999999999", text = "hello" })
print("bad=" .. json.encode(bad))

local function refused(result, code)
  return type(result) == "table" and result.ok == false and result.error == code
    and result.effect == "none" and result.id == nil
end
local phase = os.getenv("OUTBOX_PROBE_PHASE")
if phase == "with" then
  assert(type(good) == "table" and good.ok == true and good.error == nil
    and good.state == "pending" and good.queue_state == "queued" and good.attempts == 0
    and type(good.id) == "number" and good.id > 0 and good.id % 1 == 0,
    "valid JID did not return a queued job")
  -- The host can synthesize bad_chat from missing structuredContent. Require the guest's detail.
  assert(refused(bad, "whatsapp_send_bad_chat")
    and bad.detail == "chat is not an exact JID (expected <digits>@s.whatsapp.net, <digits>@lid or <digits>@g.us)",
    "bare number did not return the guest's bad_chat refusal")
else
  assert(phase == "without", "unknown outbox probe phase")
  assert(refused(good, "outbox_component_absent"), "valid JID did not report outbox_component_absent")
  assert(refused(bad, "outbox_component_absent"), "bare number did not report outbox_component_absent")
end
print("outbox-probe-complete=" .. phase)
LUA

run() { # run <phase> <success message>
  local phase=$1 home=$root/$1 out=$root/$1.out rc=0
  # The caller chooses the source, never the runtime component directory, account or fleet.
  env -i PATH="$PATH" SystemRoot="${SystemRoot:-${SYSTEMROOT:-}}" \
    HOME="$home" TMPDIR="$home" WASM_AGENT_HOME="$home" WASM_AGENT_LUA_ROOT="$ROOT" \
    WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= WASM_AGENT_MANAGED=0 \
    OUTBOX_PROBE_PHASE="$phase" WA_SCRIPT="$script" \
    timeout 300 "$bin" --db "$home/t.db" </dev/null >"$out" 2>&1 || rc=$?
  if [ "$rc" = 0 ] && [ "$(grep -Fxc "outbox-probe-complete=$phase" "$out")" = 1 ]; then
    say "$2"
  else
    say "FAIL - $phase outbox component: dispatch probe did not complete successfully (exit $rc)"
    sed -n '1,12s/^/     /p' "$out"
    fail=1
  fi
}

run with "ok - with the outbox component a valid JID is accepted and a bare number is refused by the contract"
run without "ok - without the component the node says outbox_component_absent: nothing in the host answers it"
[ "$fail" = 0 ] && say "outbox component: 2 checks, 0 failed"
exit "$fail"
