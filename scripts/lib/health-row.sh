# ONE OWNER FOR "IS THIS ROW GREEN AT THIS COMMIT?" (factory-health.sh's confirm and bisect, and the queue's re-judge of a
# health revert at its turn - scripts/factory-health-row.sh). The row alone, in one stable tree (warm builds).
#   health_row_at <repo> <tree> <work> <log> <commit> <section> <name> -> 0 green, 1 red, 2 could not run it,
#   3 the row does not exist at that commit (Fable 01/12: a row a landing ADDED is new in it - never a reason for no
#   verdict; measured 01/12: test-low-priority, added by 83d96465, made health STUCK "could not run it alone at
#   b64d467f" for 1.7 h)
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
  : > "$work/rows"; : > "$work/checks"
  case "$2" in lua) echo "$3" > "$work/rows" ;; *) echo none > "$work/rows"; echo "$3" > "$work/checks" ;; esac
  rm -f "$work/row.json"
  ( cd "$tree" && WA_FAST_ALONE=1 WA_FAST_JOBS=1 WA_FAST_ROWS="$work/rows" WA_FAST_CHECKS="$work/checks" WA_FAST_RESULT="$work/row.json" \
      nice -n 19 bash scripts/fast.sh ) >> "$log" 2>&1
  [ -s "$work/row.json" ] || return 2
  # The row must have RUN: a result that does not name it judged nothing.
  jq -e --arg n "$3" '[.checks[] | select(.name == $n)] | length > 0' "$work/row.json" >/dev/null 2>&1 || return 2
  jq -e --arg n "$3" '[.checks[] | select(.name == $n and .status == "fail")] | length == 0' "$work/row.json" >/dev/null 2>&1 && return 0
  return 1
}
