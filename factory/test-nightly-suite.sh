#!/bin/bash
# factory/test-nightly-suite.sh - the row for factory/nightly-suite.sh's REAL-HOME GUARD and its stop lines.
#
# WHY IT EXISTS (nightly-real-home-guard, 02/12): on 01/12 an installer row wrote the operator's real home while
# a suite ran. The nightly gate was about to run the same ~25 test-deploy-* rows every night, so the wrapper now
# has to be able to SAY that the real home changed, name the files, stop its own timer and free the suite lock
# for whoever is waiting on it. A wrapper that could only report a red suite would report none of that.
#
# WHAT IT PROVES, each against a FIXTURE SUITE and a SCRATCH passwd - never the operator's home, never $HOME:
#   * a row that writes the scratch "real home" -> result "REAL HOME TOUCHED", the file named, and the
#     timer-disable command really called (a stub systemctl records the call);
#   * an untouched run -> the same two snapshots, equal, and no timer call at all;
#   * the row table in the verdict (green/red per row, from the gate's own per-row record);
#   * a real process blocked on the suite lock for longer than the yield line -> result "yielded" with the
#     waiter's pid, the lock freed and the suite's rows stopped;
#   * the 06:00 line -> "budget_hit_0600", and not red;
#   * the guard's file list is the installer's list (lua/core/font_setup.lua M.FONTS), not a second list.
#
# The real-home lookup is pointed at a scratch passwd through WA_REAL_HOME_PASSWD, which only this row sets: the
# wrapper's HOME here is a THIRD directory, so a guard that read $HOME instead of the account would see nothing
# change and this row would fail.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/.." && pwd)
NIGHTLY=$HERE/nightly-suite.sh

