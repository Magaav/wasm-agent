#!/usr/bin/env bash
# THE STATUS LINE SAYS HOW OLD THE LAST REAL VERDICT IS, AND TURNS RED PAST TWO LANDINGS OR AN HOUR (mission
# health-verdict-has-one-owner, 02/12).
#
# WHY: ~/Work/missions/main-health.json was last written 06:35 BRT (73f94e74) and four landings went by while the
# status line said "main-health green" - true of a commit from hours earlier. A verdict without its age and its
# distance is the same bug in one line, so scripts/health-line.sh prints both and goes RED when the answer is stale.
#
#   bash scripts/test-health-line.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
line=$ROOT/scripts/health-line.sh
[ -f "$line" ] || { echo "FAIL no scripts/health-line.sh in this tree (the status line has no age) "; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP test-health-line: jq is not on PATH"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "SKIP test-health-line: git is not on PATH"; exit 0; }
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
work=$(TMPDIR=/tmp mktemp -d) || { echo "SKIP test-health-line: mktemp failed"; exit 0; }
trap 'rm -rf "$work"' EXIT
export HOME=$work/home TMPDIR=$work/tmp
mkdir -p "$HOME" "$TMPDIR" "$work/missions"
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- line"; cat "$work/line" 2>/dev/null; exit 1; fi; }
repo=$work/repo; mkdir -p "$repo"; git init -q "$repo"
for i in 1 2 3 4; do echo "$i" > "$repo/f"; git -C "$repo" add -A; git -C "$repo" -c user.name=t -c user.email=t@t commit -qm "c$i"; done
s1=$(git -C "$repo" rev-parse HEAD~3); tip=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" update-ref refs/remotes/origin/main HEAD
rec=$work/missions/main-health.json
line_at() { # <sha> <iso-at> [verdict] [reason]
  jq -n --arg sha "$1" --arg at "$2" --arg v "${3:-green}" --arg r "${4:-}" \
    '{schema:1, sha:$sha, at:$at, verdict:$v, ok:($v == "green"), failed:[], counts:{checks:1,passed:1,failed:0}} + (if $r == "" then {} else {reason:$r} end)' \
    > "$rec"
}
run() { bash "$line" --record "$rec" --repo "$repo" > "$work/line" 2>&1; printf '%s' "$?"; }
now=$(date -u +%FT%TZ); old=$(date -u -d '2 hours ago' +%FT%TZ)
# 1. a fresh verdict about the tip: not red, and it says both numbers.
line_at "$tip" "$now"
rc=$(run)
ok '[ "$rc" = 0 ]' "a fresh verdict is not an alarm (rc $rc)"
ok 'grep -qvF RED "$work/line" && grep -q "last verdict ${tip:0:12}" "$work/line" && grep -q "0 landings behind" "$work/line"' 'it names the tip, the distance and the age'
# 2. three landings behind: RED (past two).
line_at "$s1" "$now"
rc=$(run)
ok '[ "$rc" = 1 ] && grep -q "^RED health: last verdict ${s1:0:12}" "$work/line" && grep -q "3 landings behind" "$work/line"' 'three landings behind is RED, and says how far behind'
# 3. an hour old: RED even at the tip.
line_at "$tip" "$old"
rc=$(run)
ok '[ "$rc" = 1 ] && grep -q "2h0" "$work/line"' 'an hour-old line says its age (2h0m old)'
ok '[ "$rc" = 1 ] && grep -q "^RED" "$work/line"' 'a two-hour-old verdict is RED at the tip'
# 4. a run that could not judge is NOT a real verdict, and the line says which run and why.
line_at "$tip" "$now" "not judged" "environment: the binary went away"
rc=$(run)
ok '[ "$rc" = 1 ] && grep -q "no real verdict" "$work/line" && grep -q "environment: the binary went away" "$work/line"' 'not judged is named, with its reason, and is RED'
# 5. no record at all is RED too (unknown is not yes).
rm -f "$rec"
rc=$(run)
ok '[ "$rc" = 1 ] && grep -q "^RED" "$work/line" && grep -q "no verdict recorded" "$work/line"' 'no record at all is RED and says so'
# 6. THE STATUS LINE THE OPERATOR READS PRINTS IT. That file lives in the missions root, outside this tree, so this
# is a check on the DEPLOYED line (and a named skip on a machine that has none).
m=/home/$(id -un)/Work/missions
if [ -f "$m/status.sh" ]; then
  ok 'grep -q "scripts/health-line.sh" "$m/status.sh"' 'the status line that is deployed reads the age of the last verdict here'
else
  echo "ok - no $m/status.sh on this machine, so the deployed status line was not checked (SKIP, not a pass)"
fi
echo "health line: $n checks passed"
