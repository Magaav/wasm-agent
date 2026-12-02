#!/usr/bin/env bash
# scripts/factory-health.sh on a fixture repo: three landings, the second breaks row x; row y is red in the full
# run but mixed alone. Health must confirm x, bisect to the second landing, revert it through the (stub) queue,
# record y as flaky and revert nothing for it, and measure each tip once. Seconds, no node, no suite.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- health.log"; cat "$REPO/.git/wa-factory/health.log" 2>/dev/null; exit 1; fi; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t "$@"; }
git init -q --bare "$T/origin.git" -b main
REPO="$T/canonical"; git clone -q "$T/origin.git" "$REPO" 2>/dev/null
echo base > "$REPO/README"; g add -A; g commit -qm base; g push -q origin HEAD:main
land() { # name file -> a first-parent landing (merge --no-ff), pushed
  g checkout -q -b "$1" main; echo "$1" > "$REPO/$2"; g add -A; g commit -qm "$1"; g checkout -q main
  g merge -q --no-ff -m "merge($1)" "$1"; g push -q origin main; }
cat > "$T/measure" <<'EOF'
#!/usr/bin/env bash
# sha out: x is red where the tree has a file named broken; y is red in the full run once l3 landed (file c).
f=''; git -C "$REPO" cat-file -e "$1:c" 2>/dev/null && f='{"row":"y","section":"checks"}'
git -C "$REPO" cat-file -e "$1:broken" 2>/dev/null && f='{"row":"x","section":"lua"}'"${f:+,$f}"
git -C "$REPO" cat-file -e "$1:broken2" 2>/dev/null && f='{"row":"z","section":"checks"}'"${f:+,$f}"
printf '{"sha":"%s","failed":[%s]}\n' "$1" "$f" > "$2"
# ... and the VERDICT, in the shared record factory-health names on argv 3 (one record, one writer).
[ -n "${3:-}" ] && cp "$2" "$3"
EOF
cat > "$T/row" <<'EOF'
#!/usr/bin/env bash
# tree section name: x red where broken exists; y alternates red/green (flaky).
echo "$1 $3 $(git -C "$1" rev-parse HEAD)" >> "$T/row-calls"
case "$3" in
  x) [ -f "$1/broken" ] && exit 1; exit 0 ;;
  z) [ -f "$1/broken2" ] && exit 1; exit 0 ;;
  y) c=$(cat "$T/y" 2>/dev/null || echo 0); echo $((c + 1)) > "$T/y"; [ $((c % 2)) = 0 ] && exit 1; exit 0 ;;
esac
EOF
printf '#!/usr/bin/env bash\necho "$1" >> "%s/landed"; echo "$2" >> "%s/rejudge"; exit "${WA_T_LAND_RC:-0}"\n' "$T" "$T" > "$T/land"
chmod +x "$T/measure" "$T/row" "$T/land"
export WA_BG_LANE=0   # the lane's own checks are below; SCHED_IDLE would starve a test run under load
# ITS OWN MISSIONS ROOT (mission health-verdict-has-one-owner, 02/12): the verdict of a run started beside a landing
# goes to the SHARED record (scripts/main-health.sh's default path), and a fixture health run must never write the
# operator's. With this, the fixture's record is $T/missions/main-health.json.
export WA_MISSIONS_ROOT="$T/missions"
mkdir -p "$WA_MISSIONS_ROOT"
export REPO T WA_HEALTH_MEASURE="$T/measure" WA_HEALTH_ROW="$T/row" WA_HEALTH_LAND="$T/land" WA_HEALTH_REPO="$REPO"
H() { bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1; }
ITEMS="$REPO/.git/wa-factory"