[ -f "$NIGHTLY" ] || { echo "FAIL the wrapper is not there: $NIGHTLY"; exit 1; }
. "$HERE/lib/scratch-home.sh"
REAL=$(wa_real_home)
# THE SCRATCH ROOT IS THE LIBRARY'S, not mktemp of this session's TMPDIR: measured 02/12, this node's TMPDIR is
# ~/.wasm-agent/tmp, which is under the real home, so a bare mktemp here would put the whole fixture - a fake
# install, a fake passwd and a fake "real home" - inside the very home the row is about. wa_scratch_home picks a
# base outside the real home (factory/lib/scratch-home.sh) and is called, never captured, so its exports land.
wa_scratch_home nightly-test || { echo "FAIL could not create a scratch root"; exit 1; }
ROOT=$WA_SCRATCH
case "$ROOT" in "$REAL"|"$REAL"/*) echo "FAIL the scratch root is under the real home ($ROOT)"; exit 3 ;; esac
# THE FIXTURE SUITES CARRY THIS RUN'S OWN NAME (the scratch root's), so "the rows are gone" is a question about
# the processes this run started and not about a sleep another run (or the base-discrimination check) is still
# holding. Measured 02/12: a bare name made this row see a neighbour's fixture and call a stopped suite alive.
NAME=$(basename "$ROOT")   # the fixture suites' name, so a neighbour's never answers for this run
nightly_pid=''; waiter_pid=''
cleanup() {
  # Every process this row started is one it stops: the wrapper by pid, and its fixture suites by the name this
  # run gave them above (so this is "the pids I started", never a pattern hunt). A leftover suite here would be a
  # row that leaked a writer into the next run.
  pkill -f "wa-nightly-suite-$NAME" 2>/dev/null || true
  [ -n "$nightly_pid" ] && kill -TERM "$nightly_pid" 2>/dev/null
  [ -n "$waiter_pid" ] && kill -TERM "$waiter_pid" 2>/dev/null
  rm -rf "$ROOT"
}
trap cleanup EXIT

checks=0; failed=0
ok() { checks=$((checks + 1)); [ "$2" = "$3" ] && return 0; failed=$((failed + 1)); printf 'FAIL %s: expected [%s], got [%s]\n' "$1" "$3" "$2"; }

# ------------------------------------------------------------------------------- one fixture, all scratch
# make_case <name> <suite body from stdin> -> prints the case dir. Five of the eight guarded paths are created
# (.zshrc and the two JetBrains faces are deliberately absent: the snapshot has to say "absent" by name), the
# env file holds a secret that must never appear in anything the wrapper writes, and the account in the scratch
# passwd is one no real node has.
make_case() {
  local d=$ROOT/$1 suite
  mkdir -p "$d/realhome/.config/systemd/user" "$d/realhome/.local/share/fonts" "$d/realhome/.wasm-agent" \
           "$d/missions" "$d/state" "$d/tree/scripts" "$d/bin" "$d/home-elsewhere"
  printf 'a profile line\n' > "$d/realhome/.profile"
  printf 'a bashrc line\n' > "$d/realhome/.bashrc"
  printf 'an icon face\n' > "$d/realhome/.local/share/fonts/waIcons-Regular.ttf"
  printf 'unit file for the sentinel\n' > "$d/realhome/.config/systemd/user/wa-sentinel.service"
  printf 'WA_SECRET_TOKEN=do-not-print-this-6f2a\n' > "$d/realhome/.wasm-agent/env"
  printf 'wa-nightly-fixture:x:4242:4242::%s:/bin/bash\nsomeone-else:x:9999:9999::/nonexistent:/bin/sh\n' "$d/realhome" > "$d/passwd"
  cat > "$d/bin/systemctl" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$d/systemctl.calls"
exit 0
STUB
  chmod +x "$d/bin/systemctl"
  suite=$(cat)
  printf '%s\n' "$suite" > "$d/tree/scripts/test.sh"
  printf '%s\n' "$d"
}

# A STOPPED ROW IS A PROCESS THAT IS GONE, and the kernel takes a moment: the wrapper TERMs the suite's process
# group and waits for its leader, so this row asks again for up to ten seconds instead of reading one instant and
# calling the wrapper wrong (measured 02/12: one run saw the fixture's sleep in the millisecond it was dying).
gone_within() { # <seconds> <pattern>
  local until=$(( $(date +%s) + $1 )) n
  while :; do
    n=$(pgrep -f "$2" 2>/dev/null | wc -l | tr -d ' ')
    [ "$n" = 0 ] && { echo 0; return 0; }
    [ "$(date +%s)" -ge "$until" ] && { echo "$n"; return 1; }
    sleep 0.2
  done
}

# wait_for_pgid <case dir> -> the suite's pgid once the wrapper has it, or nothing after ten seconds
wait_for_pgid() {
  local d=$1 f i=0
  while [ "$i" -lt 100 ]; do
    for f in "$d"/state/*.pgid; do
      [ -s "$f" ] && { cat "$f" 2>/dev/null; return 0; }
    done
    sleep 0.1; i=$(( i + 1 ))
  done
  return 1
}

# run_nightly <case dir> [VAR=value ...] -> runs the wrapper the way the nightly unit does: a private
# environment, a HOME that is neither the scratch real home nor this node's, the scratch passwd, one stub on
# PATH, and a stop line far enough away that the 06:00 case is the only one that reaches it.
run_nightly() {
  local d=$1; shift
  local exec_it=no
  if [ "${1:-}" = "--exec" ]; then exec_it=yes; shift; fi
  local -a launch=(env -i PATH="$d/bin:/usr/local/bin:/usr/bin:/bin" HOME="$d/home-elsewhere" USER=wa-nightly-fixture
    WA_REAL_HOME_PASSWD="$d/passwd" WA_NIGHTLY_TREE="$d/tree" WA_NIGHTLY_STATE="$d/state"
    WA_MISSIONS="$d/missions" WA_NIGHTLY_STOP_AT="@$(( $(date +%s) + 120 ))"
    WA_NIGHTLY_POLL=1 WA_NIGHTLY_YIELD_AFTER=300 WA_NIGHTLY_TIMER=orch-nightly-suite.timer "$@"
    bash "$NIGHTLY")
  # --exec is for the caller that has to SIGNAL the wrapper: a function started with & runs in a subshell, so the
  # pid a test would send a signal to is the subshell's, not the wrapper's (measured 02/12: the TERM went to the
  # subshell, the wrapper kept running its rows and the lock stayed held). With exec, that pid IS the wrapper.
  if [ "$exec_it" = yes ]; then exec "${launch[@]}"; fi
  "${launch[@]}"
}

verdict_field() { jq -r "$2" "$1/state/nightly.json" 2>/dev/null; }

# ------------------------------------------------------------------------- 1. a suite that touches the home
C=$(make_case touched <<'SUITE'
#!/bin/bash
printf 'a line an installer row appended\n' >> "__REALHOME__/.bashrc"
echo 'fake suite: 1 row touched the real home'
SUITE
)
sed -i "s#__REALHOME__#$C/realhome#g" "$C/tree/scripts/test.sh"
run_nightly "$C" > "$C/out" 2>&1
rc=$?
ok "the wrapper is advisory: exit 0 even when the home was touched" "$rc" 0
ok "a changed real home is the verdict, above ok/red" "$(verdict_field "$C" .result)" 'REAL HOME TOUCHED'
ok "the changed file is named" "$(verdict_field "$C" '.home.changed | join(" ")')" '.bashrc'
ok "the verdict says the snapshots differ" "$(verdict_field "$C" .home.equal)" false
ok "the real home used is the account's from the scratch passwd, not HOME" "$(verdict_field "$C" .home.real)" "$C/realhome"
ok "both snapshots are in the state dir" "$( [ -s "$C/state/"*.home-before ] && [ -s "$C/state/"*.home-after ] && echo yes || echo no )" yes
ok "the before-snapshot names all eight guarded paths" "$(grep -c . "$C"/state/*.home-before)" 8
ok "an absent file is recorded as absent, not as a blank hash" "$(grep -c $'^absent\t' "$C"/state/*.home-before)" 3
ok "the snapshot holds hashes and no file contents" "$(grep -c 'bashrc line' "$C"/state/*.home-before)" 0
ok "the env secret never reaches the state dir" "$(grep -rl 'do-not-print-this-6f2a' "$C/state" 2>/dev/null | wc -l | tr -d ' ')" 0
ok "the timer-disable command was called exactly once" "$(grep -c . "$C/systemctl.calls" 2>/dev/null || echo 0)" 1
ok "and it was the timer's own disable" "$(cat "$C/systemctl.calls" 2>/dev/null)" '--user disable --now orch-nightly-suite.timer'
ok "the verdict records the timer as disabled" "$(verdict_field "$C" .timer.disabled)" true

# ------------------------------------------------------------------ 2. an untouched run, and its row table
C=$(make_case untouched <<'SUITE'
#!/bin/bash
# A SUITE MUST NOT INHERIT THE LOCK'S DESCRIPTOR: measured 20/11, one fixture's sleep 600 inherited the suite
# lock's fd and held the lock for ten minutes after the suite ended. The suite's own descriptors are recorded
# here and the row below asserts the lock file is not among them.
ls -l "/proc/$$/fd" > "__FDS__" 2>/dev/null
# The gate's own per-row record (scripts/lib/gate-timing.sh): "ms<TAB>status<TAB>command", one line per row.
printf '1200\t0\tscripts/test-one.sh\n' >> "$GATE_TIMINGS_TSV"
printf '3400\t1\tscripts/test-two.sh --flag\n' >> "$GATE_TIMINGS_TSV"
echo 'fake suite: rows ran, nothing touched the home'
SUITE
)
sed -i "s#__FDS__#$C/fds#" "$C/tree/scripts/test.sh"
run_nightly "$C" > "$C/out" 2>&1
ok "an untouched run exits 0" "$?" 0
ok "an untouched run is ok" "$(verdict_field "$C" .result)" ok
ok "an untouched run says its snapshots are equal" "$(verdict_field "$C" .home.equal)" true
ok "an untouched run lists no changed file" "$(verdict_field "$C" '.home.changed | length')" 0
ok "an untouched run leaves the timer alone" "$(verdict_field "$C" .timer)" null
ok "and calls systemctl not at all" "$( [ -f "$C/systemctl.calls" ] && echo called || echo quiet )" quiet
ok "the two snapshots are byte-identical" "$(diff -q "$C"/state/*.home-before "$C"/state/*.home-after >/dev/null 2>&1 && echo same || echo differ)" same
ok "the verdict counts the rows the gate ran" "$(verdict_field "$C" .rows.ran)" 2
ok "and how many are green" "$(verdict_field "$C" .rows.green)" 1
ok "and how many are red" "$(verdict_field "$C" .rows.red)" 1
ok "and names them" "$(verdict_field "$C" '.rows.items | map(.name) | join(" ")')" 'scripts/test-one.sh scripts/test-two.sh'
ok "with their status" "$(verdict_field "$C" '.rows.items | map(.status) | join(" ")')" 'green red'
ok "a plain rows file is written beside the verdict" "$(cat "$C"/state/*.rows 2>/dev/null | tr '\n' '|' | sed 's/|$//')" "$(printf 'scripts/test-one.sh\tgreen|scripts/test-two.sh\tred')"
ok "a complete run records the row plan" "$( [ -s "$C/state/nightly-rows-plan.tsv" ] && echo yes || echo no )" yes
ok "an untouched home gained no top-level entry" "$(verdict_field "$C" .home.new_entries.count)" 0
ok "the suite never inherits the suite lock's descriptor" "$(grep -c '.suite.lock' "$C/fds" 2>/dev/null; true)" 0
ok "the verdict carries the gate's own last lines, for the rows it runs inline" "$(verdict_field "$C" 'if (.log_tail | length) > 0 then "yes" else "no" end')" yes

# ------------------------------------------------ 2b. a run that reached fewer rows reports did-not-run
grep -v 'test-two' "$C/tree/scripts/test.sh" > "$C/tree/scripts/test.sh.2" && mv "$C/tree/scripts/test.sh.2" "$C/tree/scripts/test.sh"
run_nightly "$C" > "$C/out2" 2>&1
ok "a later run that reached one row fewer says so" "$(verdict_field "$C" .rows.did_not_run)" 1

# -------------------------------------- 2c. entries that APPEAR in the home: reported, and NOT a timer-disable
C=$(make_case newentries <<'SUITE'
#!/bin/bash
# 1,464 wa-heat*/wa-seed* directories and 228 .wa-copied-notice files arrived exactly this way: nothing compared
# the top level of the home before and after the rows.
mkdir -p "__REALHOME__/wa-heat-1" "__REALHOME__/wa-seed-2"
printf 'a notice\n' > "__REALHOME__/.wa-copied-notice"
SUITE
)
sed -i "s#__REALHOME__#$C/realhome#g" "$C/tree/scripts/test.sh"
run_nightly "$C" > "$C/out" 2>&1
ok "a new top-level entry does not make the night red or touched" "$(verdict_field "$C" .result)" ok
ok "it is not a timer-disable (the eight tracked files did not move)" "$( [ -f "$C/systemctl.calls" ] && echo called || echo quiet )" quiet
ok "the tracked eight are still equal" "$(verdict_field "$C" .home.equal)" true
ok "the entries that appeared are counted" "$(verdict_field "$C" .home.new_entries.count)" 3
ok "and named" "$(verdict_field "$C" '.home.new_entries.names | join(" ")')" '.wa-copied-notice wa-heat-1 wa-seed-2'
ok "and the list is complete, not truncated" "$(verdict_field "$C" .home.new_entries.truncated)" false


