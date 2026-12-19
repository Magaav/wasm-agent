#!/usr/bin/env bash
# THE PROVE ENVIRONMENT GRADES THE ROWS HEALTH GRADES (mission prove-environment-sees-what-health-sees, 02/12).
#
# WHY THIS ROW EXISTS (measured). The release-cuts prove re-ran 18 red names on main's own tree (73f94e74) and 15
# of them were filed as main's own red - while main-health's recorded run of that very commit was red on 6 rows and
# agreed on ONE of the 15. Fourteen rows were green in health and red in the prove, so a landing would have waved
# through exactly the rows the day's work was about. The cause was not the tree: it was WHO started the run.
# main-health is started by factory/health-loop.sh from a supervisor (operator PATH, no turn markers); a prove is
# started by scripts/landing-queue.mjs from an ORCHESTRATOR TURN (PATH=/usr/local/bin:/usr/bin, where no `wa` exists;
# WASM_AGENT_IN_TURN=1, WASM_AGENT_PROVENANCE=orchestrator, the turn's WASM_AGENT_DB, WA_MESH=1). The rows inherited
# that and answered it: a row that asks whether the machine is a worker (`landing-baseline`, `landing-queue`,
# `deploy-on-main`), a row that spells `wa` and needs it on PATH (`wct-query`, `wct-waiting`), a row that runs a
# binary the caller named (`pin-label`, `build-info` - the queue handed in ~/.local/bin/wa, an OLDER commit, and
# scripts/fast.sh honours an explicit WA_BIN as the caller's choice).
#
# THE RULE: the environment a run hands its rows is the RUNNER's, never the caller's - and a red row in a prove must
# not be filed as main's red when health's record for the same commit calls it green. Both halves are asserted here.
#
# ONE run, in the PROVE'S shape, of a row set that is green in health: that is the comparison. It fails on 73f94e74
# (measured there, same tree, same binary: `wct-query: env: 'wa': No such file or directory`, and `mission-verb:
# the node's word about session ... is unknown`), and passes once scripts/fast.sh gives a contract check the
# allow-list every Lua row has always had and puts this run's binary first on PATH
# (scripts/lib/fast-row-exec.sh:wa_row_unset_flags). A second run in health's shape is available with
# WA_TEST_PROVE_BOTH=1 for a machine that has the minutes; it is not the default because the nested runner's own
# startup (the component build's lock, the binary's probe) is what costs, not the rows.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
TREE=${WA_TEST_TREE:-$ROOT}
# Rows that were GREEN in main-health on 73f94e74 and RED in that prove. pin-label and build-info carry the stale
# binary's verdict; mission-verb and wct-query carry the turn's environment. landing-baseline and landing-queue are
# left out of the default set on purpose: they detach themselves (setsid --fork) when a `wa` CLI is an ancestor and
# report the FORK's status, so under a row's own ancestry they are a false green whatever they measured.
# pin-label compares the BINARY's own version line with this tree's lua/core/build_identity.lua, so it is a question
# about the binary as much as the environment: it can only be judged when the runner named the binary (WA_BIN, which
# scripts/fast.sh exports for every row). Run by hand, `command -v wa` may be another commit's build and the row would
# be red for that instead - a verdict about the wrong thing is worse than a smaller row set.
BIN=${WA_BIN:-${WA_FAST_BIN:-$(command -v wa 2>/dev/null || true)}}
row_default="mission-verb wct-query"
[ -n "${WA_BIN:-}" ] && row_default="$row_default pin-label"
ROW_SET=${WA_TEST_PROVE_ROWS:-$row_default}
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-prove-env-XXXXXX") || { echo 'prove-environment: cannot make a scratch directory' >&2; exit 1; }
trap 'rm -rf "$work"' EXIT
checks=0
ok() { if [ "$2" = 1 ]; then checks=$((checks + 1)); echo "ok - $1"; else echo "FAIL - $1${3:+: $3}"; exit 1; fi; }
[ -n "$BIN" ] && [ -x "$BIN" ] || { echo 'SKIP test-prove-environment: no wa binary (WA_BIN/WA_FAST_BIN/PATH), so the rows cannot be run'; exit 0; }
[ -f "$TREE/scripts/fast.sh" ] || { echo "prove-environment: $TREE is not a tree with scripts/fast.sh" >&2; exit 1; }
printf '%s\n' $ROW_SET > "$work/checks"
# The runner insists its own probe row ran (scripts/fast.sh: a probe that never ran is a failure), and it costs
# nothing, so it is the whole Lua request: these are contract checks.
printf 'scripts/test-fast-row-environment.lua\n' > "$work/rows"

