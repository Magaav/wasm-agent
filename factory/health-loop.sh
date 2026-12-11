#!/bin/bash
# health-loop (Fable 27/11; the binary rule Victor 27/11): fast.sh on main's tip, continuously, BESIDE the
# train. A new red is rerun alone once (green -> flaky.tsv); still red -> the landings since the last green
# tip are named in _orch/REVERT-PROPOSAL-<sha>.txt for the orchestrator. It never stops the train and never
# reverts by itself.
#
# THE ONE CHANGE FROM THE RUNNING COPY: the rows are given MAIN'S OWN BINARY. They used to get
# `~/.local/bin/wa`, the laptop's installed build - and since a landing no longer installs by default, that
# binary lags main, so a row that needs the new code went red for the wrong reason. `wa_main_binary` (this
# directory's lib/) names the published bundle for the tip, or the tree's own build of it, or builds one in
# its own target dir; it never returns the installed binary, and when it can name none the loop SAYS SO and
# does not grade.
. "$(cd "$(dirname "$0")" && pwd)/lib/refresh-self.sh"   # refresh the clone between iterations (factory/lib/refresh-self.sh)
set -uo pipefail
M=$HOME/Work/missions; H=$M/HANDOVER.md; C=$HOME/wasm-agent/checkout
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib/main-binary.sh"
# ONE VERDICT PER TIP (28/11, Victor): every tip ends in exactly one line - green, red, or NO VERDICT with a named reason
# - and a killed suite names its killer. The shapes live in this lib so the loop has no path that prints nothing.
. "$HERE/lib/health-verdict.sh"
# MAY THE MACHINE UNDO ITS OWN RED (step 4a, 11/12): the decision and the queue call live in one lib so the row that
# judges them does not need a loop, a suite or a node. WA_HEALTH_REVERT=land arms it; the default proposes.
. "$HERE/lib/health-revert.sh"

# WHICH COPY OF THE FACTORY IS RUNNING (28/11). MEASURED: every tip printed "NOT GRADED" for hours after the fix had
# LANDED, because this loop runs from a copy under _orch that is swapped by hand between landings (factory/MAP.md) and
# a running shell loop sources its lib once, at start. The lib in use had no release-resolution bound, no sidecar build
# and no step name - the fix was in the repo and nothing on the running node could have read it. A worker reading the
# HANDOVER had no way to tell. So the loop now says which copies it is running, and how far behind the landed ones they
# are, on every start and once per grading: a swap that was forgotten is a line, not an afternoon.
wa_factory_selfcheck() {
  local mine_lib=$HERE/lib/main-binary.sh note="" landed_sha landed_date running_sha running_mtime
  [ -r "$mine_lib" ] || { printf '%s\n' ""; return 0; }
  # COMPARED WITH origin/main, NOT WITH THE CHECKOUT'S WORKING TREE (28/11). The first version of this check read
  # $C/factory/lib/main-binary.sh, and on the first real swap it accused a copy that was NEWER than the thing it
  # compared to: _orch was swapped at 21:53 while the checkout sat commits behind main at 16:32, so the loop wrote
  # "the running lib differs - swap _orch" about work somebody had just done. Truth comes from the landed blob.
  landed_sha=$(git -C "$C" show origin/main:factory/lib/main-binary.sh 2>/dev/null | sha256sum 2>/dev/null | awk '{print $1}')
  [ -n "$landed_sha" ] || { printf '%s\n' ""; return 0; }
  running_sha=$(sha256sum "$mine_lib" 2>/dev/null | awk '{print $1}')
  [ "$running_sha" = "$landed_sha" ] && { printf '%s\n' ""; return 0; }
  # They differ: the USEFUL fact is which one is behind, so compute it instead of guessing from two mtimes.
  landed_date=$(git -C "$C" log -1 --format=%ct origin/main -- factory/lib/main-binary.sh 2>/dev/null)
  running_mtime=$(stat -c %Y "$mine_lib" 2>/dev/null)
  case "$landed_date" in ''|*[!0-9]*) landed_date=0 ;; esac
  case "$running_mtime" in ''|*[!0-9]*) running_mtime=0 ;; esac
  if [ "$landed_date" -gt "$running_mtime" ]; then
    note="the running lib is STALE: main changed it $(date -u -d "@$landed_date" +%Y-%m-%dT%H:%MZ) and this copy is $(date -u -d "@$running_mtime" +%Y-%m-%dT%H:%MZ); swap _orch per factory/MAP.md and restart"
  else
    note="the running lib is AHEAD of origin/main ($(date -u -d "@$running_mtime" +%Y-%m-%dT%H:%MZ) vs $(date -u -d "@$landed_date" +%Y-%m-%dT%H:%MZ)) - nothing to swap; check the checkout is on main before swapping anything"
  fi
  printf '%s\n' "$note"
}
FACTORY_NOTE=$(wa_factory_selfcheck)
if [ -n "$FACTORY_NOTE" ]; then
  m="$(date -u +%H:%MZ) WATCHDOG: health runs a factory copy that is not the landed one - $FACTORY_NOTE"
  echo "$m" >> $M/ATTENTION; echo "$m" >> $H
