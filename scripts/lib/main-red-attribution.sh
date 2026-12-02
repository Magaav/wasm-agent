#!/usr/bin/env bash
# WHO OWNS "RED ON MAIN" (mission prove-environment-sees-what-health-sees, 02/12).
#
# MEASURED on 73f94e74: the release-cuts prove
# (.git/wa-landing-queue/prove-change-release-cuts-a-named-commit-9d7227a8ad9a.log) re-ran its 18 red names on
# main's own tree and wrote 15 of them to <git dir>/wa-factory/items.tsv as main's own red - while
# main-health's recorded run of that very commit (~/.wasm-agent/main-health/fast-73f94e74ea7d.log, 09:13-09:35Z)
# was red on 6 rows and agreed on ONE of the 15. Fourteen rows were green in health and "main's red" in the
# prove, so a landing would have waved them through - and today's work is exactly those rows (the installer P0's
# test-install / test-fresh-install).
#
# The rule this file exists to make true: HEALTH OWNS "RED ON MAIN"; A PROVE ONLY READS IT.
#   * health has a record for the SAME commit and the row is not in its failed list  -> `green`: the prove's row
#     is the prove's ENVIRONMENT, not main's red, and calling it main's hides the difference;
#   * health has a record and the row IS in its failed list                             -> `red`: main's own, as before;
#   * health's record is about another commit, is missing, or cannot be read             -> `unknown`: the caller
#     keeps its own behaviour. A record about a different commit is not evidence about this one (unknown is not
#     yes), and a prove never invents a health verdict.
#
# The reader is deliberately small and read-only: no network, no lock, one jq call per row.

# The record this machine keeps, in the order scripts/main-health.sh writes it.
wa_health_record_path() {
  if [ -n "${WA_MAIN_HEALTH:-}" ]; then printf '%s' "$WA_MAIN_HEALTH"; return 0; fi
  printf '%s' "${WA_MISSIONS_ROOT:-$HOME/Work/missions}/main-health.json"
}

# <record> <commit> <row name> -> green | red | unknown
wa_health_row_state() {
  local json=${1:-} sha=${2:-} row=${3:-} hsha rows
  [ -n "$json" ] && [ -r "$json" ] || { printf unknown; return 0; }
  command -v jq >/dev/null 2>&1 || { printf unknown; return 0; }
  hsha=$(jq -r '.sha // ""' "$json" 2>/dev/null) || { printf unknown; return 0; }
  [ -n "$hsha" ] || { printf unknown; return 0; }
  # SAME COMMIT, compared the way each writer spells it: health records all 40 characters, a prove may hold the
  # abbreviation, so either may be the prefix of the other.
  if [ "$sha" != "$hsha" ]; then
    case "$sha" in "$hsha"*) ;; *) case "$hsha" in "$sha"*) ;; *) printf unknown; return 0 ;; esac ;; esac
  fi
  # A GREEN RECORD NAMES NO ROWS: `ok: true` is every row green on that commit.
  if [ "$(jq -r '.ok // false' "$json" 2>/dev/null)" = true ]; then printf green; return 0; fi
  rows=$(jq -r '.failed[]?.row' "$json" 2>/dev/null) || { printf unknown; return 0; }
  if printf '%s\n' "$rows" | grep -qxF -- "$row"; then printf red; return 0; fi
  printf green
}

