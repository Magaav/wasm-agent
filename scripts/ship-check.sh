#!/usr/bin/env bash
# THE SHIP CHECK: what a landing runs before it moves main (five-lanes step 1, 30/11; Victor's rule "a landing runs
# NO gate; the gate runs only at release"). The landing queue runs this by default and refuses any other check
# command on a ship. The full suite runs beside the train (main-health), never in front of it.
#
#   1. WHICH: the Lua rows the diff requires (scripts/required-rows.sh, with the never-dropped core rows) and the
#      checks it can reach (scripts/lib/ship-select.mjs). An unaccounted change, or a diff that cannot be read,
#      runs everything - never less than the rule can prove.
#   2. RUN them on this tree with scripts/fast.sh. A row red in the pool and green alone is FLAKY there already
#      (counted as passed, its first log kept).
#   3. A row still red is RE-RUN ON MAIN (a detached worktree of the base). Red there too = a failure main already
#      has: reported and recorded (<git dir>/wa-factory/items.tsv), never charged to this branch. Green on main
#      and red here = the branch's: exit 1, each named on a "FAIL <name>" line.
#
# Exit: 0 ship it; 1 a failure this branch adds; 3 the machine could not run the checks (the queue retries).
# Env: WA_SHIP_BASE (default origin/main) - what "the diff" and "main" mean.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
base=${WA_SHIP_BASE:-origin/main}
work=$(mktemp -d "${TMPDIR:-/tmp}/ship-check-XXXXXX")
cleanup() { [ -d "$work/base" ] && git worktree remove --force "$work/base" >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT
say() { printf 'ship-check: %s\n' "$*"; }
items="$(git rev-parse --git-common-dir)/wa-factory"; mkdir -p "$items"
started=$(date +%s)

full=0
bash scripts/required-rows.sh "$base" > "$work/required" 2> "$work/required.err"; rc=$?
case $rc in
  0) grep -v '^#' "$work/required" | grep -vx '\*' > "$work/rows" || true ;;
  3) full=1; say "an unaccounted change: every row and check runs ($(grep -v '^#' "$work/required" | head -1))" ;;
  *) full=1; say "required-rows exit $rc ($(head -1 "$work/required.err")): every row and check runs" ;;
esac
if [ "$full" = 0 ] && ! node scripts/lib/ship-select.mjs --fast scripts/fast.sh --required "$work/required" --base "$base" \
    > "$work/checks" 2> "$work/select.err"; then
  full=1; say "ship-select failed ($(tail -1 "$work/select.err")): every check runs"
fi
if [ "$full" = 0 ]; then
  say "$(wc -l < "$work/rows" | tr -d ' ') Lua row(s) + core rows, $(head -1 "$work/select.err" | sed 's/^ship-select: //')"
  WA_FAST_ROWS="$work/rows" WA_FAST_CHECKS="$work/checks" WA_FAST_RESULT="$work/here.json" bash scripts/fast.sh; code=$?
else
  WA_FAST_RESULT="$work/here.json" bash scripts/fast.sh; code=$?
fi
if [ "$code" = 0 ]; then say "green in $(( $(date +%s) - started ))s"; exit 0; fi
if [ "$code" = 3 ]; then say "the machine could not run the checks (exit 3)"; exit 3; fi

# The names that failed here, by section.
node -e '
  const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  for (const c of r.checks || []) if (c.status === "fail") console.log(c.section + "\t" + c.name);
' "$work/here.json" > "$work/failed" 2>/dev/null || true
if [ ! -s "$work/failed" ]; then
  say "fast.sh exited $code and named no failing row: the failure is the runner's own contract, charged to this branch"
  echo "FAIL fast.sh (exit $code, no failing row named)"
  exit 1
fi
awk -F'\t' '$1=="lua"{print $2}' "$work/failed" > "$work/failed.rows"
awk -F'\t' '$1=="checks"{print $2}' "$work/failed" > "$work/failed.checks"
awk -F'\t' '$1!="lua" && $1!="checks"{print $2}' "$work/failed" > "$work/failed.other"
say "$(wc -l < "$work/failed" | tr -d ' ') failing name(s) here; re-running them on $base to see which are main's own"

# Main, for exactly those names. Crate/other sections are not re-runnable by name: charged here.
basecommit=$(git rev-parse "$base") || { say "cannot resolve $base"; exit 1; }
git worktree add --detach -q "$work/base" "$basecommit" 2>/dev/null || { say "cannot make a worktree of $base"; exit 1; }
( cd "$work/base" && WA_FAST_ROWS="$work/failed.rows" WA_FAST_CHECKS="$work/failed.checks" WA_FAST_RESULT="$work/base.json" \
    bash scripts/fast.sh ) > "$work/base.log" 2>&1
node -e '
  const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  for (const c of r.checks || []) if (c.status === "fail") console.log(c.section + "\t" + c.name);
' "$work/base.json" > "$work/base.failed" 2>/dev/null || true

new=0; shared=""
while IFS="$(printf '\t')" read -r section name; do
  [ -n "$name" ] || continue
  if [ "$section" != "lua" ] && [ "$section" != "checks" ]; then
    echo "FAIL $name (section $section: not re-runnable on main by name, charged here)"; new=$((new + 1)); continue
  fi
  if grep -qxF "$(printf '%s\t%s' "$section" "$name")" "$work/base.failed"; then
    shared="$shared $name"
    printf '%s\tmain-red\t%s\t%s\n' "$(date -u +%s)" "$name" "$(git rev-parse --short "$basecommit")" >> "$items/items.tsv"
  else
    echo "FAIL $name (red here, green on main $(git rev-parse --short "$basecommit"))"; new=$((new + 1))
  fi
done < "$work/failed"
[ -n "$shared" ] && say "already red on main, not this branch's:$shared (recorded in $items/items.tsv)"
if [ "$new" = 0 ]; then say "green in $(( $(date +%s) - started ))s: every failure is main's own"; exit 0; fi
say "$new failure(s) this branch adds ($(( $(date +%s) - started ))s)"
exit 1