H; ok '[ $? = 0 ] && grep -q "first measurement recorded" "$T/out"' 'the first run records main and compares nothing'
base=$(g rev-parse HEAD)
ok 'grep -qP "\trequested\t$base\thealth green" "$ITEMS/artifacts.tsv"' 'a tip green on the full suite is requested from the release lane'
# ONE VERDICT FORMAT (Fable 01/12 22:35Z): a fully clean tip ends in the same judged line the release lane reads.
ok 'grep -qE "factory-health: ${base:0:12} judged: 0 reverted, 0 not reverted, 0 flaky, 0 blocking green$" "$T/out"' 'a fully clean tip ends in the judged line the release lane reads'
H; ok 'grep -q "already measured" "$T/out"' 'a tip is measured once'
land l1 a; land l2 broken; m2=$(g rev-parse HEAD); land l3 c; tip=$(g rev-parse HEAD)
H; rc=$?
ok '[ "$rc" = 0 ]' "the run that acts exits 0 (rc $rc)"
ok 'grep -qP "\treverted\tx\t${m2:0:12} reverted by factory/revert-${m2:0:12}" "$ITEMS/items.tsv"' 'x is bisected to the landing that broke it and reverted'
ok '[ "$(cat "$T/landed")" = "factory/revert-${m2:0:12}" ]' 'the revert goes through the queue as a branch, once'
ok '! git -C "$REPO" cat-file -e "factory/revert-${m2:0:12}:broken" 2>/dev/null && git -C "$REPO" cat-file -e "factory/revert-${m2:0:12}:c"' 'the revert removes only that landing (l3 stays)'
ok '[ "$(git -C "$REPO" rev-parse "factory/revert-${m2:0:12}^")" = "$tip" ]' 'the revert is a new commit on the tip, never a rewrite'
ok 'git -C "$REPO" log -1 --format=%an%n%B "factory/revert-${m2:0:12}" | grep -q "first landing on main.s first-parent line"' 'the revert says why, in its message'
ok 'grep -q "scripts/factory-health-row.sh.* lua x$" "$T/rejudge"' 'the revert is queued with its re-judge: the same row, alone, on the tip at its turn'
ok 'grep -qP "\tflaky\ty\t" "$ITEMS/items.tsv" && ! grep -q "revert-.*y" "$T/landed"' 'y, mixed alone, is a flaky item and nothing is reverted for it'
calls=$(grep -c " x " "$T/row-calls")
ok '[ "$calls" -le 5 ]' "the bisect runs x at most 5 times for 3 landings ($calls)"
ok '[ "$(jq -r .sha "$WA_MISSIONS_ROOT/main-health.json")" = "$tip" ]' 'the measured tip is recorded'
ok '! grep -q "$tip" "$ITEMS/artifacts.tsv"' 'a red tip is never requested, so never published'
ok '[ -z "$(git -C "$REPO" worktree list --porcelain | grep -c health-tree | grep -v ^0)" ]' 'the bisect tree is removed'
# The queue's side: the health identity lands factory/revert-<sha12> and nothing else.
scope=$(cd "$ROOT" && node --input-type=module -e '
import {resolveOwner, hostName} from "./scripts/lib/landing-queue.mjs";
const id = "health@" + hostName();
const ok = resolveOwner({owner: id, allowHealth: true});
let refused = ""; try { resolveOwner({owner: id}); } catch (e) { refused = e.code || e.message; }
console.log(ok.id === id && ok.source === "health" ? "accepted" : "wrong", refused);' 2>&1)
ok '[ "$scope" = "accepted owner_health_scope" ]' "health@<host> lands a revert branch and is refused anywhere else ($scope)"
ok 'grep -q "options.allowHealth = /^factory\\\\/revert-\[0-9a-f\]{12}\$/" "$ROOT/scripts/landing-queue.mjs"' 'and only factory/revert-<sha12> marks a landing allowHealth'

# THE TRAIN HAS PRIORITY (Fable 30/11): health and artifact builds go through the background lane.
lane=$(WA_BG_LANE=1 WA_BG_LANE_DRY=1 WA_BG_SCOPE=0 bash "$ROOT/scripts/background-lane.sh" true)
ok 'grep -q "chrt --idle 0 nice -n 19 ionice -c3 true" <<< "$lane" && { [ "$(nproc)" -lt 2 ] || grep -q "taskset -c $(( $(nproc) / 2 ))-" <<< "$lane"; }' "the background lane is the upper half of the cores, SCHED_IDLE, nice 19, idle IO: $lane"
ok 'grep -q "WA_BUILD_HOST_LOCK_HELD=1 WA_COMPONENT_BUILD_ROOT=.*-background$" <<< "$lane"' "and takes no lock the train waits on (node build lock, component source lock): $lane"
ok 'grep -q "background-lane.sh" "$ROOT/scripts/factory-health.sh" && grep -q "background-lane.sh" "$ROOT/scripts/factory-artifact.sh"' 'health and the artifact build both run in it'

# A HEALTH RUN IS NEVER PREEMPTED (Fable 30/11 20:46Z): the tip moving twice during a run does not stop it; one run
# waits, a third does not; the run after it measures the NEWEST tip.
cat > "$T/slow" <<'EOF'
#!/usr/bin/env bash
[ -f "$T/hold" ] && { echo "$1" > "$T/slow-started"; while [ -f "$T/hold" ]; do sleep 0.1; done; echo "$1" > "$T/slow-finished"; }
exec "$T/measure" "$@"
EOF
chmod +x "$T/slow"; touch "$T/hold"
land l5 e; first_tip=$(g rev-parse HEAD)
WA_HEALTH_MEASURE="$T/slow" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out-first" 2>&1 & first=$!
for _ in $(seq 100); do [ -f "$T/slow-started" ] && break; sleep 0.1; done
land l6 f
WA_HEALTH_MEASURE="$T/measure" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out-waiter" 2>&1 & waiter=$!
for _ in $(seq 100); do grep -q "it finishes, and this run then measures the newest tip" "$ITEMS/health.log" && break; sleep 0.1; done
land h7 g7; newest=$(g rev-parse HEAD)
WA_HEALTH_MEASURE="$T/measure" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out-third" 2>&1; third_rc=$?
ok 'kill -0 "$first" 2>/dev/null && [ ! -f "$T/slow-finished" ]' 'the tip moving twice does not stop the run measuring'
ok '[ "$third_rc" = 0 ] && grep -q "another already waits" "$T/out-third"' 'one run waits for it; a third does not queue behind'
rm -f "$T/hold"; wait "$first"; wait "$waiter"
ok '[ "$(cat "$T/slow-finished")" = "$first_tip" ] && [ "$(jq -r .sha "$WA_MISSIONS_ROOT/main-health.json")" = "$newest" ]' 'the run finishes its tip; the next run measures the newest, skipping the one between'
ok '! grep -q "stopping" "$ITEMS/health.log"' 'and nothing was stopped'
ok '! pgrep -f "$T/slow" >/dev/null' 'nothing of either run is left running'

# THE ONE EXCEPTION, AND INSIDE A REAL HEALTH RUN (measured 30/11): a run whose tip was REVERTED is stopped. The suite's
# fixture runs inherit the real run's handoff variables; they must still take a group of their own, so a fixture's stop
# can never TERM the real run's group.
rm -f "$T/slow-started" "$T/slow-finished"; touch "$T/hold"; land h8 g8; reverted=$(g rev-parse HEAD)
setsid bash -c '
  export WA_HEALTH_COPIED=1 WA_HEALTH_HERE="$1"
  WA_HEALTH_MEASURE="$T/slow" bash "$1/scripts/factory-health.sh" --repo "$REPO" > "$T/out-in1" 2>&1 & s=$!
  for _ in $(seq 100); do [ -f "$T/slow-started" ] && break; sleep 0.1; done
  touch "$T/outer-ready"; for _ in $(seq 100); do [ -f "$T/outer-go" ] && break; sleep 0.1; done
  bash "$1/scripts/factory-health.sh" --repo "$REPO" > "$T/out-in2" 2>&1; wait "$s" 2>/dev/null
  echo survived > "$T/outer-survived"' _ "$ROOT" & outer=$!
for _ in $(seq 100); do [ -f "$T/outer-ready" ] && break; sleep 0.1; done
g commit -q --allow-empty -m "Revert merge(h8)" -m "This reverts commit $reverted." && g push -q origin main; touch "$T/outer-go"; wait "$outer"; rm -f "$T/hold"
ok '[ -f "$T/outer-survived" ] && [ ! -f "$T/slow-finished" ] && grep -q "was reverted: stopping that run" "$ITEMS/health.log"' 'a run whose tip was reverted is stopped - its own stale run, never the real run that holds it'

# "JUDGED NOTHING" IS NEVER A RESTING STATE: once more by itself, then STUCK, an item and health.stuck; a verdict clears it.
printf '#!/usr/bin/env bash
echo "$1" >> "$T/nothing-calls"
echo "main-health: REFUSED(no_result): the fast path wrote no result file (exit 143)" >> "$REPO/.git/wa-factory/health.log"
exit 2
' > "$T/nothing"; chmod +x "$T/nothing"
land h9 g9; stuck_tip=$(g rev-parse HEAD)
WA_HEALTH_MEASURE="$T/nothing" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 2 ] && [ "$(grep -c . "$T/nothing-calls")" = 2 ] && grep -q "judged nothing (REFUSED(no_result)" "$ITEMS/health.log"' 'a measurement that judged nothing is measured once more by itself'
ok 'grep -q "STUCK: no verdict for ${stuck_tip:0:12} after two measurements: REFUSED(no_result): the fast path wrote no result file (exit 143)" "$ITEMS/health.log" && grep -qP "\tstuck\thealth\t${stuck_tip:0:12}\t" "$ITEMS/items.tsv"' 'then it is STUCK with the cause, as an item'
ok 'grep -qP "^\d+\t$stuck_tip\tREFUSED" "$ITEMS/health.stuck"' 'and health.stuck holds it for wa factory status'
g rm -q broken; g commit -qm "fix x"; g push -q origin main; land h10 g10; H
ok '[ ! -e "$ITEMS/health.stuck" ]' 'the next verdict clears STUCK'
h10=$(g rev-parse HEAD)
ok 'grep -q "${h10:0:12} green: 1 flaky row(s) not counted: artifact requested" "$ITEMS/health.log" && grep -qP "\trequested\t$h10\t" "$ITEMS/artifacts.tsv"' 'a tip whose only red row is flaky alone is green, and requested'

