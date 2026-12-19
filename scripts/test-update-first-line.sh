#!/usr/bin/env bash
# THE FIRST LINE NEVER WAITS FOR THE NETWORK, AND IT NAMES WHAT THIS NODE RUNS (C2, Fable 03/12; Victor 27/11:
# "instantaneous").
#
#   bash scripts/test-update-first-line.sh     # WA_BIN defaults to ~/.local/bin/wa (run read-only, this tree's Lua)
#
# WHAT WAS WRONG. /update asked updater.from_to({}) for its first line, and that runs a 5 s-bounded `git ls-remote`
# first: up to 5 s of nothing on a slow or dead network. `wa update` drew "checking for updates" at once but named no
# build, and its from/to line asked origin a SECOND time after the fast path had already been refused (3 s + 3 s
# measured with a hanging transport).
#
# THE FIXTURE: a scratch node whose origin is `ssh://blackhole.invalid/x.git` and whose ssh is GIT_SSH_COMMAND='sleep
# 3;:' - every connection hangs 3 s and fails, and nothing touches a real network. Lines are stamped in ms from just
# before the process starts (a pipe; no pty - script(1) is never used). Claims:
#   1. `wa update`: the FIRST line is on the pipe in < 300 ms (median of three starts) and is "from v0.1.3 (<installed>) -> checking for updates";
#   2. its from/to line follows after ONE bounded ask of origin, never two: the bound is the ask's own 5 s plus this box's
#      overhead for the same command (median of three runs against an origin that refuses at once) plus half an ask;
#   3. /update (lua/core/update_slash.lua, the code chat.lua runs, driven with a ui that stamps each line): the FIRST
#      line is the same text, in < 300 ms;
#   4. and its second line says origin did not answer, after one wait;
#   5. the WHOLE command - wa update and /update alike - costs that one bounded ask: the update itself does not ask
#      origin again (its source sync used to run an unbounded `git fetch`), it ends "not updated: origin did not
#      answer ..." (C2, Fable 03/12: one bounded ask for all of /update);
#   6. an origin that ANSWERS the ask and then stalls on the fetch is bounded too (120 s, WA_UPDATE_FETCH_SECONDS for the
#      row): "not updated: the fetch stopped after N s; nothing was changed." (Fable 03/12).
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WA_BIN="${WA_BIN:-$HOME/.local/bin/wa}"
BUDGET_MS="${BUDGET_MS:-300}"
HANG_S=3
# ONE ask of origin is bounded by the `timeout 5` in update.lua (the fake ssh sleeps, then says nothing, so git waits for the
# bound). The bounds below are RELATIVE (Fable 03/12): that 5 s, plus this box's own overhead for the same command -
# measured now, as the median of three runs against an origin that refuses AT ONCE (everything but the wait) - plus
# half an ask of slack. A second ask would cost a whole one more, so one and two stay apart on a loaded box too.
ASK_BOUND_MS=5000
SLACK_MS=$((ASK_BOUND_MS / 2))
checks=0
fail() { echo "FAIL test-update-first-line: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }
[ -x "$WA_BIN" ] || fail "no node binary at $WA_BIN"
BASE="$HOME/.wasm-agent/tmp"; mkdir -p "$BASE" || fail "cannot create $BASE"
S="$(mktemp -d "$BASE/update-first-line-XXXXXX")" || fail "no scratch directory"
TOKEN="wa-first-line-$$-$RANDOM"
cleanup() {
  # the hanging "ssh" is a sleep; wait it out rather than leave it behind
  for _ in $(seq 1 100); do
    grep -lsa "WA_ROW_TOKEN=$TOKEN" /proc/[0-9]*/environ >/dev/null 2>&1 || break
    sleep 0.1
  done
  rm -rf "$S"
}
trap cleanup EXIT

mkdir -p "$S/home" "$S/install"
git init -q "$S/wasm-agent"
( cd "$S/wasm-agent" && mkdir -p lua/core && printf 'local M = {}\nM.PRODUCT_VERSION = "0.1.3"\nreturn M\n' > lua/core/build_identity.lua \
  && git add -A && git -c user.name=t -c user.email=t@t commit -q -m one && git branch -q -M main \
  && git remote add origin ssh://blackhole.invalid/x.git ) || fail "fixture"
printf '%s\n' "$S/wasm-agent" > "$S/install/runtime-worktree.txt"
# a sentinel that answers preflight, so the update gets PAST its preconditions to where it would fetch: the whole
# command, not only its first lines, is what has to cost one bounded ask of origin
cat > "$S/install/wa-sentinel" <<'EOF'
#!/bin/sh
case "$1" in
  preflight) echo '{"schema":1,"ownership":"watcher_lifetime_lock","watcher":"running","watcher_pid":1,"capabilities":{"health_free":true,"atomic_deploy_dedupe":true},"pending_deploys":[],"inventory_verified":true}' ;;
  *) echo "stand-in sentinel: $*" >&2; exit 3 ;;
