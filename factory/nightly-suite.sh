#!/usr/bin/env bash
# THE NIGHTLY FULL SUITE (Victor, 28/11): scripts/test.sh once a night, no parallel width, behind the suite
# lock, ADVISORY - it reports and nothing waits on it.
#
# Why it exists: the full gate is 431 rows and, measured four times on this node (the archives under
# ~/.wasm-agent/main-health/rows), it costs 2403 s quiet and up to 4049 s while other missions build into
# the shared target - 39 to 67 minutes. Nothing ran it on a schedule (checked 28/11: the only relevant unit
# was orch-health-loop, which runs fast.sh on main's tip), so the cost archive only ever held a table per
# release, never a trend.
#
# THE RULES THIS SCRIPT IS:
#   1. NO PARALLEL WIDTH. One suite at a time and each row alone (WA_GATE_JOBS=1, which test.sh applies to
#      cargo jobs and test threads): the loaded runs above are exactly what width plus a busy node looks
#      like, and a nightly number that moves with the load tells nobody anything.
#   2. BEHIND THE SUITE LOCK, and never in front of it: if the rows are running, the night is
#      SKIPPED BY NAME in the log rather than queued behind an hour of somebody else's work.
#   3. ADVISORY. The unit exits 0 whatever the suite says, because a red suite is a verdict to read, not a
#      unit failure to restart; systemd retrying it would only add a second run nobody asked for.
#   4. EVERY RUN SAYS WHAT IT COST: nightly-<stamp>.log holds the output, nightly.json the verdict
#      {at, sha, rc, seconds, log} so a machine can read the trend.
#
# FOUR RULES ADDED 02/12 (nightly-real-home-guard), because an installer row wrote the REAL home on 01/12 and
# the nightly was about to run the same ~25 test-deploy-* rows every night:
#
#   5. THE WRAPPER GUARDS THE REAL HOME ITSELF. A real_home_snapshot - sha256, or the word that says why there
#      is no hash - of the eight files an install writes into the operator's home, taken BEFORE the first row
#      and AFTER the last. The real home is resolved from the ACCOUNT (getent passwd via
#      factory/lib/scratch-home.sh), never from $HOME: a row with a private HOME still writes the operator's
#      files if it resolves them the same way. Hash only - contents never reach the log, the state dir or this
#      file (that env file holds secrets). WA_REAL_HOME_PASSWD (a passwd-format file) is the ONE override and
#      only the row sets it, so a fixture can point the guard at its own scratch home.
#      AND WHAT APPEARED: the top level of the home is compared too (names only), because 1,464 wa-heat*/wa-seed*
#      directories and 228 .wa-copied-notice files arrived while nothing looked there. A new entry is REPORTED
#      (home.new_entries: count, first 20 names, truncated) and is NOT a timer-disable - only the eight tracked
#      files moving is.
#      ANY difference -> result "REAL HOME TOUCHED" naming the files, and the wrapper disables its OWN timer
#      (systemctl --user disable --now <timer>) so the next night cannot touch the same files again unseen.
#   6. IT YIELDS TO THE LOCK'S REAL OWNERS. main-health takes $missions/.suite.lock after every landing, and so
#      do drive.sh's land and preflight: that is work somebody is waiting on, this is not. When one of them has
#      been WAITING on the lock for more than WA_NIGHTLY_YIELD_AFTER (300 s), the wrapper stops its rows,
#      records "yielded" with the waiter's pid, and frees the lock.
#      WAITER DETECTION, named: scripts/lib/lock-wait.sh's wa_lock_waiter_pids, which reads /proc/locks and
#      takes the rows the kernel marks '->' as queued. lslocks cannot answer it (it lists the HOLDER only), and
#      /proc/locks is matched on the inode's last colon-separated field because the device printed there is a
#      btrfs subvolume's and not st_dev (both measured, scripts/lib/lock-wait.sh records them). A row probe
#      blocks a real flock on the lock file and shows both factory shapes as '-> FLOCK ADVISORY WRITE <pid>'
#      (factory/test-nightly-suite.sh).
#   7. IT STOPS ITSELF AT 06:00 LOCAL (WA_NIGHTLY_STOP_AT, BRT on this node), recorded as "budget_hit_0600" and
#      not as red: a night that runs into the morning measures the morning's load, and main-health needs the
#      lock before people are awake. WA_NIGHTLY_SECONDS stays the hard wall behind it.
#   8. THE VERDICT CARRIES A ROW TABLE: name/status for EVERY row the gate ran, read from the gate's own
#      per-row record (scripts/lib/gate-timing.sh writes one TSV line per gate_run child) rather than parsed
#      back out of the log, which a row's own output would pollute. GATE_TIMINGS_TSV points at the state dir,
#      so a nightly also stops overwriting the clone's .git/wa-gate-check-timings.tsv. The table is
#      nightly-<stamp>.rows (name<TAB>green|red) and the same items in nightly.json under rows.items, so the
#      morning read - green, red, did-not-run - costs one jq. "did not run" is measured against the row list of
#      the newest COMPLETE run (nightly-rows-plan.tsv): the gate does not publish its plan, and a stopped run
#      cannot name what it never reached, so where no complete run exists the count is null and its reason is
#      named instead of guessed. WHAT IT DOES NOT COVER, measured 02/12: the gate also runs rows INLINE
#      (319 "$BIN" invocations, ~230 of them not under gate_run), and those are in no per-row record, so the
#      table is "every row the gate ran through gate_run/run_proof_fixture" plus the log's own last lines
#      (log_tail) for the row that stopped it. A wider table needs test.sh to record its inline rows, which is
#      a change to the gate, not to this wrapper.
#
# THE ONE ENDING THAT IS NOT THE END: a nightly stopped from outside (systemctl stop, a reboot, a person) runs the
# SAME ending through the TERM/INT trap - stop the rows, then the after-snapshot, the compare, the new entries, the
# timer and the verdict - because a night killed mid-install is the one that was writing the home when it died.
#
# Exit status is always 0 (rule 3). Everything a reader needs is nightly.json.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)

