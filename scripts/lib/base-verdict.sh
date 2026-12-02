#!/usr/bin/env bash
# WHO ANSWERS "IS THIS ROW RED ON THE BASE?" (mission every-proof-leaves-a-record, amendment 02/12 15:31Z).
#
# MEASURED, and the most serious defect we have: the union's full prove (0bb467b5d + main e0fcfb45). The branch ADDS
# scripts/lib/recorded-readers.sh; the check `fast-rows` went red on it ("a second copy of the row inventory lives
# in: scripts/lib/recorded-readers.sh"); the prove re-ran that row on a base tree of its own, which ALSO said red - so
# the ship called it "already red on main, not this branch's" and the proof said GREEN for a RED branch. Health's own
# run of that very commit (fast-result-e0fcfb454ef2.json: `fast-rows` = pass) says the row is green there. A re-run is
# a second opinion, and a second opinion in another environment is not a fact about main.
#
# SO HEALTH ANSWERS, ONCE. When health has a real verdict for the base sha, THAT verdict is the answer and nothing
# re-runs the row on a base tree: one question, one owner. The reader reads, in order of fidelity:
#
#   1. health's own result file for that commit - <main-health root>/fast-result-<sha12>.json, the same artifact shape
#      every run writes (scripts/fast-result.mjs): one row per check, with its section and its verdict;
#   2. health's own log of that commit - <root>/fast-<sha12>.log: "FAIL <name> (...)", "fast: <name> ok (Nms)", and a
#      verdict line ("fast path ok|FAILED|could not run") that says the run finished at all;
#   3. the record health writes for the machine - <missions>/main-health.json (scripts/lib/main-red-attribution.sh
#      already reads it; wa_health_row_state is reused, not copied).
#
# A row named as failing is `red` (main's own, as before). A row the run finished without failing is `green` - it was
# NOT red there, so a prove that sees it red is looking at the BRANCH or at its own environment, and the caller decides
# which (scripts/ship-check.sh: the branch's own rows are not judged, exit 3). Anything else - no record, a record
# about another commit, an unfinished run - is `unknown`, and the caller keeps its own answer: unknown is never yes.
#
# This file is the ONE place a later owner (health-verdict-has-one-owner) has to change: every caller asks
# wa_base_has_verdict / wa_base_verdict / wa_base_source, and nothing else.

# Where health keeps its own runs (scripts/main-health.sh: root=${WA_MAIN_HEALTH_ROOT:-$HOME/.wasm-agent/main-health}).
wa_health_root() {
  printf '%s' "${WA_MAIN_HEALTH_ROOT:-$HOME/.wasm-agent/main-health}"
}

# <commit> <prefix> -> the file named <prefix>-<12 of the commit>.<ext>, by prefix so an abbreviation works either way.
wa_health_file_for() {
  local sha=${1:-} prefix=${2:-} ext=${3:-} dir f base
  [ -n "$sha" ] && [ -n "$prefix" ] || return 0
  dir=$(wa_health_root)
  f="$dir/$prefix-$(printf '%s' "$sha" | cut -c1-12).$ext"
  [ -r "$f" ] && { printf '%s' "$f"; return 0; }
  for f in "$dir/$prefix"-*."$ext"; do
    [ -r "$f" ] || continue
    base=$(basename "$f"); base=${base#"$prefix"-}; base=${base%."$ext"}
    [ -n "$base" ] || continue
    case "$sha" in "$base"*) printf '%s' "$f"; return 0 ;; esac
    case "$base" in "$sha"*) printf '%s' "$f"; return 0 ;; esac
  done
  return 0
}

# <commit> -> health's result file for it, or empty.
wa_health_result_for() { wa_health_file_for "${1:-}" fast-result json; }

# <commit> -> health's log for it, or empty.
wa_health_log_for() { wa_health_file_for "${1:-}" fast log; }