# THE GREEN RULE (Fable 30/11): a row red alone at the tip AND at the previous tip is MAIN RED - STUCK, never green;
# one that cannot be run alone is STUCK too (measured 30/11: an unrun row was read as red, and as main's own).
cat > "$T/measure-z" <<'EOF'
#!/usr/bin/env bash
# the fixture measure, plus a check row z red in the full run wherever the tree has a file zz
"$T/measure" "$@"
git -C "$REPO" cat-file -e "$1:zz" 2>/dev/null && jq '.failed += [{"row":"z","section":"checks"}]' "$2" > "$2.t" && mv "$2.t" "$2"
[ -n "${3:-}" ] && cp "$2" "$3"
exit 0
EOF
cat > "$T/row-z" <<'EOF'
#!/usr/bin/env bash
[ "$3" = z ] && exit "${Z_ALONE:-1}"
exec "$T/row" "$@"
EOF
chmod +x "$T/measure-z" "$T/row-z"
land h11 zz; z_prev=$(g rev-parse HEAD)
WA_HEALTH_MEASURE="$T/measure-z" WA_HEALTH_ROW="$T/row-z" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1
land h12 g12; z_tip=$(g rev-parse HEAD)
WA_HEALTH_MEASURE="$T/measure-z" WA_HEALTH_ROW="$T/row-z" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1
ok 'grep -qP "^\d+\t$z_tip\tmain red: z since ${z_prev:0:12}" "$ITEMS/health.stuck" && ! grep -qP "\trequested\t$z_tip\t" "$ITEMS/artifacts.tsv"' 'a row red alone at the tip and red at the previous tip is MAIN RED: STUCK, never requested'
land h13 g13; z3=$(g rev-parse HEAD)
Z_ALONE=2 WA_HEALTH_MEASURE="$T/measure-z" WA_HEALTH_ROW="$T/row-z" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1
ok 'grep -qP "^\d+\t$z3\tcould not run z alone" "$ITEMS/health.stuck" && ! grep -qP "\trequested\t$z3\t" "$ITEMS/artifacts.tsv"' 'a row that could not be run alone is STUCK, never read as red or green'
# The real health_row_at (no seam): a check declared with an env prefix exists; a name fast.sh lacks is absent (3).
( unset WA_HEALTH_ROW
  R2="$T/hr-repo"; git init -q "$R2"; mkdir -p "$R2/scripts"
  printf '%s\n' 'WA_BIN="$bin" check pref-row bash scripts/x.sh' '  check plain-row bash scripts/y.sh' > "$R2/scripts/fast.sh"
  git -C "$R2" add -A; git -C "$R2" -c user.name=t -c user.email=t@t commit -qm r2
  . "$ROOT/scripts/lib/health-row.sh"; W2="$T/hr-work"; mkdir -p "$W2"; c=$(git -C "$R2" rev-parse HEAD)
  health_row_at "$R2" "$T/hr-tree" "$W2" "$W2/log" "$c" checks pref-row; a=$?
  health_row_at "$R2" "$T/hr-tree" "$W2" "$W2/log" "$c" checks plain-row; b=$?
  health_row_at "$R2" "$T/hr-tree" "$W2" "$W2/log" "$c" checks no-such-row; z=$?
  echo "$a $b $z" > "$T/hr-rc" )
