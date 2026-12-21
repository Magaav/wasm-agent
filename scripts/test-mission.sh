#!/usr/bin/env bash
# Fixture proof for scripts/mission.sh against a scratch repository, a scratch NODE and a stub 'wa'.
#
# The shape every case exists for, measured on avell 18/11: the CLI exits rc=1 while the node keeps
# running that session and writing into the worktree, so liveness from the launcher's pid says
# "finished" and the next launch is a second writer. The stub reproduces exactly that: 'chat' prints the
# session id on stderr and exits with its rc, and the node's own state files - the run lease, the
# session row, the boot claim - are what decide whether a launch is refused.
#
#   bash scripts/test-mission.sh
# ONE OWNER for "run git where this row means, not where the caller redirects git" (27/11): a suite started from a git
# hook exports GIT_DIR/GIT_INDEX_FILE/GIT_WORK_TREE, and a bare `git init`/`git config` then writes into the shared
# repository instead of this row’s fixture. scripts/lib/git-env.sh is the one place that clears them.
. "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/git-env.sh"
git() { wa_git "$@"; }
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd -P)
MISSION=${MISSION_UNDER_TEST:-$ROOT/scripts/mission.sh}
# THIS ROW NEVER READS ITS CALLER'S STDIN. `wa chat --once` treats a stdin that is not a terminal as a queue of
# prompts (docs/SCRIPTED-RUNS.md), so a child that inherited the caller's stdin ATE THE REST OF IT - measured
# 22/11 by scripts/test-discriminates.sh, whose row list arrives on stdin: six tests were listed and three ran,
# the other three consumed as extra prompts by a row's `wa chat --once`. One line, before anything starts a CLI.
exec </dev/null
   # a saved head runs the same fixture
WORK=$(mktemp -d)
HOLD=''
KIDS=''
# WHAT THIS SWEEP MAY KILL (round 7): the processes this fixture started, and nothing else. Round 6 also killed
# the number written in every $MISSIONS/*/run.pid and launch.pid without asking whose it was: a run killed
# mid-flight leaves those files behind, the kernel hands the number out again, and the sweep SIGTERMed whatever
# held it - on this node that can be a 'wa serve' of another session, a process nothing here is allowed to
# touch. A pid is this fixture's when its own cmdline names this run's scratch dir ($WORK: a runner launched
# here always does), or - for a pid this shell registered in KIDS - when the shell that forked it is this one.
pid_sweep() { # the kill list: this fixture's own processes
  local p cmd ppid
  for p in ${KIDS-}; do
    case $p in ''|*[!0-9]*) continue ;; esac
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    ppid=$(sed -n 's/^PPid:[[:space:]]*//p' "/proc/$p/status" 2>/dev/null)
    case $cmd in *"$WORK"*) kill "$p" 2>/dev/null; continue ;; esac
    [ -n "$ppid" ] && [ "$ppid" = "$$" ] && kill "$p" 2>/dev/null
  done
  for p in $(cat "$MISSIONS"/*/run.pid "$MISSIONS"/*/launch.pid 2>/dev/null); do
    case $p in ''|*[!0-9]*) continue ;; esac
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null) || continue
    case $cmd in *"$WORK"*) kill "$p" 2>/dev/null ;; esac
  done
  return 0
}
cleanup() {
  if [ -n "${KEEP-}" ]; then printf 'kept %s\n' "$WORK"; return; fi
  exec 9>&- 2>/dev/null || true
  [ -n "$HOLD" ] && kill "$HOLD" 2>/dev/null
  # Everything this fixture started, and every runner it launched. A child that outlives the script keeps
  # the CALLER's stdout open, so a piped run ('bash scripts/test-mission.sh | tail -3') never sees EOF
  # even though the fixture has already printed its verdict. Measured 18/11 on this node: a mutated run
  # failed after the presence case, left its 'sleep 600' holding the pipe, and two harness shells sat on
  # that line for ten minutes; one of them then ran its own restore step over uncommitted work in this
  # tree. A fixture that fails must exit, not wedge the caller.
  pid_sweep
  chmod -R u+w "$WORK" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
checks=0
ok() { checks=$((checks + 1)); }
fail() { printf 'mission fixture FAILED: %s\n' "$*" >&2; exit 1; }
has() { case $1 in *"$2"*) ok ;; *) fail "$3: '$2' not in: $(printf '%s' "$1" | head -3)" ;; esac; }
lacks() { case $1 in *"$2"*) fail "$3: '$2' should not be in: $1" ;; *) ok ;; esac; }
field() { printf '%s\n' "$1" | sed -n "s/^$2 *//p" | head -1; }

export REPO=$WORK/repo MISSION_ROOT=$WORK
MISSIONS=$WORK/missions TARGET=$WORK/target NODEHOME=$WORK/node
mkdir -p "$REPO" "$WORK/bin" "$MISSIONS" "$NODEHOME/resources" "$WORK/toolchain"
git -C "$REPO" init -q -b main
git -C "$REPO" config user.email fixture@example.invalid
git -C "$REPO" config user.name fixture
printf 'base\n' > "$REPO/README.md"
git -C "$REPO" add README.md && git -C "$REPO" commit -qm 'base commit'

# --- the node: a claim store (session:<id> -> boot) and two boots, one held and one free. The held
#     boot is a real exclusive lock on its lease file, taken by a sqlite3 connection kept open on a
#     fifo - the same lock rust/wa-capabilities takes for a live boot, which is why a probe can tell.
export STUB_STATE=$WORK/node
sqlite3 "$NODEHOME/resources/claims.sqlite" \
  "create table claims(key text primary key, boot text);" || fail 'cannot build the claim store'
sqlite3 "$NODEHOME/resources/boot-held.lease.sqlite" "create table owner(x)" || fail 'cannot build a lease'
sqlite3 "$NODEHOME/resources/boot-free.lease.sqlite" "create table owner(x)" || fail 'cannot build a lease'
mkfifo "$WORK/lease.fifo"
sqlite3 "$NODEHOME/resources/boot-held.lease.sqlite" < "$WORK/lease.fifo" >/dev/null 2>&1 &
HOLD=$!
exec 9> "$WORK/lease.fifo"
printf 'BEGIN EXCLUSIVE;\n' >&9
: > "$STUB_STATE/sessions.tsv"
# The node's own presence table, built with the rest of the node. Before round 5 it was created only where the
# first presence row was planted - well past the first launch - so every early case read a node whose memory.db
# did not exist, and round 5 turns that into an 'unknown' refusal instead of a launch permission.
sqlite3 "$NODEHOME/memory.db" \
  "create table if not exists session_presence(session_id text primary key, pid integer, boot text, role text, started_at real, heartbeat_at real)" \
  || fail 'cannot build the node presence table'

now() { date +%s; }
node_session() { # <id> <state> <age-seconds-or-dash> <title>
  grep -v "^$1	" "$STUB_STATE/sessions.tsv" > "$STUB_STATE/sessions.tmp" 2>/dev/null
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$STUB_STATE/sessions.tmp"
  mv "$STUB_STATE/sessions.tmp" "$STUB_STATE/sessions.tsv"
}

# --- the stub 'wa'. 'chat' is the CLI that exits and does NOT settle the node's run.
cat > "$WORK/bin/wa" <<'STUB'
#!/usr/bin/env bash
D=$STUB_STATE
case ${1-} in
  sessions)
    # round 3, item 1: a node that cannot be asked. Its output is empty, not a list.
    [ "${STUB_SESSIONS_FAIL-}" = yes ] && exit 1
    printf '[lua] memory: sessions served natively: component_missing\n'
    while IFS=$'\t' read -r id state age title; do
      [ -n "$id" ] || continue
      printf '%s  %-10s messages=%-3d %-12s %s\n' "$id" master 3 "$state" "$title"
      [ "$state" = unfinished ] && [ "$age" != - ] && printf '      stopped after a tool result with no next step, %ss ago\n' "$age"
    done < "$D/sessions.tsv"
    ;;
  steer)
    if [ -f "$D/steer.$2" ]; then cat "$D/steer.$2"; else printf '{"note":"x","receipts":[],"target":{}}\n'; fi
    ;;
  chat)
    # one fresh session: the id is said on STDERR (lua/core/chat.lua), stdout is the run's own output.
    # The title is the node's own rule, roughly (first line, furniture stripped, 60 chars): the marker
    # this fixture matches on carries none of that furniture.
    # A DEPLOY WAITING ON THE NODE (22/11, review MUST 3): the node's own refusal, word for word - exit 2 and
    # the sentence on stdout - for as many turns as STUB_DEPLOY_REFUSALS says. The runner must wait and ask
    # again instead of recording rc=2 as a failed turn.
    n=$(cat "$D/chat.count" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$D/chat.count"
    # ...a COUNTDOWN file, so a case can put a fresh number down without knowing how many turns ran before it.
    left=$(cat "$D/deploy.left" 2>/dev/null || echo 0)
    case ${left:-0} in ''|*[!0-9]*) left=0 ;; esac
    if [ "$left" -gt 0 ] || [ "${STUB_DEPLOY_FOREVER:-}" = yes ]; then
      [ "$left" -gt 0 ] && echo $((left - 1)) > "$D/deploy.left"
      printf 'deploy_waiting: waiting for the install of 8082b42e1111 (deploy request 1795341684727384607-2971842-00000000000000000000, asked 2s ago). This node starts no new turn while a build is waiting for it or being installed - a turn in flight is exactly what keeps the node from going idle - and this turn did not start. Nothing was lost: this is a wait, not a failure. To stop waiting, withdraw the request: wa-sentinel request withdraw 1795341684727384607-2971842-00000000000000000000\n'
      exit 2
    fi
    id=$STUB_ID
    title=$(printf '%s' "${3-}" | head -1 | tr -d '#*_>|' | sed 's/  */ /g' | cut -c1-60)
    printf 'wa: session %s %s\n' "$id" "$STUB_RESULT" >&2
    printf 'transcript of %s\n' "$id"
    if [ "$STUB_NODE_KEEPS_RUN" = yes ]; then
      # THE FAILURE: the node keeps the session unfinished and its run in flight after the CLI exits
      printf '%s\tunfinished\t0\t%s\n' "$id" "$title" >> "$D/sessions.tsv"
      printf '{"note":"x","receipts":[],"target":{"boot":"boot-held","owner":"master","run_id":"run-of-%s","session_id":"%s","state":"active","updated_at":%s}}\n' \
        "$id" "$id" "$(date +%s)" > "$D/steer.$id"
      sqlite3 "$D/resources/claims.sqlite" \
        "insert into claims(key,boot) values('session:$id','boot-held') on conflict(key) do update set boot=excluded.boot"
    else
      printf '%s\tanswered\t-\t%s\n' "$id" "$title" >> "$D/sessions.tsv"
      printf '{"note":"x","receipts":[],"target":{"boot":"boot-free","owner":"master","run_id":"run-of-%s","session_id":"%s","state":"settled","updated_at":%s}}\n' \
        "$id" "$id" "$(date +%s)" > "$D/steer.$id"
    fi
    exit "$STUB_RC"
    ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/wa"
printf '# demo brief\n\nBuild the demo thing. Report what you verified.\n' > "$WORK/brief.md"

