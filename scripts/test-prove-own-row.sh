#!/usr/bin/env bash
# CASE (a) OF THE OWN-ROWS SPLIT (amendment 2026-12-02T11:22:19Z, Fable): a differing row that is THE BRANCH'S OWN
# is NOT JUDGED - the prove exits 3 ("the machine could not run the checks"), as it did before the split.
#
# A differing row is red here, red in the base tree, and GREEN in main-health on the same commit. That is the prove's
# environment or a load flake for a row the branch did not touch - but a row the DIFF REACHED is the branch's to
# answer, and a record about another environment never excuses it. Fable's own-rows rule names three ways a row is the
# branch's own, and this row checks all three, then the verdict, then the leg that acts on it.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$ROOT/scripts/lib/main-red-attribution.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-prove-own-XXXXXX") || { echo 'prove-own-row: no scratch directory' >&2; exit 1; }
trap 'rm -rf "$work"' EXIT
checks=0
ok() { if [ "$2" = 1 ]; then checks=$((checks + 1)); echo "ok - $1"; else echo "FAIL - $1${3:+: $3}"; exit 1; fi; }
: > "$work/rows"; : > "$work/checks"; : > "$work/paths"
printf 'memory-setup-once\n' > "$work/checks"                       # in the plan: the diff reached it
printf 'lua/core/land.lua\nscripts/test-pin-label.sh\n' > "$work/paths"  # the diff names two rows' own scripts

# 1. The plan says it: a check the ship selected is a check the diff reached.
ok 'a check in the plan is the branch own' \
  "$([ "$(wa_row_is_own memory-setup-once checks "$work/rows" "$work/checks" "$work/paths")" = yes ] && echo 1 || echo 0)" \
  "$(wa_row_is_own memory-setup-once checks "$work/rows" "$work/checks" "$work/paths")"
# 2. The diff says it: a check whose own script the diff names, with no plan list at all.
ok 'a check whose script the diff names is the branch own' \
  "$([ "$(wa_row_is_own pin-label checks '' '' "$work/paths")" = yes ] && echo 1 || echo 0)" \
  "$(wa_row_is_own pin-label checks '' '' "$work/paths")"
# 3. A Lua row IS a script path, so the diff names it exactly.
printf 'scripts/test-cli-view.lua\n' > "$work/paths.lua"
ok 'a Lua row the diff names is the branch own' \
  "$([ "$(wa_row_is_own scripts/test-cli-view.lua lua '' '' "$work/paths.lua")" = yes ] && echo 1 || echo 0)"
# 4. A row nothing names is NOT the branch's own (case (b)'s territory, asserted here from the other side).
printf 'docs/UNRELATED.md\n' > "$work/paths.other"
ok 'a row nothing names is not the branch own' \
  "$([ "$(wa_row_is_own wct-query checks '' '' "$work/paths.other")" = no ] && echo 1 || echo 0)" \
  "$(wa_row_is_own wct-query checks '' '' "$work/paths.other")"

# 5. The verdict: one own row among the differing ones refuses the judgement.
printf 'checks\tpin-label\nchecks\twct-query\n' > "$work/differs"
printf 'pin-label\n' > "$work/own"
verdict=$(wa_prove_differing_verdict "$work/differs" "$work/own")
ok 'the verdict is refuse-own, with the row named' "$(case "$verdict" in 'refuse-own pin-label') echo 1 ;; *) echo 0 ;; esac)" "$verdict"
# An own row wins over the count: two differing rows, one of them the branch's.
printf 'checks\tpin-label\nchecks\ta\nchecks\tb\n' > "$work/differs.4"
printf 'pin-label\n' > "$work/own.one"
ok 'one own row refuses even beside three others' \
  "$(case "$(wa_prove_differing_verdict "$work/differs.4" "$work/own.one")" in 'refuse-own pin-label') echo 1 ;; *) echo 0 ;; esac)" \
  "$(wa_prove_differing_verdict "$work/differs.4" "$work/own.one")"

# 6. The leg that acts on it: the refuse-own arm names the row and exits 3 (the queue's environment_blocked path).
leg=$ROOT/scripts/ship-check.sh
ok 'the prove refuses an own differing row (exit 3) instead of waving it through' \
  "$(grep -q 'refuse-own\*)' "$leg" && sed -n '/refuse-own\*)/,/;;/p' "$leg" | grep -q 'exit 3' && echo 1 || echo 0)"
ok 'and it names the row on a SHIP-FAIL line' \
  "$(sed -n '/refuse-own\*)/,/;;/p' "$leg" | grep -q 'SHIP-FAIL' && echo 1 || echo 0)"
printf 'test-prove-own-row: %s checks, all ok\n' "$checks"

