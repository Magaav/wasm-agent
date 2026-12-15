#!/usr/bin/env bash
# "DONE" MEANS ON MAIN (ARCHITECTURE.md law 21b; docs/missions/factory-boring.md item 1).
#
# Measured 13/12: docs/missions/QUEUE.md said change/vault-one (5cd9a710) was "done" for 25 days and none of
# its commits was on main. `scripts/mission.sh queue` (and the overview of `mission.sh status`) reads every row
# whose state starts with done/landed and refuses it when its commits - or, naming none, its branch - are not on
# origin/main. This row proves it on a fixture repository and queue, then runs the same check on the real
# docs/missions/QUEUE.md against this tree's HEAD (the tree being landed is what main becomes).
#
# What is real: scripts/mission.sh itself and git. The fixture repo lives in a scratch directory; nothing reads
# ~/Work/missions, a node or the network.
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
BASE=${WA_TEST_ROOT:-${GATE_ROOT:-${TMPDIR:-/tmp}}}
WORK=$(mktemp -d "$BASE/wa-queue-done-XXXXXX") || exit 2
trap 'rm -rf "$WORK"' EXIT
fail=0 checks=0
check() { checks=$((checks + 1)); if eval "$1"; then :; else echo "FAIL $2"; fail=1; fi; }
export MISSIONS_DIR="$WORK/missions"   # never the operator's missions
unset MISSION_QUEUE_REF

R="$WORK/repo"
g() { git -C "$R" -c user.name=fixture -c user.email=fixture@localhost -c commit.gpgsign=false "$@"; }
mkdir -p "$R/docs/missions" && git init -q -b main "$R" || exit 2
g commit -q --allow-empty -m base
A=$(g rev-parse --short=9 HEAD)
g checkout -q -b change/kept && g commit -q --allow-empty -m kept && g checkout -q main
g merge -q --no-ff -m "merge(change/kept): kept" change/kept
g checkout -q -b change/landed && g commit -q --allow-empty -m landed
L=$(g rev-parse --short=9 HEAD)
g checkout -q main && g merge -q --no-ff -m "merge(change/landed): merge origin/main into change/landed" change/landed
g branch -q -D change/landed                        # landed, then deleted: only the merge subject is left
g checkout -q -b change/unlanded && g commit -q --allow-empty -m unlanded
C=$(g rev-parse --short=9 HEAD)
g checkout -q main
g update-ref refs/remotes/origin/main main          # the default ref, as a fetched clone has it

Q="$R/docs/missions/QUEUE.md"
cat > "$Q" <<EOF
# fixture queue

| # | mission | state | why here |
|---|---|---|---|
| 1 | change/kept | done | a branch that is an ancestor of main |
| 2 | change/landed | **landed** (phase 1) | a deleted branch, merged by the land door |
| 3 | change/x ($A) | done, tests re-run green | a commit on main |
| 4 | change/unlanded | done on the branch, waiting for review | the vault-one shape: done, never landed |
| 5 | change/y ($C) | done | a named commit that is not on main |
| 6 | change/vault ($C) | CLOSED 14/12, NEVER LANDED (read "done" for 25 days) | closed: not a done row |
| 7 | change/q | queued | not a done row |
| 8 | the whatsapp sweep | done | names nothing that can be checked |
| 9 | change/z ($L) | landed | a commit merged through a branch that is gone |
| 10 | change/w (deadbee1) | done | a commit this repository does not have |
EOF

out=$(bash "$HERE/scripts/mission.sh" queue "$Q" 2>&1); rc=$?
check '[ "$rc" -eq 1 ]' "a queue with done-but-unlanded rows must exit 1 (rc=$rc): $out"
for n in 4 5 8 10; do check 'printf "%s\n" "$out" | grep -q "^queue REFUSED #$n "' "row $n reads done and is not on main, so it must be refused: $out"; done
for n in 1 2 3 9; do check 'printf "%s\n" "$out" | grep -q "^queue ok      #$n "' "row $n is on main and must read ok: $out"; done
for n in 6 7; do check '! printf "%s\n" "$out" | grep -q "#$n "' "row $n is not a done row and must not be judged: $out"; done
check 'printf "%s\n" "$out" | grep -q "^queue: 8 done row(s), 4 refused (against origin/main)$"' "the summary counts 8 done rows and 4 refusals: $out"
check 'printf "%s\n" "$out" | grep "#5 " | grep -q "not on origin/main"' "a refusal names why: $out"

# The fix is to land it or re-mark it: re-marked, the same queue is green.
sed -i -e 's/| done on the branch, waiting for review |/| waiting for review (on its branch) |/' \
       -e 's/^| 5 \(.*\)| done |/| 5 \1| closed, superseded |/' -e 's/^| 8 \(.*\)| done |/| 8 \1| dropped |/' \
       -e 's/^| 10 \(.*\)| done |/| 10 \1| queued |/' "$Q"
out=$(bash "$HERE/scripts/mission.sh" queue "$Q" 2>&1); rc=$?
check '[ "$rc" -eq 0 ]' "a queue whose done rows are all on main exits 0 (rc=$rc): $out"
check 'printf "%s\n" "$out" | grep -q "^queue: 4 done row(s), 0 refused"' "four done rows remain, none refused: $out"

# Landing it is the other fix: merge change/unlanded and its row is ok without a re-mark.
printf '| 11 | change/unlanded | done | landed now |\n' >> "$Q"
out=$(bash "$HERE/scripts/mission.sh" queue "$Q" 2>&1)
check 'printf "%s\n" "$out" | grep -q "^queue REFUSED #11 "' "before the merge the branch is not on main: $out"
g merge -q --no-ff -m "merge(change/unlanded): landed" change/unlanded && g update-ref refs/remotes/origin/main main
out=$(bash "$HERE/scripts/mission.sh" queue "$Q" 2>&1); rc=$?
check '[ "$rc" -eq 0 ] && printf "%s\n" "$out" | grep -q "^queue ok      #11 "' "after the merge the row is ok: $out"

# An unreadable ref is not "no refusals": rc 2 and the ref named.
out=$(MISSION_QUEUE_REF=origin/nope bash "$HERE/scripts/mission.sh" queue "$Q" 2>&1); rc=$?
check '[ "$rc" -eq 2 ] && printf "%s\n" "$out" | grep -q "cannot read origin/nope"' "an unknown ref exits 2 and says so (rc=$rc): $out"

# THE REAL QUEUE: every done row of docs/missions/QUEUE.md is on this tree's HEAD. A shallow clone cannot see old
# commits, so it says so instead of failing on history it was not given.
if [ "$(git -C "$HERE" rev-parse --is-shallow-repository 2>/dev/null)" = true ]; then
  echo "note: shallow clone - the real QUEUE.md is not judged here"
elif [ -r "$HERE/docs/missions/QUEUE.md" ]; then
  out=$(MISSION_QUEUE_REF=HEAD bash "$HERE/scripts/mission.sh" queue "$HERE/docs/missions/QUEUE.md" 2>&1); rc=$?
  check '[ "$rc" -eq 0 ]' "docs/missions/QUEUE.md has a done row that is not on main - land it or re-mark it: $out"
fi

if [ "$fail" -ne 0 ]; then echo "queue-done: FAIL"; exit 1; fi
echo "queue-done ok ($checks checks)"