# ------------------------------------------------------------- 3. a real waiter on the lock: the nightly yields

C=$(make_case yielded <<'SUITE'
#!/bin/bash
# Rows still running when the night is told to get out of the way. exec -a gives the process a name this row
# can look for afterwards; without it "the suite stopped" would be a claim about a pid nobody can name.
exec -a "__MARK__" sleep 120
SUITE
)
sed -i "s#__MARK__#wa-nightly-suite-$NAME#" "$C/tree/scripts/test.sh"
( run_nightly "$C" WA_NIGHTLY_YIELD_AFTER=2 > "$C/out" 2>&1 ) &
nightly_pid=$!
# WAIT FOR THE WRAPPER'S OWN FOOTPRINT, NOT BY PROBING THE LOCK: a probe here takes the lock for a few
# milliseconds at a time, and a wrapper that tries during one of those windows says suite_lock_held and never
# runs a row (measured 02/12: one run of this row failed six checks that way). The pgid file appears only after
# the wrapper has the lock and has started the suite, so it is the race-free signal.
started_at=''; i=0
while [ "$i" -lt 100 ]; do
  for f in "$C"/state/*.pgid; do
    [ -s "$f" ] && started_at=$(cat "$f" 2>/dev/null) && break 2
  done
  sleep 0.1; i=$(( i + 1 ))
done
ok "the wrapper started its suite (so it holds the lock)" "$( [ -n "$started_at" ] && echo yes || echo no )" yes
ok "and the suite lock really is held for the whole run" "$(flock -n "$C/missions/.suite.lock" true 2>/dev/null && echo free || echo held)" held
flock "$C/missions/.suite.lock" true &
waiter_pid=$!
sleep 7   # longer than the yield line, so the waiter has been queued past it
wait "$nightly_pid"
nightly_pid=''
wait "$waiter_pid" 2>/dev/null
ok "a landing queued past the yield line is the verdict" "$(verdict_field "$C" .result)" yielded
ok "the waiter's pid is named" "$(verdict_field "$C" .stop.waiter)" "$waiter_pid"
waiter_pid=''
ok "the verdict says how the waiter was seen" "$(verdict_field "$C" .stop.waiter_detection)" proc_locks_arrow
ok "the lock is free again" "$(flock -n "$C/missions/.suite.lock" true 2>/dev/null && echo free || echo held)" free
ok "a yield is not the timer's business" "$(verdict_field "$C" .timer)" null
ok "the stopped suite's rows are gone" "$(gone_within 10 "wa-nightly-suite-$NAME")" 0
secs=$(verdict_field "$C" .seconds)
case "$secs" in ''|null|*[!0-9]*) secs=999 ;; esac
ok "and it did not wait out the fixture's own 120 s (a stopped suite, not a finished one)" "$( [ "$secs" -lt 60 ] && echo yes || echo no )" yes
ok "the suite's own exit is recorded, not invented" "$(verdict_field "$C" .rc)" 143

# ------------------------------- 3b. the wrapper stopped from outside: the rows stop and the lock is freed
C=$(make_case interrupted <<'SUITE'
#!/bin/bash
exec -a "__MARK__-int" sleep 120
SUITE
)
sed -i "s#__MARK__#wa-nightly-suite-$NAME#" "$C/tree/scripts/test.sh"
run_nightly "$C" --exec > "$C/out" 2>&1 &
nightly_pid=$!
pgid_seen=$(wait_for_pgid "$C")
ok "the interrupted case started its suite" "$( [ -n "$pgid_seen" ] && echo yes || echo no )" yes
kill -TERM "$nightly_pid"
wait "$nightly_pid" 2>/dev/null
nightly_pid=''
ok "a wrapper killed from outside still stops its rows" "$(gone_within 15 "wa-nightly-suite-$NAME-int")" 0
ok "and frees the lock for whoever is waiting" "$(flock -n "$C/missions/.suite.lock" true 2>/dev/null && echo free || echo held)" free
ok "and the verdict names the interruption instead of leaving yesterday's" "$(verdict_field "$C" .result)" stopped_from_outside
ok "a night stopped from outside still CHECKED the home (first amend)" "$(verdict_field "$C" .home.checked)" true
ok "and says the home was unchanged, because it looked" "$(verdict_field "$C" .home.equal)" true
ok "and counts the top-level entries it saw appear" "$(verdict_field "$C" .home.new_entries.count)" 0

# --------------------- 3c. killed WHILE a row was writing the home: the trap takes the after-snapshot and acts
C=$(make_case interrupted-touched <<'SUITE'
#!/bin/bash
# The shape the trap exists for: a row has already written the home when the signal arrives.
printf 'a line a killed installer row appended\n' >> "__REALHOME__/.bashrc"
exec -a "__MARK__-it" sleep 120
SUITE
)
sed -i "s#__REALHOME__#$C/realhome#; s#__MARK__#wa-nightly-suite-$NAME#" "$C/tree/scripts/test.sh"
run_nightly "$C" --exec > "$C/out" 2>&1 &
nightly_pid=$!
pgid_seen=$(wait_for_pgid "$C")
ok "the killed-mid-write case started its suite" "$( [ -n "$pgid_seen" ] && echo yes || echo no )" yes
wrote=no; i=0
while [ "$i" -lt 100 ]; do
  grep -q 'a killed installer row appended' "$C/realhome/.bashrc" 2>/dev/null && { wrote=yes; break; }
  sleep 0.1; i=$(( i + 1 ))
done
ok "the fixture row wrote the real home before the signal" "$wrote" yes
kill -TERM "$nightly_pid"
wait "$nightly_pid" 2>/dev/null
nightly_pid=''
ok "a night killed mid-write still reports the home it was given" "$(verdict_field "$C" .result)" 'REAL HOME TOUCHED'
ok "and names the file the killed row wrote" "$(verdict_field "$C" '.home.changed | join(" ")')" '.bashrc'
ok "and its snapshots differ, because the trap looked" "$(verdict_field "$C" .home.equal)" false
ok "and it disables the timer from the trap" "$(grep -c . "$C/systemctl.calls" 2>/dev/null || echo 0)" 1
ok "the killed rows are gone" "$(gone_within 15 "wa-nightly-suite-$NAME-it")" 0


# ------------------------------------------------------------------- 4. the 06:00 line: stop, and not red
C=$(make_case stopline <<'SUITE'
#!/bin/bash
exec -a "__MARK__-stop" sleep 120
SUITE
)
sed -i "s#__MARK__#wa-nightly-suite-$NAME#" "$C/tree/scripts/test.sh"
start=$(date +%s)
run_nightly "$C" WA_NIGHTLY_STOP_AT="@$(( start + 3 ))" > "$C/out" 2>&1
rc=$?
ok "the wrapper is advisory on the stop line too" "$rc" 0
ok "the 06:00 line is recorded by its own name" "$(verdict_field "$C" .result)" budget_hit_0600
ok "and it is not reported as a red suite" "$(verdict_field "$C" .suite_result)" budget_hit_0600
ok "it stopped instead of waiting for the rows (under 60 s)" "$( [ $(( $(date +%s) - start )) -lt 60 ] && echo yes || echo no )" yes
ok "the stopped rows are gone" "$(gone_within 10 "wa-nightly-suite-$NAME-stop")" 0
ok "the stop line does not disable the timer" "$( [ -f "$C/systemctl.calls" ] && echo called || echo quiet )" quiet

# ------------------------------------------------------- 5. the guard list is the installer's list, one owner
paths=$(bash "$NIGHTLY" --print-real-home-paths)
ok "the guard has eight paths" "$(printf '%s\n' "$paths" | grep -c .)" 8
faces=$(sed -n 's/^M\.FONTS = {\(.*\)}.*/\1/p' "$TOP/lua/core/font_setup.lua" | tr -d '"' | tr ',' ' ')
ok "the installer still declares three faces" "$(printf '%s\n' "$faces" | wc -w | tr -d ' ')" 3
for face in $faces; do
  ok "the guard's list carries the installer's face $face" "$(printf '%s\n' "$paths" | grep -c "/$face$")" 1
