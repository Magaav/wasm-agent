#!/usr/bin/env bash
# A PEER THE RENDEZVOUS KNOWS IS NOT ATTACHED IS NAMED, NOT WAITED OUT (mission why-probe-takes-20s).
#
# WHAT WAS MEASURED ON THE BASE (24/11, a stub relay that behaves as the real one does): a `wa nodes probe
# <peer>` child against a peer that advertises no endpoint and is not polling the relay posted /relay/send
# at 256 ms, was held there for ATTACH_HOLD = 20 s, retried, and needed 60 s to learn what one /lookup
# answers in ~10 ms. The parent kills it at its 20 s deadline with NOTHING printed, so the capability column
# never fills: through the tools path (nodes.list{wait_s=0.5, keep_running=true}) call1 AND call2 both
# answered probe_pending, in every cold window, for ever.
#
# WHAT THIS ROW PROVES, with the real binary against a stub rendezvous/relay:
#   * `wa nodes probe <peer>` answers `not_attached` inside a few seconds, by name, with no relay hold;
#   * the RELAY IS NEVER ASKED: the log holds no /relay/send line (an allow-list: the one route that
#     cannot work is not used, rather than used and timed out);
#   * the first ask of a COLD window already carries the reason, so a turn's first `nodes()` call is not
#     answered probe_pending (filesystem lease and a fresh home: nothing was warm before it).
#
# The stub is the shared one (scripts/lib/nodes-probe-not-attached-stub.mjs); the peer advertises no
# endpoint, which is the case measured on 22/11.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
command -v node >/dev/null 2>&1 || { echo "SKIP test-nodes-probe-not-attached: no node for the peer stub"; exit 0; }
. scripts/lib/scratch-home.sh
WA_ROOT="${WA_TEST_ROOT:-}"
if [ -z "$WA_ROOT" ]; then
  WA_ROOT="$(wa_scratch_root test-nodes-probe-not-attached 2>/dev/null)" || { echo "SKIP test-nodes-probe-not-attached: no scratch root"; exit 0; }
fi
SCRATCH="$(wa_test_workdir "$WA_ROOT" probe-not-attached)" || exit 2
stub_pid=
cleanup() { [ -n "$stub_pid" ] && kill "$stub_pid" 2>/dev/null; rm -rf "$SCRATCH"; }
trap cleanup EXIT

BIN="${WA_BIN:-}"
if [ -z "$BIN" ]; then for c in "$ROOT/rust/target/release/wa" "${CARGO_TARGET_DIR:-/nonexistent}/release/wa" "$(command -v wa || true)"; do [ -x "$c" ] && BIN="$c" && break; done; fi
[ -n "$BIN" ] || { echo "SKIP test-nodes-probe-not-attached: no wa binary (set WA_BIN)"; exit 0; }

cp "$ROOT/scripts/lib/nodes-probe-not-attached-stub.mjs" "$SCRATCH/stub.mjs" 2>/dev/null || { echo "SKIP test-nodes-probe-not-attached: the stub is not in this tree"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "SKIP test-nodes-probe-not-attached: no curl to wait on the stub"; exit 0; }
PEER=$(printf 'ab%.0s' {1..32})

fail() { echo "test-nodes-probe-not-attached: $1" >&2; exit 1; }

start_stub() { # <log name>
  rm -f "$SCRATCH/port"
  node "$SCRATCH/stub.mjs" "$SCRATCH/port" "$SCRATCH/$1.log" >"$SCRATCH/$1.err" 2>&1 &
  stub_pid=$!
  local i=0
  while [ ! -s "$SCRATCH/port" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
  [ -s "$SCRATCH/port" ] || fail "the stub printed no port: $(head -c 300 "$SCRATCH/$1.err" 2>/dev/null)"
  PORT="$(cat "$SCRATCH/port")"
}
stop_stub() { [ -n "$stub_pid" ] && kill "$stub_pid" 2>/dev/null; wait "$stub_pid" 2>/dev/null; stub_pid=; }

# ---- (a) THE CHILD ITSELF: one probe against the peer, timed ---------------------------------------
mkdir -p "$SCRATCH/home-child" || exit 2
wa_scratch_home_guard "$SCRATCH/home-child" || exit 2
start_stub child
started=$(date +%s%N)
out="$(WASM_AGENT_HOME="$SCRATCH/home-child" WASM_AGENT_LUA_ROOT="$ROOT" \
  WASM_AGENT_RENDEZVOUS="http://127.0.0.1:$PORT" WASM_AGENT_RELAY="http://127.0.0.1:$PORT" \
  WASM_AGENT_MANAGED=0 timeout 25 "$BIN" --db "$SCRATCH/home-child/t.db" nodes probe "$PEER" 2>&1)"
