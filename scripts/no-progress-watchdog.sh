#!/usr/bin/env bash
# A RUN THAT STOPS MOVING IS STOPPED, AND SAYS WHERE (Fable 30/11, after a full suite sat 50 min at "rust - no crate
# touched" and a health run died unseen). Wraps any long factory step:
#
#   bash scripts/no-progress-watchdog.sh [--name <step>] [--seconds N] [--items <dir>] -- <command...>
#
# Runs <command> as its own process group, its output streamed through unchanged (callers keep their redirects) and
# kept in a log. STALLED IS DECIDED BY PROGRESS, NOT BY OUTPUT (Fable 01/12, law 7: a clock where an event exists -
# six silent-but-working runs were refused "stalled" in one day: cold builds, a buffered check pool, lock queues).
# Every WA_STALL_POLL_S (5) it sums the CPU time (utime+stime, and the cutime+cstime of children already reaped) of
# every live process under the command - the tree by parent pid, so a row that made its own group is still counted.
# A process tree whose CPU grew, or whose output grew, made progress. Only a `flock` queued in /proc/locks is a
# lock wait: a wrapper holding the lock while its child runs gets the normal progress checks. A queued flock's
# wait is said once ("watchdog: <step> waiting on a lock: <command>") and bounded by that lock's own wait, never
# called a stall. When neither happened for N seconds (default 900 = WA_STALL_S), the whole group is stopped (TERM,
# then KILL after 10 s), and the run ends with:
#   STALLED <step>: no progress for N s (no output, no CPU in its processes, no lock wait); last line: <the last line it printed>
# plus a row "<epoch> stalled <step> <last line>" in <items>/items.tsv (default <git common dir>/wa-factory), and
# exit 124. Otherwise the exit is the command's own.
set -uo pipefail
name=run; secs=${WA_STALL_S:-900}; items=''
while [ $# -gt 0 ]; do case $1 in
  --name) name=$2; shift 2 ;; --seconds) secs=$2; shift 2 ;; --items) items=$2; shift 2 ;; --) shift; break ;;
  *) echo "no-progress-watchdog: refused(unknown_argument): $1" >&2; exit 2 ;; esac; done
[ $# -gt 0 ] || { echo "usage: no-progress-watchdog.sh [--name s] [--seconds N] -- <command...>" >&2; exit 2; }
[ -n "$items" ] || items="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || echo /tmp)/wa-factory"
log=$(mktemp "${TMPDIR:-/tmp}/watchdog-XXXXXX.log")
setsid "$@" > "$log" 2>&1 < /dev/null & child=$!
# The group this started goes with this watchdog: a TERM or INT to the watchdog is passed to the whole group (01/12:
# a worker's ship-check was stopped and its watchdog's setsid'd fast.sh ran on, orphaned, writing to no one).
trap 'kill -TERM -- "-$child" 2>/dev/null; sleep 2; kill -KILL -- "-$child" 2>/dev/null; rm -f "$log"; exit 143' TERM INT
tail -n +1 -f --pid="$child" "$log" 2>/dev/null & streamer=$!
poll=${WA_STALL_POLL_S:-5}
# <ticks>\t<waiter pid or empty>: tree CPU ticks and the first blocked flock in that tree.
tree_state() {
  cat /proc/[0-9]*/stat 2>/dev/null | awk -v root="$child" '
    # Read once, only if we encounter flock. Owner rows lack the arrow; without kernel evidence do not excuse a stall.
    function queued(pid) {
      if (!checked) {
        while ((getline < "/proc/locks") > 0)
          if ($2=="->" && $3=="FLOCK") waiting[$6]=1
        checked=1
      }
      return (pid in waiting)
    }
    { pid=$1; o=index($0,"("); c=0; for(i=length($0);i>0;i--) if(substr($0,i,1)==")"){c=i;break}
      comm=substr($0,o+1,c-o-1); n=split(substr($0,c+2),f," ")
      ppid[pid]=f[2]; ticks[pid]=f[12]+f[13]+f[14]+f[15]; name[pid]=comm; kids[f[2]]=kids[f[2]] " " pid }
    END { stack[1]=root; sp=1; total=0; lock=""
      while (sp>0) { p=stack[sp--]; if (!(p in ticks)) continue; total+=ticks[p]
        if (lock=="" && name[p]=="flock" && queued(p)) lock=p
        m=split(kids[p],k," "); for(j=1;j<=m;j++) stack[++sp]=k[j] }
      printf "%d\t%s\n", total, lock }'
}
last_ticks=-1; last_size=-1; idle=0; stalled=0; said_lock=''
while kill -0 "$child" 2>/dev/null; do
  sleep "$poll"
  IFS="$(printf '\t')" read -r ticks lockpid < <(tree_state)
  if [ -n "$lockpid" ]; then
    idle=0
    if [ "$lockpid" != "$said_lock" ]; then
      said_lock=$lockpid
      echo "watchdog: $name waiting on a lock: $(tr '\0' ' ' < "/proc/$lockpid/cmdline" 2>/dev/null | cut -c1-160)" >&2
    fi
  else
    size=$(stat -c %s "$log" 2>/dev/null || echo 0)
    if [ "${ticks:-0}" != "$last_ticks" ] || [ "$size" != "$last_size" ]; then idle=0; else idle=$((idle + poll)); fi
    last_size=$size
  fi
  last_ticks=${ticks:-0}
  if [ "$idle" -ge "$secs" ]; then
    stalled=1
    kill -TERM -- "-$child" 2>/dev/null
    for _ in $(seq 10); do kill -0 "$child" 2>/dev/null || break; sleep 1; done
    kill -KILL -- "-$child" 2>/dev/null
    break
  fi
done
wait "$child" 2>/dev/null; rc=$?
wait "$streamer" 2>/dev/null
if [ "$stalled" = 1 ]; then
  lastline=$(grep -v '^\s*$' "$log" | tail -1 | cut -c1-200)
  echo "STALLED $name: no progress for $secs s (no output, no CPU in its processes, no lock wait); last line: ${lastline:-(none)}"
  mkdir -p "$items" 2>/dev/null && printf '%s\tstalled\t%s\t%s\n' "$(date +%s)" "$name" "$(printf '%s' "$lastline" | tr '\t' ' ')" >> "$items/items.tsv"
  rm -f "$log"; exit 124
fi
rm -f "$log"; exit "$rc"