done
ok "and it is the directory the installer copies into" "$(printf '%s\n' "$paths" | grep -c '^.local/share/fonts/')" 3

# ONE OWNER FOR THE EIGHT PATHS (Fable's second amend, 02/12). scripts/verify-fresh-install.sh carries its own
# real_home_snapshot list; that file lands with main, and two copies of one list is exactly how lists drift. So this
# row compares them the moment a tree carries both, and when they differ it prints the difference back.
other=$TOP/scripts/verify-fresh-install.sh
if grep -q 'real_home_snapshot()' "$other" 2>/dev/null; then
  theirs=$(grep -o '\$REAL_HOME/[^"]*' "$other" | sed 's#^\$REAL_HOME/##' | LC_ALL=C sort -u)
  mine=$(printf '%s\n' "$paths" | LC_ALL=C sort -u)
  if [ "$theirs" = "$mine" ]; then same=equal; else same="DIFFER: $(printf '%s\n' "$theirs" | diff - <(printf '%s\n' "$mine") | tr '\n' ' ')"; fi
  ok "the eight guarded paths are ONE list, here and in scripts/verify-fresh-install.sh" "$same" equal
else
  echo "note: scripts/verify-fresh-install.sh carries no real_home_snapshot list in this tree, so there is no second copy to compare yet (it arrives with main; this row compares the two the moment it does)"
