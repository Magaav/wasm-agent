#!/usr/bin/env bash
# A CONFIRMATION WHOSE ALONE RUN SELECTED 0 ROWS IS "NOT JUDGED", NEVER "FLAKY" (mission
# health-verdict-has-one-owner, 02/12).
#
# MEASURED 02/12: #315's health on a81b18c1 lost its binary mid-suite and 511 of 659 rows went red with
#   env: '<tree>/release/wa': No such file or directory
# Health then "confirmed" each red one, alone. Every one of those alone runs selected 0 rows and the runner recorded
# the row as `skip`; scripts/lib/health-row.sh read "not failed" as green, so each came back "flaky (alone 0/0), not
# acted on" - ~10-15 s each, two hours in all, and a REAL red would have been excused the same way.
#
# This row drives the real health_row_at on fixture trees whose scripts/fast.sh writes the result this row decides,
# and then the real scripts/factory-health.sh with a measure seam that reports one red row: the confirmation must
# say "not judged" and must not say "flaky".
#
#   bash scripts/test-health-alone-row.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ -f "$ROOT/scripts/lib/health-row.sh" ] || { echo "FAIL no scripts/lib/health-row.sh in this tree"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "SKIP test-health-alone-row: git is not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP test-health-alone-row: jq is not on PATH"; exit 0; }
# THE ENCLOSING RUN'S ENVIRONMENT IS NOT PART OF THIS FIXTURE (measured 02/12, stack-3b tip daca54b8c: this row was
# red on the tip that landed it and green alone). A landing runs a check with WA_FAST_CHECKS / WA_FAST_RESULT / WA_BIN
# EXPORTED (scripts/fast.sh reads them, and a prefix assignment stays in the environment of every child), so a fixture
# that branches on WA_FAST_CHECKS behaved as an alone run inside its own full run - 0 checks, "green". Same family as
# scripts/test-main-health.sh's note about WA_BIN. Cleared here; the values a fixture needs are set by its own calls.
unset WA_FAST_CHECKS WA_FAST_ROWS WA_FAST_RESULT WA_FAST_ALONE WA_FAST_JOBS WA_FAST_KEEP_LOGS \
      WA_FAST_ALLOW_STALE_BINARY WA_FAST_SKIP_BUILD WA_FAST_CHECK_SELECTION WA_FAST_IN_DOCKER \
      WA_BIN WA_TEST_ROOT GATE_ROOT
. "$ROOT/scripts/lib/git-env.sh"
git() { wa_git "$@"; }
work=$(mktemp -d) || { echo "SKIP test-health-alone-row: mktemp failed"; exit 0; }
trap 'rm -rf "$work"' EXIT
export HOME=$work/home WASM_AGENT_HOME=$work/node TMPDIR=$work/tmp
mkdir -p "$HOME" "$WASM_AGENT_HOME" "$TMPDIR" "$work/missions"
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- out"; tail -20 "$work/out" 2>/dev/null; exit 1; fi; }
g() { git -C "$2" -c user.name=t -c user.email=t@t "$@"; }
. "$ROOT/scripts/lib/health-row.sh"
# A tree whose suite writes the given result, whatever it was asked to run: this is the run that selected 0 rows.
make_tree() { # <dir> <result-json>
  local dir=$1 json=$2
  git init -q "$dir"; mkdir -p "$dir/scripts"; echo base > "$dir/README"
  printf '%s\n' "$json" > "$dir/result.json"
  cat > "$dir/scripts/fast.sh" <<'STUB'
#!/usr/bin/env bash
# The suite the row decides: it IGNORES what it was asked to run and copies this result, which is what an alone
# run that selected no row (or skipped it) looks like.
# check alpha
# check beta
set -uo pipefail
cp "$(dirname "$0")/../result.json" "$WA_FAST_RESULT"
STUB
  ( cd "$dir" && git add -A && git -c user.name=t -c user.email=t@t commit -qm base )
  # origin/main, so the fixture behaves like a checkout a landing produced (factory-health measures it)
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
}
row_rc() { # <repo> <dir> <section> <name> -> prints the exit code
  local repo=$1 dir=$2 section=$3 name=$4 w
  w=$work/work-$section-$name; mkdir -p "$w"
  health_row_at "$repo" "$dir" "$w" "$w/log" HEAD "$section" "$name" > /dev/null 2>&1
  printf '%s' "$?"
}
# 1. 0 rows in the result (what an alone run with a dead binary produces), exit code 0 from the runner.
z=$work/zero; make_tree "$z" '{"schema":1,"summary":{"checks":0,"passed":0,"failed":0,"skipped":0,"ok":true},"checks":[]}'
rc=$(row_rc "$z" "$z" checks alpha)
ok '[ "$rc" = 4 ]' "a result naming no row is 4 (the row did not run), got $rc"
# 2. The row recorded as skipped - the shape MEASURED on 02/12 - is not a green row either.
s=$work/skip; make_tree "$s" '{"schema":1,"summary":{"checks":1,"passed":0,"failed":0,"skipped":1,"ok":false},"checks":[{"name":"alpha","status":"skip","first_error":"env: the binary went away"}]}'
rc=$(row_rc "$s" "$s" checks alpha)
ok '[ "$rc" = 4 ]' "a skipped row is 4 (did not run), got $rc"
# 3. And a row that really ran still answers green or red, so the rule is not "everything is 4".
p=$work/pass; make_tree "$p" '{"schema":1,"summary":{"checks":1,"passed":1,"failed":0,"skipped":0,"ok":true},"checks":[{"name":"alpha","status":"pass","first_error":""}]}'
rc=$(row_rc "$p" "$p" checks alpha)
ok '[ "$rc" = 0 ]' "a row that ran and passed is 0, got $rc"
f=$work/fail; make_tree "$f" '{"schema":1,"summary":{"checks":1,"passed":0,"failed":1,"skipped":0,"ok":false},"checks":[{"name":"alpha","status":"fail","first_error":"boom"}]}'
rc=$(row_rc "$f" "$f" checks alpha)
ok '[ "$rc" = 1 ]' "a row that ran and failed is 1, got $rc"
# 4. THE CONFIRMATION LOOP: one red row, and the alone run selects nothing. Exception, not "flaky".
export WA_MISSIONS_ROOT=$work/missions WA_SUITE_LOCK=$work/missions/.suite.lock WA_BG_LANE=0
unset WA_HEALTH_ROW WA_HEALTH_LAND
tip=$(g -C "$z" rev-parse HEAD)
cat > "$work/measure" <<STUB
#!/usr/bin/env bash
# sha out: one red row, alpha (as a suite that ran nothing would report it)
printf '{"sha":"%s","failed":[{"row":"alpha","section":"checks"}]}\n' "\$1" > "\$2"
STUB
chmod +x "$work/measure"
WA_HEALTH_MEASURE=$work/measure bash "$ROOT/scripts/factory-health.sh" --repo "$z" > "$work/out" 2>&1
ok 'grep -q "not judged: the alone run did not run alpha" "$work/out"' 'the confirmation says NOT JUDGED and names the 0-row run'
ok '! grep -q "flaky (alone" "$work/out" && ! grep -qP "\tflaky\t" "$z/.git/wa-factory/items.tsv"' 'and never calls it flaky: no flaky line, no flaky item'
ok 'grep -qP "\tunjudged\talpha\t" "$z/.git/wa-factory/items.tsv"' 'the item is unjudged, so nobody reads it as a row that passed'
echo "health alone row: $n checks passed"
