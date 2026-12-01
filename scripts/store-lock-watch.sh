#!/usr/bin/env bash
# WHO HOLDS THE LIVE STORE'S WRITE LOCK (wa-always-opens item 1, 30/11). Measured 30/11 12:31-12:32 BRT: wa would not
# open on avell ("database_busy: BEGIN IMMEDIATE could not get the lock within 20137ms") and serve's own writes failed
# the same way for ~70 s, and nothing named the holder.
#
#   bash scripts/store-lock-watch.sh [--db <memory.db>] [--out <tsv>] [--min-ms 2000] [--every-ms 500] [--for <s>]
#
# It never touches the database. SQLite in WAL mode takes its write lock as a POSIX lock on byte 120 of <db>-shm
# (WAL_WRITE_LOCK), and /proc/locks names the pid that holds it. Every --every-ms it reads /proc/locks; a pid that
# holds the write lock for --min-ms or more is one row per hold in --out:
#   <start epoch>  <held ms>  <pid>  <command>  <cwd>  <WASM_AGENT_HOME>  <process start>
# (written when the hold ends, and a "holding" row every 10 s while it lasts, so a hold that never ends is seen).
# Defaults: the live store ~/.wasm-agent/memory.db, rows to <canonical git dir>/wa-factory/store-locks.tsv.
set -uo pipefail
db="${WASM_AGENT_HOME:-$HOME/.wasm-agent}/memory.db"; out=''; min_ms=2000; every_ms=500; dur=0
while [ $# -gt 0 ]; do case $1 in
  --db) db=$2; shift 2 ;; --out) out=$2; shift 2 ;; --min-ms) min_ms=$2; shift 2 ;; --every-ms) every_ms=$2; shift 2 ;;
  --for) dur=$2; shift 2 ;; *) echo "store-lock-watch: refused(unknown_argument): $1" >&2; exit 2 ;; esac; done
[ -n "$out" ] || out="$(git -C "$HOME/wasm-agent/checkout" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || echo /tmp)/wa-factory/store-locks.tsv"
mkdir -p "$(dirname "$out")"
now_ms() { date +%s%3N; }
describe() { # pid -> command, cwd, home, start (tab separated)
  local p=$1 cmd cwd home st
  cmd=$(tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline" | cut -c1-200); cwd=$(readlink "/proc/$p/cwd" 2>/dev/null)
  home=$(tr '\0' '\n' 2>/dev/null < "/proc/$p/environ" | sed -n 's/^WASM_AGENT_HOME=//p' | head -1)
  st=$(ps -o lstart= -p "$p" 2>/dev/null | sed 's/  */ /g')
  printf '%s\t%s\t%s\t%s' "${cmd:-?}" "${cwd:-?}" "${home:-(unset: HOME/.wasm-agent)}" "${st:-?}"
}
holder='' since=0 last_note=0 desc=''
started=$(date +%s)
sleep_s=$(awk -v m="$every_ms" 'BEGIN{printf "%.3f", m/1000}')
while [ "$dur" = 0 ] || [ $(( $(date +%s) - started )) -lt "$dur" ]; do
  ino=$(stat -c %i "$db-shm" 2>/dev/null || true)
  pid=''
  [ -n "$ino" ] && pid=$(awk -v i=":$ino" '$2=="POSIX" && $4=="WRITE" && $6 ~ i"$" && $7==120 {print $5; exit}' /proc/locks)
  t=$(now_ms)
  if [ -n "$pid" ] && [ "$pid" = "$holder" ]; then
    if [ $(( t - since )) -ge "$min_ms" ] && [ $(( t - last_note )) -ge 10000 ]; then
      [ -n "$desc" ] || desc=$(describe "$pid")
      printf '%s\t%s\t%s\tholding\t%s\n' "$(( since / 1000 ))" "$(( t - since ))" "$pid" "$desc" >> "$out"; last_note=$t
    fi
    [ -n "$desc" ] || { [ $(( t - since )) -ge "$min_ms" ] && desc=$(describe "$pid"); }
  else
    if [ -n "$holder" ] && [ $(( t - since )) -ge "$min_ms" ]; then
      printf '%s\t%s\t%s\theld\t%s\n' "$(( since / 1000 ))" "$(( t - since ))" "$holder" "${desc:-$(describe "$holder")}" >> "$out"
    fi
    holder=$pid since=$t last_note=0 desc=''
  fi
  sleep "$sleep_s"
done