# ---------------------------------------------------------------- the real home's guard list, ONE OWNER
# The installer's own list is lua/core/font_setup.lua: M.FONTS is the three faces it copies into
# M.font_dir("linux", home) = <home>/.local/share/fonts, and factory/test-nightly-suite.sh asserts the three
# names below are still the ones that Lua file declares, so this list cannot drift from the installer.
real_home_paths() {
  cat <<'PATHS'
.config/systemd/user/wa-sentinel.service
.wasm-agent/env
.profile
.bashrc
.zshrc
.local/share/fonts/waIcons-Regular.ttf
.local/share/fonts/JetBrainsMono-Regular.ttf
.local/share/fonts/JetBrainsMono-Bold.ttf
PATHS
}

tree=${WA_NIGHTLY_TREE:-$HOME/wasm-agent/checkout}
state=${WA_NIGHTLY_STATE:-$HOME/.wasm-agent/main-health}
missions=${WA_MISSIONS:-$HOME/Work/missions}
lock=${WA_SUITE_LOCK:-$missions/.suite.lock}
budget=${WA_NIGHTLY_SECONDS:-7200}
nice_level=${WA_NIGHTLY_NICE:-10}
stop_at=${WA_NIGHTLY_STOP_AT:-06:00}
yield_after=${WA_NIGHTLY_YIELD_AFTER:-300}
poll=${WA_NIGHTLY_POLL:-20}
timer=${WA_NIGHTLY_TIMER:-orch-nightly-suite.timer}
passwd_db=${WA_REAL_HOME_PASSWD:-}

# The account's home is the operator's; scratch-home.sh is the ONE owner of that derivation (27/11 rule), and
# this file only layers the fixture override in front of it.
# shellcheck source=lib/scratch-home.sh
. "$here/lib/scratch-home.sh" 2>/dev/null || true
# The one owner of "who is queued on a file lock": rule 6.
# shellcheck source=lock-wait.sh
. "$here/../scripts/lib/lock-wait.sh" 2>/dev/null || true