run() { # <args...> with the fixture's environment
  # MISSION_START_WAIT_SECONDS is mission.sh's wait-for-run.pid cap (600 s by default), shortened by WAIT_SECONDS
  # for the round-6 cap case only: a shorter wait can only refuse sooner, never permit.
  MISSION_REPO=$REPO MISSIONS_DIR=$MISSIONS MISSIONS_TARGET_ROOT=$TARGET MISSIONS_TOOLCHAIN=$WORK/toolchain \
    WA_BIN=$WORK/bin/wa MISSION_NODE_HOME=$NODEHOME MISSION_START_WAIT_SECONDS=${WAIT_SECONDS-} \
    bash "$MISSION" "$@" 2>&1
}
status_of() { run status "$1"; }
run_node() { # <node home> <args...> - the same script, against a node home of the case's choosing
  local nh=$1; shift
  MISSION_REPO=$REPO MISSIONS_DIR=$MISSIONS MISSIONS_TARGET_ROOT=$TARGET MISSIONS_TOOLCHAIN=$WORK/toolchain \
    WA_BIN=$WORK/bin/wa MISSION_NODE_HOME=$nh bash "$MISSION" "$@" 2>&1
}
# The same read from a node whose lease store does not exist: "cannot tell" must not become "released".
# Round 5: that node still carries a readable memory.db, or the presence read (which now refuses when it cannot
# tell) would answer for the lease store too, and this would stop being a test of one read.
NOCLAIMS=$WORK/node-noclaims; mkdir -p "$NOCLAIMS"
cp "$NODEHOME/memory.db" "$NOCLAIMS/memory.db"
run_nonode() { MISSION_REPO=$REPO MISSIONS_DIR=$MISSIONS MISSIONS_TARGET_ROOT=$TARGET MISSIONS_TOOLCHAIN=$WORK/toolchain \
  WA_BIN=$WORK/bin/wa MISSION_NODE_HOME=$NOCLAIMS bash "$MISSION" "$@" 2>&1; }
export STUB_ID=11111111-2222-3333-4444-555555555555
export STUB_RC=0 STUB_RESULT=ok STUB_NODE_KEEPS_RUN=no
# The launch is over when every take in lease.log has its cli-exit. Waiting on the done marker alone
# raced the previous launch's marker, which is a real thing a reader hits too.
wait_done() { # <mission>
  local i=0 takes exits L
  L=$MISSIONS/$1/lease.log
  while [ "$i" -lt 300 ]; do
    if [ -f "$L" ]; then
      takes=$(grep -c '^take ' "$L" 2>/dev/null)
      exits=$(grep -c '^cli-exit ' "$L" 2>/dev/null)
      [ "$takes" -gt 0 ] && [ "$takes" -eq "$exits" ] && return 0
    fi
    sleep 0.1; i=$((i + 1))
  done
  return 1
}

# ================================================================ stage
# Keep the real sweep in an isolated home. Staging registers a nested live tree;
# cleaning it makes the cache eligible, not the mission's evidence or another owner.
(
  export WASM_AGENT_HOME="$WORK/build-home" WA_BUILD_SWEEP=1
  unset WA_BUILD_THIS_TREE
  TARGET=''
  run stage owned main "$WORK/brief.md" || exit 1
  wt="$MISSIONS/owned/wt"
  resolver="$ROOT/scripts/lib/build-target.sh"
  island=$(bash "$resolver" target "$wt") || exit 1
  [[ $island == "$WASM_AGENT_HOME"/.wasm-agent/build/target/wt-* ]] || exit 1
  grep -Fxq "TARGET='$island'" "$MISSIONS/owned/env" || exit 1
  mkdir -p "$wt/rust/wa-host-support"; touch "$wt/rust/wa-host-support/Cargo.toml" "$island/cached"
  bash "$resolver" sweep || exit 1
  [ -f "$island/cached" ] || exit 1
  rm "$wt/rust/wa-host-support/Cargo.toml"
  run clean owned || exit 1
  bash "$resolver" sweep || exit 1
  [ ! -e "$island" ] && [ -f "$MISSIONS/owned/prompt.md" ]
) && ok || fail 'onebuild must keep a live mission and retire its build output after clean'
out=$(run stage demo main "$WORK/brief.md"); rc=$?
[ "$rc" = 0 ] || fail "stage exited $rc: $out"
has "$out" 'staged demo' 'stage names the mission'
has "$(cat "$MISSIONS/demo/env")" "TARGET='$TARGET/m-demo'" 'an explicit target root stays caller-owned'
MARKER="mission demo in $MISSIONS/demo/wt"
[ "$(head -1 "$MISSIONS/demo/prompt.md")" = "$MARKER" ] && ok \
  || fail "prompt.md must start with the marker the node shows as the session title, got: $(head -1 "$MISSIONS/demo/prompt.md")"
has "$(cat "$MISSIONS/demo/prompt.md")" '## Where you are' 'the prompt still says where the session is'
has "$(cat "$MISSIONS/demo/prompt.md")" "$MISSIONS/demo/wt" 'the prompt still names the worktree'
has "$(cat "$MISSIONS/demo/prompt.md")" 'do not use session_worktree' 'the prompt forbids a session worktree'
# THE REPORT LIVES IN THE MISSION DIR, AND THE BASE IS RUN IN A DETACHED WORKTREE (mission
# brief-says-where-the-report-lives, found 02/12 21:27Z): the prompt said "run it on the base (git stash)" and
# "Write REPORT.md in the worktree root", so every worker measured its base on the stash stack every worktree of
# the checkout shares, and every worker wrote the handover into the tree a landing merges. Both lines were false.
prompt=$(cat "$MISSIONS/demo/prompt.md")
lacks "$prompt" 'git stash' 'the prompt never tells a worker to stash: the stash stack is shared by every worktree'
has "$prompt" 'DETACHED WORKTREE' 'the base is run in a detached worktree'
has "$prompt" 'git worktree add --detach' 'with the command that makes one'
has "$prompt" 'git worktree remove' 'and the one that removes it after'
has "$prompt" "$MISSIONS/demo/REPORT.md" 'the report is named by its absolute path in the MISSION DIR'
lacks "$prompt" 'Write REPORT.md in the worktree root' 'and not in the worktree root any more'
has "$prompt" 'never committed' 'the report is never committed'
has "$(cat "$MISSIONS/demo/run.sh")" 'run.lock' 'the runner takes the lock before the node is asked for a session'
has "$(cat "$MISSIONS/demo/run.sh")" 'lease.log' 'the runner records the take/bind/cli-exit in lease.log'
has "$(cat "$MISSIONS/demo/run.sh")" 'chat --once' 'the runner is one fresh session'
lacks "$(cat "$MISSIONS/demo/run.sh")" --resume 'the runner never resumes'
code_of() { grep -v '^[[:space:]]*#' "$1"; }   # a comment may name the pattern; the code must not use it
lacks "$(code_of "$MISSIONS/demo/run.sh")$(code_of "$MISSION")" 'pkill -f' 'nothing kills by pattern'
lacks "$(code_of "$MISSION")$(code_of "$MISSIONS/demo/run.sh")" 'pgrep -f' 'nothing finds a process by pattern'
out=$(run stage demo main "$WORK/brief.md") && fail 'stage twice must refuse (one branch per mission)' || ok
has "$out" 'already staged' 'the second stage refuses: one worktree, one branch per mission'

# ================================================================ a clean launch the node settles
out=$(run start demo); has "$out" 'started demo' 'start reports the launch'
wait_done demo || fail 'no done marker after the launch (the marker with the rc is the point)'
has "$(cat "$MISSIONS/demo/done")" 'rc=0' 'done carries the rc'
has "$(cat "$MISSIONS/demo/err.log")" '11111111-2222-3333-4444-555555555555' 'the session id is read where the CLI says it: stderr'
has "$(cat "$MISSIONS/demo/lease.log")" 'take ' 'lease.log records the take'
has "$(cat "$MISSIONS/demo/lease.log")" 'bind ' 'lease.log records the moment the node named the session'
has "$(cat "$MISSIONS/demo/lease.log")" 'cli-exit' 'lease.log records the CLI exit as a CLI exit'
has "$(grep 'cli-exit' "$MISSIONS/demo/lease.log")" 'rc=0' 'the CLI exit line carries the rc'
s=$(status_of demo)
case "$(field "$s" run)" in released*) ok ;; *) fail "status run after a settled launch: '$(field "$s" run)'" ;; esac
has "$s" '11111111-2222-3333-4444-555555555555' 'status names the session from the lock, not from run.pid'
[ -f "$MISSIONS/demo/run.lock" ] && fail 'status must release a lock the node says is settled' || ok
has "$(cat "$MISSIONS/demo/lease.log")" 'release ' 'the release is a line in lease.log, with its reason'

# ================================================================ a launch whose first turn is refused for a waiting deploy
# Review MUST 3 (22/11): while a deploy waits for or installs on this node, `wa chat --once` refuses a NEW turn by
# name and exits 2 (docs/SCRIPTED-RUNS.md). The runner used to write rc=2 into `done`, so the factory read a
# mission that never ran as one whose turn failed - and the worker-gate above it spent a round on the wait.
export STUB_ID=33333333-4444-5555-6666-777777777777 STUB_RC=0 STUB_RESULT=ok STUB_NODE_KEEPS_RUN=no
export WA_DEPLOY_WAIT_STEP=1 WA_DEPLOY_WAIT_LIMIT=60
echo 2 > "$STUB_STATE/deploy.left"
rm -f "$MISSIONS/demo/done"
: > "$MISSIONS/demo/lease.log"
out=$(run start demo); has "$out" 'started demo' 'a launch whose turn is refused still launches'
wait_done demo || fail 'the refused launch wrote no done marker'
has "$(cat "$MISSIONS/demo/done")" 'rc=0' 'the turn that finally ran is the rc: the refusal was waited out'
has "$(cat "$MISSIONS/demo/out.log")" 'deploy-wait' 'the wait is written in the mission log'
has "$(cat "$MISSIONS/demo/lease.log")" 'deploy-wait' 'and in lease.log, where an operator looks for a launch'
[ "$(cat "$STUB_STATE/deploy.left")" = 0 ] || fail "both refusals were consumed, not $(cat "$STUB_STATE/deploy.left")"; ok
has "$(cat "$MISSIONS/demo/lease.log")" 'bind ' 'and the session the turn finally ran in is still bound'

# ---- ...and a wait that never ends is recorded as itself: rc=2 in done, the line in the log, nothing claimed
export STUB_DEPLOY_FOREVER=yes
rm -f "$MISSIONS/demo/done"
echo 0 > "$STUB_STATE/deploy.left"
export WA_DEPLOY_WAIT_LIMIT=2
out=$(run start demo); has "$out" 'started demo' 'a launch the node will keep refusing still launches'
wait_done demo || fail 'the never-ending refusal wrote no done marker'
has "$(cat "$MISSIONS/demo/done")" 'rc=2' 'a wait that never ended is rc=2, not a failed turn'
has "$(cat "$MISSIONS/demo/out.log")" 'gave up after' 'and the log says the wait ended and nothing ran'
unset STUB_DEPLOY_FOREVER WA_DEPLOY_WAIT_LIMIT WA_DEPLOY_WAIT_STEP