ok '[ "$(cat "$T/hr-rc")" = "2 2 3" ]' "a check with an env prefix or plain is found (ran, no result: 2); a name fast.sh lacks is absent (3): $(cat "$T/hr-rc" 2>/dev/null)"
# A row a landing ADDS (Fable 01/12; measured: test-low-priority made health STUCK for 1.7 h): absent at the previous
# tip is "new in this landing" - judged on the tip alone, bisected to the landing that added it, never STUCK.
cat > "$T/measure-n" <<'EOF'
#!/usr/bin/env bash
"$T/measure-z" "$@"
git -C "$REPO" cat-file -e "$1:nrow" 2>/dev/null && jq '.failed += [{"row":"n","section":"checks"}]' "$2" > "$2.t" && mv "$2.t" "$2"
[ -n "${3:-}" ] && cp "$2" "$3"
exit 0
EOF
cat > "$T/row-n" <<'EOF'
#!/usr/bin/env bash
[ "$3" = n ] && { [ -f "$1/nrow" ] || exit 3; exit 1; }
exec "$T/row-z" "$@"
EOF
chmod +x "$T/measure-n" "$T/row-n"
land h15 g15
Z_ALONE=0 WA_HEALTH_MEASURE="$T/measure-n" WA_HEALTH_ROW="$T/row-n" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1
land h16 nrow; n16=$(g rev-parse HEAD); land h17 g17; n_tip=$(g rev-parse HEAD)
Z_ALONE=0 WA_HEALTH_MEASURE="$T/measure-n" WA_HEALTH_ROW="$T/row-n" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1
ok 'grep -qP "\treverted\tn\t${n16:0:12} reverted" "$ITEMS/items.tsv" && ! grep -qP "^\d+\t$n_tip\tcould not run n" "$ITEMS/health.stuck" && grep -q "n: not at .* new since then" "$T/out"' 'a row the previous tip does not have is new: judged on the tip, bisected to the landing that added it, never STUCK'