nightly_real_home() {
  local u=${SUDO_USER:-${USER:-}} h=''
  [ -n "$u" ] || u=$(id -un 2>/dev/null || echo victor)
  if [ -n "$passwd_db" ]; then
    [ -r "$passwd_db" ] || return 1
    h=$(awk -F: -v u="$u" '$1 == u { print $6; exit }' "$passwd_db" 2>/dev/null)
    [ -n "$h" ] || return 1
    printf '%s\n' "$h"
    return 0
  fi
  if declare -F wa_real_home >/dev/null 2>&1; then wa_real_home; return 0; fi
  h=$(getent passwd "$u" 2>/dev/null | cut -d: -f6)
  [ -n "$h" ] || h=/home/$u
  printf '%s\n' "$h"
}

# The two questions a person or a row asks this file without running a suite. They are answered HERE, below the
# functions they call, so a reader can run them and get an answer instead of a shell error.
case "${1:-}" in
  --print-real-home-paths) real_home_paths; exit 0 ;;
  --print-real-home) nightly_real_home || exit 1; exit 0 ;;   # a home it cannot resolve is not an answer
  '') ;;
  *) echo "refused(nightly): unknown argument: $1 (known: --print-real-home-paths, --print-real-home)" >&2; exit 2 ;;
esac

mkdir -p "$state" 2>/dev/null || true

stamp=$(date -u +%Y%m%dT%H%M%SZ)
log=$state/nightly-$stamp.log
verdict=$state/nightly.json
before=$state/nightly-$stamp.home-before
after=$state/nightly-$stamp.home-after
rows_tsv=$state/nightly-$stamp.rows.tsv
rows_table=$state/nightly-$stamp.rows
plan=$state/nightly-rows-plan.tsv
pgid_file=$state/nightly-$stamp.pgid
rc_file=$state/nightly-$stamp.rc

say() { echo "$(date -u +%Y-%m-%dT%H:%MZ) nightly: $*"; }

# A JSON string with the bytes that would break the line removed. Row names come from commands, so they are
# sanitized rather than trusted; a name that loses a character is still a name a reader can find.
jstr() { printf '%s' "$1" | tr -d '\000-\037' | sed 's/\\//g; s/"/'"'"'/g'; }
json_items_from_table() { awk -F'\t' 'BEGIN { first = 1 } { n = $1; s = $2; gsub(/\\/, "", n); gsub(/"/, "", n); if (!first) printf ","; printf "{\"name\":\"%s\",\"status\":\"%s\"}", n, s; first = 0 }' "$1"; }

# --------------------------------------------------------------------------------- the real-home snapshot
# sha256 hex, or one of the words that say WHY there is no hash. "absent" (the file is not there) is a
# different fact from "unreadable" (it is there and this user cannot read it), and reporting the second as the
# first would be the quiet lie this guard exists to stop.
nightly_hash() {
  local f=$1 out=''
  [ -e "$f" ] || { printf 'absent'; return 0; }
  [ -f "$f" ] || { printf 'not_a_file'; return 0; }
  [ -r "$f" ] || { printf 'unreadable'; return 0; }
  if command -v sha256sum >/dev/null 2>&1; then
    out=$(sha256sum -- "$f" 2>/dev/null | cut -d' ' -f1)
  elif command -v shasum >/dev/null 2>&1; then
    out=$(shasum -a 256 -- "$f" 2>/dev/null | awk '{ print $1 }')
  else
    printf 'nohasher'; return 0
  fi
  case "$out" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) printf '%s' "$out" ;;
    *) printf 'unreadable' ;;
  esac
}

real_home_snapshot() {  # <real home> <out file>: one line "<hash><TAB><relative path>", contents never read out
  local home=$1 out=$2 p
  : > "$out" || return 1
  real_home_paths | while IFS= read -r p; do
    [ -n "$p" ] || continue
    printf '%s\t%s\n' "$(nightly_hash "$home/$p")" "$p" >> "$out"
  done
  [ -s "$out" ]
}

home_changed_paths() {  # <before> <after> -> "<before><TAB><after><TAB><path>" for every difference
  awk -F'\t' 'NR == FNR { b[$2] = $1; next } ($2 in b) && b[$2] != $1 { print b[$2] "\t" $1 "\t" $2 }' "$1" "$2"
}

