#!/usr/bin/env bash
# CASE (c) OF THE OWN-ROWS SPLIT (amendment 2026-12-02T11:22:19Z, Fable): MORE THAN THREE differing rows is not a busy
# machine, it is a broken environment - the prove exits 3, as it did before the split, and names every row.
#
# The count is the whole point: one to three differing rows are the load; four or more in one proof means the
# environment the prove grades with is not the one health grades with, and that is a defect to fix, not to tolerate.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$ROOT/scripts/lib/main-red-attribution.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-prove-broken-XXXXXX") || { echo 'prove-environment-broken: no scratch directory' >&2; exit 1; }
trap 'rm -rf "$work"' EXIT
checks=0
ok() { if [ "$2" = 1 ]; then checks=$((checks + 1)); echo "ok - $1"; else echo "FAIL - $1${3:+: $3}"; exit 1; fi; }
: > "$work/own"
printf 'checks\ta\nchecks\tb\nchecks\tc\nchecks\td\n' > "$work/four"
ok 'four differing rows that are not the branch own refuse the judgement' \
  "$([ "$(wa_prove_differing_verdict "$work/four" "$work/own")" = 'refuse-many 4' ] && echo 1 || echo 0)" \
  "$(wa_prove_differing_verdict "$work/four" "$work/own")"
# The count is what is reported, so a reader can tell a broken environment from a busy one.
printf 'lua\tscripts/a.lua\nlua\tscripts/b.lua\nlua\tscripts/c.lua\nlua\tscripts/d.lua\nlua\tscripts/e.lua\n' > "$work/five"
ok 'and it reports how many there were' \
  "$([ "$(wa_prove_differing_verdict "$work/five" "$work/own")" = 'refuse-many 5' ] && echo 1 || echo 0)" \
  "$(wa_prove_differing_verdict "$work/five" "$work/own")"
# The leg: that arm refuses (exit 3) and names the rows it refused on.
leg=$ROOT/scripts/ship-check.sh
arm=$(sed -n '/refuse-many\*)/,/;;/p' "$leg")
ok 'the prove refuses a broken environment (exit 3)' "$(printf '%s' "$arm" | grep -q 'exit 3' && echo 1 || echo 0)"
ok 'and it says the environment itself is broken, not the tree' \
  "$(printf '%s' "$arm" | grep -q 'environment itself is broken' && echo 1 || echo 0)"
ok 'and every differing row is named' "$(printf '%s' "$arm" | grep -q 'SHIP-FAIL' && echo 1 || echo 0)"
printf 'test-prove-environment-broken: %s checks, all ok\n' "$checks"

