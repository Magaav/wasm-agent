#!/usr/bin/env bash
# WHICH ROWS A BRANCH'S OWN CHANGE REQUIRES: the command a narrowed run is built from.
#
# `scripts/fast.sh` is narrowed by a WA_FAST_ROWS file, and until this script the file was written by hand or
# by the landing plan's naming rule - which misses the rows that RENDER a change or drive the binary that
# carries it (scripts/lib/fast-rows.sh, the map, says how each one is derived). This command answers the same
# question from the tree: given the paths a branch changed, which rows may a narrowed run not leave out.
#
#   scripts/required-rows.sh                 # the diff against the merge base with main, working tree included
#   scripts/required-rows.sh <base>          # the diff against <base>
#   scripts/required-rows.sh --paths <path>...   # exactly these paths (a test, or a hand-made what-if)
#
# STDOUT is one row path per line (comments start with '#'), plus the single line `*` when the whole suite is
# required - the answer for a changed path no rule and no row accounts for.
# EXIT: 0 rows were printed; 3 the whole suite is required (a caller that narrows on 0 is narrowing on an
# unaccounted change); 4 the base could not be resolved (nothing was read, so nothing is proved); 2 usage.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
. scripts/lib/fast-rows.sh

usage() {
  printf 'usage: scripts/required-rows.sh [<base>] [--paths <path>...]\n' >&2
  printf '  no argument: the changed paths of THIS branch (git diff --name-only <merge-base with main> + untracked)\n' >&2
}

paths=()
base=""
diff_mode=1
case "${1:-}" in
  ''|--paths) ;;
  -h|--help) usage; exit 0 ;;
  -*) usage; exit 2 ;;
  *) base="$1"; shift ;;
esac
if [ "${1:-}" = --paths ]; then
  shift
  diff_mode=0
  if [ $# -eq 0 ]; then usage; exit 2; fi
  paths=("$@")
  if [ $# -gt 0 ] && [ -n "${base}" ]; then usage; exit 2; fi
elif [ $# -gt 0 ]; then
  usage; exit 2
fi

if [ "$diff_mode" = 1 ]; then
  if [ -z "$base" ]; then base="${WA_FAST_BASE:-}"; fi
  if [ -z "$base" ]; then
    # The branch's base, in the order a worker's worktree actually has them. A base that cannot be resolved is
    # NOT guessed: exit 4 and the caller decides (scripts/fast.sh runs the whole suite rather than narrow).
    if git rev-parse --verify -q main >/dev/null 2>&1; then
      base=$(git merge-base HEAD main 2>/dev/null) || base=""
    elif git rev-parse --verify -q origin/main >/dev/null 2>&1; then
      base=$(git merge-base HEAD origin/main 2>/dev/null) || base=""
    fi
  fi
  if [ -z "$base" ]; then
    printf 'required-rows:no_base: no main and no origin/main in %s, so the branch\047s changed paths cannot be read (WA_FAST_BASE names a base)\n' "$(pwd)" >&2
    exit 4
  fi
  if ! git rev-parse --verify -q "$base^{commit}" >/dev/null 2>&1; then
    printf 'required-rows:unknown_base: %s is not a commit in %s\n' "$base" "$(pwd)" >&2
    exit 4
  fi
  # COMMITTED AND UNCOMMITTED: a worker narrows a run before the last commit as often as after it, and a new
  # file is untracked until it is added - a path the diff does not show is a requirement nothing checked.
  listing=$( { git diff --name-only "$base" 2>/dev/null; git ls-files --others --exclude-standard 2>/dev/null; } | sort -u )
  if [ -z "$listing" ]; then
    printf '# required rows: no changed path since %s (%s)\n' "$base" "$(git rev-parse --short "$base" 2>/dev/null)"
    exit 0
  fi
  while IFS= read -r path; do [ -n "$path" ] && paths+=("$path"); done <<< "$listing"
  printf '# required rows for %d changed path(s) since %s (%s)\n' "${#paths[@]}" "$base" "$(git rev-parse --short "$base" 2>/dev/null)"
else
  printf '# required rows for %d named path(s)\n' "${#paths[@]}"
fi

# A deletion is read against the base (scripts/lib/fast-rows.sh): only a diff run has one.
# A --paths caller that knows its base (scripts/ship-check.sh) passes it as WA_REQUIRED_BASE; a what-if names none.
if [ "$diff_mode" = 1 ]; then export WA_REQUIRED_BASE="$base"; fi
report=$(wa_fast_required_rows "${paths[@]}")
status=$?
if [ "$status" != 0 ] && [ "$status" != 3 ]; then exit "$status"; fi

# WHY EACH ROW, on stderr, so stdout stays a list a script can take and a reader can still see the reason.
while IFS="$(printf '\t')" read -r kind one why; do
  [ -n "${kind:-}" ] || continue
  case "$kind" in
    skip) printf '# not a row this path can give: %s (%s)\n' "$one" "$why" >&2 ;;
    none) printf '# %s: %s\n' "$one" "$why" >&2 ;;
    full) printf '# WHOLE SUITE: %s: %s\n' "$one" "$why" >&2 ;;
  esac
done <<< "$report"

if [ "$status" = 3 ]; then
  printf '*\n'
  exit 3
fi
rows=$(printf '%s\n' "$report" | awk -F"\t" '$1 == "row" { print $2 }' | sort -u)
if [ -n "$rows" ]; then printf '%s\n' "$rows"; else printf '# no row is required by these paths\n'; fi
exit 0