# ================================================================ THE CASE: the CLI exits, the node keeps writing
export STUB_ID=22222222-3333-4444-5555-666666666666 STUB_RC=1 STUB_RESULT=failed STUB_NODE_KEEPS_RUN=yes
out=$(run start demo); has "$out" 'started demo' 'a launch the node will keep is still launched'
wait_done demo || fail 'the failing launch wrote no done marker'
has "$(cat "$MISSIONS/demo/done")" 'rc=1' 'the done marker keeps the CLI rc=1'
s=$(status_of demo)
case "$(field "$s" run)" in active*) ok ;; *) fail "status must report the node's run as active, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" '22222222-3333-4444-5555-666666666666' 'the active run is named by its session'
has "$(field "$s" run)" 'held boot' 'the verdict rests on the node boot lease, not on a pid'
[ -f "$MISSIONS/demo/run.lock" ] && ok || fail 'the lock must stay: the node is still writing for this mission'
has "$(field "$s" launcher)" 'not liveness' 'status shows the CLI pid and says it is not liveness'
out=$(run start demo) && fail 'a second start must refuse while the node still runs that session' || ok
has "$out" 'refusing' 'the refusal says it refuses'
has "$out" '22222222-3333-4444-5555-666666666666' 'the refusal NAMES the session id'
has "$out" 'second writer' 'the refusal says what a second launch would be'
out=$(run start demo --force) && fail 'start must not take --force at all' || ok
has "$out" 'no --force' 'start says in as many words that it has no --force'
has "$out" 'cleared by hand' 'and that a stuck mission is cleared by hand, not forced past'
out=$(run verify demo true) && fail 'verify must refuse while the node runs that session' || ok
has "$out" 'in flight' 'verify refuses with the reason'
out=$(run clean demo --force) && fail 'clean must refuse while the node runs that session' || ok
has "$out" 'in flight' 'clean refuses: nothing here kills a process'
[ -d "$MISSIONS/demo/wt" ] && ok || fail 'clean --force removed the worktree of a live run'

# ================================================================ the node settles: the observer releases
node_session 22222222-3333-4444-5555-666666666666 answered - "mission demo in $MISSIONS/demo/wt"
printf '{"note":"x","receipts":[],"target":{"boot":"boot-held","owner":"master","run_id":"run-of-22222222","session_id":"22222222-3333-4444-5555-666666666666","state":"settled","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.22222222-3333-4444-5555-666666666666"
s=$(status_of demo)
case "$(field "$s" run)" in released*) ok ;; *) fail "status after the node settled: '$(field "$s" run)'" ;; esac
[ -f "$MISSIONS/demo/run.lock" ] && fail 'the lock must be released once the node says the run settled' || ok
has "$(cat "$MISSIONS/demo/lease.log")" 'by=status' 'lease.log says which observer released it'
export STUB_ID=33333333-4444-5555-6666-777777777777 STUB_RC=0 STUB_RESULT=ok STUB_NODE_KEEPS_RUN=no
out=$(run start demo); has "$out" 'started demo' 'once the node has settled it, a launch is allowed again'
wait_done demo || fail 'the third launch wrote no done marker'
has "$out" 'previous launch finished' 'start says the previous launch finished, and that this is a new session'

# ================================================================ the writer nobody recorded
# Measured on this node 18/11, mission-fabric: the session the mission dir recorded was 'failed', and a
# second session named by no run.lock - 6cdf7ddf, pid 1758185 - had the mission dir itself as its cwd with
# a heartbeat 0s old. A 'start' that asks only about its recorded session launches a second writer there,
# so the node's own presence table (session_presence: session_id, pid, heartbeat_at) is read as well and
# the process's cwd is what ties it to this mission.
presence() { # <session> <pid> <heartbeat-age-seconds>
  sqlite3 "$NODEHOME/memory.db" \
    "insert into session_presence(session_id,pid,boot,role,started_at,heartbeat_at) values('$1',$2,'boot-free','master',strftime('%s','now'),strftime('%s','now')-$3) on conflict(session_id) do update set pid=$2, heartbeat_at=strftime('%s','now')-$3" \
    || fail 'cannot write a presence row'
}
( cd "$MISSIONS/demo" && exec sleep 600 ) </dev/null >/dev/null 2>&1 &   # a process working IN the mission dir, as the CLI does
OTHER=$!
KIDS="$KIDS $OTHER"
sleep 0.2
presence aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee "$OTHER" 5
s=$(status_of demo)
case "$(field "$s" run)" in active*) ok ;; *) fail "a live process with the mission dir as its cwd must read active, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' 'the verdict names the session the node records for that pid'
has "$(field "$s" run)" "$MISSIONS/demo" 'the verdict says which directory that process works in'
has "$s" 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' 'status prints the writer, distinct from the session this mission records'
out=$(run start demo) && fail 'start must refuse while another session works in this mission directory' || ok
has "$out" 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' 'that refusal NAMES the session the mission never recorded'
has "$out" 'second writer' 'and says what a launch now would be'
out=$(run start demo --force) && fail 'start takes no flag, not even with a writer in the directory' || ok
has "$out" 'no --force' 'and it says so instead of reading a flag that no longer exists'

# Round 4: the heartbeat age is not asked any more. A presence row whose pid still has the mission dir as
# its cwd is a process working here NOW - it refuses whether it beat a second ago or an hour ago, and so
# does a row whose boot lease is held. No age, no lease, no flag.
presence aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee "$OTHER" 4000
s=$(status_of demo)
case "$(field "$s" run)" in active*) ok ;; *) fail "a quiet process in the mission dir must still read active, got: '$(field "$s" run)'" ;; esac
# the age is the node's own arithmetic (now - heartbeat_at, both seconds), so a row written and read across a
# second boundary answers 4000 or 4001: the fixture asks that the age is REPORTED, not that a clock agrees
case "$(field "$s" run)" in
  *"4000s ago"*|*"4001s ago"*) ok ;;
  *) fail "the heartbeat age is reported, not obeyed: '$(field "$s" run)'" ;;
esac
# the same row, but the node still HOLDS its boot lease: the writer is named for the live pid either way
sqlite3 "$NODEHOME/resources/claims.sqlite" \
  "insert into claims(key,boot) values('session:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee','boot-held') on conflict(key) do update set boot=excluded.boot" \
  || fail 'cannot give the quiet presence row a held boot'
out=$(run start demo) && fail 'a writer whose boot lease is held must refuse too' || ok
has "$out" 'clear it by hand' 'and gives the command that clears it by hand'
has "$out" 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' 'naming the session it refuses for'
sqlite3 "$NODEHOME/resources/claims.sqlite" "delete from claims where key='session:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'" \
  || fail 'cannot free the quiet presence row'


# the process is gone: a row with a dead pid is not a writer, and a launch is allowed again
kill "$OTHER" 2>/dev/null; wait "$OTHER" 2>/dev/null
# A pid the kernel cannot hand out again: this row is about a process that is GONE, and a real pid the fixture
# later re-uses would make the row mean something else (round 5 reads /proc/<pid> to tell the two cases apart).
DEADPID=2147483647
presence aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee "$DEADPID" 5
s=$(status_of demo)
case "$(field "$s" run)" in released*) ok ;; *) fail "a presence row whose pid is gone must not refuse a launch, got: '$(field "$s" run)'" ;; esac
out=$(run start demo); has "$out" 'started demo' 'with the stray process gone, a launch is allowed'
wait_done demo || fail 'the launch after the stray process wrote no done marker'

# ================================================================ a run row left behind: stale, and a refusal
# Round 4: a leftover is NOT a launch permission. The node lists the run in flight and its boot lease can
# be taken, so the owner has exited - and that is a state an operator clears with a command, not a flag.
export STUB_ID=44444444-5555-6666-7777-888888888888 STUB_RC=0 STUB_RESULT=ok STUB_NODE_KEEPS_RUN=no
run start demo >/dev/null; wait_done demo || fail 'the fourth launch wrote no done marker'
node_session 44444444-5555-6666-7777-888888888888 unfinished 0 "mission demo in $MISSIONS/demo/wt"
printf '{"note":"x","receipts":[],"target":{"boot":"boot-free","owner":"master","run_id":"run-of-44444444","session_id":"44444444-5555-6666-7777-888888888888","state":"active","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.44444444-5555-6666-7777-888888888888"
sqlite3 "$NODEHOME/resources/claims.sqlite" "insert into claims(key,boot) values('session:44444444-5555-6666-7777-888888888888','boot-free') on conflict(key) do update set boot=excluded.boot"
s=$(status_of demo)
case "$(field "$s" run)" in stale*) ok ;; *) fail "a run row whose process is gone must read stale, got: '$(field "$s" run)'" ;; esac
out=$(run start demo) && fail 'a stale run row must refuse' || ok
has "$out" 'refusing [stale]' 'the leftover refusal names its state'
has "$out" 'leftover' 'and says the row is a leftover, not a launch permission'
has "$out" 'clear it by hand' 'and gives the command that clears it by hand'
has "$out" 'steering_runs' 'the exact row an operator settles, named'
has "$out" '44444444-5555-6666-7777-888888888888' 'naming the session'
# the operator does exactly that, and the launch is allowed again
printf '{"note":"x","receipts":[],"target":{"boot":"boot-free","owner":"master","run_id":"run-of-44444444","session_id":"44444444-5555-6666-7777-888888888888","state":"settled","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.44444444-5555-6666-7777-888888888888"
out=$(run start demo); has "$out" 'started demo' 'once the leftover row is settled by hand, the launch is allowed'

