#!/bin/bash
# THE HEALTH LOOP MAY UNDO ITS OWN RED - under three conditions, and only under them (factory step 4a, 11/12).
#
#   bash factory/test-health-loop.sh
#
# WHAT THIS RUNS: factory/lib/health-revert.sh AS IT SHIPS (sourced, not copied), against a fixture repository with
# known history, and a stub node where the queue would be. The loop itself is not started: `factory/health-loop.sh`
# is a `while` loop that grades main and sleeps, so what is judged here is the part that decides and the command it
# builds - plus two drift checks that the loop still writes the proposal and still calls the lib.
#
# THE THREE ANSWERS THAT MATTER:
#   * a red that reproduces alone, with ONE landing since the last green tip, is reverted - the branch really undoes
#     that change and the queue is asked with `--class revert`, `--rejudge` and `--rejudge-row`;
#   * with TWO landings it is not reverted, and the reason says why (attribution is a judgement);
#   * `WA_HEALTH_REVERT` unset or misspelt never arms a revert.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib/health-revert.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/wa-test-health-loop.XXXXXX") || exit 2
trap 'rm -rf "$WORK"' EXIT
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "${2:-}" = 1 ]; then echo "ok   $1"; else failed=$((failed + 1)); echo "FAIL $1${3:+: $3}"; fi; }

# ---- a fixture repository with a known history --------------------------------------------------------------
repo=$WORK/repo; mkdir -p "$repo"
git -C "$repo" init -q -b main && git -C "$repo" config user.name row && git -C "$repo" config user.email row@example.invalid || exit 2
commit_file() { printf '%s\n' "$2" > "$repo/$1"; git -C "$repo" add -A; git -C "$repo" commit -qm "land $1"; git -C "$repo" rev-parse HEAD; }
C1=$(commit_file a.txt one)
C2=$(commit_file b.txt two)
printf 'one but wrong\n' > "$repo/a.txt"; git -C "$repo" add -A; git -C "$repo" commit -qm 'land a.txt'; C3=$(git -C "$repo" rev-parse HEAD)

# ---- 1. the mode: propose unless it is armed with exactly `land` --------------------------------------------
unset WA_HEALTH_REVERT
ok 'unset means propose' "$([ "$(wa_health_revert_mode)" = propose ] && echo 1)"
WA_HEALTH_REVERT=land
ok 'land arms it' "$([ "$(wa_health_revert_mode)" = land ] && echo 1)"
WA_HEALTH_REVERT=lAnd
ok 'a misspelt switch never arms a revert' "$([ "$(wa_health_revert_mode)" = propose ] && echo 1)"
WA_HEALTH_REVERT=1
ok 'a number never arms a revert' "$([ "$(wa_health_revert_mode)" = propose ] && echo 1)"
unset WA_HEALTH_REVERT

# ---- 2. the candidate: one landing is a rule, two are a judgement -------------------------------------------
cand=$(wa_health_revert_candidate "$repo" "$C2" "$C3" 2>"$WORK/why-one")
ok 'one landing between green and red is the candidate' "$([ "$cand" = "$C3" ] && echo 1)" "$cand"
if wa_health_revert_candidate "$repo" "$C1" "$C3" >"$WORK/cand-many" 2>"$WORK/why-many"; then many_rc=0; else many_rc=$?; fi
ok 'two landings give no candidate' "$([ "$many_rc" = 1 ] && echo 1)" "rc=$many_rc"
ok '...and the reason says it is a judgement' "$(grep -q 'many: 2 landings' "$WORK/why-many" && echo 1)" "$(cat "$WORK/why-many")"
if wa_health_revert_candidate "$repo" "$C3" "$C2" >/dev/null 2>"$WORK/why-back"; then back_rc=0; else back_rc=$?; fi
ok 'a tip that is not an ancestor is unknown, not empty' "$([ "$back_rc" = 2 ] && echo 1)" "rc=$back_rc $(cat "$WORK/why-back")"
if wa_health_revert_candidate "$repo" "$C3" "$C3" >/dev/null 2>"$WORK/why-none"; then none_rc=0; else none_rc=$?; fi
ok 'no landing between the same tip and itself' "$([ "$none_rc" = 1 ] && grep -q 'none:' "$WORK/why-none" && echo 1)" "rc=$none_rc"

# ---- 3. the landing: a real revert commit, and the exact command the queue is asked with --------------------
cat > "$WORK/node" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" > "$STUB_ARGV"
echo 'landing-queue: state: queued #999 (stub)'
exit 0
STUB
chmod +x "$WORK/node"
WA_NODE="$WORK/node" STUB_ARGV="$WORK/argv"
if OUT=$(STUB_ARGV="$WORK/argv" WA_NODE="$WORK/node" wa_health_revert_land "$repo" "$C3" 'row-from-failure' 'bash rerun-row.sh row-from-failure' 2>&1); then land_rc=0; else land_rc=$?; fi
ok 'the queue accepted the revert' "$([ "$land_rc" = 0 ] && echo 1)" "rc=$land_rc $OUT"
short=$(printf '%s' "$C3" | cut -c1-12)
ok "the branch is factory/revert-$short" "$(git -C "$repo" rev-parse --verify -q "refs/heads/factory/revert-$short" >/dev/null && echo 1)"
ok 'the branch really undoes that landing (a.txt is back to one, b.txt stays)' \
  "$([ "$(git -C "$repo" show "refs/heads/factory/revert-$short:a.txt")" = one ] && git -C "$repo" cat-file -e "refs/heads/factory/revert-$short:b.txt" 2>/dev/null && echo 1)" \
  "$(git -C "$repo" show "refs/heads/factory/revert-$short:a.txt" 2>&1 | head -1)"
ok 'the queue is asked with --class revert' "$(grep -qx -- '--class' "$WORK/argv" && grep -qx 'revert' "$WORK/argv" && echo 1)" "$(tr '\n' ' ' < "$WORK/argv")"
ok 'the queue is asked to re-judge that row on the tip it would land on' \
  "$(grep -qx -- '--rejudge' "$WORK/argv" && grep -q 'row-from-failure' "$WORK/argv" && grep -qx -- '--rejudge-row' "$WORK/argv" && echo 1)"
ok 'the throwaway worktree is gone' "$([ "$(git -C "$repo" worktree list | wc -l)" = 1 ] && echo 1)" "$(git -C "$repo" worktree list | wc -l) worktrees"

# ---- 4. drift: the loop still writes the record and still calls this lib ------------------------------------
ok 'the loop still writes the proposal file (the record a reader looks for)' "$(grep -q 'REVERT-PROPOSAL-' "$HERE/health-loop.sh" && echo 1)"
ok 'the loop calls wa_health_revert_land' "$(grep -q 'wa_health_revert_land' "$HERE/health-loop.sh" && echo 1)"
ok 'the loop only lands when the mode says land' "$(grep -q 'wa_health_revert_mode)" = land' "$HERE/health-loop.sh" && echo 1)"

if [ "$failed" -gt 0 ]; then echo "health-loop: FAILED ($failed of $checks)"; exit 1; fi
echo "health-loop ok ($checks checks)"