# In a real scope (where the user's systemd answers): a fixture that started its own session goes with the run.
if systemd-run --user --scope --quiet true >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nsetsid sleep 300 & echo $! > "$T/escaped"\nexec "$T/measure" "$@"\n' > "$T/leaky"; chmod +x "$T/leaky"
  land l7 g
  WA_BG_LANE=1 WA_HEALTH_MEASURE="$T/leaky" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1; sleep 0.5
  ok '[ -s "$T/escaped" ] && ! kill -0 "$(cat "$T/escaped")" 2>/dev/null' 'a fixture that escaped its process group is stopped with the run (its scope)'
  # A run inside SOMEONE ELSE's scope (the real health run's, when its suite runs this file) reaps nothing of it.
  land l8 h
  systemd-run --user --scope --quiet bash -c 'sleep 60 & echo $! > "$1/bystander"; WA_BG_LANE=0 bash "$2/scripts/factory-health.sh" --repo "$3" > "$1/out-nested" 2>&1; sleep 0.5' _ "$T" "$ROOT" "$REPO"
  ok 'kill -0 "$(cat "$T/bystander")" 2>/dev/null' 'a run inside a scope it does not own stops nothing of that scope'
  ok '[ ! -s "$ITEMS/health.cgroup" ]' 'and records no scope as its own'
  kill "$(cat "$T/bystander")" 2>/dev/null
fi
ok 'grep -qE "phases: waited [0-9]+s, suite [0-9]+s, confirm [0-9]+s \([0-9]+ alone run\(s\)\), bisect [0-9]+s" "$ITEMS/health.log" && [ -s "$ITEMS/health.phases" ]' 'every verdict says where its time went (waited, suite, confirm, bisect), and keeps it for status'
ok '! grep -q "WA_FAST_ALONE" "$ROOT/scripts/factory-health.sh" || grep -q "WA_FAST_ALONE=1 WA_FAST_JOBS=1" "$ROOT/scripts/factory-health.sh"' 'a confirmation runs its row alone, without the core rows'
# A REVERT WITHDRAWN AT ITS TURN (Fable 01/12): the queue answers 4 - the row was green on the tip it would land on.
# Health records the row as fixed forward, counts no revert, and does not block on it.
land l4 broken2; m4=$(g rev-parse HEAD)
WA_T_LAND_RC=4 H
ok 'grep -qP "\tfixed-forward\tz\trevert of ${m4:0:12} withdrawn at its turn" "$ITEMS/items.tsv"' 'a withdrawn revert is recorded as fixed forward'
ok '! grep -qP "\treverted\tz\t" "$ITEMS/items.tsv"' '...and never as reverted'
ok 'grep -q "z: fixed forward" "$ITEMS/health.log"' '...and said'
ok 'WA_HEALTH_ROW="$T/row" bash "$ROOT/scripts/factory-health-row.sh" --repo "$REPO" lua x "$tip"; [ $? = 1 ]' 'the re-judge answers red where the row is still red'
ok 'WA_HEALTH_ROW="$T/row" bash "$ROOT/scripts/factory-health-row.sh" --repo "$REPO" lua x "$base"; [ $? = 0 ]' '...and green where it is green'
echo "factory health: $n checks passed"