fi
# The lookup itself, on its own: the account named in a scratch passwd, and a HOME that says something else.
mkdir -p "$ROOT/probehome"
printf 'wa-nightly-fixture:x:4242:4242::%s:/bin/bash\n' "$ROOT/probehome" > "$ROOT/probe.passwd"
ok "the real home is resolved from the passwd entry for the account, not from HOME" \
  "$(env USER=wa-nightly-fixture HOME=/tmp WA_REAL_HOME_PASSWD="$ROOT/probe.passwd" bash "$NIGHTLY" --print-real-home)" "$ROOT/probehome"
ok "and an account the passwd file does not carry is a refusal, never a guess" \
  "$(env USER=nobody-in-this-passwd HOME=/tmp WA_REAL_HOME_PASSWD="$ROOT/probe.passwd" bash "$NIGHTLY" --print-real-home; echo "rc=$?")" 'rc=1'

# ---------------------------------------------------------------------------- 6. no suite: refused by name
C=$(make_case nosuite <<'SUITE'
echo 'this suite must never run'
SUITE
)
rm -f "$C/tree/scripts/test.sh"
run_nightly "$C" > "$C/out" 2>&1
ok "a missing suite is refused by name" "$(verdict_field "$C" .reason)" no_suite
ok "and nothing was run" "$( [ -f "$C/systemctl.calls" ] && echo called || echo quiet )" quiet

printf 'nightly-suite: %s checks, %s failed\n' "$checks" "$failed"
[ "$failed" -eq 0 ]