# <commit> -> the ROW LIST that run wrote (amendment 02/12 15:49Z): the archive scripts/fast.sh keeps at
# <root>/rows/<stamp>-<sha12>.tsv, one line per Lua row (exit, ms, row, last line, kind). It is the only record of WHICH
# rows a run executed, so "not failed" can be read as green only for a row that is LISTED.
wa_health_rows_for() {
  local sha=${1:-} dir f base
  [ -n "$sha" ] || return 0
  dir="$(wa_health_root)/rows"
  [ -d "$dir" ] || return 0
  for f in $(ls -1t "$dir"/*.tsv 2>/dev/null); do
    base=$(basename "$f")
    base=${base#*-}
    base=${base%.tsv}
    [ -n "$base" ] || continue
    case "$sha" in "$base"*) printf '%s' "$f"; return 0 ;; esac
    case "$base" in "$sha"*) printf '%s' "$f"; return 0 ;; esac
  done
  return 0
}

# <rows file> <row> -> green | red | unknown. Listed with exit 0 is green; listed with a non-zero exit is red; NOT
# LISTED IS UNKNOWN - a row the run never ran was not "not red", it was not graded.
wa_health_rows_row_state() {
  local file=${1:-} row=${2:-} exit_code
  [ -n "$row" ] && [ -r "$file" ] || { printf unknown; return 0; }
  exit_code=$(awk -F'\t' -v want="$row" '$3 == want { print $1; found = 1; exit } END { if (!found) exit 1 }' "$file" 2>/dev/null) || { printf unknown; return 0; }
  if [ "${exit_code:-1}" = 0 ]; then printf green; else printf red; fi
}

# <result file> <row> -> green | red | unknown. A row the result does not name is unknown (health did not run it).
wa_health_result_row_state() {
  local file=${1:-} row=${2:-} status
  [ -n "$row" ] && [ -r "$file" ] || { printf unknown; return 0; }
  command -v jq >/dev/null 2>&1 || { printf unknown; return 0; }
  status=$(jq -r --arg row "$row" '[.checks[]? | select(.name == $row) | .status] | first // ""' "$file" 2>/dev/null) || { printf unknown; return 0; }
  case "$status" in
    pass) printf green ;;
    fail) printf red ;;
    *) printf unknown ;;
  esac
}

# <log> <row> -> green | red | unknown. `red` only for a FAIL line that names it, and `green` ONLY for a row the run
# NAMED as ok (amendment 02/12 15:49Z): this used to answer green for any name the log did not mention, which turned "a
# row health never ran" into "green on main" and excused it. An unfinished log says nothing about any row.
wa_health_log_row_state() {
  local log=${1:-} row=${2:-}
  [ -n "$row" ] && [ -r "$log" ] || { printf unknown; return 0; }
  grep -qE '^fast path (ok|FAILED|could not run)' "$log" 2>/dev/null || { printf unknown; return 0; }
  if awk -v want="$row" '
      $1 == "FAIL" {
        name = $2
        if (name == "lua") name = $3          # a Lua row prints "FAIL lua <script>"
        if (name == want) found = 1
      }
      END { exit found ? 0 : 1 }
    ' "$log"; then printf red; return 0; fi
  # The runner names a passing check on its own ok line; a Lua row that failed would have printed FAIL above, and the
  # lua summary line says how many ran.
  if grep -qF -- ": $row ok (" "$log" 2>/dev/null || grep -qF -- "ok $row " "$log" 2>/dev/null; then printf green; return 0; fi
  printf unknown
}

# <commit> <row> -> green | red | unknown. The verdict health owns, in the order the file header states.
wa_base_verdict() {
  local sha=${1:-} row=${2:-} file state
  file=$(wa_health_result_for "$sha")
  if [ -n "$file" ]; then
    state=$(wa_health_result_row_state "$file" "$row")
    [ "$state" = unknown ] || { printf '%s' "$state"; return 0; }
  fi
  # THE RUN'S OWN ROW LIST (amendment 02/12 15:49Z): listed and not failed = green, NOT LISTED = unknown.
  file=$(wa_health_rows_for "$sha")
  if [ -n "$file" ]; then
    state=$(wa_health_rows_row_state "$file" "$row")
    [ "$state" = unknown ] || { printf '%s' "$state"; return 0; }
  fi
  file=$(wa_health_log_for "$sha")
  if [ -n "$file" ]; then
    state=$(wa_health_log_row_state "$file" "$row")
    [ "$state" = unknown ] || { printf '%s' "$state"; return 0; }
  fi
  if command -v wa_health_row_state >/dev/null 2>&1; then
    state=$(wa_health_row_state "$(wa_health_record_path 2>/dev/null)" "$sha" "$row" 2>/dev/null)
    [ "$state" = unknown ] || { printf '%s' "$state"; return 0; }
  fi
  printf unknown
}

# <commit> -> 0 when health has a real verdict for that commit at all (so nothing needs re-running on a base tree).
wa_base_has_verdict() {
  local sha=${1:-} file
  [ -n "$sha" ] || return 1
  file=$(wa_health_result_for "$sha")
  if [ -n "$file" ] && command -v jq >/dev/null 2>&1; then
    [ "$(jq -r '.summary.ok // "" | tostring' "$file" 2>/dev/null)" != "" ] && return 0
  fi
  file=$(wa_health_log_for "$sha")
  if [ -n "$file" ] && grep -qE '^fast path (ok|FAILED|could not run)' "$file" 2>/dev/null; then return 0; fi
  if command -v wa_health_row_state >/dev/null 2>&1 && command -v wa_health_record_path >/dev/null 2>&1; then
    if command -v jq >/dev/null 2>&1; then
      file=$(wa_health_record_path 2>/dev/null)
      if [ -r "$file" ]; then
        chain=$(jq -r '.sha // ""' "$file" 2>/dev/null) || chain=""
        [ -n "$chain" ] || return 1
        case "$sha" in "$chain"*) return 0 ;; esac
        case "$chain" in "$sha"*) return 0 ;; esac
      fi
    fi
  fi
  return 1
}

# <commit> -> the file that answered (for the ship check's line: a reader must be able to see WHO was asked).
wa_base_source() {
  local sha=${1:-} file
  file=$(wa_health_result_for "$sha"); [ -n "$file" ] && { printf '%s' "$file"; return 0; }
  file=$(wa_health_log_for "$sha"); [ -n "$file" ] && { printf '%s' "$file"; return 0; }
  if command -v wa_health_record_path >/dev/null 2>&1; then wa_health_record_path; fi
  return 0
}