# ---- 1. the mechanism, without a run: the allow-list names the turn's markers and keeps the runner's own vars ---
. "$ROOT/scripts/lib/fast-row-exec.sh"
flags=$(WASM_AGENT_IN_TURN=1 WASM_AGENT_PROVENANCE=orchestrator WASM_AGENT_DB=/tmp/x.db WA_MESH=1 \
        WASM_AGENT_HOME=/home/x WASM_AGENT_LUA_ROOT=/t bash -c '. "$1" >/dev/null 2>&1; wa_row_unset_flags' _ "$ROOT/scripts/lib/fast-row-exec.sh")
for name in WASM_AGENT_IN_TURN WASM_AGENT_PROVENANCE WASM_AGENT_DB WA_MESH; do
  ok "a row is not handed $name" "$(printf '%s\n' "$flags" | grep -qxF "$name" && echo 1 || echo 0)"
done
for name in WASM_AGENT_HOME WASM_AGENT_LUA_ROOT; do
  ok "and keeps $name, which the runner sets for the row itself" "$(printf '%s\n' "$flags" | grep -qxF "$name" && echo 0 || echo 1)"
done

# ---- 2. health's recorded verdict for this commit, when the record is about THIS commit -----------------------
. "$ROOT/scripts/lib/main-red-attribution.sh"
HEAD_SHA=$(git -C "$TREE" rev-parse HEAD 2>/dev/null || true)
health=$(wa_health_record_path)
health_state=unknown
if [ -n "$HEAD_SHA" ]; then health_state=$(wa_health_row_state "$health" "$HEAD_SHA" "${ROW_SET%% *}"); fi
case "$health_state" in
  green) ok "health's record for this commit calls the row set green ($(basename "$health"))" 1 ;;
  red) ok 'health records the first row of this set RED on this commit, so this row cannot make the comparison' 0 \
         "$health says ${ROW_SET%% *} is red on $HEAD_SHA"; ;;
  *) echo "SKIP test-prove-environment: no main-health record for $HEAD_SHA ($health), so health's own verdict is unknown - the prove run below is still checked for green"; ;;
esac

# ---- 3. the prove's shape: the row set is green, in the environment that was RED before this change -------------
run_shape() { # <label> prove|health
  local label=$1 shape=$2
  local -a shape_env=()
  if [ "$shape" = prove ]; then
    shape_env=(PATH=${WA_TEST_PROVE_PATH:-/usr/local/bin:/usr/bin} WASM_AGENT_IN_TURN=1 WASM_AGENT_PROVENANCE=orchestrator)
  fi
  # -u WASM_AGENT_HOME: this row's own scratch home must not become every nested row's home, or the runs would
  # share one node store and the comparison would be about that collision instead of the environment.
  ( cd "$TREE" && env -u WASM_AGENT_IN_TURN -u WASM_AGENT_PROVENANCE -u WASM_AGENT_DB -u WA_MESH -u WASM_AGENT_HOME \
      -u WASM_AGENT_LUA_ROOT -u WA_FAST_SERIAL -u WA_FAST_JOBS \
      "${shape_env[@]}" WA_BIN="$BIN" WA_FAST_ALONE=1 \
      WA_FAST_ROWS="$work/rows" WA_FAST_CHECKS="$work/checks" WA_FAST_RESULT="$work/$label.json" \
      bash scripts/fast.sh ) > "$work/$label.log" 2>&1
}
verdicts() { # <label> -> "name<TAB>status" per line, sorted
  node -e '
    const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    for (const c of r.checks || []) if (c.section === "checks") console.log(c.name + "\t" + c.status);
  ' "$work/$1.json" 2>/dev/null | sort
}
run_shape prove prove
verdicts prove > "$work/prove.verdicts"
ok 'the runner produced a result for the prove-shaped run' "$([ -s "$work/prove.verdicts" ] && echo 1 || echo 0)" \
   "$(tail -3 "$work/prove.log" | tr '\n' ' ')"
for row in $ROW_SET; do
  ok "a prove grades $row green" \
     "$(awk -F'\t' -v r="$row" '$1==r && $2=="pass"{print 1}' "$work/prove.verdicts")" \
     "$(grep -m1 -F "FAIL $row " "$work/prove.log" || awk -F'\t' -v r="$row" '$1==r{print $2}' "$work/prove.verdicts")"
done
# A row must not be red for being a worker: the words the prove's rows answered with before this change.
ok 'no row answered "land from a worker" or "no such file or directory: wa"' \
  "$(! grep -qE 'land from a worker|env: .wa.: No such file|wa: command not found' "$work/prove.log" && echo 1 || echo 0)" \
  "$(grep -m1 -E 'land from a worker|No such file|wa: command not found' "$work/prove.log")"
