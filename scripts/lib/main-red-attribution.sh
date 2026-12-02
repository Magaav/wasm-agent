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
  # A RECORD THAT IS NOT A JUDGEMENT ANSWERS NOTHING (mission health-verdict-has-one-owner, 02/12; found by the
  # stack-3b run of tip daca54b8c). scripts/main-health.sh writes `verdict: "not judged"` with its reason when a run
  # was stopped, lost its binary or saw more reds than a landing can make - and its `failed` rows are then the
  # MACHINE's, while every other row was never looked at. Read through the old rule below, a not-judged record would
  # make a prove call its own red rows "already red on main" (the bug preflight.sh had) and call every unlisted row
  # GREEN. Neither is a fact, so: unknown, and the caller keeps its own answer.
  #
  # THIS IS THE LINE EVERY-PROOF'S READER ENDS AT: scripts/lib/base-verdict.sh:wa_base_verdict asks
  # wa_health_row_state last, so health's record is read here and nowhere else.
  if [ "$(jq -r '.verdict // ""' "$json" 2>/dev/null)" = "not judged" ]; then printf unknown; return 0; fi
  # A GREEN RECORD NAMES NO ROWS: `ok: true` is every row green on that commit.
  if [ "$(jq -r '.ok // false' "$json" 2>/dev/null)" = true ]; then printf green; return 0; fi
  rows=$(jq -r '.failed[]?.row' "$json" 2>/dev/null) || { printf unknown; return 0; }
  if printf '%s\n' "$rows" | grep -qxF -- "$row"; then printf red; return 0; fi
  printf green
}

# -----------------------------------------------------------------------------------------------------------
# WHEN A DIFFERING ROW STOPS THE LINE (amendment 2026-12-02T11:22:19Z, Fable): THE OWN-ROWS SPLIT.
#
# A row that is red here AND red in the base tree, but GREEN in health on that same commit, is either the prove's
# environment or a load flake - and at load 20 that is most proofs. Refusing on every one of them would stop the
# lease line with `environment_blocked` for a machine that is merely busy, so the refusal is split by whose row it is:
#
#   (a) the differing row is the BRANCH'S OWN - its diff touches the row's script or a file the row reads, or the
#       brief names it. Not judged: exit 3, as before. A row the branch changed is never tolerated by a record
#       about another environment.
#   (b) the differing rows are NOT the branch's own and there are at most three: each is recorded as `environment` in
#       items.tsv and printed by name ("NOT JUDGED, not this branch's: ..."), and the prove goes on - it may be green.
#   (c) more than three differing rows: the environment itself is broken, not the tree. Exit 3, as before.
#
# Both functions are pure reads of files (the plan's row list, the plan's check list, the changed paths), so the three
# cases can be run without a prove: scripts/test-prove-own-row.sh, scripts/test-prove-tolerates-others.sh and
# scripts/test-prove-environment-broken.sh.

# <row name> <section> <plan rows file> <plan checks file> <changed paths file> -> yes | no
#
# "The branch's own" is Fable's own-rows rule and it is answered from the plan the ship already made
# (scripts/lib/ship-select.mjs + scripts/required-rows.sh wrote it): a row in that plan is a row the diff reached -
# its script changed, or a file it reads did. When the plan cannot answer (a whole-suite plan writes no list, or a
# caller passed none), the changed paths answer instead: a Lua row IS a script path, and a check's script is named
# after the check (scripts/test-<name>.sh and friends). A row nothing names is not the branch's own.
wa_row_is_own() {
  local name=${1:-} section=${2:-} rows=${3:-} checks=${4:-} paths=${5:-} base
  [ -n "$name" ] || { printf no; return 0; }
  if [ "$section" = lua ]; then
    [ -n "$rows" ] && [ -r "$rows" ] && grep -qxF -- "$name" "$rows" && { printf yes; return 0; }
  else
    [ -n "$checks" ] && [ -r "$checks" ] && grep -qxF -- "$name" "$checks" && { printf yes; return 0; }
  fi
  if [ -n "$paths" ] && [ -r "$paths" ]; then
    # The diff names the row's own script: exact for a Lua row, by the check's script name for a check.
    if [ "$section" = lua ]; then
      grep -qxF -- "$name" "$paths" && { printf yes; return 0; }
    else
      base=$(printf '%s' "$name" | sed 's/[^A-Za-z0-9._-]/_/g')
      if grep -qE "(^|/)test-${base}[.](sh|mjs|lua|cjs|py)$|(^|/)${base}[.](sh|mjs|lua|cjs|py)$" "$paths" 2>/dev/null; then
        printf yes; return 0
      fi
    fi
  fi
  printf no
}

# <differing rows file: "section<TAB>name" per line> <own names file: one name per line> -> ONE line:
#   continue                 (b) at most 3, none of them the branch's own
#   refuse-own <names...>    (a) a differing row is the branch's own
#   refuse-many <n>          (c) more than 3 differing rows: the environment itself is broken
wa_prove_differing_verdict() {
  local differs=${1:-} own=${2:-} count=0 name mine=""
  if [ -n "$differs" ] && [ -r "$differs" ]; then
    count=$(grep -c . "$differs" 2>/dev/null || printf 0)
  fi
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  if [ "$count" = 0 ]; then printf 'continue'; return 0; fi
  if [ -n "$own" ] && [ -r "$own" ]; then
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      mine="$mine $name"
    done < "$own"
  fi
  # (a) first: a row this branch's diff reached is never tolerated by a record about another environment.
  [ -n "$mine" ] && { printf 'refuse-own %s' "${mine# }"; return 0; }
  # (c) then the count: more than three is the machine, not the tree.
  if [ "$count" -gt 3 ]; then printf 'refuse-many %s' "$count"; return 0; fi
  printf 'continue'
}
