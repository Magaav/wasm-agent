#!/usr/bin/env bash
# NO ROW TOUCHES THE OPERATOR'S LIVE STORES, AND NOTHING OF A RUN OUTLIVES IT (wa-always-opens item 5, 30/11).
# Measured 30/11: Victor could not open wa while the factory's suite ran, and 12 "wa chat --once" workers from
# test-mission-amend had outlived their runs by up to 6.7 h. fast.sh gives every row a scratch WASM_AGENT_HOME;
# this proves it held, instead of trusting it.
#
#   live-home-guard.sh watch <run dir> <out dir>   beside a run: every second, each process whose environment names
#                                                  <run dir> and has one of the live home's stores open is a row
#   live-home-guard.sh report <run dir> <out dir>  after the run: stop the watch; print "FAIL live-home-guard ..." per
#                                                  offender (exit 1); reap what still carries <run dir> (a LEAK row
#                                                  per process, printed, never a failure: exit 0 when only leaks)
#
# The live home is the OPERATOR's (getent passwd), never $HOME/$WASM_AGENT_HOME, which a row or a test may have
# moved; WA_LIVE_HOME overrides it (tests). Its stores are the files directly in it named *.db or *.sqlite (with
# their -wal/-shm/-journal): memory.db, graph.db, binding.transport.sqlite, ... - not the build roots or main-health
# trees below it, which rows read on purpose - and EVERY file under its lane/ directory, which holds the release lane's
# environment (release.env, read only by the orch-release unit).
set -uo pipefail
verb=${1:-}; run=${2:-}; out=${3:-}
[ -n "$verb" ] && [ -n "$run" ] && [ -n "$out" ] || { echo "usage: live-home-guard.sh watch|report <run dir> <out dir>" >&2; exit 2; }
live=${WA_LIVE_HOME:-$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)/.wasm-agent}
mkdir -p "$out"
ours() { grep -lsF -- "$run" /proc/[0-9]*/environ 2>/dev/null | cut -d/ -f3 | grep -vx "$$"; }
describe() { local p=$1; printf '%s\t%s' "$(tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline" | cut -c1-160)" \
  "$(tr '\0' '\n' 2>/dev/null < "/proc/$p/environ" | sed -n 's/^WASM_AGENT_HOME=//p' | head -1)"; }
# A process of the guard's OWN (the report's pipeline inherits the run's environment) or one already gone is
# not a leak: measured 30/11, the first full run reported four of the report's own short-lived children.
mine_or_gone() { local p=$1 pp; [ -r "/proc/$p/stat" ] || return 0; pp=$(awk '{print $4}' "/proc/$p/stat" 2>/dev/null)
  [ -z "$pp" ] || [ "$pp" = $$ ] || [ "$p" = $$ ] || [ -z "$(head -c 1 2>/dev/null < "/proc/$p/cmdline")" ]; }  # /proc files report size 0: read, never -s
case "$verb" in
  watch)
    echo $$ > "$out/watch.pid"
    while [ -d "$run" ]; do
      for p in $(ours); do
        for fd in /proc/"$p"/fd/*; do
          f=$(readlink "$fd" 2>/dev/null) || continue
          case "$f" in "$live"/*) ;; *) continue ;; esac
          # The release lane's environment (~/.wasm-agent/lane/, Fable 30/11): ANY file there is refused - only the
          # orch-release unit's EnvironmentFile reads it.
          case "$f" in "$live"/lane/*) ;; *)
            [ "$(dirname "$f")" = "$live" ] || continue
            case "$f" in *.db|*.sqlite|*.db-wal|*.db-shm|*.db-journal|*.sqlite-wal|*.sqlite-shm|*.sqlite-journal) ;; *) continue ;; esac ;;
          esac
          grep -qsF "$p	$f" "$out/offenders.tsv" || printf '%s\t%s\t%s\n' "$p" "$f" "$(describe "$p")" >> "$out/offenders.tsv"
        done
      done
      sleep "${WA_LIVE_GUARD_EVERY:-1}"
    done ;;
  report)
    [ -f "$out/watch.pid" ] && kill "$(cat "$out/watch.pid")" 2>/dev/null
    rc=0
    if [ -s "$out/offenders.tsv" ]; then
      rc=1
      while IFS=$'\t' read -r p f cmd home; do
        echo "FAIL live-home-guard (exit 1): a row's process opened the operator's live store $f - pid $p, $cmd, its WASM_AGENT_HOME ${home:-unset}"
      done < "$out/offenders.tsv"
    fi
    for p in $(ours); do
      [ "$p" = "$PPID" ] && continue
      mine_or_gone "$p" && continue
      tr '\0' '\n' 2>/dev/null < "/proc/$p/environ" | grep -q '^WA_LIVE_GUARD_RUNNER=1$' && continue
      echo "fast: LEAK pid $p outlived its row and is stopped: $(describe "$p" | tr '\t' ' ')"
      printf '%s\tleak\t%s\t%s\n' "$(date +%s)" "$(tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline" | cut -c1-80 | tr '\t' ' ')" "$p" >> "$out/leaks.tsv"
      kill -TERM "$p" 2>/dev/null
    done
    exit "$rc" ;;
  *) echo "usage: live-home-guard.sh watch|report <run dir> <out dir>" >&2; exit 2 ;;
esac