# ================================================================ status/verify/report/clean on a quiet mission
wait_done demo || fail 'the launch after the leftover wrote no done marker'
s=$(status_of demo)
[ "$(field "$s" commits)" = 0 ] && ok || fail "status counted $(field "$s" commits) commits, there are none"
[ "$(field "$s" dirty)" = 0 ] && ok || fail 'status called a clean worktree dirty'
printf 'work\n' > "$MISSIONS/demo/wt/thing.txt"
git -C "$MISSIONS/demo/wt" add thing.txt && git -C "$MISSIONS/demo/wt" commit -qm 'demo commit'
[ "$(field "$(status_of demo)" commits)" = 1 ] && ok || fail 'status missed one commit'
printf 'unsaved\n' > "$MISSIONS/demo/wt/draft.txt"
[ "$(field "$(status_of demo)" dirty)" = 1 ] && ok || fail 'status missed one uncommitted path'
rm -f "$MISSIONS/demo/wt/draft.txt"
out=$(run verify demo pwd); rc=$?
[ "$rc" = 0 ] && ok || fail "verify pwd exited $rc"
has "$out" "$MISSIONS/demo/wt" 'verify runs in the mission worktree'
run verify demo false >/dev/null; rc=$?
[ "$rc" = 1 ] && ok || fail "verify false exited $rc, not 1"
has "$(cat "$MISSIONS/demo/verify.log")" 'rc=1' 'verify records the failing rc'
out=$(run report demo)
has "$out" '-- lease' 'report has a lease section'
has "$out" 'cli-exit' 'report quotes the CLI exit from lease.log'
has "$out" 'no REPORT.md' 'report says the handover file is missing'
# THE HANDOVER IS READ FROM THE MISSION DIR FIRST, and the worktree copy is only the old location.
printf '# demo, the handover
' > "$MISSIONS/demo/REPORT.md"
has "$(status_of demo)" "$MISSIONS/demo/REPORT.md" 'status reads the report in the mission dir'
printf 'a stale copy in the tree
' > "$MISSIONS/demo/wt/REPORT.md"
has "$(status_of demo)" "$MISSIONS/demo/REPORT.md" 'and the mission-dir report wins over a copy in the worktree'
has "$(run report demo)" "$MISSIONS/demo/REPORT.md" 'report shows the mission-dir handover'
rm -f "$MISSIONS/demo/REPORT.md"
has "$(status_of demo)" "$MISSIONS/demo/wt/REPORT.md" 'the worktree copy is still the fallback for a mission staged before the rule'
has "$(status_of demo)" 'the old location' 'and the line says that is what it is'
rm -f "$MISSIONS/demo/wt/REPORT.md"
mkdir -p "$MISSIONS/demo/wt/docs/missions/reports"
printf '# demo, round 4
' > "$MISSIONS/demo/wt/docs/missions/reports/demo.md"
has "$(status_of demo)" 'docs/missions/reports/demo.md' 'status reads a round report kept under docs/missions/reports/<name>.md'
rm -rf "$MISSIONS/demo/wt/docs"
printf 'dirty\n' >> "$MISSIONS/demo/wt/thing.txt"
out=$(run clean demo) && fail 'clean on a dirty worktree must refuse' || ok
has "$out" 'uncommitted' 'the refusal names the uncommitted paths'
out=$(run clean demo --force) && ok || fail "clean --force failed: $out"
[ -d "$MISSIONS/demo/wt" ] && fail 'clean left the worktree' || ok
git -C "$REPO" show-ref --verify -q refs/heads/change/demo && ok || fail 'clean deleted the branch'
[ -f "$MISSIONS/demo/lease.log" ] && ok || fail 'clean deleted the lease log'
[ -f "$MISSIONS/demo/done" ] && ok || fail 'clean deleted the done marker'
out=$(run clean demo) && ok || fail "the second clean should be a no-op: $out"
# round 7: clean HOLDS start.flock while it removes the worktree, and a lock is the kernel's, not the file's -
# deleting the file it holds would hand the next start a different inode. The file stays; the lock is gone.
[ -f "$MISSIONS/demo/start.flock" ] && ok || fail 'clean deleted the start lock file it held'
has "$out" 'already clean' 'the second clean says there is nothing to remove'

# ================================================================ a mission staged before this script
#     (no env file, no lock): the id is in out.log, and the node is asked about it.
legacy=$MISSIONS/legacy; mkdir -p "$legacy"
git -C "$REPO" worktree add -q -b change/legacy "$legacy/wt" main
printf '! run_failed: legacy_provider - a failure in a mission staged by the old launcher\n' > "$legacy/out.log"
printf 'wa: session 55555555-6666-7777-8888-999999999999 ok\n' >> "$legacy/out.log"
node_session 55555555-6666-7777-8888-999999999999 answered - "mission legacy in $legacy/wt"
printf '{"note":"x","receipts":[],"target":{"boot":"boot-free","owner":"master","run_id":"run-of-legacy","session_id":"55555555-6666-7777-8888-999999999999","state":"settled","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.55555555-6666-7777-8888-999999999999"
s=$(status_of legacy)
[ "$(field "$s" worktree)" = "$legacy/wt" ] && ok || fail "legacy worktree: '$(field "$s" worktree)'"
[ "$(field "$s" session)" = "55555555-6666-7777-8888-999999999999" ] && ok || fail "legacy session: '$(field "$s" session)'"
[ "$(field "$s" failures)" = 1 ] && ok || fail "legacy failures: '$(field "$s" failures)'"
case "$(field "$s" run)" in released*) ok ;; *) fail "legacy run: '$(field "$s" run)'" ;; esac
has "$(run status)" 'name       legacy' 'status with no name lists a mission that has only a worktree'

# ================================================================ the marker match: no lock, no log line, and
#     the only thing tying the session to the mission is the title the node shows.
orphan=$MISSIONS/orphan; mkdir -p "$orphan"
git -C "$REPO" worktree add -q -b change/orphan "$orphan/wt" main
printf '%s\n' "mission orphan in $orphan/wt" > "$orphan/prompt.md"
node_session 66666666-7777-8888-9999-aaaaaaaaaaaa unfinished 0 "mission orphan in $orphan/wt"
printf '{"note":"x","receipts":[],"target":{"boot":"boot-held","owner":"master","run_id":"run-of-orphan","session_id":"66666666-7777-8888-9999-aaaaaaaaaaaa","state":"active","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.66666666-7777-8888-9999-aaaaaaaaaaaa"
sqlite3 "$NODEHOME/resources/claims.sqlite" "insert into claims(key,boot) values('session:66666666-7777-8888-9999-aaaaaaaaaaaa','boot-held') on conflict(key) do update set boot=excluded.boot"
s=$(status_of orphan)
[ "$(field "$s" session)" = "66666666-7777-8888-9999-aaaaaaaaaaaa" ] && ok \
  || fail "the marker must find the session by the node's title, got: '$(field "$s" session)'"
case "$(field "$s" run)" in active*) ok ;; *) fail "the matched session's run: '$(field "$s" run)'" ;; esac

# ================================================================ a node whose lease store cannot be read:
#     "active" with an old updated_at must be a REFUSAL, never a release. Measured 18/11 by the other
#     session on this mission: a live run 25 minutes in reported state=active with updated_at 1533 s old,
#     because that field is the run's start, not its last context boundary.
quiet=$MISSIONS/quiet; mkdir -p "$quiet"
git -C "$REPO" worktree add -q -b change/quiet "$quiet/wt" main
printf '%s\n' "MISSION='quiet'" "SESSION='77777777-8888-9999-aaaa-bbbbbbbbbbbb'" "WORKTREE='$quiet/wt'" \
  "NODE='$(hostname -s)'" "LAUNCHER='0'" "LOCKED='2026-11-18T00:00:00Z'" > "$quiet/run.lock"
node_session 77777777-8888-9999-aaaa-bbbbbbbbbbbb unfinished 1533 "mission quiet in $quiet/wt"
printf '{"note":"x","receipts":[],"target":{"boot":"boot-unprobeable","owner":"master","run_id":"run-of-quiet","session_id":"77777777-8888-9999-aaaa-bbbbbbbbbbbb","state":"active","updated_at":%s}}\n' "$(( $(now) - 1533 ))" \
  > "$STUB_STATE/steer.77777777-8888-9999-aaaa-bbbbbbbbbbbb"
s=$(run_nonode status quiet)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "active with an unreadable lease store must refuse, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" 'nothing here can show the owner is gone' 'and says why it cannot release it'
case "$(field "$s" boot)" in unknown*) ok ;; *) fail "an unreadable store must say unknown, got: '$(field "$s" boot)'" ;; esac

# ================================================================ an unreachable node: unknown, and nothing else
# Measured in this fixture before round 3: a 'wa sessions' that fails left mission_run at 'unknown' and
# start launched, because the launcher of the previous launch had already exited. Round 4 removes the last
# way past it: unknown refuses whether or not a session was ever recorded, and the manual command it names
# is the one that makes the node answer. There is no --force left to try.
out=$(run stage nodead main "$WORK/brief.md"); [ $? = 0 ] || fail "stage nodead: $out"
export STUB_SESSIONS_FAIL=yes
nodead=$MISSIONS/nodead
printf '%s\n' "MISSION='nodead'" "SESSION='aaaaaaaa-1111-2222-3333-444444444444'" "WORKTREE='$nodead/wt'" \
  "NODE='$(hostname -s)'" "LAUNCHER='0'" "LOCKED='2026-11-18T00:00:00Z'" > "$nodead/run.lock"
s=$(status_of nodead)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "a node that cannot be asked must read unknown, got: '$(field "$s" run)'" ;; esac
out=$(run start nodead) && fail 'start must refuse when the node cannot be asked' || ok
has "$out" 'refusing [unknown]' 'the unknown refusal names its state'
has "$out" 'could not be asked' 'and says the node could not be asked'
has "$out" 'aaaaaaaa-1111-2222-3333-444444444444' 'the unknown refusal NAMES the recorded session'
has "$out" 'wa sessions 100' 'and gives the exact command that makes the node answer'
[ -f "$nodead/done" ] && fail 'a refused start must not have launched anything' || ok
rm -f "$nodead/run.lock"
out=$(run start nodead) && fail 'an unanswerable node refuses even with nothing recorded' || ok
has "$out" 'refusing [unknown]' 'and it is the same unknown'
# round 5, item 4: a clean is refused on the same answer. 'active' was its only refusal, so an unknown verdict
# went straight to 'git worktree remove' - a cleanup of a mission whose node could not even be asked.
out=$(run clean nodead) && fail 'clean must refuse when the node cannot be asked' || ok
has "$out" 'refusing [unknown]' 'the unknown refusal names its state'
has "$out" 'a clean removes the worktree' 'and says what it would have done'
[ -d "$nodead/wt" ] && ok || fail 'a refused clean removed the worktree'
export STUB_SESSIONS_FAIL=no

# ================================================================ round 3, item 2: quiet is not gone
# The 300 s window is a guess about the gap between a run's context boundaries; the boot lease is the
# owner's own statement that it has not exited. Measured on this node: a live run whose last boundary was
# 969 s old read 'stale', and --force launched past it. So a held lease is active at ANY age, and stale
# only when the lease can be TAKEN.
out=$(run stage qheld main "$WORK/brief.md"); [ $? = 0 ] || fail "stage qheld: $out"
qheld=$MISSIONS/qheld
node_session bbbbbbbb-1111-2222-3333-444444444444 unfinished 4000 "mission qheld in $qheld/wt"
sqlite3 "$NODEHOME/resources/claims.sqlite" \
  "insert into claims(key,boot) values('session:bbbbbbbb-1111-2222-3333-444444444444','boot-held') on conflict(key) do update set boot=excluded.boot" \
  || fail 'cannot claim a held boot for the quiet session'
printf '{"note":"x","receipts":[],"target":{"boot":"boot-held","owner":"master","run_id":"run-of-qheld","session_id":"bbbbbbbb-1111-2222-3333-444444444444","state":"active","updated_at":%s}}\n' "$(( $(now) - 4000 ))" \
  > "$STUB_STATE/steer.bbbbbbbb-1111-2222-3333-444444444444"