fi
# A TIP THAT WAS OPENED AND NEVER VERDICTED IS REPORTED, ONCE (28/11, Victor).
#
# MEASURED: 03:11Z wrote "grading d6b73496 with waited-90s-build-sidecars-built", 03:24Z moved to 848d9ce1, and
# d6b73496 got NO line at all - no green, no red, no NO VERDICT, no SIGTERM line - while _orch/health-loop-run.out was
# 0 bytes with an mtime from hours earlier, i.e. the suite line was never reached. Some path between the grading line
# and the suite kills the shell without a word (a `set -u` exit, a kill the trap cannot see, a restart mid-write), and
# no amount of reading the code found it. So the loop no longer relies on understanding that path: it RECORDS the tip
# it opened and, on the next pass, reports any tip that was left open. "superseded by <sha> before a verdict" is a
# verdict line: it says which tip was dropped and by what.
wa_health_open_note() { # <current-sha>  -> a line on stdout when a previous tip was left open
  local now=${1:-} open="$M/_orch/health-open" prev
  [ -r "$open" ] || return 0
  prev=$(head -1 "$open" 2>/dev/null | tr -d '[:space:]')
  [ -n "$prev" ] || { rm -f "$open"; return 0; }
  if [ "$prev" != "$now" ]; then
    printf '%s NO VERDICT: superseded by %s before a verdict (opened, graded or resolving, and the loop moved on - see _orch/health-loop-run.out)\n'       "${prev:0:8}" "${now:0:8}"
  fi
  rm -f "$open"
}

G="env -u GIT_DIR -u GIT_INDEX_FILE -u GIT_WORK_TREE git -C $C"
GREEN=$(cat $M/_orch/health-green 2>/dev/null); KNOWN=" $(cat $M/_orch/health-known 2>/dev/null) "
# A UNIT RESTART IS THE MOST COMMON KILLER, AND IT USED TO BE INVISIBLE. systemd stops the unit with SIGTERM to the
# whole cgroup; the loop died mid-suite and the handover kept a "grading ... - resolving" line with no verdict, which
# read as "stuck" for 30+ minutes. This trap writes what happened, with the elapsed time, before the process goes.
TIP_STARTED=0; TIP_SHA=""
wa_health_on_term() {
  local took=0 what
  # MEASURED 02:29Z, the first time this trap fired: it printed "<sha>  NO VERDICT after 0s: this loop was TERMINATED
  # (SIGTERM) while - a unit restart ..." - an empty sha gave a double space and the word "while" hung with nothing
  # after it, because the signal arrived BETWEEN tips, when TIP_SHA is empty. A message that reads as half a sentence is
  # the same failure as no message: say plainly what was interrupted, or that nothing was.
  if [ "${TIP_STARTED:-0}" -gt 0 ] 2>/dev/null; then took=$(( $(date +%s) - TIP_STARTED )); fi
  if [ -n "${TIP_SHA:-}" ] && [ "$took" -gt 0 ]; then
    what="while grading ${TIP_SHA:0:8} (${took}s into the attempt)"
  elif [ -n "${TIP_SHA:-}" ]; then
    what="while grading ${TIP_SHA:0:8}"
  else
    what="between tips - no tip was being graded"
  fi
  echo "$(date -u +%H:%MZ) orch(health): NO VERDICT: this loop was TERMINATED (SIGTERM) ${what} - a unit restart or an explicit kill ended the run" >> $H
  exit 143
}
trap wa_health_on_term TERM INT