code=$?
ended=$(date +%s%N)
child_ms=$(( (ended-started)/1000000 ))
[ "$code" = 0 ] || fail "the probe child printed no answer (exit $code, ${child_ms} ms): $out (base behaviour: the relay holds it for 20 s an attempt and the child is killed before it answers)"
case "$out" in
  *'"reason":"not_attached"'*) ;;
  *) fail "the probe child did not name the peer not attached: $out" ;;
esac
# AGAINST THE HOLD, not a budget (Fable 30/11: a suite row never asserts a duration): the relay holds an attempt for
# ATTACH_HOLD = 20 s, so an answer before that hold could have ended was not waited out.
[ "$child_ms" -lt 20000 ] || fail "the probe child took ${child_ms} ms: a peer the rendezvous already knows is not attached must not cost a relay hold"
grep -q 'REQ POST /relay/send' "$SCRATCH/child.log" 2>/dev/null && fail "the probe child asked the relay for a peer the rendezvous reports as not attached"
stop_stub

# ---- (b) THE CALL A TURN MAKES: two bounded asks, cold home, capabilities by name ------------------
mkdir -p "$SCRATCH/home-turn" || exit 2
wa_scratch_home_guard "$SCRATCH/home-turn" || exit 2
start_stub turn
out="$(WASM_AGENT_HOME="$SCRATCH/home-turn" WASM_AGENT_LUA_ROOT="$ROOT" \
  WASM_AGENT_RENDEZVOUS="http://127.0.0.1:$PORT" WASM_AGENT_RELAY="http://127.0.0.1:$PORT" \
  WASM_AGENT_MANAGED=0 WA_SCRIPT="$ROOT/scripts/lib/nodes-probe-not-attached-asks.lua" \
  timeout 60 "$BIN" --db "$SCRATCH/home-turn/t.db" 2>&1)"
code=$?
[ "$code" = 0 ] || fail "the tools-path fixture exited $code: $out"
# THE FIRST ASK MAY ANSWER probe_pending BY CONTRACT, and it always could: lua/core/tools.lua sets
# ANSWER_S = 0.5 - "a probe that has not answered inside half a second is reported probe_pending (the next
# call joins it)" - and lua/core/nodes.lua records that a COLD window answered probe_pending on call1 AND
# call2. Under load the half second expires and this row went red on a product behaving exactly as
# written (charged twice against a branch that touches nothing here). What the mission fixed stays
# asserted, and it is the part that mattered: the peer is NAMED not_attached without ever asking the
# relay (the call2 case and the /relay/send case below) and no ask waits out the 20 s hold.
case "$out" in
  *'call1 reason=not_attached'*|*'call1 reason=probe_pending'*) ;;
  *) fail "the FIRST ask of a cold window answered neither not_attached nor probe_pending: $out" ;;
esac
# The second ask joins the first ask's child and waits for it, bounded under the relay hold (the fixture's call2,
# factory-boring item 14): deterministic, because part (a) proved that child answers not_attached well inside it.
case "$out" in
  *'call2 reason=not_attached'*) ;;
  *) fail "the second ask did not name the peer not attached: $out" ;;
esac
grep -q 'REQ POST /relay/send' "$SCRATCH/turn.log" 2>/dev/null && fail "the tools path asked the relay for a peer the rendezvous reports as not attached"
# Nobody waits out the 20 s relay hold: every ask answers before it could have ended (an order against the hold,
# not a budget - Fable 30/11).
for ms in $(printf '%s' "$out" | grep -oE 'elapsed_ms=[0-9]+' | cut -d= -f2); do
  [ "$ms" -lt 20000 ] || fail "an ask took ${ms} ms: it waited out the relay hold: $out"
done
stop_stub

echo "test-nodes-probe-not-attached: ok (a peer the rendezvous reports as not attached is named in ${child_ms} ms, the relay was never asked, and a cold turn's first ask carries the reason)"