esac
EOF
chmod +x "$S/install/wa-sentinel"
printf 'commit=%s\n' "$(git -C "$S/wasm-agent" rev-parse HEAD)" > "$S/install/installed.txt"
SHORT="$(git -C "$S/wasm-agent" rev-parse HEAD | cut -c1-8)"
WANT="from v0.1.3 ($SHORT) -> checking for updates"

stamp() { while IFS= read -r line; do printf '%s %s\n' "$(( ($(date +%s%N) - T0) / 1000000 ))" "$line"; done; }
run_stamped() { # <out file> <args...>
  local out="$1"; shift
  T0=$(date +%s%N)
  ( cd / && env HOME="$S/home" WASM_AGENT_HOME="$S/home" WA_INSTALL_DIR="$S/install" WASM_AGENT_LUA_ROOT="$ROOT_DIR" \
      GIT_SSH_COMMAND="sleep $HANG_S;:" WA_RELEASE_FEED=off WA_UPDATE_CHECK_TRANSPORT=none WA_ROW_TOKEN="$TOKEN" ${EXTRA_ENV:-} \
      timeout 20 "$WA_BIN" "$@" 2>&1; echo "__end__ rc=$?" ) | stamp > "$out"
}
# <args...> -> "<ms> <first line>" of a run cut at 1 s: a SAMPLE of the first line only (three are taken and the median
# is judged, so one cold start on a busy box is reported, not mistaken for the product; every sample is printed).
sample_first() {
  T0=$(date +%s%N)
  ( cd / && env HOME="$S/home" WASM_AGENT_HOME="$S/home" WA_INSTALL_DIR="$S/install" WASM_AGENT_LUA_ROOT="$ROOT_DIR" \
      GIT_SSH_COMMAND="sleep $HANG_S;:" WA_RELEASE_FEED=off WA_UPDATE_CHECK_TRANSPORT=none WA_ROW_TOKEN="$TOKEN" ${EXTRA_ENV:-} \
      timeout 1 "$WA_BIN" "$@" 2>&1 ) | { IFS= read -r line; printf '%s %s\n' "$(( ($(date +%s%N) - T0) / 1000000 ))" "$line"; cat > /dev/null; }
}
median3() { printf '%s\n' "$@" | sort -n | sed -n 2p; }
end_ms_of() { local l; l="$(grep -n ' __end__ ' "$1" | cut -d: -f1)"; [ -n "$l" ] && sed -n "${l}p" "$1" | cut -d' ' -f1; }
# <args...> -> the median ms of three whole runs against an origin that refuses at once (HANG_S=0): the overhead
overhead_ms() {
  local a b c
  HANG_S=0 run_stamped "$S/oh.txt" "$@"; a="$(end_ms_of "$S/oh.txt")"
  grep -q 'origin did not answer' "$S/oh.txt" || fail "the overhead run did not take the same path: $(cat "$S/oh.txt")"
  HANG_S=0 run_stamped "$S/oh.txt" "$@"; b="$(end_ms_of "$S/oh.txt")"
  HANG_S=0 run_stamped "$S/oh.txt" "$@"; c="$(end_ms_of "$S/oh.txt")"
  [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] || fail "an overhead run did not end: $(cat "$S/oh.txt")"
  echo "$(median3 "$a" "$b" "$c") $a/$b/$c"
}
ms_of() { sed -n "${2}p" "$1" | cut -d' ' -f1; }
text_of() { sed -n "${2}p" "$1" | cut -d' ' -f2-; }

# ---- 1+2. wa update -----------------------------------------------------------------------------------------
read -r CLI_OH CLI_OH_ALL <<< "$(overhead_ms update --detach)"
ONE_ASK_MS=$((ASK_BOUND_MS + CLI_OH + SLACK_MS))
run_stamped "$S/cli.txt" update --detach
FIRST_MS="$(ms_of "$S/cli.txt" 1)"; FIRST="$(text_of "$S/cli.txt" 1)"
[ -n "$FIRST_MS" ] || fail "wa update printed nothing: $(cat "$S/cli.txt")"
[ "$FIRST" = "$WANT  0:00" ] || fail "wa update's first line does not name the installed build:
  got:  $FIRST
  want: $WANT  0:00"