# ------------------------------------------------------------------------------------- the stop line (06:00)
nightly_stop_epoch() {
  local at=$1 now today
  now=$(date +%s)
  case "$at" in
    @*) case "${at#@}" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "${at#@}"; return 0 ;;
  esac
  case "$at" in
    [0-2][0-9]:[0-5][0-9]) ;;
    *) return 1 ;;
  esac
  today=$(date -d "$at" +%s 2>/dev/null) || return 1
  case "$today" in ''|*[!0-9]*) return 1 ;; esac
  [ "$today" -gt "$now" ] || today=$(( today + 86400 ))
  printf '%s' "$today"
}

stop_suite() {  # [pgid]: SIGTERM the suite's whole process group, SIGKILL if it does not go
  local pgid=${1:-} i=0
  # The group's pid is read from the file when the caller does not have it, because the TERM trap below is armed
  # before the suite starts: a signal in that window must still reach the rows (measured 02/12: a signal that
  # arrived before the trap existed killed the wrapper and left the fixture suite running in its own session).
  [ -n "$pgid" ] || pgid=$(cat "$pgid_file" 2>/dev/null || echo '')
  if [ -z "$pgid" ]; then [ -n "${suite_pid:-}" ] && kill -TERM "$suite_pid" 2>/dev/null; return 0; fi
  kill -TERM -- "-$pgid" 2>/dev/null
  while [ "$i" -lt 30 ] && kill -0 "$pgid" 2>/dev/null; do sleep 1; i=$(( i + 1 )); done
  kill -0 "$pgid" 2>/dev/null && kill -KILL -- "-$pgid" 2>/dev/null
  return 0
}