s=$(status_of qheld)
case "$(field "$s" run)" in active*) ok ;; *) fail "a quiet session whose boot lease is held must read active, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" 'held boot' 'and says which fact decided it: the boot lease is held'
has "$(field "$s" run)" 'bbbbbbbb-1111-2222-3333-444444444444' 'the verdict names the session it matched by title'
out=$(run start qheld) && fail 'a quiet session with a held lease must refuse' || ok
has "$out" 'refusing [active]' 'the refusal names the held lease as active'
has "$out" 'bbbbbbbb-1111-2222-3333-444444444444' 'and names the session'
# the same row, with a lease the probe can take: the owner exited, so the row is a leftover: stale
sqlite3 "$NODEHOME/resources/claims.sqlite" "update claims set boot='boot-free' where key='session:bbbbbbbb-1111-2222-3333-444444444444'"
s=$(status_of qheld)
case "$(field "$s" run)" in stale*) ok ;; *) fail "a quiet session whose lease can be taken must read stale, got: '$(field "$s" run)'" ;; esac
out=$(run start qheld) && fail 'a stale row must refuse' || ok
has "$out" 'refusing [stale]' 'a lease the probe can take is a leftover, and a leftover refuses'
export STUB_ID=eeeeeeee-1111-2222-3333-444444444444 STUB_RC=0 STUB_RESULT=ok STUB_NODE_KEEPS_RUN=no
printf '{"note":"x","receipts":[],"target":{"boot":"boot-free","owner":"master","run_id":"run-of-qheld","session_id":"bbbbbbbb-1111-2222-3333-444444444444","state":"settled","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.bbbbbbbb-1111-2222-3333-444444444444"
out=$(run start qheld) && ok || fail "the launch after the operator settled the row failed: $out"
has "$out" 'started qheld' 'and then the launch happens'
wait_done qheld || fail 'the launch of qheld wrote no done marker'

# ================================================================ round 3, item 3: cannot tell is not released
# The session list's unfinished branch answered 'released' when the boot lease could not be probed (no
# sqlite3, no store, an unreadable one). That is the same 'cannot tell' the run-lease branch already
# refuses, so it is active here too - for a session with an age and for one with none.
noage=$MISSIONS/noage; mkdir -p "$noage"
git -C "$REPO" worktree add -q -b change/noage "$noage/wt" main
printf '%s\n' "mission noage in $noage/wt" > "$noage/prompt.md"
node_session cccccccc-1111-2222-3333-444444444444 unfinished - "mission noage in $noage/wt"
s=$(run_nonode status noage)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "an unfinished session with no age and an unprobeable lease must refuse, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" 'nothing here can show it is settled' 'and says so instead of releasing it'
node_session cccccccc-1111-2222-3333-444444444444 unfinished 4000 "mission noage in $noage/wt"
s=$(run_nonode status noage)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "a quiet unfinished session with an unprobeable lease must refuse, got: '$(field "$s" run)'" ;; esac
case "$(field "$s" boot)" in unknown*) ok ;; *) fail "the boot read must say unknown: '$(field "$s" boot)'" ;; esac

# the same class from the run lease: a state of 'unknown' is the node saying it cannot tell, not a release
printf '{"note":"x","receipts":[],"target":{"boot":"boot-held","owner":"master","run_id":"run-of-quiet","session_id":"77777777-8888-9999-aaaa-bbbbbbbbbbbb","state":"unknown","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.77777777-8888-9999-aaaa-bbbbbbbbbbbb"
sqlite3 "$NODEHOME/resources/claims.sqlite" \
  "insert into claims(key,boot) values('session:77777777-8888-9999-aaaa-bbbbbbbbbbbb','boot-held') on conflict(key) do update set boot=excluded.boot" \
  || fail 'cannot claim a boot for the unknown-state session'
s=$(status_of quiet)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "a run lease that answers 'unknown' must not release a held boot, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" "answered 'unknown'" 'and says the run lease answered nothing usable'

# ================================================================ ONE START AT A TIME: flock -n, one launch
# Round 3 held the check-and-launch window with 'mkdir $M/start.lock' and cleared a dead holder with
# 'rm -rf'. Two starts could then both clear it and both take it. Round 4 uses one kernel lock instead:
# flock -n on $M/start.flock, held until the launch has a run.pid and dropped by the kernel when the holder
# exits. There is no dead lock left behind to clear, and two starts cannot both get past the check.
out=$(run stage race main "$WORK/brief.md"); [ $? = 0 ] || fail "stage race: $out"
race=$MISSIONS/race
# A runner that takes 300 ms to write run.pid: the window an operator's second start opens anyway (bash
# start-up under load), made deterministic so the fixture can prove the exclusion instead of hoping for it.
sed -i '2i sleep 0.3' "$race/run.sh"
bash -n "$race/run.sh" || fail 'the slowed runner does not parse'
export STUB_ID=ffffffff-1111-2222-3333-444444444444 STUB_RC=0 STUB_RESULT=ok STUB_NODE_KEEPS_RUN=no
start_bg() { # <mission> <log>
  ( MISSION_REPO=$REPO MISSIONS_DIR=$MISSIONS MISSIONS_TARGET_ROOT=$TARGET MISSIONS_TOOLCHAIN=$WORK/toolchain \
    WA_BIN=$WORK/bin/wa MISSION_NODE_HOME=$NODEHOME bash "$MISSION" start "$1" >"$2" 2>&1 ) &
}
start_bg race "$WORK/race-1"; r1=$!
sleep 0.1
start_bg race "$WORK/race-2"; r2=$!
wait "$r1" "$r2"
wins=$(grep -l 'started race' "$WORK/race-1" "$WORK/race-2" 2>/dev/null | wc -l)
[ "$wins" = 1 ] && ok || fail "two starts 100 ms apart must make ONE launch, made $wins: $(cat "$WORK/race-1") | $(cat "$WORK/race-2")"
loser=$(grep -L 'started race' "$WORK/race-1" "$WORK/race-2" | head -1)
has "$(cat "$loser")" 'start.flock' 'the start that lost says which lock stopped it'
has "$(cat "$loser")" 'refusing' 'and refuses instead of launching'
has "$(cat "$loser")" 'nothing to clear' 'and says the kernel releases it: no dead lock to clear by hand'
wait_done race || fail 'the winning launch wrote no done marker'

# round 4, item 2: two starts clearing a DEAD lock. A leftover lock FILE - a start killed before it could
# launch - is not a lock any more: the kernel dropped it with the process. Planted, it must neither stop a
# launch nor let two launches through.
: > "$race/start.flock"
start_bg race "$WORK/dead-1"; d1=$!
sleep 0.1
start_bg race "$WORK/dead-2"; d2=$!
wait "$d1" "$d2"
wins=$(grep -l 'started race' "$WORK/dead-1" "$WORK/dead-2" 2>/dev/null | wc -l)
[ "$wins" = 1 ] && ok || fail "a leftover lock FILE must not let two starts launch, made $wins: $(cat "$WORK/dead-1") | $(cat "$WORK/dead-2")"
wait_done race || fail 'the launch beside the leftover lock file wrote no done marker'

# a start already inside its window: a real holder of the lock. The second start refuses, names the file,
# and there is nothing to pass it with.
( exec 9>>"$race/start.flock"; flock -n 9 || exit 9; sleep 30 ) & HOLDER=$!
KIDS="$KIDS $HOLDER"
sleep 0.2
out=$(run start race) && fail 'a start must refuse while another start holds the window' || ok
has "$out" 'start.flock' 'the refusal names the lock file'
has "$out" 'refusing' 'and refuses instead of launching'
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
out=$(run start race) && ok || fail "once the holder exits, the kernel has released it and the launch happens: $out"
wait_done race || fail 'the launch after the holder exited wrote no done marker'

# ================================================================ round 4, item 3(a): a live launcher whose
# new session is not yet named. The runner has taken run.lock (SESSION='' until the node names one) and
# run.pid names the process standing in the window, so nothing but alive_launcher can catch it.
out=$(run stage launch main "$WORK/brief.md"); [ $? = 0 ] || fail "stage launch: $out"
launch=$MISSIONS/launch
printf '%s\n' "MISSION='launch'" "SESSION=''" "WORKTREE='$launch/wt'" "NODE='$(hostname -s)'" \
  "LAUNCHER='0'" "LOCKED='$(date -u +%FT%TZ)'" > "$launch/run.lock"
( cd "$launch" && exec sleep 600 ) </dev/null >/dev/null 2>&1 &    # the launcher, cwd = the mission dir
LPID=$!
KIDS="$KIDS $LPID"
sleep 0.2
printf '%s\n' "$LPID" > "$launch/run.pid"
out=$(run start launch) && fail 'a live launcher that has not named its session must refuse a launch' || ok
has "$out" 'refusing [launcher]' 'the launcher refusal names its state'
has "$out" "$LPID" 'and names the pid standing in the window'
has "$out" "rm $launch/run.pid" 'and gives the exact file an operator removes after checking'
[ -f "$launch/done" ] && fail 'the refused launch must not have started anything' || ok
kill "$LPID" 2>/dev/null; wait "$LPID" 2>/dev/null
rm -f "$launch/run.pid" "$launch/run.lock"
out=$(run start launch); has "$out" 'started launch' 'with the launcher gone and nothing recorded, it launches'
wait_done launch || fail 'the launch after the planted launcher wrote no done marker'

# ================================================================ round 4, item 3(d): a session that is
# STARTING - listed unfinished, no run row yet, no claim row and no lease file. Round 3 read a boot claim it
# could not find as a boot the probe could take, so it said 'stale' and --force launched through it.
out=$(run stage starting main "$WORK/brief.md"); [ $? = 0 ] || fail "stage starting: $out"
starting=$MISSIONS/starting
node_session dddddddd-1111-2222-3333-444444444444 unfinished 0 "mission starting in $starting/wt"
printf '%s\n' "MISSION='starting'" "SESSION='dddddddd-1111-2222-3333-444444444444'" "WORKTREE='$starting/wt'" \
  "NODE='$(hostname -s)'" "LAUNCHER='0'" "LOCKED='$(date -u +%FT%TZ)'" > "$starting/run.lock"
rm -f "$STUB_STATE/steer.dddddddd-1111-2222-3333-444444444444"   # the CLI has not got as far as a run row
s=$(status_of starting)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "a starting session must refuse a launch, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" 'STARTING' 'and says the session is starting: no run row, no claim, no lease file'
out=$(run start starting) && fail 'a session that is starting must refuse a launch' || ok
has "$out" 'refusing [unknown]' 'the refusal names its state'
has "$out" 'wa steer dddddddd-1111-2222-3333-444444444444 --status' 'and gives the exact command to read it again'

# ================================================================ round 4, item 3(c): unknown AND a writer
# the harness started. The node cannot be asked at all, and memory.db still names a live process working in
# the mission dir. It must refuse, and name the writer rather than only the silence.
export STUB_SESSIONS_FAIL=yes
( cd "$starting" && exec sleep 600 ) </dev/null >/dev/null 2>&1 &
HPID=$!
KIDS="$KIDS $HPID"
sleep 0.2
presence eeeeeeee-ffff-0000-1111-222222222222 "$HPID" 0
out=$(run start starting) && fail 'unknown plus a writer in the mission dir must refuse' || ok
has "$out" 'refusing [active]' 'the writer is the reason, and not the silence of the node'
has "$out" 'eeeeeeee-ffff-0000-1111-222222222222' 'and the refusal names the session the harness started'
has "$out" "$starting" 'and the directory that process works in'
export STUB_SESSIONS_FAIL=no
kill "$HPID" 2>/dev/null; wait "$HPID" 2>/dev/null
sqlite3 "$NODEHOME/memory.db" "delete from session_presence where session_id='eeeeeeee-ffff-0000-1111-222222222222'" \
  || fail 'cannot drop the harness writer presence row'
rm -f "$starting/run.lock"