# The mechanism, said in the run's own log, so a reader does not have to trust the verdicts alone: a row that
# spells `wa` runs the binary THIS run proved, not whichever build the caller's PATH happened to hold.
ok 'the runner names the binary a row that spells wa will run' \
  "$(grep -q "a row that runs wa runs this run's binary" "$work/prove.log" && echo 1 || echo 0)" \
  "$(grep -m1 'row that runs' "$work/prove.log")"
if [ "${WA_TEST_PROVE_BOTH:-0}" = 1 ]; then
  run_shape health health
  verdicts health > "$work/health.verdicts"
  ok 'the two environments agree, row for row' "$(cmp -s "$work/prove.verdicts" "$work/health.verdicts" && echo 1 || echo 0)" \
     "$(diff "$work/prove.verdicts" "$work/health.verdicts" | tr '\n' ' ')"
fi

# ---- 4. HEALTH OWNS "RED ON MAIN": the prove's re-run reads it, and never files a green row as main's red --------
SHA=73f94e74ea7df5e58085ca863457dfdee28e8de3
cat > "$work/health-red.json" <<JSON
{"schema":1,"sha":"$SHA","ok":false,"failed":[{"row":"memory-setup-once","first_lines":["x"]},{"row":"scripts/test-remote-pending.lua","first_lines":["x"]}]}
JSON
cat > "$work/health-green.json" <<JSON
{"schema":1,"sha":"$SHA","ok":true,"failed":[]}
JSON
cat > "$work/health-other.json" <<JSON
{"schema":1,"sha":"1111111111111111111111111111111111111111","ok":false,"failed":[{"row":"pin-label","first_lines":["x"]}]}
JSON
ok 'a row health records RED on this commit is main red' \
  "$([ "$(wa_health_row_state "$work/health-red.json" "$SHA" memory-setup-once)" = red ] && echo 1 || echo 0)" \
  "$(wa_health_row_state "$work/health-red.json" "$SHA" memory-setup-once)"
ok 'a row health does NOT record on this commit is GREEN there, so the red is the prove environment' \
  "$([ "$(wa_health_row_state "$work/health-red.json" "$SHA" pin-label)" = green ] && echo 1 || echo 0)" \
  "$(wa_health_row_state "$work/health-red.json" "$SHA" pin-label)"
ok 'a green record says every row was green on this commit' \
  "$([ "$(wa_health_row_state "$work/health-green.json" "$SHA" build-info)" = green ] && echo 1 || echo 0)"
ok 'an abbreviated commit is the same commit' \
  "$([ "$(wa_health_row_state "$work/health-red.json" 73f94e74 memory-setup-once)" = red ] && echo 1 || echo 0)"
ok 'a record about ANOTHER commit proves nothing about this one (unknown is not yes)' \
  "$([ "$(wa_health_row_state "$work/health-other.json" "$SHA" pin-label)" = unknown ] && echo 1 || echo 0)" \
  "$(wa_health_row_state "$work/health-other.json" "$SHA" pin-label)"
ok 'a record that is not there is unknown' \
  "$([ "$(wa_health_row_state "$work/nothing.json" "$SHA" pin-label)" = unknown ] && echo 1 || echo 0)"
# The leg that acts on it: scripts/ship-check.sh asks this reader for every name it shares with the base tree, writes
# `environment` instead of `main-red`, and refuses (exit 3 = "the machine could not run the checks") instead of
# waving the row through. Read here so a reader does not need a 20-minute prove to see the call site.
ok 'the prove leg asks health before it files a row as main red' \
  "$(grep -qF 'wa_health_row_state "$health_json" "$basecommit"' "$ROOT/scripts/ship-check.sh" && echo 1 || echo 0)"
# AND IT ACTS ON IT BY THE OWN-ROWS SPLIT (amendment 2026-12-02T11:22:19Z): the refusal is not a blanket one any more -
# the decision is the lib's, and the three cases have their own rows (scripts/test-prove-own-row.sh,
# scripts/test-prove-tolerates-others.sh, scripts/test-prove-environment-broken.sh, which assert each arm's behaviour).
# What this row keeps is the wiring: the leg asks whose row it is, and every outcome goes through one verdict.
ok 'and the differing rows go through the own-rows split, not a blanket refusal' \
  "$(grep -q 'wa_row_is_own' "$ROOT/scripts/ship-check.sh" && grep -q 'wa_prove_differing_verdict' "$ROOT/scripts/ship-check.sh" \
     && grep -q 'refuse-own\*)' "$ROOT/scripts/ship-check.sh" && grep -q 'refuse-many\*)' "$ROOT/scripts/ship-check.sh" \
     && grep -q 'NOT JUDGED, not this branch' "$ROOT/scripts/ship-check.sh" && echo 1 || echo 0)"

printf 'test-prove-environment: %s checks, all ok\n' "$checks"