while true; do
  wa_factory_refresh_self "$0" "$@"
  $G fetch -q origin; N=$($G rev-parse origin/main)
  # THE TIP IS CLAIMED HERE, NOT AFTER RESOLUTION (28/11). Measured 02:48Z: a restart caught the loop while it was
  # resolving 4bc7b430 - fifteen minutes of legitimate work - and the trap said "between tips - no tip was being
  # graded", because TIP_SHA was only set after resolution. Resolution IS grading; a reader must not be told otherwise.
  OPEN_NOTE=$(wa_health_open_note "$N")
  if [ -n "$OPEN_NOTE" ]; then echo "$(date -u +%H:%MZ) orch(health): $OPEN_NOTE" >> $H; fi
  TIP_SHA="$N"; TIP_STARTED=$(date +%s)
  if [ "$N" = "$(cat $M/_orch/health-last 2>/dev/null)" ]; then
    # A TIP LEFT "NOT JUDGED: STOPPED" IS MEASURED AGAIN ONCE (amendment 02/12 12:46Z): a run stopped by a unit
    # restart or a newer run judged nothing about main, and "the next landing happens to come" is not an answer.
    # Once, named, and never in a loop - a tip that stops twice waits for a hand. "environment" is a hand's job
    # and is never retried here (it already has its item and its line).
    if jq -e '.verdict == "not judged" and .not_judged_because == "stopped"' "$M/main-health.json" >/dev/null 2>&1 \
       && [ ! -f "$M/_orch/health-retried-${N:0:8}" ]; then
      : > "$M/_orch/health-retried-${N:0:8}"
      echo "$(date -u +%H:%MZ) orch(health): re-measuring ${N:0:8} once: the last run was stopped, so nothing judged it" >> $H
    else
      sleep 300; continue
    fi
  fi
  # A COLD STAGE NEEDS MORE THAN THE DEFAULT BOUND (28/11: every tip NOT GRADED while c1fcda27 WAS published).
  # MEASURED: the release resolver, asked for a tip whose bundle is on GitHub, stops its digest scan at
  # WA_NODE_RELEASE_DIGEST_SECONDS and answers "no release" - and the default is 20 s. The SAME call with 60 s
  # resolved the published bundle in 76 s, no build. This loop's fallback is a fifteen-minute cargo build, so a
  # longer scan is the cheap answer; a warm stage is unaffected because it answers before the scan runs.
  export WA_NODE_RELEASE_DIGEST_SECONDS=${WA_NODE_RELEASE_DIGEST_SECONDS:-120}
  # NOT IN A COMMAND SUBSTITUTION (28/11). wa_main_binary names the step it used by EXPORTING WA_MAIN_BINARY_STEP,
  # and `WA_BIN=$(wa_main_binary ...)` runs it in a subshell, so the export died and every graded line read
  # "with unknown" - measured 00:53Z on a tip that WAS graded: "grading 242e69c4 with unknown (pinned/.../wa)".
  # The binary goes to a file and is read back, so the step survives in this shell, where the line is written.
  # SAY THAT A GRADING IS UNDER WAY (28/11). Resolving a binary takes from seconds to fifteen minutes (a cold build),
  # and until it answers the handover is SILENT - measured 01:23Z to 01:30Z: a build was running for the tip and the
  # only way to know was `ps`. A reader must not have to inspect processes to tell "working" from "stuck": the first
  # line says the grading started and on what, the second one says what answered.
  echo "$(date -u +%H:%MZ) orch(health): grading ${N:0:8} - resolving a binary of this tip (its own bundle, else one covering its compiled inputs, else waiting for its publish)" >> $H
  WA_BIN=""
  if ! wa_main_binary "$N" > "$M/_orch/health-binary.out" 2> "$M/_orch/health-binary.err"; then
    echo "$(date -u +%H:%MZ) orch(health): NOT GRADED for ${N:0:8}: no binary of main's own (the installed one is not used)" >> $H
    # A WATCHDOG THAT NEVER BARKS IS WORSE THAN NONE: one ungraded tip can be a release still publishing, two in
    # a row is a resolver that cannot see anything, and that must reach the operator instead of scrolling by in
    # HANDOVER (27/11: every tip from 18:23 to 18:34 was NOT GRADED and nothing said so).
    if ! n=$(wa_note_ungraded "$N" $M/_orch); then
      m="$(date -u +%H:%MZ) WATCHDOG: health has not graded the last $n tips (newest ${N:0:8}) - the loop is blind, not idle"
      echo "$m" >> $M/ATTENTION; echo "$m" >> $H
    fi
    sleep 300; continue
  fi
  # READ BACK HERE, in the shell that writes the line, so WA_MAIN_BINARY_STEP (exported by the lib) is still set.
  WA_BIN=$(head -1 "$M/_orch/health-binary.out" 2>/dev/null)
  wa_note_graded $M/_orch
  # WHICH STEP GAVE THE BINARY, on the line that records the grading, so "graded" is never mistaken for "built".
  echo "${N}" > "$M/_orch/health-open"
  echo "$(date -u +%H:%MZ) orch(health): grading ${N:0:8} with ${WA_MAIN_BINARY_STEP:-unknown} (${WA_BIN})" >> $H
  # The lib that produced that binary, named: a grading line is evidence only if a reader can tell WHICH factory said it.
  echo "$(date -u +%H:%MZ) orch(health): factory lib $(stat -c %y "$HERE/lib/main-binary.sh" 2>/dev/null | cut -d. -f1)${FACTORY_NOTE:+  [$FACTORY_NOTE]}" >> $H
  export WA_BIN
  # A LOCK WAIT IS NOT SILENCE, IT IS A WAIT WITH A HOLDER (28/11). Measured 02:14Z: the tip 8b8b6400 had been
  # "resolving" for 39 minutes because .suite.lock was held by an unrelated job (a row run for diff-card-reads), and
  # nothing in the handover said so - the reader could only have learned it from `fuser`. Name the holder before waiting.
  SUITE_LOCK=$M/.suite.lock
  if [ -e "$SUITE_LOCK" ] && command -v fuser >/dev/null 2>&1; then
    HOLDERS=$(fuser "$SUITE_LOCK" 2>/dev/null | tr -s ' ' ' ' | sed 's/^ //;s/ $//')
    if [ -n "$HOLDERS" ]; then
      echo "$(date -u +%H:%MZ) orch(health): ${N:0:8} waiting for the suite lock ($SUITE_LOCK held by pid $HOLDERS) before the rows can start" >> $H
    fi
  fi
    # THE BUDGET MUST BE BIGGER THAN ONE RUN (28/11). MEASURED: the last full suite on this node (553 checks,
  # 407 passed) reported seconds=1491 in main-health.json - 24.9 minutes - and the run for d6b73496 passed the old
  # 2400 s default and was killed at 2936 s (HANDOVER 03:52Z: "NO VERDICT after 2936s: the suite hit its 2400s
  # budget"). A budget 1.6x a normal run is not a watchdog, it is a coin flip: the tip gets an honest "hit its
  # budget" line and no verdict. 3600 s is 2.4x the measured run, which leaves room for a loaded node without letting a
  # truly hung suite sit for an hour and a half.
  # TWO NUMBERS, ONE LOOP, and they are not the same question (28/11): SUITE_BUDGET bounds how long ONE health run may
  # take (3600 s), while the refresh at the top of this iteration decides which BYTES that run uses. A landing is
  # therefore picked up within one budget, never mid-run - and if the clone cannot be refreshed, the line the helper
  # writes ("factory: refresh failed, still running ...") is what says so instead of a silent stale loop.
  SUITE_BUDGET=${WA_HEALTH_SUITE_SECONDS:-3600}
  # THE TIP THIS LOOP CLAIMED IS THE TIP THAT MUST BE GRADED (28/11): without --sha the suite graded the
