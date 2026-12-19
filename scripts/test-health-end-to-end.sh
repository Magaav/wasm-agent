#!/usr/bin/env bash
# THE REAL HEALTH CHAIN, END TO END, ON A TINY SUITE (Fable 30/11, after the fourth health run our own lane changes
# killed that day). Nothing here is a seam: scripts/factory-health.sh (copy, setsid, background lane, its scope and
# reap) -> scripts/main-health.sh (worktree, suite lock, no-progress watchdog) -> the fixture repo's scripts/fast.sh.
# The suite is one row; the second run's suite also runs THIS tree's test-factory-health.sh inside the measured run,
# as the real suite does - its fixture runs of factory-health inherit the real run's environment, and on 30/11 one of
# them TERMed the real measurement (exit 143, "judged nothing"). The row fails if any run writes no verdict.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
systemd-run --user --scope --quiet true >/dev/null 2>&1 || { echo "SKIP test-health-end-to-end: no user systemd scope here (the lane needs one)"; exit 0; }
command -v jq >/dev/null || { echo "SKIP test-health-end-to-end: no jq"; exit 0; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- health.log"; cat "$REPO/.git/wa-factory/health.log" 2>/dev/null | tail -20; echo "--- nested"; tail -5 "$T/nested.out" 2>/dev/null; exit 1; fi; }
export HOME="$T/home" WA_MAIN_HEALTH_ROOT="$T/mh" WA_MISSIONS_ROOT="$T/missions" WA_SUITE_LOCK="$T/missions/.suite.lock" WA_STALL_S=120 WA_BG_LANE=1
unset WA_HEALTH_MEASURE WA_HEALTH_COPIED WA_HEALTH_HERE WA_FAST_RESULT
mkdir -p "$HOME" "$T/missions"; cd "$T" || exit 1
g() { git -C "$REPO" -c user.name=t -c user.email=t@t "$@"; }
git init -q --bare "$T/origin.git" -b main; REPO="$T/canonical"; git clone -q "$T/origin.git" "$REPO" 2>/dev/null
mkdir -p "$REPO/scripts"
cat > "$REPO/scripts/fast.sh" <<'STUB'
#!/usr/bin/env bash
# The one-row suite. With E2E_NESTED it first runs that health test INSIDE the measured run, as the real suite does.
set -uo pipefail
if [ -n "${E2E_NESTED:-}" ]; then bash "$E2E_NESTED" > "$E2E_T/nested.out" 2>&1 || { echo "nested health test failed"; exit 1; }; fi
jq -n '{schema:1, env:{bin:"", commit:"", bin_sha256:""}, summary:{checks:1, passed:1, failed:0, skipped:0, ok:true, exit_code:0}, checks:[{name:"alpha", status:"pass", first_error:""}]}' > "$WA_FAST_RESULT"
STUB
chmod +x "$REPO/scripts/fast.sh"; g add -A; g commit -qm base; g push -q origin HEAD:main
export E2E_T="$T"
items="$REPO/.git/wa-factory"

bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out1" 2>&1
tip=$(g rev-parse HEAD)
ok 'grep -q "first measurement recorded: 0 red row(s) on ${tip:0:12}" "$items/health.log" && [ "$(jq -r .sha "$WA_MISSIONS_ROOT/main-health.json")" = "$tip" ]' 'the real chain (lane, watchdog, reap) writes a verdict for the tip'
ok 'grep -qP "\trequested\t$tip\t" "$items/artifacts.tsv"' 'and requests its artifact'

echo two > "$REPO/b"; g add -A; g commit -qm two; g push -q origin HEAD:main; tip2=$(g rev-parse HEAD)
E2E_NESTED="$ROOT/scripts/test-factory-health.sh" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out2" 2>&1
ok 'grep -q "factory health: .* checks passed" "$T/nested.out"' 'the suite ran the health test (fixture runs of factory-health) inside the measured run'
ok 'grep -q "${tip2:0:12}: no row turned red" "$items/health.log" && [ "$(jq -r .sha "$WA_MISSIONS_ROOT/main-health.json")" = "$tip2" ]' 'and the real measurement still wrote its verdict'
ok '! grep -qE "judged nothing|STUCK" "$items/health.log" && [ ! -e "$items/health.stuck" ]' 'no run judged nothing'
echo "health end to end: $n checks passed"