# ================================================================ round 3, item 6: a log is not a session id
# The id goes from run.lock / err.log / out.log into SQL (claims.sqlite). 36 characters of [0-9a-f-], or
# nothing: a quote in a log line must never become part of a query.
badid=$MISSIONS/badid; mkdir -p "$badid"
git -C "$REPO" worktree add -q -b change/badid "$badid/wt" main
INJ="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'"
[ "${#INJ}" = 36 ] || fail 'the fixture injection string is not 36 characters long'
printf '%s\n' "MISSION='badid'" "SESSION='$INJ'" "WORKTREE='$badid/wt'" "NODE='$(hostname -s)'" \
  "LAUNCHER='0'" "LOCKED='2026-11-18T00:00:00Z'" > "$badid/run.lock"
s=$(status_of badid)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "a recorded session id that is not an id must refuse, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" 'not a session id' 'and the reason is the id: it never becomes part of a query'
case "$(field "$s" boot)" in unknown*) ok ;; *) fail "the boot read must be unknown for a non-id: '$(field "$s" boot)'" ;; esac
rm -f "$badid/run.lock"
printf 'wa: session zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz ok\n' > "$badid/out.log"
s=$(status_of badid)
[ "$(field "$s" session)" = '-' ] && ok || fail "a log line that is not a session id must not be read as one: '$(field "$s" session)'"

# ================================================================ round 5, item 1: the presence read's "cannot
# tell" is 'unknown', never 'no writer'. node_presence answers rc 2 when the node's memory.db cannot be read,
# and round 4's writers_check turned that rc 2 into "no writer": mission_run said 'released' and start LAUNCHED
# past a read it could not make.
out=$(run stage nomem main "$WORK/brief.md"); [ $? = 0 ] || fail "stage nomem: $out"
nomem=$MISSIONS/nomem
NOMEM=$WORK/node-nomem; mkdir -p "$NOMEM/resources"       # a node with a claim store and NO memory.db at all
cp "$NODEHOME/resources/claims.sqlite" "$NOMEM/resources/claims.sqlite"
s=$(run_node "$NOMEM" status nomem)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "a node with no memory.db must read unknown, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" 'memory.db' 'the reason names the file it could not read'
has "$(field "$s" run)" 'cannot be told' 'and says what it cannot tell: where the writers are'
out=$(run_node "$NOMEM" start nomem) && fail 'start must refuse when the presence read cannot be made' || ok
has "$out" 'refusing [unknown]' 'the refusal names the state'
has "$out" 'cannot be read' 'and quotes the read that failed'
has "$out" 'memory.db' 'and the file it names'
[ -f "$nomem/done" ] && fail 'a refused start must not have launched anything' || ok
[ -f "$nomem/run.lock" ] && fail 'a refused start must not have taken the run lock' || ok
# the same node, with a memory.db this user cannot read - the shape the brief's row names
if [ "$(id -u)" = 0 ]; then
  printf 'note: running as root, so chmod 000 is still readable - the unreadable-memory.db case is skipped\n'
else
  DENIED=$WORK/node-denied; mkdir -p "$DENIED/resources"
  cp "$NODEHOME/memory.db" "$DENIED/memory.db"; chmod 000 "$DENIED/memory.db"
  cp "$NODEHOME/resources/claims.sqlite" "$DENIED/resources/claims.sqlite"
  s=$(run_node "$DENIED" status nomem)
  case "$(field "$s" run)" in unknown*) ok ;; *) fail "an unreadable memory.db must read unknown, got: '$(field "$s" run)'" ;; esac
  has "$(field "$s" run)" 'unreadable' 'the reason says the file is unreadable'
  out=$(run_node "$DENIED" start nomem) && fail 'start must refuse on an unreadable memory.db' || ok
  has "$out" 'refusing [unknown]' 'and that refusal is unknown too'
  chmod 644 "$DENIED/memory.db"
fi
# and with a memory.db that reads and holds no writer, the same mission is released: the refusal was the read
s=$(status_of nomem)
case "$(field "$s" run)" in released*) ok ;; *) fail "with a readable memory.db and no writer, nomem must be released, got: '$(field "$s" run)'" ;; esac

# ================================================================ round 5, item 2: a live process whose cwd
# cannot be read. /proc/<pid> still existing means the process is there, so readlink failing is NOT "it exited".
# pid 1 is another user's process: its /proc entry exists and its cwd is unreadable for a normal user - the same
# shape hidepid gives every other user's process.
if readlink /proc/1/cwd >/dev/null 2>&1; then
  printf 'note: /proc/1/cwd is readable here (root?) - the unreadable-cwd case is skipped\n'
else
  out=$(run stage noread main "$WORK/brief.md"); [ $? = 0 ] || fail "stage noread: $out"
  noread=$MISSIONS/noread
  presence ffffffff-2222-3333-4444-555555555555 1 0
  s=$(status_of noread)
  case "$(field "$s" run)" in unknown*) ok ;; *) fail "a live pid whose cwd cannot be read must read unknown, got: '$(field "$s" run)'" ;; esac
  has "$(field "$s" run)" 'pid 1' 'the reason names the pid it could not place'
  has "$(field "$s" run)" 'cannot be read' 'and says its cwd could not be read'
  out=$(run start noread) && fail 'start must refuse while a live process it cannot place is running' || ok
  has "$out" 'refusing [unknown]' 'the refusal names the state'
  has "$out" 'pid 1' 'and the pid it could not place'
  [ -f "$noread/done" ] && fail 'a refused start must not have launched anything' || ok
  sqlite3 "$NODEHOME/memory.db" "delete from session_presence where session_id='ffffffff-2222-3333-4444-555555555555'" \
    || fail 'cannot drop the unreadable-cwd row'
  out=$(run start noread); has "$out" 'started noread' 'with the unplaceable process gone, the launch happens'
  wait_done noread || fail 'the launch after the unreadable-cwd row wrote no done marker'
fi
# 13/12: a row older than the process that now holds its pid is a pid the kernel reused (after a reboot), not a
# writer: pid 1 started at boot, so a row written before it (started_at 1) cannot name it.
if ! readlink /proc/1/cwd >/dev/null 2>&1; then
  out=$(run stage reused main "$WORK/brief.md"); [ $? = 0 ] || fail "stage reused: $out"
  sqlite3 "$NODEHOME/memory.db" \
    "insert into session_presence(session_id,pid,boot,role,started_at,heartbeat_at) values('cdcdcdcd-1313-2424-3535-464646464646',1,'boot-old','master',1,1)" \
    || fail 'cannot insert the reused-pid row'
  s=$(status_of reused)
  case "$(field "$s" run)" in unknown*) fail "a row older than the process holding its pid must not read unknown, got: '$(field "$s" run)'" ;; *) ok ;; esac
  out=$(run start reused); has "$out" 'started reused' 'a reused pid does not block the launch'
  wait_done reused || fail 'the launch past a reused pid wrote no done marker'
  sqlite3 "$NODEHOME/memory.db" "delete from session_presence where session_id='cdcdcdcd-1313-2424-3535-464646464646'" \
    || fail 'cannot drop the reused-pid row'
fi

# ================================================================ round 5, item 3: the start window closes on
# run.pid, never on a clock. A runner that ENDS before writing one (95 wrong node, 96 cannot cd, 98 no env)
# launched nothing, and round 4 printed "started" for it after 5 s and returned 0.
out=$(run stage early main "$WORK/brief.md"); [ $? = 0 ] || fail "stage early: $out"
early=$MISSIONS/early
sed -i '2i exit 95' "$early/run.sh"
bash -n "$early/run.sh" || fail 'the early-exit runner does not parse'
out=$(run start early) && fail 'a runner that exits before writing run.pid must not be reported as started' || ok
has "$out" 'refusing [launcher]' 'the refusal names the state'
has "$out" 'rc=95' "and carries the runner's own exit"
lacks "$out" 'started early' 'and never says the mission started'
[ -f "$early/done" ] && fail 'the refused launch wrote a done marker' || ok
[ -s "$early/run.pid" ] && fail 'the refused launch left a run.pid' || ok
# a runner that is SLOW to write it: start waits for the marker instead of calling the launch done after 5 s
out=$(run stage slow main "$WORK/brief.md"); [ $? = 0 ] || fail "stage slow: $out"
slow=$MISSIONS/slow
sed -i '2i sleep 6' "$slow/run.sh"
bash -n "$slow/run.sh" || fail 'the slow runner does not parse'
out=$(run start slow) || fail "the slow runner's start failed: $out"
has "$out" 'started slow' 'a slow runner is still a launch'
[ -s "$slow/run.pid" ] && ok || fail 'start printed started before the runner had written run.pid (the 5 s cap)'
wait_done slow || fail 'the slow launch wrote no done marker'

# ================================================================ round 5, item 4: clean refuses anything that
# is not 'released'. 'active' was its only refusal, so a leftover row (stale) and a read that could not be made
# (unknown, above) went through to 'git worktree remove'.
out=$(run stage leftover main "$WORK/brief.md"); [ $? = 0 ] || fail "stage leftover: $out"
leftover=$MISSIONS/leftover
node_session 12121212-3434-5656-7878-909090909090 unfinished 0 "mission leftover in $leftover/wt"
printf '{"note":"x","receipts":[],"target":{"boot":"boot-free","owner":"master","run_id":"run-of-leftover","session_id":"12121212-3434-5656-7878-909090909090","state":"active","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.12121212-3434-5656-7878-909090909090"
sqlite3 "$NODEHOME/resources/claims.sqlite" "insert into claims(key,boot) values('session:12121212-3434-5656-7878-909090909090','boot-free') on conflict(key) do update set boot=excluded.boot" \
  || fail 'cannot give the leftover row a free boot'
s=$(status_of leftover)
case "$(field "$s" run)" in stale*) ok ;; *) fail "the leftover mission must read stale, got: '$(field "$s" run)'" ;; esac
out=$(run clean leftover) && fail 'clean must refuse a leftover (stale) run' || ok
has "$out" 'refusing [stale]' 'the refusal names the leftover'
has "$out" 'clear it by hand' 'and gives the command that clears it by hand'
has "$out" 'steering_runs' 'the exact row an operator settles, named'
[ -d "$leftover/wt" ] && ok || fail 'a refused clean removed the worktree of a leftover mission'
out=$(run clean leftover --force) && fail '--force must not clean past a leftover either' || ok
[ -d "$leftover/wt" ] && ok || fail 'clean --force removed the worktree of a leftover mission'
# the operator settles the row by hand: then a clean is allowed, and it is the clean that removes the worktree
printf '{"note":"x","receipts":[],"target":{"boot":"boot-free","owner":"master","run_id":"run-of-leftover","session_id":"12121212-3434-5656-7878-909090909090","state":"settled","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.12121212-3434-5656-7878-909090909090"
out=$(run clean leftover) || fail "the clean after the row was settled failed: $out"
has "$out" 'removed worktree' 'and it is the clean that removes it'
[ -d "$leftover/wt" ] && fail 'the clean left the worktree' || ok