# checkout's local main, which lags, and the verdict named a commit nobody had measured.
  timeout "$SUITE_BUDGET" bash $C/scripts/main-health.sh --sha "$N" > $M/_orch/health-loop-run.out 2>&1; RC=$?
  TOOK=$(( $(date +%s) - TIP_STARTED ))
  # ONE LINE, ALWAYS. When the suite did not produce a readable verdict - killed, out of space, lock, budget - the reason
  # is named here instead of leaving the "resolving" line as the last word for half an hour.
  # THE JSON DECIDES (28/11): rc=1 with a readable report is MAIN RED, and its rows must reach the attribution below.
  # Only a report that cannot be read is a tip with no verdict at all.
  if ! jq -e . $M/main-health.json >/dev/null 2>&1; then
    rm -f "$M/_orch/health-open"
    echo "$(date -u +%H:%MZ) orch(health): $(wa_health_verdict_line "$N" "$RC" "$TOOK" "$M/_orch/health-loop-run.out" "$M/main-health.json" "$SUITE_BUDGET")" >> $H
    TIP_STARTED=0
    sleep 300; continue
  fi
  S=$(jq -r .sha $M/main-health.json); echo $S > $M/_orch/health-last
  # A RECORD THAT IS NOT A JUDGEMENT IS NOT MAIN RED (mission health-verdict-has-one-owner, 02/12). An environment
  # break, a stopped run or a lost binary writes `verdict: "not judged"` with its reason; rerunning ITS rows one at a
  # time is exactly the two hours of 02/12 (511 rows, every one excused). One line, no loop, and the tip stays open.
  V=$(jq -r '.verdict // ""' $M/main-health.json)
  if [ "$V" = "not judged" ]; then
    rm -f "$M/_orch/health-open"
    echo "$(date -u +%H:%MZ) orch(health): ${S:0:8} NOT JUDGED: $(jq -r '.reason // "no reason recorded"' $M/main-health.json | cut -c1-200) (no row is rerun: this is not a verdict about main)" >> $H
    TIP_STARTED=0
    sleep 300; continue
  fi
  R=$(jq -r '.failed[]?.row' $M/main-health.json | sort -u)
  STILL=""; for r in $R; do
    case "$KNOWN" in *" $r "*) continue;; esac
    L=$(cut -d' ' -f1 /proc/loadavg)
    if WA_BIN="$WA_BIN" bash $M/_orch/rerun-row.sh $r $S > $M/_orch/health-rerun-$r.log 2>&1; then
      printf '%s\t%s\t%s\t%s\n' "$(date -u +%FT%H:%MZ)" "$r" "hl-${S:0:8}" "load $L" >> $M/_orch/flaky.tsv
    else STILL="$STILL$r "; fi
  done
  if [ -z "$STILL" ]; then echo $S > $M/_orch/health-green; GREEN=$S
    rm -f "$M/_orch/health-open"
    echo "$(date -u +%H:%MZ) orch(health): ${S:0:8} $(jq -r '"\(.counts.passed)/\(.counts.checks)"' $M/main-health.json) green (${TOOK}s; reds rerun green: $(echo $R))" >> $H
  else
    P=$M/_orch/REVERT-PROPOSAL-${S:0:8}.txt
    { echo "new red on ${S:0:8} (still red alone): $STILL"; echo "last green: ${GREEN:0:8}"; echo "landings since:"; $G log --first-parent --format='%h %s' ${GREEN:-$S~1}..$S; } > $P
    rm -f "$M/_orch/health-open"
    echo "$(date -u +%H:%MZ) orch(health): MAIN RED on ${S:0:8} after ${TOOK}s: $STILL -> $P (attribute + propose revert)" >> $H
    # 4a (11/12): WHEN THE MACHINE MAY UNDO IT. The row is still red alone, so the only question left is WHICH
    # landing did it - and that is a rule only when there is exactly one candidate. With two, attributing is a
    # judgement (docs/FACTORY.md names who makes it), and reverting the wrong landing costs more than a red that
    # waits for that judgement. WA_HEALTH_REVERT=land arms this; the default proposes, so landing this file changes
    # nothing on the node until the swap turns it on.
    if [ "$(wa_health_revert_mode)" = land ]; then
      if CAND=$(wa_health_revert_candidate "$C" "${GREEN:-}" "$S" 2>"$M/_orch/health-revert-why"); then
        ROW=$(printf '%s' "$STILL" | awk '{print $1}')
        if OUT=$(wa_health_revert_land "$C" "$CAND" "$ROW" "bash $M/_orch/rerun-row.sh $ROW" "$S"); then
          echo "$(date -u +%H:%MZ) orch(health): MAIN RED on ${S:0:8}: reverting ${CAND:0:12} through the queue ($(printf '%s' "$OUT" | tail -1 | cut -c1-160))" >> $H
        else
          echo "$(date -u +%H:%MZ) orch(health): MAIN RED on ${S:0:8}: the revert of ${CAND:0:12} was NOT taken ($(printf '%s' "$OUT" | tail -1 | cut -c1-160)); the proposal stands" >> $H
        fi
      else
        echo "$(date -u +%H:%MZ) orch(health): MAIN RED on ${S:0:8}: not reverted - $(tail -1 "$M/_orch/health-revert-why" 2>/dev/null | cut -c1-200)" >> $H
      fi
    fi
  fi
  TIP_STARTED=0
  sleep 60
done
