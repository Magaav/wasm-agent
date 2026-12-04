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
ID4=44444444-4444-4444-8444-444444444444
ID5=55555555-5555-4555-8555-555555555555
ID6=66666666-6666-4666-8666-666666666666
ID7=77777777-7777-4777-8777-777777777777
ID8=88888888-8888-4888-8888-888888888888
ID9=99999999-9999-4999-8999-999999999999
IDA=aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa
HOST=$(hostname -s 2>/dev/null || uname -n)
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
  steer) [ "\$2" = "$ID4" ] && exit 3   # a session this node never ran: the measured '' lease answer
         [ "\$2" = "$ID8" ] && { printf '{"target":{"state":"active","updated_at":1700000000,"run_id":"r8"}}\n'; exit 0; }
         printf '{"target":{"state":"settled","updated_at":1700000000,"run_id":"r1"}}\n' ;;
  session) [ \$# -ge 3 ] || { echo "usage: wa session end <id> [--reason <text>]"; exit 2; }
           printf '%s\n' "\$*" >> "$WORK/calls"; echo "ended \$3" ;;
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

# A FINISHED MISSION IS SETTLED, AND ITS SESSIONS END ON THE NODE THAT HOSTED THEM (Fable 03/12). Measured 03/12 in
# mission-end.log: "mission remote-waiting-costs-no-turns landed but its run is unknown (session 6f50f9f7...: the run
# lease answered '' ...)" - it had its done file, run.lock SESSION='' NODE='omarchy', and it ran on
# WA=/var/tmp/wa-haiku/wa-h.sh. Each row below is a mission with a done file; only the launcher and the wa differ.
sed -i '/"run_id":"r1"/s/"state":"active"/"state":"settled"/' "$WORK/wa"
dead=$(sh -c 'echo $'); while kill -0 "$dead" 2>/dev/null; do sleep 0.1; done   # a pid that has exited
landed_row() { # <mission> <branch> -> out, rc
  out=$(MISSIONS_DIR=$MISSIONS MISSION_NODE_HOME=$WORK/node MISSION_REPO=$WORK/repo WA_BIN=$WORK/wa \
    bash "$(dirname "$0")/mission.sh" landed "$2" 2>&1); rc=$?
}
finished() { # <dir> <branch> <session> <node> [<WA=>]: done, SESSION='' with the id in err.log, a dead LAUNCHER
  mkdir -p "$1"
  printf "WT='%s'\nBRANCH='%s'\nNODE='%s'\n" "$1/wt" "$2" "$4" > "$1/env"
  [ -n "${5-}" ] && printf "WA='%s'\n" "$5" >> "$1/env"
  printf "SESSION=''\nNODE='%s'\nLAUNCHER='%s'\n" "$4" "$dead" > "$1/run.lock"
  printf 'wa: session %s ok\n' "$3" > "$1/err.log"
  echo 0 > "$1/done"
}

# done + dead launcher + this node's wa: ended, with the reason.
finished "$MISSIONS/m2" change/m2 "$ID4" "$HOST"
: > "$WORK/calls"; landed_row m2 change/m2
calls=$(cat "$WORK/calls" 2>/dev/null)
check '[ "$rc" -eq 0 ]' "landed m2 exits 0 (rc=$rc): $out"
check 'printf "%s" "$calls" | grep -qx "session end $ID4 --reason mission m2 landed"' "a finished mission's session is ended with the reason although its lease answered '': [$calls] $out"
check 'printf "%s" "$out" | grep -q "is finished"' "and the line says it was finished: $out"

# done + the env's WA= (another node's wa wrapper): ended THERE, not by this node's wa.
mkdir -p "$WORK/home-other"
cat > "$WORK/wa-other" <<EOF
#!/usr/bin/env bash
case "\$1" in
  paths) printf 'data         %s\n' "$WORK/home-other" ;;
  sessions) printf '%s  messages=2  settled  mission m3 in %s\n' "$ID3" "$MISSIONS/m3/wt" ;;
  steer) printf '{}\n' ;;
  session) [ \$# -ge 3 ] || { echo "usage: wa session end <id> [--reason <text>]"; exit 2; }
           printf '%s\n' "\$*" >> "$WORK/calls-other"; echo "ended \$3" ;;
esac
EOF
chmod +x "$WORK/wa-other"
finished "$MISSIONS/m3" change/m3 "$ID5" "$HOST" "$WORK/wa-other"
: > "$WORK/calls"; landed_row m3 change/m3
other=$(cat "$WORK/calls-other" 2>/dev/null)
check 'printf "%s" "$other" | grep -qx "session end $ID5 --reason mission m3 landed"' "the session is ended by the wa it ran with: [$other] $out"
check 'printf "%s" "$other" | grep -qx "session end $ID3 --reason mission m3 landed"' "and that node's title-matched session too: [$other]"
check '! grep -q "$ID5" "$WORK/calls"' "this node's wa is not asked to end it: [$(cat "$WORK/calls")]"

# a wa without 'session end' (an older build): nothing changed, and the line names the node and the command.
cat > "$WORK/wa-old" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$WORK/calls-old"
case "\$1" in
  sessions) printf '%s  messages=2  settled  other\n' "$ID3" ;;
  steer) printf '{}\n' ;;
  *) echo "unknown command: \$1"; exit 2 ;;
