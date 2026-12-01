#!/usr/bin/env bash
# A RUN THAT STOPS MOVING IS STOPPED, AND SAYS WHERE (Fable 30/11, after a full suite sat 50 min at "rust - no crate
# touched" and a health run died unseen). Wraps any long factory step:
#
#   bash scripts/no-progress-watchdog.sh [--name <step>] [--seconds N] [--items <dir>] -- <command...>
#
# Runs <command> as its own process group, its output streamed through unchanged (callers keep their redirects) and
# kept in a log. When that output has not grown for N seconds (default 900 = WA_STALL_S: nothing the suite runs goes
# 15 min without a line; its slowest rows print within minutes), the whole group is stopped (TERM, then KILL after
# 10 s), and the run ends with:
#   STALLED <step>: no output for N s; last line: <the line it was stuck after>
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
tail -n +1 -f --pid="$child" "$log" 2>/dev/null & streamer=$!
last_size=-1; still=0; stalled=0
while kill -0 "$child" 2>/dev/null; do
  sleep 1
  size=$(stat -c %s "$log" 2>/dev/null || echo 0)
  if [ "$size" = "$last_size" ]; then still=$((still + 1)); else still=0; last_size=$size; fi
  if [ "$still" -ge "$secs" ]; then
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
  echo "STALLED $name: no output for $secs s; last line: ${lastline:-(none)}"
  mkdir -p "$items" 2>/dev/null && printf '%s\tstalled\t%s\t%s\n' "$(date +%s)" "$name" "$(printf '%s' "$lastline" | tr '\t' ' ')" >> "$items/items.tsv"
  rm -f "$log"; exit 124
fi
rm -f "$log"; exit "$rc"
