#!/usr/bin/env bash
# BAR: USEFULNESS 3 (a mission that ends leaves nothing behind) and RELIABILITY (no wake fires for an ended session).
#
# A MISSION THAT ENDS ENDS ITS SESSIONS, BY CLEAN OR BY LANDING (R3, Fable 03/12). Measured on avell 03/12: the session of an ended mission
# (7a5d6ea2) kept a repeating wake that the node fired 56 times in 22 hours. `scripts/mission.sh clean` is the one
# verb that retires a mission, so it must end EVERY session the node lists for it - the one run.lock records and the
# ones whose title is the mission's marker - by name: `wa session end <id> --reason "mission <name> cleaned"`
# (lua/core/selfloop.lua end_session cancels their wakes and holds the session).
#
# What is real: scripts/mission.sh itself, its own checks (presence read from a node store, the node's session list,
# each run lease). The only stand-in is the `wa` binary, a script that answers those three reads as a node whose runs
# are all settled and records every `session end` it is asked for. Nothing touches a real node home, ~/Work/missions
# or the repository (MISSION_REPO is a scratch git repo).
set -u
BASE=${WA_TEST_ROOT:-${GATE_ROOT:-${TMPDIR:-/tmp}}}
WORK=$(mktemp -d "$BASE/wa-mission-clean-XXXXXX") || exit 2
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { if eval "$1"; then :; else echo "FAIL $2"; fail=1; fi; }

ID1=11111111-1111-4111-8111-111111111111
ID2=22222222-2222-4222-8222-222222222222
ID3=33333333-3333-4333-8333-333333333333
MISSIONS=$WORK/missions; M=$MISSIONS/m1; WT=$M/wt
mkdir -p "$M" "$WORK/node" "$WORK/repo"
git -C "$WORK/repo" init -q
printf "WT='%s'\nBRANCH='change/m1'\n" "$WT" > "$M/env"
printf "SESSION='%s'\n" "$ID1" > "$M/run.lock"
sqlite3 "$WORK/node/memory.db" "create table session_presence(session_id text primary key, pid integer, boot text, role text, lease text, started_at real, heartbeat_at real)"
cat > "$WORK/wa" <<EOF
#!/usr/bin/env bash
case "\$1" in
  sessions)
    printf '%s  messages=3  settled  some other work\n' "$ID3"
    printf '%s  messages=9  settled  mission m1 in %s\n' "$ID2" "$WT" ;;
  steer) printf '{"target":{"state":"settled","updated_at":1700000000,"run_id":"r1"}}\n' ;;
  session) printf '%s\n' "\$*" >> "$WORK/calls"; echo "ended \$3" ;;
esac
EOF
chmod +x "$WORK/wa"

out=$(MISSIONS_DIR=$MISSIONS MISSION_NODE_HOME=$WORK/node MISSION_REPO=$WORK/repo WA_BIN=$WORK/wa \
  bash "$(dirname "$0")/mission.sh" clean m1 2>&1); rc=$?
check '[ "$rc" -eq 0 ]' "clean exits 0 (rc=$rc): $out"
calls=$(cat "$WORK/calls" 2>/dev/null)
check 'printf "%s" "$calls" | grep -qx "session end $ID1 --reason mission m1 cleaned"' "the recorded session is ended by name: [$calls]"
check 'printf "%s" "$calls" | grep -qx "session end $ID2 --reason mission m1 cleaned"' "the title-matched session is ended by name: [$calls]"
check '! printf "%s" "$calls" | grep -q "$ID3"' "a session that is not this mission's is left alone: [$calls]"
check '[ ! -f "$M/run.lock" ]' "the lock is released as before"

# A node that refuses the end is said, not hidden.
printf "SESSION='%s'\n" "$ID1" > "$M/run.lock"
sed -i 's/echo "ended \$3"/exit 1/' "$WORK/wa"
out=$(MISSIONS_DIR=$MISSIONS MISSION_NODE_HOME=$WORK/node MISSION_REPO=$WORK/repo WA_BIN=$WORK/wa \
  bash "$(dirname "$0")/mission.sh" clean m1 2>&1)
check 'printf "%s" "$out" | grep -q "the node did not end session $ID1"' "a refused end is named: $out"

# A LANDING DOES NOT REACH clean (7a5d6ea2's mission had landed): the landing queue runs `mission.sh landed <branch>`
# beside the train, and the mission whose env names that branch has its sessions ended - once the node says settled.
sed -i 's/exit 1/echo "ended \$3"/' "$WORK/wa"
: > "$WORK/calls"
printf "SESSION='%s'\n" "$ID1" > "$M/run.lock"
out=$(MISSIONS_DIR=$MISSIONS MISSION_NODE_HOME=$WORK/node MISSION_REPO=$WORK/repo WA_BIN=$WORK/wa \
  bash "$(dirname "$0")/mission.sh" landed change/m1 2>&1); rc=$?
calls=$(cat "$WORK/calls" 2>/dev/null)
check '[ "$rc" -eq 0 ]' "landed exits 0 (rc=$rc): $out"
check 'printf "%s" "$calls" | grep -qx "session end $ID1 --reason mission m1 landed"' "the landed mission's recorded session is ended: [$calls]"
check 'printf "%s" "$calls" | grep -qx "session end $ID2 --reason mission m1 landed"' "and its title-matched session: [$calls]"
check '[ -d "$M" ]' "a landing cleans nothing else: the mission dir stays"
: > "$WORK/calls"
out=$(MISSIONS_DIR=$MISSIONS MISSION_NODE_HOME=$WORK/node MISSION_REPO=$WORK/repo WA_BIN=$WORK/wa \
  bash "$(dirname "$0")/mission.sh" landed change/other 2>&1)
check '[ ! -s "$WORK/calls" ]' "a branch no mission records ends nothing: [$(cat "$WORK/calls")]"
check 'printf "%s" "$out" | grep -q "no mission records branch change/other"' "and says so: $out"
# A run that is not settled is never ended under its own turn.
sed -i 's/"state":"settled"/"state":"active"/' "$WORK/wa"
: > "$WORK/calls"
out=$(MISSIONS_DIR=$MISSIONS MISSION_NODE_HOME=$WORK/node MISSION_REPO=$WORK/repo WA_BIN=$WORK/wa \
  bash "$(dirname "$0")/mission.sh" landed change/m1 2>&1)
check '[ ! -s "$WORK/calls" ]' "a live run's session is not ended at landing: [$(cat "$WORK/calls")]"
check 'printf "%s" "$out" | grep -q "its sessions are not ended now"' "and the line says clean will: $out"

[ "$fail" -eq 0 ] && echo "ok test-mission-clean-ends-sessions" || exit 1