ok
A="$(sample_first update --detach | cut -d' ' -f1)"; B="$(sample_first update --detach | cut -d' ' -f1)"
CLI_MED="$(median3 "$FIRST_MS" "$A" "$B")"
[ "$CLI_MED" -lt "$BUDGET_MS" ] || fail "wa update's first line: median $CLI_MED ms of $FIRST_MS/$A/$B (budget $BUDGET_MS)"
ok
FT_LINE="$(grep -n ' from v0.1.3 .* -> origin/main did not answer' "$S/cli.txt" | head -1 | cut -d: -f1)"
[ -n "$FT_LINE" ] || fail "wa update's from/to line did not say origin did not answer: $(cat "$S/cli.txt")"
ok
FT_MS="$(ms_of "$S/cli.txt" "$FT_LINE")"
[ "$FT_MS" -lt $ONE_ASK_MS ] || fail "the from/to line came at $FT_MS ms: origin was asked more than once"
ok
END_LINE="$(grep -n ' __end__ ' "$S/cli.txt" | cut -d: -f1)"; END_MS="$(ms_of "$S/cli.txt" "$END_LINE")"
VERDICT="$(text_of "$S/cli.txt" $((END_LINE - 1)))"
[ "$END_MS" -lt "$ONE_ASK_MS" ] || fail "the whole wa update took $END_MS ms on a dead origin: it asked origin again after the bounded ask (last line: $VERDICT)"
ok
case "$VERDICT" in "not updated: origin did not answer"*) ;; *) fail "wa update's last line does not say origin did not answer: $VERDICT" ;; esac
ok
echo "  wa update: line 1 at $FIRST_MS / $A / $B ms (median $CLI_MED): $FIRST"
echo "  wa update: ended at ${END_MS} ms: $VERDICT"
echo "  wa update: from/to at ${FT_MS} ms (one bounded ask of origin): $(text_of "$S/cli.txt" "$FT_LINE")"
echo "  wa update: bound ${ONE_ASK_MS} ms = ask ${ASK_BOUND_MS} + overhead ${CLI_OH} (median of ${CLI_OH_ALL}) + slack ${SLACK_MS}"

# ---- 3+4. /update ---------------------------------------------------------------------------------------------
cat > "$S/slash.lua" <<'EOF'
-- /update as chat.lua runs it, with a ui that writes each line at once (the row stamps them) and no status file.
local ui = { say = function(text) io.write(tostring(text) .. "\n"); io.flush() end }
dofile("lua/core/update_slash.lua").run({ ui = ui, session_id = "", status = function() end })
EOF
read -r SLASH_OH SLASH_OH_ALL <<< "$(EXTRA_ENV="WA_SCRIPT=$S/slash.lua" overhead_ms --db "$S/slash-oh.db")"
SLASH_ONE_ASK_MS=$((ASK_BOUND_MS + SLASH_OH + SLACK_MS))
EXTRA_ENV="WA_SCRIPT=$S/slash.lua" run_stamped "$S/slash.txt" --db "$S/slash.db"
S_MS="$(ms_of "$S/slash.txt" 1)"; S_FIRST="$(text_of "$S/slash.txt" 1)"
[ "$S_FIRST" = "$WANT" ] || fail "/update's first line does not name the installed build:
  got:  $S_FIRST
  want: $WANT
  all:  $(cat "$S/slash.txt")"