# --------------------------------------------------------------------------- THE END OF A RUN, ONCE
# The after half of rule 5, the top-level entries rule 5 now also asks for, the row table of rule 8, the timer and
# the verdict. It is a function because it has TWO callers: the end of a night that finished, and on_signal (armed
# further down, before the suite starts) - and the second is the path Fable's first amend is about: a night killed
# mid-install used to end without looking at the home it had just been writing.
finish() {  # <the result this ending gives: ok|red|budget_hit|budget_hit_0600|yielded|stopped_from_outside>
  local suite_end=$1 result_json changed='' changed_lines='' equal_json=null timer_json=null
  result=$suite_end; suite_result=$suite_end
  local checked=false changed_known=false

  # RULE 5, after half. A run that ended before its before-snapshot exists says NOT CHECKED: claiming "unchanged"
  # for a home nobody looked at is the quiet lie this guard exists to stop, in either direction.
  if [ "${before_ready:-no}" = yes ] && [ -s "$before" ]; then
    if real_home_snapshot "$real_home" "$after"; then
      changed_lines=$(home_changed_paths "$before" "$after")
      changed=$(printf '%s\n' "$changed_lines" | grep -c . || true); : "${changed:=0}"
      checked=true; changed_known=true
    else
      say "real home $real_home: the after-snapshot could not be written to $after - the guard cannot answer, so it says TOUCHED and stops the timer"
      changed='?'; checked=true; changed_known=true
    fi
  else
    say "real home $real_home: this run ended before its before-snapshot was taken, so the home is NOT CHECKED - not unchanged"
  fi
  if [ "$changed_known" = true ]; then
    case "$changed" in 0) equal_json=true ;; *) equal_json=false ;; esac
  fi

  # RULE 5's third question (Fable, 02/12): WHAT APPEARED at the top of the home. The eight files above are the ones
  # an install writes over; 1,464 wa-heat*/wa-seed* directories and 228 .wa-copied-notice files arrived unseen
  # because nobody compared the top level. Names only, and the first 20 with the rest counted.
  local entries_json='{"count":null,"names":[],"truncated":false,"known":false}' entries_after='' new_lines=''
  local new_count='' names_json='' truncated=false
  if [ "${entries_before_ready:-no}" = yes ]; then
    if entries_after=$(ls -A -- "$real_home" 2>/dev/null | LC_ALL=C sort); then
      new_lines=$(LC_ALL=C comm -13 <(printf '%s\n' "$entries_before") <(printf '%s\n' "$entries_after") | grep -v '^$' || true)
      new_count=$(printf '%s\n' "$new_lines" | grep -c . || true); : "${new_count:=0}"
      names_json=$(printf '%s\n' "$new_lines" | grep . | head -20 | awk 'BEGIN { first = 1 } { n = $0; gsub(/\\/, "", n); gsub(/"/, "", n); if (!first) printf ","; printf "\"%s\"", n; first = 0 }')
      [ "$new_count" -gt 20 ] && truncated=true
      entries_json=$(printf '{"count":%s,"names":[%s],"truncated":%s,"known":true}' "$new_count" "$names_json" "$truncated")
      if [ "$new_count" -gt 0 ]; then
        say "real home $real_home: $new_count new top-level entries appeared while the rows ran"
        printf '%s\n' "$new_lines" | grep . | head -20 | while IFS= read -r entry; do say "  new: $entry"; done
      fi
    fi
  fi

  # RULE 8: the row table, from the gate's own record.
  : > "$rows_table"
  if [ -s "$rows_tsv" ]; then
    awk -F'\t' '
      NF >= 3 {
        cmd = ""
        for (i = 3; i <= NF; i++) cmd = cmd (i > 3 ? " " : "") $i
        n = split(cmd, tok, " "); name = ""
        for (i = 1; i <= n; i++) if (tok[i] ~ /^scripts\/test-/) { name = tok[i]; break }
        if (name == "") for (i = 1; i <= n; i++) if (tok[i] ~ /^scripts\//) { name = tok[i]; break }
        if (name == "") { name = cmd; gsub(/["\t]/, "", name); if (length(name) > 120) name = substr(name, 1, 120) }
        gsub(/["\\]/, "", name)
        print name "\t" ($2 == 0 ? "green" : "red")
      }' "$rows_tsv" >> "$rows_table"
  fi
  rows_ran=$(grep -c . "$rows_table" 2>/dev/null || true); : "${rows_ran:=0}"
  rows_green=$(awk -F'\t' '$2 == "green"' "$rows_table" 2>/dev/null | grep -c . || true); : "${rows_green:=0}"
  rows_red=$(awk -F'\t' '$2 == "red"' "$rows_table" 2>/dev/null | grep -c . || true); : "${rows_red:=0}"
  rows_not_run='null'; rows_not_run_note='unknown: the gate does not publish its plan and no complete earlier run is recorded to compare with'
  if [ -s "$plan" ]; then
    # The plan's first line is its own header (# complete run ...), so it is not a row that failed to run.
    rows_not_run=$(awk -F'\t' 'NR == FNR { ran[$1] = 1; next } $1 != "" && $1 !~ /^#/ && !($1 in ran) { print }' "$rows_table" "$plan" | grep -c . || true)
    : "${rows_not_run:=0}"
    rows_not_run_note="counted against the row list of the newest complete run ($(basename "$plan"))"
  fi
  if [ "$suite_end" = ok ] || [ "$suite_end" = red ]; then
    { printf '# complete run %s at %s (%s rows)\n' "$stamp" "${suitesha:0:8}" "$rows_ran"; awk -F'\t' '{ print $1 }' "$rows_table"; } > "$plan" 2>/dev/null || true
  fi

  # RULE 5, the consequence: on ANY difference the night disables its own timer, so tomorrow's run cannot touch the
  # same files again without a person having read the verdict.
  if [ "$changed_known" = true ] && [ "$changed" != '0' ]; then
    result='REAL HOME TOUCHED'
    say "REAL HOME TOUCHED: $changed of $(grep -c . "$before" 2>/dev/null || echo 0) paths under $real_home changed while the rows ran:"
    printf '%s\n' "$changed_lines" | while IFS=$'\t' read -r was now_is path; do
      [ -n "$path" ] && say "  $path ($(printf '%s' "$was" | cut -c1-12) -> $(printf '%s' "$now_is" | cut -c1-12))"
    done
    if command -v systemctl >/dev/null 2>&1; then
      systemctl --user disable --now "$timer" >/dev/null 2>&1
      disable_rc=$?
      if [ "$disable_rc" = 0 ]; then
        timer_json=$(printf '{"name":"%s","disabled":true,"rc":0,"command":"systemctl --user disable --now %s"}' "$(jstr "$timer")" "$(jstr "$timer")")
        say "timer disabled: systemctl --user disable --now $timer"
      else
        timer_json=$(printf '{"name":"%s","disabled":false,"rc":%s,"command":"systemctl --user disable --now %s"}' "$(jstr "$timer")" "$disable_rc" "$(jstr "$timer")")
        say "timer NOT disabled: systemctl --user disable --now $timer returned $disable_rc - a person has to do it"
      fi
    else
      timer_json=$(printf '{"name":"%s","disabled":false,"rc":null,"command":"systemctl --user disable --now %s","note":"systemctl is not on PATH"}' "$(jstr "$timer")" "$(jstr "$timer")")
      say "timer NOT disabled: systemctl is not on PATH"
    fi
  fi

  say "finished: $result in ${took:-0}s (rc=${rc:-none}, suite $suite_result), $rows_green green / $rows_red red rows, log $(basename "$log")"

  result_json=$(printf '"home":{"real":"%s","before":"%s","after":"%s","checked":%s,"equal":%s,"changed":[%s],"new_entries":%s}' \
    "$(jstr "$real_home")" "$(jstr "$before")" "$(jstr "$after")" "$checked" "$equal_json" \
    "$(printf '%s\n' "$changed_lines" | awk -F'\t' 'BEGIN { first = 1 } NF >= 3 { if (!first) printf ","; printf "\"%s\"", $3; first = 0 }')" "$entries_json")
  if [ -n "${yield_pid:-}" ]; then waiter_json="\"$yield_pid\""; else waiter_json=null; fi
  local stop_json rows_json log_tail_json
  stop_json=$(printf '"stop":{"reason":"%s","stop_at":"%s","waiter":%s,"waited_seconds":%s,"waiter_detection":"%s","budget_seconds":%s,"yield_after_seconds":%s}' \
    "$(jstr "${stop_reason:-finished}")" "$(jstr "${stop_clock:-}")" "$waiter_json" "${yield_waited:-null}" "${waiter_detection:-unknown}" "$budget" "$yield_after")
  rows_json=$(printf '"rows":{"ran":%s,"green":%s,"red":%s,"did_not_run":%s,"did_not_run_note":"%s","table":"%s","source":"GATE_TIMINGS_TSV, one line per gate_run child (scripts/lib/gate-timing.sh)","items":[%s]}' \
    "$rows_ran" "$rows_green" "$rows_red" "$rows_not_run" "$(jstr "$rows_not_run_note")" "$(jstr "$rows_table")" "$(json_items_from_table "$rows_table")")
  log_tail_json=$(tail -40 "$log" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -6 | while IFS= read -r line; do printf '%s\n' "$(jstr "$line" | cut -c1-200)"; done | awk 'BEGIN { first = 1 } { if (!first) printf ","; printf "\"%s\"", $0; first = 0 }')

  printf '{"at":"%s","sha":"%s","rc":%s,"result":"%s","suite_result":"%s","seconds":%s,"log":"%s","jobs":1,%s,%s,%s,"timer":%s,"log_tail":[%s]}\n' \
    "$stamp" "$suitesha" "${rc:-null}" "$(jstr "$result")" "$(jstr "$suite_result")" "$took" "$(jstr "$log")" \
    "$result_json" "$rows_json" "$stop_json" "$timer_json" "$log_tail_json" > "$verdict"
  return 0
}

# -------------------------------------------------------------------------------------------------- flow
suitesha=$(git -C "$tree" rev-parse HEAD 2>/dev/null || echo unknown)
result=''; reason=''; changed=0; changed_lines=''

refuse() {  # <result> <reason> <extra json, or empty>
  result=$1; reason=$2
  printf '{"at":"%s","sha":"%s","result":"%s","reason":"%s"%s}\n' "$stamp" "$suitesha" "$(jstr "$1")" "$(jstr "$2")" "${3:-}" > "$verdict"
}

if [ ! -f "$tree/scripts/test.sh" ]; then
  say "refused(no_suite): $tree/scripts/test.sh is not there - nothing was run"
  refuse refused no_suite ",\"tree\":\"$(jstr "$tree")\""
  exit 0
fi

real_home=$(nightly_real_home 2>/dev/null) || real_home=''
if [ -z "$real_home" ] || [ ! -d "$real_home" ]; then
  # The guard is the reason this wrapper exists, so a run that cannot take the snapshot does not run the rows
  # and say nothing: the nightly refuses by name, and the state dir keeps the reason.
  say "refused(real_home_unknown): the account's home could not be resolved${real_home:+ ($real_home)}, so the real home cannot be guarded - nothing was run"
  refuse refused real_home_unknown ",\"real_home\":\"$(jstr "${real_home:-}")\""
  exit 0
fi

# RULE 2. The lock is taken non-blocking for the WHOLE run (this process holds it on fd 9) and the holder is
# NAMED, so "skipped" can never be mistaken for "ran and found nothing". Held in this process rather than in a
# `flock` child, because yielding (rule 6) has to be able to free it.
# The lock is the whole point of rule 2, and a missing flock would read as "held" - so it is refused by name.
command -v flock >/dev/null 2>&1 || {
  say "refused(no_flock): flock is not on PATH, so $lock cannot be taken - nothing was run"
  refuse refused no_flock
  exit 0
}
if ! exec 9>>"$lock" 2>/dev/null; then
  say "refused(suite_lock_unopenable): cannot open $lock - nothing was run"
  refuse refused suite_lock_unopenable ",\"lock\":\"$(jstr "$lock")\""
  exit 0
fi
if ! flock -n 9; then  # "$lock" - this run's own lock, held on fd 9 until the run ends or yields
  holders=$(command -v fuser >/dev/null 2>&1 && fuser "$lock" 2>/dev/null | tr -s ' ' ' ' | sed 's/^ //;s/ $//')
  say "skipped(suite_lock_held): ${lock} is held${holders:+ by pid $holders} - the rows are running, and the night does not queue"
  refuse refused suite_lock_held ",\"holder\":\"$(jstr "${holders:-unknown}")\""
  exit 0
fi

if ! stop_epoch=$(nightly_stop_epoch "$stop_at"); then
  say "refused(bad_stop_at): WA_NIGHTLY_STOP_AT=$stop_at is neither HH:MM nor @<epoch> - nothing was run"
  refuse refused bad_stop_at ",\"stop_at\":\"$(jstr "$stop_at")\""
  exit 0
fi
now=$(date +%s)
until_stop=$(( stop_epoch - now ))
stop_clock=$(date -d "@$stop_epoch" +%H:%M 2>/dev/null || echo "$stop_at")

say "starting: $tree at ${suitesha:0:8}, no parallel width (WA_GATE_JOBS=1), budget ${budget}s, stop $stop_clock local (in ${until_stop}s), nice ${nice_level}"

# RULE 5, before half: the eight files, hashed, contents never read out.
: > "$log"
if ! real_home_snapshot "$real_home" "$before"; then
  say "refused(snapshot_failed): the before-snapshot of $real_home could not be written to $before - nothing was run"
  refuse refused snapshot_failed ",\"real_home\":\"$(jstr "$real_home")\""
  exit 0
fi
before_ready=yes
say "real home $real_home: before-snapshot $(basename "$before") hashed ($(grep -c . "$before" 2>/dev/null || echo 0) paths)"

# RULE 5's second question (Fable's third amend, 02/12): WHAT APPEARED at the top of the home. The eight files above
# are the ones an install WRITES OVER; 1,464 wa-heat*/wa-seed* directories and 228 .wa-copied-notice files arrived
# unseen because nothing compared the top level before and after. Names only - never the contents of an entry.
entries_before=''; entries_before_ready=no
if entries_before=$(ls -A -- "$real_home" 2>/dev/null | LC_ALL=C sort); then entries_before_ready=yes; fi

started=$(date +%s)
# RULE 8: the gate's own per-row record, into the state dir. GATE_TIMINGS_TSV is honoured by
# scripts/lib/gate-timing.sh and survives test.sh's environment fence (that fence unsets WA_*/WASM_AGENT_*
# only, which is why the name is spelled GATE_*).
export GATE_TIMINGS_TSV="$rows_tsv"
: > "$rows_tsv"

# A NIGHTLY STOPPED FROM OUTSIDE STOPS ITS ROWS **AND STILL CHECKS THE HOME** (Fable, 02/12, first amend). The trap
# used to write stopped_from_outside and exit without the after-snapshot - and a night killed mid-install is exactly
# the night whose rows were writing the home when the signal came. So the trap stops the suite's process group,
# reads what the suite said, and then runs the SAME ending a finished night runs (finish: after-snapshot, compare,
# new entries, timer, verdict). Armed before the suite starts, and stop_suite reads the group's pid from its own
# file, so the signal cannot arrive between "the suite exists" and "there is a trap to stop it".
pgid=''; suite_pid=''
stop_reason=''; yield_pid=''; yield_waited=''; waiter_detection=unknown; took=0; rc=''
on_signal() {
  stop_suite "$pgid"
  rc=$(cat "$rc_file" 2>/dev/null || echo '')
  took=$(( $(date +%s) - ${started:-$(date +%s)} ))
  stop_reason=signal
  say "stopped from outside (signal) after ${took}s - stopping the rows, then checking the home as usual"
  finish stopped_from_outside
  exit 143
}
trap on_signal TERM INT

# The suite runs in its OWN process group (setsid), because yielding or the 06:00 line has to stop every row it
# forked and not only the leader. --wait keeps the launching subshell alive for the whole run, so this wrapper
# can tell "still running" from "finished" without trusting the pgid file alone.
(
  exec 9>&-
  setsid --wait bash -c 'printf "%s" "$$" > "$1"; shift; exec "$@"' _ "$pgid_file" \
    nice -n "$nice_level" env WA_GATE_JOBS=1 CARGO_BUILD_JOBS=1 RUST_TEST_THREADS=1 GATE_TIMINGS_TSV="$GATE_TIMINGS_TSV" \
    timeout "$budget" bash -c 'cd "$1" && bash scripts/test.sh' _ "$tree"
  printf '%s' "$?" > "$rc_file"
) > "$log" 2>&1 &
suite_pid=$!

i=0
while [ "$i" -lt 100 ] && [ ! -s "$pgid_file" ] && kill -0 "$suite_pid" 2>/dev/null; do sleep 0.1; i=$(( i + 1 )); done
pgid=$(cat "$pgid_file" 2>/dev/null || echo '')

waiter_detection=unknown
if declare -F wa_lock_waiter_pids >/dev/null 2>&1; then waiter_detection=proc_locks_arrow; fi

declare -A waiter_since=()
stop_reason=''; yield_pid=''; yield_waited=''
while kill -0 "$suite_pid" 2>/dev/null; do
  now=$(date +%s)
  if [ "$now" -ge "$stop_epoch" ]; then stop_reason=budget_hit_0600; stop_suite "$pgid"; break; fi
  seen=''
  if [ "$waiter_detection" = proc_locks_arrow ]; then
    seen=$(wa_lock_waiter_pids "$lock" 2>/dev/null) || seen=''
    for p in $seen; do
      [ -n "${waiter_since[$p]:-}" ] || waiter_since[$p]=$now
      waited=$(( now - ${waiter_since[$p]} ))
      if [ "$waited" -ge "$yield_after" ] && [ -z "$yield_pid" ]; then
        yield_pid=$p; yield_waited=$waited; stop_reason=yielded; stop_suite "$pgid"
      fi
    done
  fi
  [ -n "$stop_reason" ] && break
  for p in ${!waiter_since[@]+${!waiter_since[@]}}; do
    case " $seen " in *" $p "*) ;; *) unset "waiter_since[$p]" ;; esac
  done
  sleep "$poll" 9>&- 2>/dev/null || true
done
wait "$suite_pid" 2>/dev/null
took=$(( $(date +%s) - started ))
rc=$(cat "$rc_file" 2>/dev/null || echo '')

# RULES 3 and 4: advisory exit, and a verdict a machine can read. 124 from timeout is named as a budget hit,
# not as a red suite - the two send a reader to different places.
if [ -n "$stop_reason" ]; then
  result=$stop_reason
  [ -n "$rc" ] || rc=''
else
  case "$rc" in
    0) result=ok ;;
    124) result=budget_hit ;;
    '') result=stopped ;;
    *) result=red ;;
  esac
fi
suite_result=$result

finish "$result"
rm -f "$pgid_file" "$rc_file" 2>/dev/null || true
exit 0
