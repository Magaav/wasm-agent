#!/usr/bin/env bash
# THE SECOND OPINION ON A SECTION THAT IS NOT RE-RUNNABLE BY NAME (11/12).
#
# scripts/ship-check.sh charges a `rust <crate>` failure at once, because a crate's cargo tests cannot be re-run by a name
# the runner knows. That rule cost three full re-proves in one day (a lock race under two proofs, a ship-check assertion,
# a tampered-artifact test whose neighbour overwrote its file), each passing alone. scripts/lib/second-opinion.sh re-runs
# the crate alone first; this row proves that it does, that it says so, and that it still charges a crate that fails
# twice - a second opinion must not become a way for a real red to pass.
#
#   bash scripts/test-second-opinion.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "${2:-}" = 1 ]; then echo "ok   $1"; else failed=$((failed + 1)); echo "FAIL $1${3:+: $3}"; fi; }

[ -f scripts/lib/second-opinion.sh ] || { echo 'FAIL scripts/lib/second-opinion.sh is missing'; exit 1; }
. scripts/lib/second-opinion.sh

# A CARGO THAT FAILS UNTIL A GIVEN CALL: the stub is the whole point - the decision is taken from the exit code, never
# from parsing a log, so a stub is enough to prove the rule.
stub=$(mktemp -d)
cat > "$stub/cargo" <<'STUB'
#!/usr/bin/env bash
n=$(( $(cat "${CARGO_COUNT:-/dev/null}" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "${CARGO_COUNT:-/dev/null}"
if [ -n "${EXPECT_TERM_TARGET:-}" ]; then
  [ "${CARGO_TARGET_DIR:-}" = "$EXPECT_TERM_TARGET" ] && [ -x "$CARGO_TARGET_DIR/release/wa-term" ] || {
    echo 'error: no wa-term beside the test binary' >&2; exit 101;
  }
fi
if [ "$n" -ge "${CARGO_PASS_AT:-2}" ]; then exit 0; fi
echo "thread 'a_test' panicked at wa-engine/tests/x.rs:1" >&2
exit 101
STUB
chmod +x "$stub/cargo"
export PATH="$stub:$PATH"

# 1. THE RE-RUN PASSES -> FLAKY, NOT CHARGED (ship_second_opinion returns 1, its "do not charge"). The function makes
# ONE cargo call - that call IS the second opinion, from the perspective of the proof that just charged it - so the stub
# passes on its first invocation.
export CARGO_COUNT="$stub/count1" CARGO_PASS_AT=1
export WA_SECOND_OPINION_WHY="$stub/why1"
ship_second_opinion "rust wa-engine"; rc=$?
ok 'a crate green alone is not charged' "$([ "$rc" -eq 1 ] && echo 1 || echo 0)" "exit $rc"
ok 'and a green re-run writes no charge reason' "$([ ! -s "$stub/why1" ] && echo 1 || echo 0)"

# 2. RED TWICE -> CHARGED (returns 0). The second opinion must never wave a real red through.
export CARGO_COUNT="$stub/count2" CARGO_PASS_AT=99
export WA_SECOND_OPINION_WHY="$stub/why2"
ship_second_opinion "rust wa-engine"; rc=$?
ok 'a crate red alone is charged' "$([ "$rc" -eq 0 ] && echo 1 || echo 0)" "exit $rc"
ok 'and the reason it was charged is captured for the report' "$(grep -q 'panicked' "$stub/why2" 2>/dev/null && echo 1 || echo 0)"

# #441: fast.sh built wa-term in this tree's target. The isolated cargo test used
# rust/target instead, so a graph failure turned into an unrelated pasted-image panic.
. scripts/lib/build-target.sh
term_target=$(WASM_AGENT_HOME="$stub" wa_build_target "$ROOT") || exit 1
mkdir -p "$term_target/release"
touch "$term_target/release/wa-term"; chmod +x "$term_target/release/wa-term"
export CARGO_COUNT="$stub/count-term" CARGO_PASS_AT=1 WA_SECOND_OPINION_WHY="$stub/why-term"
WASM_AGENT_HOME="$stub" EXPECT_TERM_TARGET="$term_target" CARGO_TARGET_DIR="$stub/other" \
  ship_second_opinion "rust wa-capabilities"; rc=$?
ok 'the capabilities re-run sees the terminal built by fast.sh' "$([ "$rc" -eq 1 ] && [ "$(cat "$CARGO_COUNT")" = 1 ] && echo 1 || echo 0)" "exit $rc"
CARGO_PASS_AT=99 WASM_AGENT_HOME="$stub" EXPECT_TERM_TARGET="$term_target" \
  ship_second_opinion "rust wa-capabilities"; rc=$?
ok 'a real capabilities failure still counts' "$([ "$rc" -eq 0 ] && grep -q 'panicked' "$WA_SECOND_OPINION_WHY" && echo 1 || echo 0)"

# 3. ANYTHING THAT IS NOT A CRATE HAS NO SECOND OPINION: charged as before, and nothing runs.
export CARGO_COUNT="$stub/count3" CARGO_PASS_AT=1
ship_second_opinion "checks queue-pin"; rc=$?
ok 'a non-rust section is charged without a second run' "$([ "$rc" -eq 0 ] && echo 1 || echo 0)" "exit $rc"
ok 'and it ran no cargo at all' "$([ ! -f "$stub/count3" ] && echo 1 || echo 0)"

# 4. THE WIRING: ship-check.sh sources the one implementation and charges only what stays charged.
body=$(sed -n '/THE SECOND OPINION LIVES IN ONE PLACE/,/^fi$/p' scripts/ship-check.sh)
ok 'ship-check.sh loads the one implementation' "$(grep -q 'scripts/lib/second-opinion.sh' scripts/ship-check.sh && echo 1 || echo 0)"
ok 'ship-check.sh charges from the charged list, not from the failed list' "$(grep -q 'work/charged.other' scripts/ship-check.sh && echo 1 || echo 0)"
ok 'and it says flaky out loud' "$(grep -q 'flaky, not charged' scripts/ship-check.sh && echo 1 || echo 0)"

rm -rf "$stub"
if [ "$failed" -gt 0 ]; then echo "$failed failed"; exit 1; fi
echo "second-opinion ok ($checks checks)"