ok
SA="$(EXTRA_ENV="WA_SCRIPT=$S/slash.lua" sample_first --db "$S/slash.db" | cut -d' ' -f1)"
SB="$(EXTRA_ENV="WA_SCRIPT=$S/slash.lua" sample_first --db "$S/slash.db" | cut -d' ' -f1)"
SLASH_MED="$(median3 "$S_MS" "$SA" "$SB")"
[ "$SLASH_MED" -lt "$BUDGET_MS" ] || fail "/update's first line: median $SLASH_MED ms of $S_MS/$SA/$SB (budget $BUDGET_MS)"
ok
S2_MS="$(ms_of "$S/slash.txt" 2)"; S2="$(text_of "$S/slash.txt" 2)"
case "$S2" in "from v0.1.3 ($SHORT) -> origin/main did not answer"*) ;; *) fail "/update's second line: $S2" ;; esac
ok
[ "$S2_MS" -lt $SLASH_ONE_ASK_MS ] || fail "/update's target line came at $S2_MS ms: origin was asked more than once"
ok
echo "  /update:   line 1 at $S_MS / $SA / $SB ms (median $SLASH_MED): $S_FIRST"
S_END_LINE="$(grep -n ' __end__ ' "$S/slash.txt" | cut -d: -f1)"; S_END_MS="$(ms_of "$S/slash.txt" "$S_END_LINE")"
S_VERDICT="$(text_of "$S/slash.txt" 3)"
[ "$S_END_MS" -lt "$SLASH_ONE_ASK_MS" ] || fail "the whole /update took $S_END_MS ms on a dead origin: it asked origin again (line 3: $S_VERDICT)"
ok
case "$S_VERDICT" in "not updated: origin did not answer"*) ;; *) fail "/update's verdict does not say origin did not answer: $S_VERDICT" ;; esac
ok
echo "  /update:   ended at ${S_END_MS} ms: $S_VERDICT"
echo "  /update:   line 2 at ${S2_MS} ms: $S2"
echo "  /update:   bound ${SLASH_ONE_ASK_MS} ms = ask ${ASK_BOUND_MS} + overhead ${SLASH_OH} (median of ${SLASH_OH_ALL}) + slack ${SLACK_MS}"
grep -q 'update_slash.lua' "$ROOT_DIR/lua/core/chat.lua" || fail "chat.lua does not run lua/core/update_slash.lua for /update"
ok
# ---- 6. origin answers the ask, then stalls on the fetch ----------------------------------------------------------
# THE FIXTURE: a second scratch node whose origin is a local bare repository one commit ahead, reached through
# remote.origin.uploadpack = git -c uploadpack.packObjectsHook='sleep 12;:' upload-pack: `git ls-remote` is answered at
# once (it packs nothing), and the fetch hangs in pack-objects. WA_UPDATE_FETCH_SECONDS=2 keeps the row short (the
# product bound is 120 s). Claims: the whole command ends after the bound, its last line names it - "the fetch stopped
# after 2 s; nothing was changed" - and origin/main in the tree did not move.
F="$S/stall"; mkdir -p "$F/home" "$F/install"
( set -e; git init -q --bare "$F/origin.git"
  git init -q "$F/wasm-agent"; cd "$F/wasm-agent"; mkdir -p lua/core
  printf 'local M = {}\nM.PRODUCT_VERSION = "0.1.3"\nreturn M\n' > lua/core/build_identity.lua
  git add -A; git -c user.name=t -c user.email=t@t commit -q -m one; git branch -q -M main
  git remote add origin "$F/origin.git"; git push -q origin main; git fetch -q origin
  git clone -q -b main "$F/origin.git" "$F/ahead"; cd "$F/ahead"; echo two > two
  git add two; git -c user.name=t -c user.email=t@t commit -q -m two; git push -q origin main
  git -C "$F/wasm-agent" config remote.origin.uploadpack "git -c uploadpack.packObjectsHook='sleep 12;:' upload-pack" ) \
  || fail "stalling-origin fixture"
printf '%s\n' "$F/wasm-agent" > "$F/install/runtime-worktree.txt"
cp "$S/install/wa-sentinel" "$F/install/wa-sentinel"
printf 'commit=%s\n' "$(git -C "$F/wasm-agent" rev-parse HEAD)" > "$F/install/installed.txt"
BEFORE="$(git -C "$F/wasm-agent" rev-parse origin/main)"
T0=$(date +%s%N)
( cd / && env HOME="$F/home" WASM_AGENT_HOME="$F/home" WA_INSTALL_DIR="$F/install" WASM_AGENT_LUA_ROOT="$ROOT_DIR" \
    WA_UPDATE_FETCH_SECONDS=2 WA_RELEASE_FEED=off WA_UPDATE_CHECK_TRANSPORT=none WA_ROW_TOKEN="$TOKEN" \
    timeout 20 "$WA_BIN" update --detach 2>&1; echo "__end__ rc=$?" ) | stamp > "$S/stall.txt"
ST_END_LINE="$(grep -n ' __end__ ' "$S/stall.txt" | cut -d: -f1)"; ST_END_MS="$(ms_of "$S/stall.txt" "$ST_END_LINE")"
ST_VERDICT="$(text_of "$S/stall.txt" $((ST_END_LINE - 1)))"
[ "$ST_VERDICT" = "not updated: the fetch stopped after 2 s; nothing was changed." ] \
  || fail "a stalled fetch did not end with its named answer: $ST_VERDICT
  all: $(cat "$S/stall.txt")"
ok
# relative too: the 2 s bound plus this box's overhead for wa update (measured above) plus the slack, and below the hang
ST_MAX_MS=$((2000 + CLI_OH + SLACK_MS))
[ "$ST_MAX_MS" -lt 12000 ] || fail "this box's overhead (${CLI_OH} ms) is too large to tell the 2 s bound from the 12 s hang"
[ "$ST_END_MS" -ge 2000 ] && [ "$ST_END_MS" -lt "$ST_MAX_MS" ] || fail "a stalled fetch ended at $ST_END_MS ms (bound 2 s + overhead ${CLI_OH} + slack: < ${ST_MAX_MS}; the hang is 12 s)"
ok
[ "$(git -C "$F/wasm-agent" rev-parse origin/main)" = "$BEFORE" ] || fail "origin/main moved after a stopped fetch"
ok
grep -q 'fetch_origin(facts.tree)' "$ROOT_DIR/lua/core/update.lua" || fail "wa update --check does not use the bounded fetch"
ok
echo "  stalled fetch: ended at ${ST_END_MS} ms (< ${ST_MAX_MS}): $ST_VERDICT"
echo "update first line ok: $checks checks (budget ${BUDGET_MS} ms, origin hanging ${HANG_S} s)"