esac
EOF
chmod +x "$WORK/wa-old"
finished "$MISSIONS/m4" change/m4 "$ID6" "$HOST" "$WORK/wa-old"
landed_row m4 change/m4
check '[ "$rc" -eq 0 ]' "landed m4 exits 0 (rc=$rc): $out"
check '! grep -q "session end $ID6" "$WORK/calls-old"' "no end is sent to a wa without the verb: [$(cat "$WORK/calls-old")]"
check 'printf "%s" "$out" | grep -q "node $HOST.s wa ($WORK/wa-old) has no .session end. verb"' "the line names the node and the wa: $out"
check 'printf "%s" "$out" | grep -qF "run: $WORK/wa-old session end $ID6 --reason '"'"'mission m4 landed'"'"'"' "and the exact command: $out"
# ...and a host this script cannot reach: the same, naming that node.
finished "$MISSIONS/m6" change/m6 "$ID6" elsewhere "$WORK/wa-other"
: > "$WORK/calls-other"; landed_row m6 change/m6
check '[ ! -s "$WORK/calls-other" ]' "nothing is ended for a node that cannot be reached: [$(cat "$WORK/calls-other")]"
check 'printf "%s" "$out" | grep -qF "On elsewhere run: $WORK/wa-other session end $ID6 --reason '"'"'mission m6 landed'"'"'"' "the line names that node and the command: $out"

# done + a live launcher (run.pid's CLI still standing in the mission dir): left alone, and said.
finished "$MISSIONS/m5" change/m5 "$ID7" "$HOST"
( cd "$MISSIONS/m5" && exec sleep 30 ) & live=$!
echo "$live" > "$MISSIONS/m5/run.pid"
: > "$WORK/calls"; landed_row m5 change/m5
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
check '! grep -q "$ID7" "$WORK/calls"' "a live launcher's session is not ended: [$(cat "$WORK/calls")]"
check 'printf "%s" "$out" | grep -q "its launcher is alive (pid $live"' "and the line says so: $out"

# A RUN IN FLIGHT IS NOT KILLED (Fable 03/12): done + dead launcher is finished even when the hosting node shows a
# run in flight; the end cancels the pending wakes and holds the later ones, and the line says the run finishes.
finished "$MISSIONS/m8" change/m8 "$ID8" "$HOST"
: > "$WORK/calls"; landed_row m8 change/m8
check 'grep -qx "session end $ID8 --reason mission m8 landed" "$WORK/calls"' "a finished mission with a run in flight is ended: [$(cat "$WORK/calls")] $out"
check 'printf "%s" "$out" | grep -qx "1 run in flight finishes; no wake fires after it"' "and the line says the run in flight finishes: $out"

# THE LIVE CHECK READS THE HOSTING NODE'S HOME (Fable 03/12): a mission whose WA= names a wa with its own home is
# judged from THAT home's records, never from this node's (MISSION_NODE_HOME here).
presence_db() { # <home>
  mkdir -p "$1"
  sqlite3 "$1/memory.db" "create table if not exists session_presence(session_id text primary key, pid integer, boot text, role text, lease text, started_at real, heartbeat_at real)"
}
presence_db "$WORK/home2"
cat > "$WORK/wa-home" <<EOF
#!/usr/bin/env bash
case "\$1" in
  paths) printf 'home         /nowhere\ndata         %s\n' "$WORK/home2" ;;
  sessions) printf '%s  messages=1  settled  other\n' "$ID3" ;;
  steer) printf '{"target":{"state":"settled","updated_at":1700000000,"run_id":"r9"}}\n' ;;
  session) [ \$# -ge 3 ] || { echo "usage: wa session end <id> [--reason <text>]"; exit 2; }
           printf '%s\n' "\$*" >> "$WORK/calls-home"; echo "ended \$3" ;;
esac
EOF
chmod +x "$WORK/wa-home"
hosted() { # <dir> <branch> <session>: no done file, a run lock, WA= the second home's wa
  mkdir -p "$1/wt"
  printf "WT='%s'\nBRANCH='%s'\nNODE='%s'\nWA='%s'\n" "$1/wt" "$2" "$HOST" "$WORK/wa-home" > "$1/env"
  printf "SESSION='%s'\nNODE='%s'\n" "$3" "$HOST" > "$1/run.lock"
}
# a writer the SECOND home records, working in m7: judged active from that home, so nothing is ended.
hosted "$MISSIONS/m7" change/m7 "$ID9"
( cd "$MISSIONS/m7/wt" && exec sleep 30 ) & w7=$!
sqlite3 "$WORK/home2/memory.db" "insert into session_presence values('$ID9', $w7, 'b9', 'worker', '', strftime('%s','now'), strftime('%s','now'))"
: > "$WORK/calls-home"; landed_row m7 change/m7
check '[ ! -s "$WORK/calls-home" ]' "a writer recorded in the hosting home keeps its session: [$(cat "$WORK/calls-home")] $out"
check 'printf "%s" "$out" | grep -q "run is active (session $ID9 is served by pid $w7"' "and it is judged from that home's record: $out"
# a writer only THIS node's home records, in m9: not the host's record, so m9 is released and ended there.
hosted "$MISSIONS/m9" change/m9 "$IDA"
( cd "$MISSIONS/m9/wt" && exec sleep 30 ) & w9=$!
sqlite3 "$WORK/node/memory.db" "insert into session_presence values('$IDA', $w9, 'ba', 'worker', '', strftime('%s','now'), strftime('%s','now'))"
: > "$WORK/calls-home"; landed_row m9 change/m9
check 'grep -qx "session end $IDA --reason mission m9 landed" "$WORK/calls-home"' "this node's records do not judge a mission hosted elsewhere: [$(cat "$WORK/calls-home")] $out"
kill "$w7" "$w9" 2>/dev/null; wait "$w7" "$w9" 2>/dev/null

[ "$fail" -eq 0 ] && echo "ok test-mission-clean-ends-sessions" || exit 1