# ================================================================ round 6, item 1: the 10-minute cap is not a
# launch permission. A runner that is alive and slow (the sleep stands in for a node call that never answers)
# has written no run.pid. start then closes the lock and refuses [launcher] - correct - but round 5 recorded
# that runner NOWHERE, so the next start found no run.pid, no presence row and no session, called the mission
# released, and started a SECOND runner beside the live one. start now writes $! to launch.pid before it waits,
# and mission_run answers active for as long as that process is this mission's runner.
out=$(run stage capped main "$WORK/brief.md"); [ $? = 0 ] || fail "stage capped: $out"
capped=$MISSIONS/capped
sed -i '2i sleep 600' "$capped/run.sh"          # alive, and never gets as far as run.pid
bash -n "$capped/run.sh" || fail 'the hung runner does not parse'
export WAIT_SECONDS=2                          # 2 s in place of 600 s: the same branch, one code path
out=$(run start capped) && fail 'a runner that writes no run.pid before the cap must refuse' || ok
has "$out" 'refusing [launcher]' 'the cap refuses as a launcher'
lacks "$out" 'started capped' 'and never says the mission started'
[ -f "$capped/done" ] && fail 'a refused launch wrote a done marker' || ok
[ -s "$capped/run.pid" ] && fail 'the hung runner wrote a run.pid: the case is not the cap' || ok
runners() { ps -eo pid=,args= | grep "[b]ash $capped/run.sh" | awk '{print $1}'; }   # [b]ash: grep must not match itself
# Every runner this case starts goes into KIDS as soon as it exists, so a fixture that FAILS here still leaves no
# hung runner behind: the second start below is what a mutant launches, and launch.pid then names only THAT one.
KIDS="$KIDS $(runners)"
before=$(printf '%s' "$(runners)" | grep -c . )
[ "$before" = 1 ] && ok || fail "the cap left $before runner(s) of $capped/run.sh, not 1: $out"
# THE BUG, in one count: round 5 launched a SECOND runner here. The second start's own exit code is no evidence
# either way - it hits the same cap and refuses too - so the number of runners is what this asserts.
out2=$(run start capped); rc2=$?
KIDS="$KIDS $(runners)"
after=$(printf '%s' "$(runners)" | grep -c . )
[ "$before" = "$after" ] && ok || fail "the second start launched a runner beside the live one: $before -> $after: $out2"
has "$out2" 'refusing [active]' 'and the second start refuses: the first launch is still standing'
has "$out2" 'launch.pid' 'naming the file the standing runner is recorded in'
[ "$rc2" = 1 ] && ok || fail "the second start exited $rc2, not 1: $out2"
[ -s "$capped/launch.pid" ] && ok || fail 'start must record the runner it launched in launch.pid'
RPID=$(cat "$capped/launch.pid")
kill -0 "$RPID" 2>/dev/null && ok || fail "the runner named in launch.pid ($RPID) is not running"
has "$out" 'launch.pid' 'the cap refusal names the file that runner is recorded in'
has "$out" 'refuses [active]' 'and says what the next start will answer while it lives'
s=$(status_of capped)
case "$(field "$s" run)" in active*) ok ;; *) fail "a live runner with no run.pid must read active, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" "$capped/launch.pid" 'the verdict names the file the runner is recorded in'
has "$(field "$s" run)" 'second runner' 'and says what a launch now would be'
has "$(field "$s" launcher)" "$RPID" 'status names that runner as the launcher'
unset WAIT_SECONDS
# the runner is gone: the same file names a dead pid, which is not a launcher
kill "$RPID" 2>/dev/null; sleep 0.3
s=$(status_of capped)
case "$(field "$s" run)" in released*) ok ;; *) fail "a launch.pid naming a dead pid must not refuse, got: '$(field "$s" run)'" ;; esac
# a number the kernel hands out again: launch.pid names a live process of ours that is NOT this mission's runner,
# so the file is stale and must not refuse this mission for ever
( exec sleep 600 ) </dev/null >/dev/null 2>&1 &
NOTRUN=$!
KIDS="$KIDS $NOTRUN"
sleep 0.2
printf '%s\n' "$NOTRUN" > "$capped/launch.pid"
s=$(status_of capped)
case "$(field "$s" run)" in released*) ok ;; *) fail "a launch.pid whose number belongs to another program must not refuse, got: '$(field "$s" run)'" ;; esac
# the same, even when that other program works IN the mission dir: a readable cmdline that names another
# program decides (a runner always names <mission>/run.sh), which is what keeps a re-used number from refusing
# this mission because of where that unrelated process happens to sit
kill "$NOTRUN" 2>/dev/null; sleep 0.2
( cd "$capped" && exec sleep 600 ) </dev/null >/dev/null 2>&1 &
CWDW=$!
KIDS="$KIDS $CWDW"
sleep 0.2
printf '%s\n' "$CWDW" > "$capped/launch.pid"
s=$(status_of capped)
case "$(field "$s" run)" in released*) ok ;; *) fail "a launch.pid naming another program must not refuse, even when its cwd is the mission dir, got: '$(field "$s" run)'" ;; esac
kill "$CWDW" 2>/dev/null; sleep 0.2
sed -i '2d' "$capped/run.sh"                    # the hang was this case's, not the mission's
bash -n "$capped/run.sh" || fail 'the restored runner does not parse'
export STUB_ID=30303030-4040-5050-6060-707070707070 STUB_RC=0 STUB_RESULT=ok STUB_NODE_KEEPS_RUN=no
out=$(run start capped); has "$out" 'started capped' 'with the hung runner gone, the stale launch.pid does not refuse'
wait_done capped || fail 'the launch after the hung runner wrote no done marker'

# ================================================================ round 6, item 2: a presence row with no pid is
# 'cannot tell', never 'no writer'. node_presence's '[ -n "$pid" ] || continue' skipped such a row, so the read
# answered "no writer", mission_run answered 'released' and start launched beside a session the node still
# records. A row with no pid cannot say WHERE that session works, so the read cannot tell - and cannot tell is
# never free.
out=$(run stage nopid main "$WORK/brief.md"); [ $? = 0 ] || fail "stage nopid: $out"
nopid=$MISSIONS/nopid
NOPID=abababab-2222-3333-4444-555555555555
sqlite3 "$NODEHOME/memory.db" \
  "insert into session_presence(session_id,pid,boot,role,started_at,heartbeat_at) values('$NOPID',NULL,'boot-free','master',strftime('%s','now'),strftime('%s','now'))" \
  || fail 'cannot plant a presence row with no pid'
s=$(status_of nopid)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "a presence row with an empty pid must read unknown, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" "$NOPID" 'the reason names the session whose pid is missing'
has "$(field "$s" run)" 'empty pid' 'and says what is empty: the pid'
out=$(run start nopid) && fail 'start must refuse while a presence row with no pid exists' || ok
has "$out" 'refusing [unknown]' 'the refusal names the state'
has "$out" "$NOPID" 'and names the session'
[ -f "$nopid/done" ] && fail 'a refused start must not have launched anything' || ok
[ -s "$nopid/launch.pid" ] && fail 'a refused start must not have launched a runner' || ok
# the row never named a writer: give it a pid the kernel cannot hand out and the same mission is released, which
# is what makes the refusal the empty pid and not the row itself
sqlite3 "$NODEHOME/memory.db" "update session_presence set pid=$DEADPID where session_id='$NOPID'" \
  || fail 'cannot give the empty-pid row a dead pid'
s=$(status_of nopid)
case "$(field "$s" run)" in released*) ok ;; *) fail "a row with a dead pid must not refuse, got: '$(field "$s" run)'" ;; esac
sqlite3 "$NODEHOME/memory.db" "delete from session_presence where session_id='$NOPID'" || fail 'cannot drop the row'
out=$(run start nopid); has "$out" 'started nopid' 'with the row gone, the same mission launches'
wait_done nopid || fail 'the launch after the empty-pid row wrote no done marker'

# ================================================================ round 6, item 3 + round 7, item 3: a writer row
# and a row that cannot be placed, in ONE read. Round 5 sent that read's rc 2 straight to 'unknown' and threw away
# the writer it had already named. The writer is the node's own word about a live process working in this
# mission's directory, so it is the answer. The unplaceable half here is the empty-pid row of item 2, and it is
# planted BEFORE the writer row on purpose: the node returns these rows in the order they were written, round 6
# stopped the scan at the first row it could not place (so this same case passed only because the writer happened
# to come first), and round 7 reads every row before it answers.
out=$(run stage mixed main "$WORK/brief.md"); [ $? = 0 ] || fail "stage mixed: $out"
mixed=$MISSIONS/mixed
( cd "$mixed" && exec sleep 600 ) </dev/null >/dev/null 2>&1 &   # a real writer, working IN the mission dir
MPID=$!
KIDS="$KIDS $MPID"
sleep 0.2
UNPLACE=abababab-4444-5555-6666-777777777777
sqlite3 "$NODEHOME/memory.db" \
  "insert into session_presence(session_id,pid,boot,role,started_at,heartbeat_at) values('$UNPLACE',NULL,'boot-free','master',strftime('%s','now'),strftime('%s','now'))" \
  || fail 'cannot plant the unplaceable row'
presence abababab-3333-4444-5555-666666666666 "$MPID" 0
s=$(status_of mixed)
case "$(field "$s" run)" in active*) ok ;; *) fail "a writer beside a row that cannot be placed must read active, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" 'abababab-3333-4444-5555-666666666666' 'the verdict names the writer, not only the row it could not place'
lacks "$(field "$s" run)" "$UNPLACE" 'and the row it could not place is not what decides'
out=$(run start mixed) && fail 'start must refuse beside that writer' || ok
has "$out" 'refusing [active]' 'the refusal names the writer as the reason'
has "$out" 'abababab-3333-4444-5555-666666666666' 'and names that session'
kill "$MPID" 2>/dev/null; wait "$MPID" 2>/dev/null
sqlite3 "$NODEHOME/memory.db" "delete from session_presence where session_id in ('abababab-3333-4444-5555-666666666666','$UNPLACE')" \
  || fail 'cannot drop the mixed-case presence rows'

# ================================================================ round 7, item 2: verify runs a command in the
# worktree, so it needs the permission a launch needs - 'released' - and nothing else. Round 6 refused only
# 'active', so an 'unknown' read (a presence row that cannot be placed, a node that could not be asked) and a
# 'stale' leftover both ran the command beside a possible writer in that worktree.
out=$(run stage vunk main "$WORK/brief.md"); [ $? = 0 ] || fail "stage vunk: $out"
vunk=$MISSIONS/vunk
UNKROW=abababab-9999-8888-7777-666666666666
sqlite3 "$NODEHOME/memory.db" \
  "insert into session_presence(session_id,pid,boot,role,started_at,heartbeat_at) values('$UNKROW',NULL,'boot-free','master',strftime('%s','now'),strftime('%s','now'))" \
  || fail 'cannot plant the unplaceable row for the verify case'
