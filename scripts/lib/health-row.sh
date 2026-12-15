# ONE OWNER FOR "IS THIS ROW GREEN AT THIS COMMIT?" (factory-health.sh's confirm and bisect, and the queue's re-judge of a
# health revert at its turn - scripts/factory-health-row.sh). The row alone, in one stable tree (warm builds).
#   health_row_at <repo> <tree> <work> <log> <commit> <section> <name> -> 0 green, 1 red,
#   2 the runner did not finish (no result file: a crash, a kill, a full disk),
#   3 the row does not exist at that commit (Fable 01/12: a row a landing ADDED is new in it - never a reason for no
#   verdict; measured 01/12: test-low-priority, added by 83d96465, made health STUCK "could not run it alone at
#   b64d467f" for 1.7 h),
#   4 THE ROW DID NOT RUN (the alone run selected 0 rows, or the runner recorded it as skip),
#   5 the row passed but the fast run that measured it FAILED (summary.ok is not true): not judged, never green;
#     <work>/row.why names fast's own verdict line.
#
# 4 IS NOT GREEN, AND IT IS NOT FLAKY (mission health-verdict-has-one-owner, 02/12). MEASURED: a health run lost
# its binary mid-suite and 511 rows went red with "env: '<tree>/release/wa': No such file or directory". Health
# then "confirmed" each one, alone; every one of those alone runs selected 0 rows and the runner recorded the row
# as `skip`, which the old rule read as "not failed" and therefore green - so each real red was written down as
# "flaky (alone 0/0), not acted on", ~10-15 s each and two hours in all, and a REAL red would have been excused
# the same way. A row that did not run judged nothing, and 4 says exactly that.
# Seam (tests): WA_HEALTH_ROW <tree> <section> <name> exits 0 green / 1 red.
health_row_at() {
  local repo=$1 tree=$2 work=$3 log=$4; shift 4
  if [ ! -d "$tree" ]; then git -C "$repo" worktree add -q --detach "$tree" "$1" >/dev/null 2>&1 || return 2
  else git -C "$tree" checkout -q --detach --force "$1" >/dev/null 2>&1 || return 2; fi
  if [ -n "${WA_HEALTH_ROW:-}" ]; then $WA_HEALTH_ROW "$tree" "$2" "$3"; return; fi
  case "$2" in
    lua) [ -f "$tree/$3" ] || return 3 ;;
    # `check <name>` anywhere on its line: rows are declared with env prefixes too (WA_BIN="$bin" check memory-setup-once ...;
    # measured 01/12: the start-anchored form read that real row as absent, 3/3).
    *) grep -qE "(^|[[:space:];&|])check[[:space:]]+$3([[:space:]]|$)" "$tree/scripts/fast.sh" 2>/dev/null || return 3 ;;
  esac
  : > "$work/rows"; : > "$work/checks"; rm -f "$work/row.why"
  # FAST'S OWN VERDICT NEEDS ITS PROBE (mission health-confirm-runs-rows, 14/12). fast.sh fails any run in which
  # scripts/test-fast-row-environment.lua did not run ("never ran, so nothing checked that this runner's variables
  # reach its rows"), and WA_FAST_ALONE drops the core rows - so EVERY alone run was a FAILED fast run, whatever the
  # row did. Measured 14/12 23:07Z: the re-judge of install-front-door answered green while its own run said
  # "fast path FAILED (1 of 2 checks)". The probe is named with the row, where this commit has it, so the run can
  # certify itself; the answer below reads that certification.
  local probe=scripts/test-fast-row-environment.lua
  [ -f "$tree/$probe" ] && [ "$3" != "$probe" ] && echo "$probe" >> "$work/rows"
  case "$2" in lua) echo "$3" >> "$work/rows" ;; *) [ -s "$work/rows" ] || echo none > "$work/rows"; echo "$3" > "$work/checks" ;; esac
  rm -f "$work/row.json"
  ( cd "$tree" && WA_FAST_ALONE=1 WA_FAST_JOBS=1 WA_FAST_ROWS="$work/rows" WA_FAST_CHECKS="$work/checks" WA_FAST_RESULT="$work/row.json" \
      nice -n 19 bash scripts/fast.sh ) >> "$log" 2>&1
  [ -s "$work/row.json" ] || return 2
  # THE ROW MUST HAVE RUN, and `pass` or `fail` is the only pair of statuses that means it did: fast.sh records
  # `skip` for a row that was selected but never executed (its `first_error` carries the reason). A skip is not
  # a green row - it is a row nothing judged - so it answers 4, never 0.
  jq -e --arg n "$3" '[.checks[] | select(.name == $n) | select(.status == "pass" or .status == "fail")] | length > 0' \
    "$work/row.json" >/dev/null 2>&1 || return 4
  jq -e --arg n "$3" '[.checks[] | select(.name == $n and .status == "fail")] | length == 0' "$work/row.json" >/dev/null 2>&1 || return 1
  # GREEN IS FAST'S GREEN, NOT ONLY THE ROW'S STATUS (amendment 14/12 23:07Z). A row that passed inside a fast run
  # that FAILED (a guard, the probe, a provisioning check - failures that are counted but are not rows) was not
  # proved green: the run that measured it says it cannot be trusted. That is 5 - not judged, never green.
  jq -e '.summary.ok == true' "$work/row.json" >/dev/null 2>&1 && return 0
  jq -r '"fast'"'"'s own verdict: " + (.summary.verdict // "no summary verdict")' "$work/row.json" > "$work/row.why" 2>/dev/null
  return 5
}
