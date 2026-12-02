#!/usr/bin/env bash
# CASE (b) OF THE OWN-ROWS SPLIT (amendment 2026-12-02T11:22:19Z, Fable): differing rows that are NOT the branch's
# own, at most three, do not stop the prove - each is recorded as `environment` in items.tsv and printed by name
# ("NOT JUDGED, not this branch's: ..."), and the prove goes on, so it may end green.
#
# Why this case exists at all: at load 20 a proof shows one differing row often, each one was becoming
# environment_blocked, and a lease line cannot be run at load 20 if every busy machine refuses every landing.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$ROOT/scripts/lib/main-red-attribution.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-prove-others-XXXXXX") || { echo 'prove-tolerates-others: no scratch directory' >&2; exit 1; }
trap 'rm -rf "$work"' EXIT
checks=0
ok() { if [ "$2" = 1 ]; then checks=$((checks + 1)); echo "ok - $1"; else echo "FAIL - $1${3:+: $3}"; exit 1; fi; }

# One differing row, none of them the branch's own -> continue.
printf 'checks\twct-query\n' > "$work/one"; : > "$work/own"
ok 'one differing row that is not the branch own does not stop the prove' \
  "$([ "$(wa_prove_differing_verdict "$work/one" "$work/own")" = continue ] && echo 1 || echo 0)" \
  "$(wa_prove_differing_verdict "$work/one" "$work/own")"
# Three is still the machine being busy.
printf 'checks\ta\nchecks\tb\nchecks\tc\n' > "$work/three"
ok 'three differing rows still continue (the cap is three)' \
  "$([ "$(wa_prove_differing_verdict "$work/three" "$work/own")" = continue ] && echo 1 || echo 0)" \
  "$(wa_prove_differing_verdict "$work/three" "$work/own")"
# No differing row at all is the ordinary path: nothing recorded, nothing to decide.
: > "$work/none"
ok 'no differing row is the ordinary continue' \
  "$([ "$(wa_prove_differing_verdict "$work/none" "$work/own")" = continue ] && echo 1 || echo 0)"

# The leg: it records `environment` (never `main-red`) and prints the rows by name, and does NOT exit 3 there.
leg=$ROOT/scripts/ship-check.sh
arm=$(sed -n '/^  \*)$/,/;;/p' "$leg")
ok 'a tolerated differing row is printed by name as not judged' \
  "$(printf '%s' "$arm" | grep -q 'NOT JUDGED, not this branch' && echo 1 || echo 0)"
ok 'and it is recorded as environment in items.tsv, never as main red' \
  "$(printf '%s' "$arm" | grep -q 'environment' && ! printf '%s' "$arm" | grep -q 'main-red' && echo 1 || echo 0)"
ok 'and that arm does not stop the prove' \
  "$(! printf '%s' "$arm" | grep -q 'exit 3' && echo 1 || echo 0)"
printf 'test-prove-tolerates-others: %s checks, all ok\n' "$checks"