s=$(status_of vunk)
case "$(field "$s" run)" in unknown*) ok ;; *) fail "the verify case must read unknown first, got: '$(field "$s" run)'" ;; esac
out=$(run verify vunk touch "$WORK/verify-unknown-ran") && fail 'verify ran its command on an unknown read' || ok
has "$out" 'refusing [unknown]' 'verify names the state it refuses'
has "$out" 'verify runs a command' 'and says what it would have run'
[ -f "$WORK/verify-unknown-ran" ] && fail 'verify ran the command beside an unknown read' || ok
[ -f "$vunk/verify.log" ] && fail 'a refused verify wrote its log' || ok
sqlite3 "$NODEHOME/memory.db" "delete from session_presence where session_id='$UNKROW'" || fail 'cannot drop the unplaceable row'
out=$(run verify vunk touch "$WORK/verify-released-ran") && ok || fail "verify on a released mission must run its command: $out"
[ -f "$WORK/verify-released-ran" ] && ok || fail 'the released verify did not run its command'
# the leftover half: the node lists a run in flight and its boot lease can be taken, so the row is 'stale'
node_session 13131313-2424-3535-4646-575757575757 unfinished 0 "mission vunk in $vunk/wt"
printf '{"note":"x","receipts":[],"target":{"boot":"boot-free","owner":"master","run_id":"run-of-vstale","session_id":"13131313-2424-3535-4646-575757575757","state":"active","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.13131313-2424-3535-4646-575757575757"
sqlite3 "$NODEHOME/resources/claims.sqlite" "insert into claims(key,boot) values('session:13131313-2424-3535-4646-575757575757','boot-free') on conflict(key) do update set boot=excluded.boot" \
  || fail 'cannot give the leftover row a free boot'
s=$(status_of vunk)
case "$(field "$s" run)" in stale*) ok ;; *) fail "the verify case must read stale, got: '$(field "$s" run)'" ;; esac
out=$(run verify vunk touch "$WORK/verify-stale-ran") && fail 'verify ran its command on a leftover (stale) run' || ok
has "$out" 'refusing [stale]' 'the leftover refusal names its state'
has "$out" 'clear it by hand' 'and gives the command that clears it by hand'
[ -f "$WORK/verify-stale-ran" ] && fail 'verify ran the command beside a leftover run' || ok
# the operator settles the row by hand: then, and only then, verify runs
printf '{"note":"x","receipts":[],"target":{"boot":"boot-free","owner":"master","run_id":"run-of-vstale","session_id":"13131313-2424-3535-4646-575757575757","state":"settled","updated_at":%s}}\n' "$(now)" \
  > "$STUB_STATE/steer.13131313-2424-3535-4646-575757575757"
out=$(run verify vunk touch "$WORK/verify-settled-ran") && ok || fail "verify after the row was settled by hand: $out"
[ -f "$WORK/verify-settled-ran" ] && ok || fail 'the settled verify did not run its command'

# ================================================================ round 7, item 4: the mission tree reached through
# a symlink. /proc/<pid>/cwd reports the path a directory really is, so the bare string compare against
# MISSIONS_DIR answered "another directory" for a process working in this mission's own dir: a launch beside a
# writer, and a launcher standing in the mission dir read as some other program.
ln -s "$MISSIONS" "$WORK/link"
runsym() { MISSION_REPO=$REPO MISSIONS_DIR=$WORK/link MISSIONS_TARGET_ROOT=$TARGET MISSIONS_TOOLCHAIN=$WORK/toolchain \
  WA_BIN=$WORK/bin/wa MISSION_NODE_HOME=$NODEHOME bash "$MISSION" "$@" 2>&1; }
out=$(runsym stage symm main "$WORK/brief.md"); [ $? = 0 ] || fail "stage symm through a symlinked missions dir: $out"
symm=$MISSIONS/symm
[ -d "$symm" ] && [ ! -L "$MISSIONS" ] && ok || fail 'the symlinked stage did not create the real mission dir'
( cd "$symm" && exec sleep 600 ) </dev/null >/dev/null 2>&1 &   # a writer IN the real mission dir
SPID=$!
KIDS="$KIDS $SPID"
sleep 0.2
presence aaaaaaaa-1212-3434-5656-787878787878 "$SPID" 0
s=$(runsym status symm)
case "$(field "$s" run)" in active*) ok ;; *) fail "a writer in the real mission dir must read active through a symlinked MISSIONS_DIR, got: '$(field "$s" run)'" ;; esac
has "$(field "$s" run)" 'aaaaaaaa-1212-3434-5656-787878787878' 'the verdict names that writer'
out=$(runsym start symm) && fail 'a start through a symlinked missions dir must refuse beside that writer' || ok
has "$out" 'refusing [active]' 'the symlinked start refusal names the writer'
kill "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null
sqlite3 "$NODEHOME/memory.db" "delete from session_presence where session_id='aaaaaaaa-1212-3434-5656-787878787878'" \
  || fail 'cannot drop the symlink-case presence row'
# the launcher witness: run.pid names a process standing in the real mission dir
( cd "$symm" && exec sleep 600 ) </dev/null >/dev/null 2>&1 &
LP=$!
KIDS="$KIDS $LP"
sleep 0.2
printf '%s\n' "$LP" > "$symm/run.pid"
out=$(runsym start symm) && fail 'a launcher standing in the real mission dir must refuse a launch through a symlinked MISSIONS_DIR' || ok
has "$out" 'refusing [launcher]' 'the launcher refusal names its state'
has "$out" "$LP" 'and names the pid standing in the mission dir'
kill "$LP" 2>/dev/null; wait "$LP" 2>/dev/null
rm -f "$symm/run.pid"

# ================================================================ round 7, item 5: clean takes the start lock before
# it deletes anything, and never deletes the lock it holds. Round 6 removed the worktree while a start could be
# inside its check-and-launch on the same mission - that start's gate had already read the files the removal then
# took away - and then removed start.flock, the file the lock lives on, from under any holder.
out=$(run stage cleank main "$WORK/brief.md"); [ $? = 0 ] || fail "stage cleank: $out"
cleank=$MISSIONS/cleank
( exec 9>>"$cleank/start.flock"; flock -n 9 || exit 9; sleep 30 ) &   # a start inside its window
CKHOLD=$!
KIDS="$KIDS $CKHOLD"
sleep 0.2
out=$(run clean cleank) && fail 'clean removed the worktree while a start held the start lock' || ok
has "$out" 'start.flock' 'the refusal names the lock file'
has "$out" 'refusing' 'and refuses instead of removing'
[ -d "$cleank/wt" ] && ok || fail 'the refused clean removed the worktree anyway'
[ -f "$cleank/run.sh" ] && ok || fail 'the refused clean deleted the mission files anyway'
kill "$CKHOLD" 2>/dev/null; wait "$CKHOLD" 2>/dev/null
out=$(run clean cleank) && ok || fail "the clean after the holder exited: $out"
[ -d "$cleank/wt" ] && fail 'the clean left the worktree' || ok
[ -f "$cleank/start.flock" ] && ok || fail 'clean deleted the lock file it holds'

# ================================================================ round 7, item 1: the EXIT sweep kills what this
# fixture started and nothing else. Round 6 killed the number written in every $MISSIONS/*/run.pid and launch.pid:
# a killed run leaves those files behind, the kernel hands the number to another program, and the sweep
# SIGTERMed it - on this node that can be a 'wa serve' of another session. The sweep is run here through the very
# cleanup the trap calls, against a scratch dir of its own.
SWEEP=$WORK/sweep
mkdir -p "$SWEEP/missions/old"
( exec -a "bash $SWEEP/missions/old/run.sh" sleep 600 ) </dev/null >/dev/null 2>&1 &   # this fixture's runner: its cmdline names the scratch dir
OURS=$!
( cd /tmp && exec sleep 600 ) </dev/null >/dev/null 2>&1 &                             # NOT this fixture's: no path of the scratch dir in it
FOREIGN=$!
sleep 0.3
printf '%s\n' "$FOREIGN" > "$SWEEP/missions/old/run.pid"
printf '%s\n' "$OURS" > "$SWEEP/missions/old/launch.pid"
( WORK=$SWEEP MISSIONS=$SWEEP/missions KIDS='' HOLD=''; cleanup )
kill -0 "$OURS" 2>/dev/null && fail "the EXIT sweep left the runner it started (pid $OURS) alive" || ok
kill -0 "$FOREIGN" 2>/dev/null && ok || fail "the EXIT sweep killed pid $FOREIGN, which no pid file can prove is its own (a number the kernel re-used)"
kill "$FOREIGN" 2>/dev/null

# ================================================================ law 22 (15/12): prove from a wa session. Two traps,
# each caught twice. (1) The proof inherited WASM_AGENT_IN_TURN / WASM_AGENT_PROVENANCE from the session that ran
# `mission.sh prove`, so install-guards and update-two-truths refused 'inside a turn' and a 28-minute proof was red for
# where it ran. (2) A mission whose worker had ended (no run.lock session, no presence row) was refused with 'no session
# id' while the calling session was right there. A stub landing-queue.mjs records what the proof was started with.
PREPO=$WORK/prove-repo PTRACE=$WORK/prove-trace PHOME=$WORK/prove-home
mkdir -p "$PREPO/scripts" "$PHOME" "$MISSIONS/proveend" "$WORK/proveend-wt"
cat > "$PREPO/scripts/landing-queue.mjs" <<'STUB'
import fs from 'node:fs';
fs.writeFileSync(process.env.PTRACE, JSON.stringify({argv: process.argv.slice(2),
  in_turn: process.env.WASM_AGENT_IN_TURN ?? null, provenance: process.env.WASM_AGENT_PROVENANCE ?? null}));
STUB
printf "BRANCH='mission/proveend'\nWT='%s'\n" "$WORK/proveend-wt" > "$MISSIONS/proveend/env"
CALLER=99999999-8888-7777-6666-555555555555
run_prove() { # <provenance> - the session that asks: a turn of the orchestrator, or spawned work
  rm -f "$PTRACE"
  env -u WASM_AGENT_SESSION_ID -u WA_SESSION_ID HOME="$PHOME" PTRACE="$PTRACE" WA_OPERATION_SESSION=$CALLER \
    WASM_AGENT_IN_TURN=1 WASM_AGENT_PROVENANCE="$1" MISSION_REPO=$PREPO MISSIONS_DIR=$MISSIONS \
    MISSIONS_TARGET_ROOT=$TARGET MISSIONS_TOOLCHAIN=$WORK/toolchain WA_BIN=$WORK/bin/wa MISSION_NODE_HOME=$NODEHOME \
    bash "$MISSION" prove proveend 2>&1
}
out=$(run_prove orchestrator); rc=$?
[ "$rc" = 0 ] && [ -f "$PTRACE" ] || fail "prove of a mission whose worker ended refused instead of using the calling session (rc=$rc): $out"
ok
has "$(cat "$PTRACE")" "\"--owner\",\"$CALLER\"" 'the proof is owned by the calling top-level session'
has "$(cat "$PTRACE")" '"in_turn":null' 'the proof starts without WASM_AGENT_IN_TURN'
has "$(cat "$PTRACE")" '"provenance":null' 'the proof starts without WASM_AGENT_PROVENANCE'
# ...and spawned work is still not believed about its session: the caller is read BEFORE the environment is cleaned.
out=$(run_prove child) && fail "a subagent's exported session was believed as the proof's owner: $out" || ok
has "$out" 'no session id for proveend' 'a child with no session of its own is refused by name'
[ -f "$PTRACE" ] && fail 'the refused prove still started a proof' || ok

printf 'mission fixture: %s checks ok\n' "$checks"
