#!/usr/bin/env bash
# Deploy a node: the one gate through which a build becomes the installed one.
#
#   bash scripts/deploy.sh [--reason "why"] [--session <id> --prompt "continue with…"]
#
# The tree it builds from is `..` when this script is run from a worktree, `WA_DEPLOY_ROOT` if that is set,
# and otherwise the runtime worktree recorded in <install>/runtime-worktree.txt. The last case is not a
# convenience: `request deploy` runs the copy installed beside the supervisor, whose parent is the install
# directory, so `..` alone is never a worktree there.
#
# Why this exists. Two parties install this node - the operator and the agent working in it - and for a day
# they installed over each other: the agent rebuilt from its worktree while a fix was being deployed from
# another, so "what is running" and "what is in main" disagreed, and a bug was diagnosed twice from a binary
# that did not contain the instrumentation meant to find it. That is not a code bug, it is a missing gate.
#
# So installing goes through here, and here refuses to install something that cannot be explained:
#
#   1. the tree must be clean - an install from a half-edited tree is a build nobody can reproduce;
#   2. the tree must not be behind origin/main - a node that cannot see main cannot see its own fixes, and
#      installing from a stale branch is how a node served a diff route that answered unknown_action:patch;
#   3. the install must not be a downgrade - this tree must contain the commit installed.txt names. Rules 1
#      and 2 are both about *this* tree, so neither had an opinion about the install being replaced, and a
#      deploy from main silently undid three fixes that were ahead of main (the whole story is at step 3);
#   4. the build must answer /health on a scratch port before it goes near the running node;
#   5. the restart is upgrade.sh's job, because it already waits for idle, stops by pid, verifies and rolls
#      back - and because the first version of this script reimplemented it, stopped one of two listeners on
#      the port, failed to bind, and then reported success because the *other* node answered /health. The
#      verification was reading someone else's outcome, which is the trap this project keeps writing down;
#   6. what was installed is recorded, and the pid answering must be the pid the install recorded;
#   7. the directory this deploy installs into must be the directory the service runs the node from, and the
#      port it will be restarted onto must be free of anything that is not that node. Rules 1-6 are all about
#      *this* tree; none of them asked the machine where its node lives, and on 2026-09-29 that cost 61,117
#      restarts: the unit ran a ten-day-old install at ~/.local/share/wasm-agent while this script's default
#      and upgrade.sh's Linux default were two other directories, the unit's process could not bind :8799
#      (`os error 98`, held by a stray node) and exited 0, and the deploy reported success. The answers live
#      in scripts/lib/service-target.sh, which is the one expression this project has for that question.
# INHERITED GIT VARIABLES ARE NOT THIS INSTALLER'S (25/11, item 7 of installer-refuses-a-target): a deploy or
# an upgrade started from a shell that carries GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE (a git hook hands them to every
# child) would resolve somebody else's repository as its ROOT. scripts/lib/git-env.sh is the one owner; the clear
# runs before this script's FIRST git call, which the row scripts/test-installer-clears-git-env.sh asserts.
. "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/git-env.sh" && wa_git_isolate
set -uo pipefail

# Refuse before even source/target resolution when the non-login shell lacks its tools.
# Use only builtins here: a missing dirname/date must not cause cascading false refusals.
for required in dirname date mkdir sed tr wc uname git; do
  command -v "$required" >/dev/null 2>&1 || { printf 'deploy: shell_environment_missing:%s; no installation attempted\n' "$required" >&2; exit 127; }
done

REQUIRE_MAIN=0
FORCE="${FORCE:-0}"
REASON=""
SESSION=""
PROMPT=""
REQUEST_ID=""
EXPECTED_SHA=""
DEPLOY_TARGET_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    # --force exists for one decision and one only: replacing a running commit that the target does not
    # contain. It is worthless without --reason, because an override nobody can read later is how the three
    # unrecorded rollbacks of 18/11 happened in the first place.
    --force) FORCE=1; shift ;;
    --require-main) REQUIRE_MAIN=1; shift ;;
    --request-id) REQUEST_ID="${2:-}"; shift 2 ;;
    --expected-sha) EXPECTED_SHA="${2:-}"; shift 2 ;;
    # --commit <sha>: deploy THAT proven artifact (Fable 30/11), from a detached worktree at it; see step 0a.
    --commit) DEPLOY_TARGET_ARG="${2:-}"; shift 2 ;;
    --reason) REASON="${2:-}"; shift 2 ;;
    --session) SESSION="${2:-}"; shift 2 ;;
    --prompt) PROMPT="${2:-}"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
# --force WITHOUT A REASON IS NOT AN OVERRIDE, IT IS AN UNRECORDED ONE, and the check is here rather than at
# each gate for one reason: an argument that cannot be honoured is refused before ANY work is done (no source
# resolution, no build, no install), and a gate that is added later cannot forget it. Measured 18/11: three
# rollbacks and one replacement that nobody recorded, because the tool let the intent through and the reason
# stayed in someone's head.
if [ "$FORCE" = 1 ] && [ -z "${REASON// /}" ]; then
  echo "deploy: refused(override_reason_required): --force overrides a refusal that exists to protect what is running, and an override nobody can read later is not a decision anyone can review. Say why: --force --reason <text>. Nothing was resolved, built or installed." >&2
  exit 2
fi

INSTALL_DIR=""
# Which directory does this machine run its node from? `WA_INSTALL_DIR` is a caller's explicit statement;
# otherwise the service definition's ExecStart answers, then the node process holding the node's port, and
# only then the historical default. The helper is sourced from beside this script and shipped beside it by
# the deploy below, so an installed copy answers exactly as the checkout copy does - a deploy reading a
# different source of truth than the machine runs is the whole failure this rule exists for.
WA_LIB="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/lib/service-target.sh"
[ -f "$WA_LIB" ] && . "$WA_LIB"
# The build's progress file and its requirement check (29/10): the sentinel owns the one rebuild path, so
# whoever asked for it sees the same progress, and a missing toolchain is named (or fetched) before a build.
# node-pins is the NODE's own pin record (what a rollback left here), read before anything is replaced:
# a deploy that builds first and asks later has already spent the build (round-3 item 6).
for wa_lib_part in build-status build-requirements deploy-components release-completeness node-binaries glibc-floor retire-unshipped install-record node-pins runtime-binding node-runtime sentinel-unit; do
  [ -f "$(dirname "$0")/lib/$wa_lib_part.sh" ] && . "$(dirname "$0")/lib/$wa_lib_part.sh"
done
# The one writer of installed.txt and the one ancestry verdict (scripts/lib/install-record.sh). A deploy
# without it could only write a record from its own intention, which is the failure of 18/11, so its absence
# is a refusal and not a degradation.
command -v wa_record_install >/dev/null 2>&1 && command -v wa_ancestry_verdict >/dev/null 2>&1 \
  || { echo "deploy: refused(install_record_lib_missing): scripts/lib/install-record.sh is not beside this script; it is what writes installed.txt from the binary and what asks whether a deploy would go backwards. Nothing was built and nothing was installed." >&2; exit 2; }
command -v wa_status >/dev/null 2>&1 || { wa_status() { :; }; wa_status_follow() { :; }; wa_status_unfollow() { :; }; wa_status_compiled() { :; }; wa_phase() { :; }; }
# A deploy without the lib still writes a usable record: no phases is `[]`, never an absent field a reader
# has to distinguish from an old record's.
command -v wa_phases_json >/dev/null 2>&1 || wa_phases_json() { printf '[]'; }
# Where an update's seconds went (scripts/lib/update-times.sh, C3): upgrade.sh records the idle wait and the moment the
# new build answered; write_result folds them in. Without the lib the members are null, never invented.
for update_times_lib in "$(dirname "$0")/lib/update-times.sh" "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/update-times.sh"; do
  [ -f "$update_times_lib" ] && { . "$update_times_lib"; break; }
done
command -v wa_update_times_json >/dev/null 2>&1 || {
  wa_update_times_json() { printf '"at_epoch":%s,"idle_wait_s":null,"healthy_epoch":null' "$(date +%s)"; }
  wa_update_times_reset() { :; }
}
# WHICH node, and a named refusal when there is none (scripts/lib/node-runtime.sh, 21/11). A deploy run from
# a node's own serve operation inherits that service's PATH, which does not carry the user's Node install: step
# 0c then died with "line 436: node: command not found" and the operator's only fix was to hand-install node
# where the service happens to look. One resolver for every node call below, and the same PATH for the
# helpers this deploy sources (install-default-policy.sh, build-requirements.sh) and the children it starts.
command -v wa_node_path >/dev/null 2>&1 \
  || { echo "deploy: refused(node_runtime_lib_missing): scripts/lib/node-runtime.sh is not beside this deploy, so no step that runs node can find one and nothing can say which node ran. Nothing was built and nothing was installed." >&2; exit 2; }
wa_node_path >/dev/null \
  || { printf 'deploy: refused(node_runtime_missing): %s\n' "$(wa_node_refusal)" >&2; exit 2; }
NODE_BIN="$(wa_node_require)" \
  || { printf 'deploy: refused(node_runtime_missing): %s\n' "$(wa_node_refusal)" >&2; exit 2; }
EXPLICIT_INSTALL="${WA_INSTALL_DIR:-}"
# WHICH NODE THIS DEPLOY TALKS TO (25/11). These two lines used to read `WA_PORT`/`WA_CLIENT_PORT` alone, so a
# runner that exports the node's own spelling (`WASM_AGENT_PORT` - what rust/wa-sentinel reads and
# scripts/lib/sentinel-unit.sh writes) had this deploy probing the LIVE 8799 node while it installed a scratch
# one. `service-target.sh` (sourced above) now holds the one expression, and both spellings are honoured.
if command -v wa_node_port >/dev/null 2>&1; then
  PORT="$(wa_node_port)"
  CLIENT_PORT="$(wa_node_client_port)"
else
  PORT="${WA_PORT:-${WASM_AGENT_PORT:-8799}}"
  CLIENT_PORT="${WA_CLIENT_PORT:-${WASM_AGENT_CLIENT_PORT:-8800}}"
fi
if command -v wa_install_target >/dev/null 2>&1; then
  INSTALL_DIR="$(wa_install_target)"
  wa_read_service_claim || true
else
  # No helper beside this script: an install older than this rule. Fall back to the expression that was here
  # before and say so - a target this script chose without asking the machine is worth less than one the
  # machine named, and the absence of the check is evidence too.
  INSTALL_DIR="${WA_INSTALL_DIR:-$HOME/AppData/Local/wasm-agent}"
  [ -d "$INSTALL_DIR" ] || INSTALL_DIR="${WA_INSTALL_DIR:-$HOME/.local/share/wasm-agent}"
  WA_SERVICE_DIR=""
  WA_SERVICE_CLAIM=""
fi
SENTINEL_CONFIG="${WASM_AGENT_HOME:-${USERPROFILE:-$HOME}}/.wasm-agent"


# The sentinel executes `run` scripts only from directories named here, and the install's own scripts
# live in <install>/scripts. Without this, every job whose action is `run` fails with "run is disabled:
# set WA_SENTINEL_SCRIPTS".
# Export it so the watcher this deploy starts or restarts inherits it; the service unit and the logon task
# set it too, because a watcher not started by this script must still have it.
#
# The path must be in the native form: the sentinel is a native Windows process, and a POSIX `/c/...`
# canonicalizes against `C:` into a directory that does not exist, after which every script is refused as
# "not inside WA_SENTINEL_SCRIPTS". This is the project's oldest trap, applied to itself.
WA_SCRIPTS_DIR="$INSTALL_DIR/scripts"
command -v cygpath >/dev/null 2>&1 && WA_SCRIPTS_DIR="$(cygpath -w "$WA_SCRIPTS_DIR")"
export WA_SENTINEL_SCRIPTS="${WA_SENTINEL_SCRIPTS:-$WA_SCRIPTS_DIR}"

# Explicit operator-selected privilege only for the verified installed sentinel's
# manager restart. Never infer sudo from a polkit failure or run the deploy as root.
sentinel_restart() {
  # The watcher this deploy starts inherits this process's environment, and this process has exported the
  # tree it builds from (WA_DEPLOY_ROOT) plus the pin and build-target names. A watcher that inherits them
  # hands them to the NEXT deploy, which then resolves its source tree to this deploy's detached build pin -
  # a worktree no landing ever fast-forwards, so that deploy waits its whole tree-wait bound and then
  # refuses `canonical_busy` naming the pin (measured on wasm_the_first 2026-11-11: 600 s, nothing built).
  # The supervisor is long-lived and must start from the machine's own answer, not from one deploy's.
  case "${WA_DEPLOY_SENTINEL_SUDO:-0}" in
    0) env -u WA_DEPLOY_ROOT -u WA_DEPLOY_PIN -u WA_DEPLOY_PIN_DIR -u WA_DEPLOY_BUILD_TARGET \
         -u WA_CODEMODE_TARGET_DIR WA_INSTALL_DIR="$INSTALL_DIR" "$INSTALL_DIR/$SENTINEL_NAME" restart ;;
    1)
      case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) echo 'sentinel sudo restart is POSIX-only' >&2; return 1 ;; esac
      sudo -n env "WASM_AGENT_HOME=$(wa_home_dir)" "WA_INSTALL_DIR=$INSTALL_DIR" \
        "WA_SENTINEL_SUPERVISOR=${WA_SENTINEL_SUPERVISOR:-}" \
        "$INSTALL_DIR/$SENTINEL_NAME" restart ;;
    *) echo 'WA_DEPLOY_SENTINEL_SUDO must be 0 or 1' >&2; return 1 ;;
  esac
}

# A machine-readable result, written on both sides of the outcome. `installed.txt` says what is installed;
# this says what the *deploy* did, so a woken run reads one small file instead of re-deriving the answer
# from installed.txt, deploy.log, hashes and the sentinel status. `fail` writes it too, so a refusal is a
# result and not only a log line.
# DOES THIS DEPLOY HOLD THE RUNNING-STATE RECORD? (25/11, item 6 of installer-refuses-a-target): a deploy that was
# refused before it wrote that record - deploy_alive_held, the deploy lock, a preflight refusal - must NOT rewrite
# the shared deploy-result.json, because the follower of the FIRST deploy reads it by timestamp and would call a
# running install "failed". 1 = this deploy may write the shared result; 0 = it writes only its own request and the log.
HOLDS_ALIVE=0

write_result() { # ok detail [verdict] [problems]
  case "$REQUEST_ID" in *[!a-zA-Z0-9-]*) REQUEST_ID="" ;; esac
  _esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n' '  '; }
  # `phases` is the same measurement the deploy's own output printed (`deploy: [phase] <name> <s>`), read
  # from `wa_phase`'s trace: a record that says what the deploy DID without saying where its minutes went
  # is the half a reader cannot act on. `[]` when the lib recorded none (an old deploy script, a refusal
  # before the first phase) - never a missing field, and never a number this script invented.
  # THE VERDICT IS A THIRD THING, NOT A BOOLEAN (25/11, Fable's B). ok=false is what "failed" looks like to every
  # reader there is, and after the swap nothing failed: the build installed and the deploy did not finish its job.
  # So the field is named for that state (`installed_with_problems`) and every reader prefers it when it is there;
  # a file written by an older deploy has no verdict, and then ok means what it always meant.
  local verdict="${3:-}" problems="${4:-0}"
  [ -n "$verdict" ] || { [ "$1" = true ] && verdict=installed || verdict=failed; }
  # THE SHARED RESULT BELONGS TO THE DEPLOY THAT HOLDS THE RECORD (25/11, item 6): a refusal that never touched the
  # install writes its own request's result and a log line, never this file.
  local record
  record="$(printf '{"verdict":"%s","problems":%s,"ok":%s,"commit":"%s","branch":"%s","node_sha256":"%s","sentinel_sha256":"%s","watcher_pid":"%s","detail":"%s","reason":"%s","at":"%s","request_id":"%s","expected_sha":"%s","phases":%s,"outcome":"%s","newest_proven":"%s"}' \
    "$verdict" "$problems" "$1" "${COMMIT:-}" "${BRANCH:-}" "${HASH:-}" "${SENTINEL_HASH:-}" \
    "${SENTINEL_NEW_PID:-${SENTINEL_WATCH_PID:-}}" "$(_esc "$2")" "$(_esc "$REASON")" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(_esc "$REQUEST_ID")" "$(_esc "$EXPECTED_SHA")" "$(wa_phases_json)" \
    "$(_esc "${DEPLOY_OUTCOME:-}")" "$(_esc "${NEWEST_PROVEN:-}")")"
  record="${record%\}},$(wa_update_times_json "$INSTALL_DIR")}"
  if [ "${HOLDS_ALIVE:-1}" = 1 ]; then
    printf '%s\n' "$record" > "$INSTALL_DIR/deploy-result.json" 2>/dev/null || true
  fi
  # THIS REQUEST'S OWN RESULT IS ITS OWN (25/11, Fable's read of 6c361037): the copy below used to take the SHARED file, so a
  # refused request whose shared write was skipped published the RUNNING deploy's verdict as its own ("installed") and the
  # refusal disappeared. A request that does not hold the record writes its own JSON directly - verdict failed, its own
  # detail - and never copies anybody else's.
  if [ -n "$REQUEST_ID" ]; then
    mkdir -p "$SENTINEL_CONFIG/sentinel/deploy-protocol/$REQUEST_ID"
    printf '%s\n' "$record" > "$SENTINEL_CONFIG/sentinel/deploy-protocol/$REQUEST_ID/result.json" 2>/dev/null || true
  fi
}

# A refusal is evidence: the gate saying no, with a reason, at a moment. Printing to stderr is not enough -
# after the fact, "did it refuse anything?" has to be answerable. Every refusal is appended to
# <install>/deploy.log with the time, what it was about, and why.
# NOTHING THAT CAN REFUSE RUNS AFTER THE SWAP (24/11). upgrade.sh restarts the node; from that moment the
# new bytes SERVE, so a refusal there leaves a node running bytes nobody recorded - exactly what work hit
# at 22:17Z: an interim installed.txt (commit=, record_role=interim), no lua_tree=, no binary_commit=, the
# new scripts never shipped, and `refused(build_commit_mismatch)` 94 s into a deploy that had already
# succeeded. Every post-swap problem is therefore RECORDED in installed.txt and named, and the run exits 3
# ("installed, with problems") - an exit code that says do not read this as a clean success, without
# pretending the install did not happen. The one check that must refuse (are the bytes the commit they
# were taken for?) runs BEFORE the swap, on the staged binary.
SWAPPED=0
POST_SWAP_PROBLEMS=0
POST_SWAP_LOG=""
# ONE SENTENCE IN, ONE SENTENCE RECORDED. It took `$1` and two call sites passed two arguments
# (`post_swap_problem "recording" "<what>"`), so the record kept the word "recording" and lost the message that
# said what went wrong - measured by Fable in the review of 25/11. `$*` joins whatever it is given, so even an old
# call site records the whole sentence, and every call site is one argument now regardless.
post_swap_problem() { # <what - the whole sentence>
  POST_SWAP_PROBLEMS=$((POST_SWAP_PROBLEMS + 1))
  POST_SWAP_LOG="${POST_SWAP_LOG}${POST_SWAP_LOG:+; }$*"
  note "post-swap problem: $*"
}
# Append what went wrong to the record that already exists. The interim record is what a half state leaves;
# a line appended to it is at least a fact a reader can see, and it is never written over a final record's
# identity lines.
record_post_swap_problems() {
  [ -n "${INSTALL_DIR:-}" ] && [ -f "$INSTALL_DIR/installed.txt" ] || return 0
  { printf 'post_swap_problem_count=%s\n' "$POST_SWAP_PROBLEMS"
    printf 'post_swap_problem=%s\n' "$(printf '%s' "$POST_SWAP_LOG" | tr '\r\n' '  ' | cut -c1-1000)"
  } >> "$INSTALL_DIR/installed.txt" 2>/dev/null || true
}

# ONE HELPER FOR "INSTALLED, WITH PROBLEMS" (25/11, Fable's fix 1). This verdict used to be written in two places and
# they drifted: fail()'s post-swap branch passed the verdict to write_result, and the NORMAL end of a deploy - the
# watcher case, the most common one - called write_result without it, so result.json said verdict=failed for an
# install that had SUCCEEDED with a problem. The sentinel's deploy_outcome and the remote follow both read that file,
# so the common case was reported as a failure. Both ends call this, and cannot drift again.
record_installed_with_problems() {
  INSTALLED_VERDICT="installed, with ${POST_SWAP_PROBLEMS} problem(s): ${POST_SWAP_LOG}"
  wa_status_unfollow
  wa_status installed "installed, with ${POST_SWAP_PROBLEMS} problem(s)"
  printf '%s\t%s\t%s\t%s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "${COMMIT:-unknown}" "${BRANCH:-unknown}" "$INSTALLED_VERDICT" \
    >> "$INSTALL_DIR/deploy.log" 2>/dev/null
  write_result false "$POST_SWAP_LOG" installed_with_problems "$POST_SWAP_PROBLEMS"
}

# THE ONE fail() THE WHOLE SCRIPT USES, IN TWO HALVES (25/11, Fable's A and B).
#
# BEFORE THE SWAP it IS main's fail, byte for byte. This branch had replaced it with a print-and-exit, which lost
# four things a failed deploy owes its readers: the status file marked failed (wa_status_unfollow + wa_status failed,
# so the row above the operator's input stops drawing a build that is gone), the deploy.log line (the evidence "did
# this refuse anything?"), `write_result false` (deploy-result.json, which the sentinel's deploy_outcome, `wa update`'s
# final line and the remote follow read), and the exit status 1 that all of them key on. It also read the SECOND WORD
# of a message as an exit code (`local rc="${2:-2}"`). Nothing about that half is this branch's business.
#
# AFTER THE SWAP the node already serves the new bytes, so the four writes happen with a verdict OF ITS OWN -
# "installed, with N problem(s)" - and exit 3. Never "failed" (nothing failed: the build installed) and never a
# clean "installed" (the deploy did not finish its job): a reader that only knew ok=true/false would call this
# either a clean install or a failure, and both are lies. The verdict travels in three places a reader can see: the
# record's post_swap_problem= lines, the result's `verdict` field (write_result's third argument), and this text.
fail() {
  local message="$*"
  if [ "${SWAPPED:-0}" = 1 ]; then
    post_swap_problem "$(printf '%s' "$message" | tr '\r\n' '  ' | cut -c1-600)"
    record_post_swap_problems
    record_installed_with_problems
    printf 'deploy: %s\n' "$INSTALLED_VERDICT" >&2
    exit 3
  fi
  echo "deploy: $*" >&2
  wa_status_unfollow
  wa_status failed "${WA_STATUS_PHASE:-preflight}: $(printf '%s' "$*" | cut -c1-90)"
  printf '%s\t%s\t%s\t%s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "${COMMIT:-unknown}" "${BRANCH:-unknown}" "$*" \
    >> "$INSTALL_DIR/deploy.log" 2>/dev/null
  write_result false "$*"
  # FAIL_CODE: a refusal that is a DIFFERENT answer, not an error - 75 (EX_TEMPFAIL) is "the target is on main and
  # its artifact is not published yet", which a requester may ask again for once it is (Fable 30/11).
  [ -z "${FAIL_CODE:-}" ] || exit "$FAIL_CODE"
  # A requested deploy is answered, including when the answer is no - but not from here. The report belongs to
  # the sentinel that spawned this script (`deploy_outcome`), which settles it from the `result.json` written
  # just above, from this process's exit status, or from its own watchdog. It used to be queued here, and that
  # is exactly the defect measured on 2026-11-10: this process is the one the swap kills, so a wake written
  # only by its last lines is a wake that never arrives when it matters. A hand-run deploy passes no --session
  # and has nobody to wake; a refusal at a shell is read by the person at the shell.
  exit 1
}

# A deploy that INSTALLED the node and only failed to bring a watcher back is not a failed build.
#
# MEASURED on the laptop, 22/11: seven deploys of one night installed the node correctly - `wa --version` was
# main's sha, the installed lua/core equal to main's, /health answered 200 - and every one of them ended in the
# terminal as "wasm-agent build failed (installing: node installed, but the sentinel would not start)". The
# build did not fail; it was installed and serving. What was missing was the watcher, and the one thing an
# operator needs from that state is the command that supplies it. So this refusal writes state=installed (the
# state a finished deploy writes) with a phase that names the truth, and `fail` - which writes state=failed -
# is never used for it. Both renderers draw that phase: rust/wa-term/src/build_status.rs and
# lua/core/update_banner.lua, kept in step by scripts/test-build-status.lua.
#
# The exit status stays non-zero: the deploy did not finish its job, and a green exit would tell the sentinel a
# request was performed when the machine still cannot perform the next one.
fail_installed() { # <what> <the one command that starts the watcher>
  local what="$1" command="$2"
  # RECORDED, NOT EXITED (24/11, Fable's item 2). This is the last refusal left on the far side of the swap:
  # it fired when the watcher would not start and TOOK THE REST OF THE INSTALL WITH IT - the scripts are
  # shipped after this point, so work's `/tmp`-era half state was reproduced by it in the covering-release row
  # (a final record, and no scripts/lib beside the install). The node is installed and answering by now, so the
  # deploy goes on, ships everything else, writes the command that starts the watcher into the RECORD, and
  # finishes as "installed, with problems" (exit 3) - the same outcome the rest of the far side now has.
  post_swap_problem "$what (no watcher is running: $command)"
  echo "deploy: $what" >&2
  echo "deploy: the node is installed and answering; start its watcher with: $command" >&2
  printf 'watcher_command=%s\n' "$command" >> "$INSTALL_DIR/installed.txt" 2>/dev/null || true
  wa_status installed "no watcher is running: $command"
  return 0
}

# The other half of "a refusal is evidence": a check that *could not run* is evidence too, and it must look
# like neither a refusal nor silence. A gate that goes blind quietly is worse than one that refuses, because
# nothing afterwards can tell that it never had an opinion. `note` records the same line as `fail` with a
# `note:` marker, so "was the gate blind that day?" is answerable from the same file.
note() {
  echo "deploy: $*"
  printf '%s\t%s\t%s\tnote: %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "${COMMIT:-unknown}" "${BRANCH:-unknown}" "$*" \
    >> "$INSTALL_DIR/deploy.log" 2>/dev/null
}

# THE DEPLOY-RUNNING RECORD: ITS LIBRARY IS LOADED HERE, THE RECORD IS WRITTEN BELOW (25/11, Fable). The path is
# resolved before the script changes directory. lua/core/deploy_pause.lua reads the record and holds sessions while
# the pid it names is alive.
DEPLOY_ALIVE_DIR="${WASM_AGENT_DATA:-${WASM_AGENT_HOME:-$HOME}/.wasm-agent}"
DEPLOY_ALIVE_LIB="$(dirname "$0")/lib/deploy-alive.sh"
[ -r "$DEPLOY_ALIVE_LIB" ] || DEPLOY_ALIVE_LIB="${SOURCE_ROOT:-/nonexistent}/scripts/lib/deploy-alive.sh"
if [ -r "$DEPLOY_ALIVE_LIB" ]; then
  . "$DEPLOY_ALIVE_LIB"
else
  note "the deploy-alive library is missing ($DEPLOY_ALIVE_LIB): a session paused in this deploy may be resumed while it compiles"
fi

# A staged copy that never reached its rename is residue, and nothing used to look for one.
#
# WHY (finding F6 of the review of change/deploy-unbound). Every install here stages a file beside its
# destination and renames it into place - `ship_file` as `<name>.ship.<pid>`, upgrade.sh's self-ship as
# `upgrade.sh.new.<pid>`, and the SENTINEL as a whole binary under `<name>.new.<pid>`. A SIGKILL between the
# copy and the rename leaves the staged file behind, and the sentinel is the size of a binary: the review
# measured a single leftover at 248 MB. Leftovers are now bounded, not ignored.
#
# The sweep can only touch a file one of our staging names would produce, and it is deliberately shy:
#   * the name must end in a numeric suffix (the pid) - an operator's own `.new` note is never touched;
#   * the file must be older than WA_DEPLOY_STAGING_AGE seconds (default 600), so a deploy running right now
#     - this one or a concurrent one - never has its staging eaten mid-install;
#   * at most WA_DEPLOY_STAGING_MAX files (default 8) and WA_DEPLOY_STAGING_BYTES bytes (default 536870912,
#     512 MiB) go per deploy, and hitting either bound is SAID in deploy.log rather than passed over;
#   * only $INSTALL_DIR and the three levels under it are searched, which covers scripts/lib - the deepest
#     place a staging name is written.
# Anything it cannot establish is left where it is: this is housekeeping, and a deploy that refused because
# of junk it could not classify would be worse than the junk.
sweep_stale_staging() {
  local age_minutes max_files max_bytes candidate suffix size removed=0 bytes=0 size_bytes
  age_minutes=$(( ${WA_DEPLOY_STAGING_AGE:-600} / 60 ))
  [ "$age_minutes" -ge 1 ] || age_minutes=1
  max_files="${WA_DEPLOY_STAGING_MAX:-8}"
  max_bytes="${WA_DEPLOY_STAGING_BYTES:-536870912}"
  while IFS= read -r candidate; do
    [ -f "$candidate" ] || continue
    suffix="${candidate##*.}"
    case "$suffix" in ''|*[!0-9]*) continue ;; esac
    [ "$suffix" = "$$" ] && continue
    [ -n "$(find "$candidate" -mmin +"$age_minutes" 2>/dev/null)" ] || continue
    if [ "$removed" -ge "$max_files" ]; then
      note "staging residue: the sweep stopped at its $max_files file bound; the rest is left in place"
      return 0
    fi
    size_bytes="$(wc -c < "$candidate" 2>/dev/null | tr -d ' ')"
    [ -n "$size_bytes" ] || size_bytes=0
    if [ $((bytes + size_bytes)) -gt "$max_bytes" ]; then
      note "staging residue: the sweep stopped at its $max_bytes byte bound with $bytes byte(s) removed; the rest is left in place"
      return 0
    fi
    if rm -f "$candidate"; then
      removed=$((removed + 1))
      bytes=$((bytes + size_bytes))
      note "staging residue swept: $(basename "$candidate") ($size_bytes byte(s)) - a staged copy whose rename never happened"
    fi
  done < <(find "$INSTALL_DIR" -maxdepth 3 -type f \( -name '*.ship.*' -o -name '*.new.*' \) 2>/dev/null)
  [ "$removed" -gt 0 ] && note "staging residue: removed $removed file(s), $bytes byte(s)"
  return 0
}

# A node cannot replace itself; a CLI turn may have the sentinel replace the node (scripts/lib/turn-guard.sh).
. "$(dirname "$0")/lib/turn-guard.sh"
case "$(turn_owner)" in
  node|unknown)
    fail "cannot deploy from a turn running on the node it would replace: it cannot become idle while this command waits. Build, then request it through wa-sentinel (request deploy); see skills/self-update/SKILL.md" ;;
  cli)
    sentinel_supervises "$INSTALL_DIR" \
      || fail "deploying from a CLI turn needs a sentinel supervising the node (wa-sentinel start); none is watching"
    note "deploying from a CLI turn: the sentinel replaces the node; this CLI restarts itself into its session when idle" ;;
esac

# 0a. The preconditions of running this at all: the platform's own shell, and an install directory that
#     exists. Each one refuses BY NAME, before anything is written, because the failure it replaces is a
#     deploy that "runs" for a while and then fails every write it attempts. (The third precondition - the
#     toolchain - is refused in step 4, where the build that needs it happens, so the questions that are
#     about *this tree* are answered first.)
#
#     WHY (reproduced 2026-10-02). A deploy was run from a bash with no LOCALAPPDATA - a WSL shell, where
#     `uname -s` is Linux and `HOME` is `/home/<user>` - against this repository, which is installed by the
#     platform's own shell (Git's bash on Windows). The historical default then resolved to
#     `<HOME>/AppData/Local/wasm-agent`, a directory that does not exist on that machine, and the script
#     went on: the target was a path nothing had ever installed into, every read of `installed.txt` and
#     `serve.pid` was empty, and the run ended in one of the later write failures instead of saying what
#     was wrong. `HOME=/home/victor` and a missing `$INSTALL_DIR` are both visible in the first second -
#     so they are refused in the first second, and `scripts/test-deploy-preconditions.sh` runs this script
#     under exactly that stripped environment and asserts each refusal by name.
#
#     Is this shell the platform's gate shell? `WASM_AGENT_HOME`, `LOCALAPPDATA`, `USERPROFILE` and every
#     default in `scripts/lib/service-target.sh` are asked in the gate shell's vocabulary. A Linux bash
#     with Windows interop (WSL) answers none of them the way this machine's install does, so it refuses
#     here rather than deploying into a path that will never be the running node.
is_wsl_bash() {
  if [ -n "${WSL_DISTRO_NAME:-}" ] || [ -n "${WSL_INTEROP:-}" ]; then return 0; fi
  case "$(uname -s 2>/dev/null)" in
    Linux*)
      case "$(uname -r 2>/dev/null)" in
        *icrosoft*|*WSL*) return 0 ;;
      esac ;;
  esac
  return 1
}
if is_wsl_bash; then
  fail "refused(not_the_gate_shell): this is a WSL (Linux) bash - uname -s=$(uname -s 2>/dev/null), uname -r=$(uname -r 2>/dev/null) - and this deploy installs a node for the platform whose gate shell it is, which on Windows is Git's bash and on Linux is that machine's bash. HOME here is ${HOME:-unset}, so the install directory and the service it must agree with are resolved in a different vocabulary from the machine's own. Run it in the platform's shell: 'C:/Program Files/Git/bin/bash.exe' for a Windows install (or scripts/install.sh), and the cloud tree's own bash for a Linux one. Nothing was written."
fi

if [ ! -d "$INSTALL_DIR" ]; then
  fail "refused(install_dir_missing): the install directory does not exist and carries no install record: $INSTALL_DIR (installed.txt: absent, serve.pid: absent, source: ${WA_SERVICE_CLAIM:-no service and no node on :$PORT named one}). A deploy writes installed.txt, the scripts and the binary into this directory, so every write would fail one at a time and none of them would say why. Either this is a first install - create the directory first (mkdir -p) or run scripts/install.sh, which does - or the machine's own answer is being read in the wrong vocabulary: state it explicitly (WA_INSTALL_DIR=<where the node lives>) after checking it yourself with scripts/lib/service-target.sh. Nothing was written."
fi

# (The sweep of what a killed earlier deploy left staged runs below, right after the deploy-running record is
# written: see there.)

# 0. The machine's own answer to "where does the node live" is the service that runs it, and a deploy that
#    disagrees with that must refuse instead of installing quietly beside the running node. Two installs on
#    one machine is not a cosmetic problem: the service keeps running the old one, the deploy replaces the
#    other, and every verification that reads the wrong directory passes.
if [ -n "${WA_SERVICE_DIR:-}" ] && ! wa_same_dir "$WA_SERVICE_DIR" "$INSTALL_DIR"; then
  fail "the service runs the node from $WA_SERVICE_DIR (${WA_SERVICE_CLAIM:-no source named}) and this deploy would install into $INSTALL_DIR - they are different installs. Install where the service runs (WA_INSTALL_DIR=$WA_SERVICE_DIR), or repoint the service at $INSTALL_DIR and reload it, then deploy"
fi
# THE HOME SAYS WHO ITS SENTINEL IS (Fable 01/12, foreign_home): <home>/.wasm-agent/sentinel/owner names the sentinel
# that serves this home, and a sentinel anywhere else is refused by the binary itself. The installer is the one writer
# that may move it, and only when the move is NAMED: a deploy into another install dir than the recorded owner's is
# refused here, before anything is installed, unless WA_DEPLOY_SENTINEL_OWNER_MOVE=1 says the home moves on purpose.
SENTINEL_OWNER_FILE="$(wa_config_dir)/sentinel/owner"
# The name is the non-Windows one on purpose: SENTINEL_NAME is resolved much later (from the built binary), and
# Windows has no owner record (the case below). Reading SENTINEL_NAME here was "unbound" under set -u (#231).
SENTINEL_OWNER_NEW="$(CDPATH= cd -- "$INSTALL_DIR" 2>/dev/null && pwd -P)/wa-sentinel"
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) SENTINEL_OWNER_FILE="" ;; esac
if [ -n "$SENTINEL_OWNER_FILE" ] && [ -f "$SENTINEL_OWNER_FILE" ]; then
  SENTINEL_OWNER_WAS="$(head -1 "$SENTINEL_OWNER_FILE" 2>/dev/null | tr -d '\r')"
  if [ -n "$SENTINEL_OWNER_WAS" ] && [ "$SENTINEL_OWNER_WAS" != "$SENTINEL_OWNER_NEW" ] && [ "${WA_DEPLOY_SENTINEL_OWNER_MOVE:-0}" != 1 ]; then
    fail "refused(sentinel_owner_elsewhere): this home ($(wa_home_dir)) is served by the sentinel recorded in $SENTINEL_OWNER_FILE ($SENTINEL_OWNER_WAS), and this deploy would install $SENTINEL_OWNER_NEW. A scratch install never takes over a live home. If the home really moves, say so: WA_DEPLOY_SENTINEL_OWNER_MOVE=1. Nothing was written."
  fi
fi
if [ -n "${WA_SERVICE_DIR:-}" ] && [ -n "$EXPLICIT_INSTALL" ]; then
  echo "deploy: $INSTALL_DIR is where the machine runs its node (${WA_SERVICE_CLAIM:-unknown})"
elif [ -n "${WA_SERVICE_DIR:-}" ]; then
  echo "deploy: installing into $INSTALL_DIR because ${WA_SERVICE_CLAIM:-the machine named it} (not the old default)"
else
  # Neither a unit nor a running node: a machine that has never had one, or a probe that could not see them.
  # Both are "the target is unverified", which is a note and not a refusal - the check must not invent an
  # answer, and it must not be silent about not having one.
  note "no service definition and no node on :$PORT this deploy can name, so $INSTALL_DIR is the target only because nothing contradicted it"
fi

# Which tree does this deploy build from? `dirname $0/..` is a worktree only when this script is run from
# one, and the sentinel's `deploy` verb runs the copy installed beside the supervisor - whose parent is the
# install directory. Resolve it the way upgrade.sh resolves the runtime worktree, and refuse loudly rather
# than build something that cannot say what it is.
resolve_root() {
  if [ -n "${WA_DEPLOY_ROOT:-}" ]; then printf '%s' "$WA_DEPLOY_ROOT"; return; fi
  local beside=""
  beside="$(cd "$(dirname "$0")/.." && pwd)"
  if git -C "$beside" rev-parse --is-inside-work-tree >/dev/null 2>&1; then printf '%s' "$beside"; return; fi
  local recorded=""
  if [ -f "$INSTALL_DIR/runtime-worktree.txt" ]; then
    recorded="$(tr -d '\r\n' < "$INSTALL_DIR/runtime-worktree.txt")"
  fi
  case "$recorded" in
    *\\*)
      if command -v cygpath >/dev/null 2>&1; then recorded="$(cygpath -u "$recorded")"; fi ;;
  esac
  if [ -n "$recorded" ] && git -C "$recorded" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    printf '%s' "$recorded"; return
  fi
  printf ''
}
if [ -n "$EXPECTED_SHA" ]; then
  ROOT="$(cd "$(dirname "$0")/.." && pwd)"
else
  ROOT="$(resolve_root)"
fi
[ -n "$ROOT" ] || fail "cannot tell which worktree to deploy from: run this script from one, set WA_DEPLOY_ROOT, or record it in $INSTALL_DIR/runtime-worktree.txt - a deploy that cannot say what it builds does not build"
[ -d "$ROOT" ] || fail "the worktree to deploy from does not exist: $ROOT"
cd "$ROOT" || fail "cannot enter the worktree to deploy from: $ROOT"
# The tree this command was pointed at. Everything checked before the pin below is checked HERE, and every
# fact recorded about where the deploy came from names this directory. If it is a canonical checkout a
# landing may move it at any moment; the build reads a pinned worktree instead (step 3c).
SOURCE_ROOT="$ROOT"

# 0a. A NAMED TARGET IS A PROVEN ARTIFACT (Fable 30/11, the deploy lane's first rule). `--commit <sha>` deploys that
#     commit when it is on origin/main AND a release installs it by download (scripts/lib/deploy-target.sh); anything
#     else is refused naming the newest commit that is. It never moves a node backwards: a target the installed commit
#     already contains is refused unless WA_DEPLOY_ROLLBACK=1 says this is a rollback. The deploy then runs from a
#     detached worktree at the target - this script, that tree's sources - and step 0b's ancestry rule accepts it.
# --expected-sha (the sentinel's protocol deploy) asks the same question: "this exact proven sha" (Fable 30/11, (iv)).
if [ -n "$EXPECTED_SHA" ] && [ -n "$DEPLOY_TARGET_ARG" ] && [ "$EXPECTED_SHA" != "$DEPLOY_TARGET_ARG" ]; then
  fail "refused(target_twice): --commit $DEPLOY_TARGET_ARG and --expected-sha $EXPECTED_SHA name two targets; give one"
fi
[ -n "$DEPLOY_TARGET_ARG" ] || DEPLOY_TARGET_ARG="$EXPECTED_SHA"
DEPLOY_PROVEN=""
if [ -n "$DEPLOY_TARGET_ARG" ]; then
  . "$(cd "$(dirname "$0")" && pwd)/lib/deploy-target.sh" || fail "refused(target_lib_missing): scripts/lib/deploy-target.sh is not beside this script"
  git -C "$ROOT" fetch -q origin 2>/dev/null || true
  TARGET_SHA="$(git -C "$ROOT" rev-parse --verify -q "$DEPLOY_TARGET_ARG^{commit}" 2>/dev/null)" \
    || fail "refused(target_unknown): $DEPLOY_TARGET_ARG is not a commit this checkout has (git fetch, or name a full sha)"
  git -C "$ROOT" merge-base --is-ancestor "$TARGET_SHA" origin/main 2>/dev/null \
    || fail "refused(target_not_on_main): ${TARGET_SHA:0:12} is not on origin/main; a deploy installs main commits only"
  if wa_deploy_proven "$ROOT" "$TARGET_SHA"; then
    DEPLOY_PROVEN=yes
  elif [ "${WA_DEPLOY_UNPROVEN:-0}" = 1 ]; then
    # (v): building a commit no release installs is allowed only when asked for by name, and the install record says so.
    DEPLOY_PROVEN=unproven-by-request
    note "WA_DEPLOY_UNPROVEN=1: ${TARGET_SHA:0:12} has no release installable by download; building it from source, recorded as proven=unproven-by-request"
  else
    NEWEST_PROVEN="$(wa_deploy_newest_proven "$ROOT")" || NEWEST_PROVEN=""
    # The machine-readable line a requester reads (the old one sees a refusal; the new one can ask for this sha).
    echo "deploy: newest_proven=${NEWEST_PROVEN:-none}" >&2
    # Not yet proven: on main and newer than the newest proven - its artifact may still be on its way. Exit 75.
    if [ -n "$NEWEST_PROVEN" ] && git -C "$ROOT" merge-base --is-ancestor "$NEWEST_PROVEN" "$TARGET_SHA" 2>/dev/null; then FAIL_CODE=75; fi
    [ -n "$NEWEST_PROVEN" ] || FAIL_CODE=""
    # THE ANSWER IS A FIELD, NOT A SENTENCE (Fable 30/11): result.json carries outcome=not_proven and newest_proven,
    # and a sentinel keys on that (or on exit 75) - the sentence below is for people and may be reworded.
    DEPLOY_OUTCOME=not_proven
    fail "refused(target_not_proven): ${TARGET_SHA:0:12} has no release installable by download; the newest proven commit is ${NEWEST_PROVEN:-none found among the newest ${WA_DEPLOY_PROVEN_SCAN:-20} commits of origin/main}${NEWEST_PROVEN:+ - ask for that one: --commit $NEWEST_PROVEN, or --expected-sha $NEWEST_PROVEN from a sentinel}. Nothing was built."
  fi
  INSTALLED_SHA="$(sed -n 's/^commit=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1)"
  if [ -n "$INSTALLED_SHA" ] && [ "$INSTALLED_SHA" != "$TARGET_SHA" ] && [ "${WA_DEPLOY_ROLLBACK:-0}" != 1 ] \
    && git -C "$ROOT" cat-file -e "$INSTALLED_SHA^{commit}" 2>/dev/null \
    && git -C "$ROOT" merge-base --is-ancestor "$TARGET_SHA" "$INSTALLED_SHA" 2>/dev/null; then
    fail "refused(target_behind_installed): ${TARGET_SHA:0:12} is older than the installed ${INSTALLED_SHA:0:12}; a deploy moves forward only (WA_DEPLOY_ROLLBACK=1 with --reason for a rollback). Nothing was built."
  fi
  if [ "$(git -C "$ROOT" rev-parse HEAD 2>/dev/null)" != "$TARGET_SHA" ]; then
    TARGET_TREES="${WA_DEPLOY_PIN_DIR:-${TMPDIR:-/tmp}/wa-deploy-pins}"
    TARGET_TREE="$TARGET_TREES/target-${TARGET_SHA:0:12}"
    mkdir -p "$TARGET_TREES" || fail "refused(target_tree_unwritable): $TARGET_TREES"
    if [ "$(git -C "$TARGET_TREE" rev-parse HEAD 2>/dev/null)" != "$TARGET_SHA" ]; then
      # NEVER UNDER ANOTHER PROCESS (factory-boring item 24): this tree is outside the deploy lock, so a second deploy
      # or a proof may be building in it; a held tree is refused by name, never removed.
      . "$(dirname "$0")/lib/held-dir.sh"
      if [ -d "$TARGET_TREE" ] && HELD="$(wa_dir_held "$TARGET_TREE")"; then
        fail "refused(target_tree_held): $TARGET_TREE is held by another process (pid/path: $HELD), so it is not removed; nothing was built"
      fi
      git -C "$ROOT" worktree remove --force "$TARGET_TREE" >/dev/null 2>&1; rm -rf "$TARGET_TREE"
      git -C "$ROOT" worktree add -q --detach "$TARGET_TREE" "$TARGET_SHA" >/dev/null 2>&1 \
        || fail "refused(target_tree_failed): could not make a worktree at ${TARGET_SHA:0:12} in $TARGET_TREE"
    fi
    note "deploying the proven artifact ${TARGET_SHA:0:12} from $TARGET_TREE (the checkout $SOURCE_ROOT is at $(git -C "$ROOT" rev-parse --short=12 HEAD))"
    ROOT="$TARGET_TREE"; SOURCE_ROOT="$ROOT"; export WA_DEPLOY_ROOT="$ROOT"
    cd "$ROOT" || fail "cannot enter $ROOT"
  fi
fi

# THE DEPLOY SAYS IT IS RUNNING BEFORE ANY NETWORK - AND AFTER THE REFUSALS THAT NEED NONE (25/11, Fable).
# The record used to be written after the lock claim - after the components preflight, the git fetches, the program
# download and provisioning: the WHOLE download on a fleet node (49 s on work). During it nothing said a deploy was
# alive. So it moved to the top of the script (rc-cover, 97e201d5) - and that was one step too far: measured the same
# day (deploy.log 09:48Z-10:00Z), a deploy that this script then REFUSED ("deploying from a CLI turn needs a sentinel
# supervising the node", "cannot deploy from a turn running on the node it would replace") had already written the
# record, so a deploy that was never going to run took the live record and paused sessions. The record is written
# HERE: after every check above (the turn guards, the gate shell, the install directory, the service's own install),
# none of which touches the network, and before the first thing that does (0e, the components question).
# A LIVE HOLDER'S FILE IS NEVER TAKEN OVER, and the trap below clears only our own: a second deploy that is turned
# away must not release the sessions the first one is holding.
if ! command -v wa_deploy_alive_write >/dev/null 2>&1; then
  # no record mechanism: nothing can be "held" here, so this deploy writes the shared result as it always did
  HOLDS_ALIVE=1
fi
if command -v wa_deploy_alive_write >/dev/null 2>&1; then
  # A REFUSAL IS NOT SWALLOWED (25/11, measured in the runner: rows/20261125T044552Z). The 2>/dev/null here hid
  # refused(deploy_alive_held) and the deploy then walked on - through the pin check, to a fail that cleared the
  # record it had been refused to touch. A second deploy that a live one is holding must stop HERE, by name.
  _alive_err="${TMPDIR:-/tmp}/deploy-alive.$$.err"
  if wa_deploy_alive_write "$DEPLOY_ALIVE_DIR" "${WA_DEPLOY_IDLE_BOUND:-1800}" "${COMMIT:-unknown}" 2>"$_alive_err"; then
    rm -f "$_alive_err"
    HOLDS_ALIVE=1
    note "deploy: running state written (pid $$)"
  else
    _alive_rc=$?
    _alive_msg="$(tr '\n' ' ' < "$_alive_err" 2>/dev/null)"
    rm -f "$_alive_err"
    case "$_alive_msg" in
      "refused(deploy_alive_held)"*)
        # A REFUSED DEPLOY DOES NOT OWN THE RECORD (25/11, item 6): the deploy that IS running holds it, and this one
        # must not rewrite the result its follower is reading.
        HOLDS_ALIVE=0
        # A REFUSAL BEFORE ANYTHING WAS TOUCHED IS A PRE-SWAP REFUSAL (25/11, Fable's fix 2): it used to exit 3
        # with problems=1, and exit 3 now MEANS "installed, with problems" - a lie about a deploy that never
        # touched the node. fail() is the pre-swap path: exit 1, problems 0, the same four writes as every other.
        fail "$_alive_msg"
        ;;
    esac
    # NO RECORD MECHANISM IS NOT A CONFLICT (25/11): with no `wa_deploy_alive_write` there is no running-state record
    # to own, so the shared result keeps being written exactly as before.
    HOLDS_ALIVE=1
    note "could not write the deploy-running state in $DEPLOY_ALIVE_DIR: a session paused in this deploy may be resumed while it compiles"
  fi
fi
command -v wa_deploy_alive_clear >/dev/null 2>&1 && trap 'command -v wa_deploy_alive_clear >/dev/null 2>&1 && wa_deploy_alive_clear "$DEPLOY_ALIVE_DIR"' EXIT

# Before this deploy builds anything: collect what a killed earlier deploy left staged (see the rule above
# sweep_stale_staging). Early on purpose - a 248 MB leftover should not sit through a build, and the bound means the
# sweep's own cost cannot grow with the junk. AFTER THE RECORD on purpose (25/11, the orchestrator's read of this
# hunk): a second deploy started while a live one installs is refused above (deploy_alive_held) BEFORE it can sweep,
# so it never deletes the staged files of the install that is still running.
sweep_stale_staging

# 0e. THE COMPONENTS, ASKED BEFORE ANYTHING IS TOUCHED (24/11, work at 20:56Z). The update downloaded and
#     verified node-9a0c589adfa0, then found no bundle for its lock (components-df6f97708c72: HTTP 404),
#     spent two minutes fetching a toolchain for a fallback build, and died inside cargo - 117 s for an
#     answer that was available in the first second. A core and its components are ONE install
#     (docs/KERNEL.md, stream C), so a deploy whose components cannot be supplied has nothing to do here:
#     it says which bundle is missing and why this node cannot make one, and stops before the binary
#     decision, the build, or the download.
#
#     The question costs one sha256 per component and no network when they are already installed; the
#     channel is asked only when something is missing. An UNANSWERABLE question (no network, no lib) is a
#     note, not a refusal: the deploy then goes on and fails later where it can say more.
if command -v wa_components_preflight >/dev/null 2>&1 && command -v wa_components_shipped >/dev/null 2>&1; then
  PREFLIGHT_NAMES="$(wa_components_shipped "$ROOT" 2>/dev/null)"
  if [ -n "$PREFLIGHT_NAMES" ]; then
    PREFLIGHT_SAID="$(wa_components_preflight "$ROOT" "$INSTALL_DIR" $PREFLIGHT_NAMES 2>&1)"; PREFLIGHT_RC=$?
    case "$PREFLIGHT_RC" in
      0) [ -z "$PREFLIGHT_SAID" ] || note "$PREFLIGHT_SAID" ;;
      2) note "$PREFLIGHT_SAID" ;;
      *) fail "refused(component_not_installable): $PREFLIGHT_SAID. The components are the other half of this install, so nothing was fetched, built or installed. Publish that bundle where its bytes were pinned (bash scripts/publish-components.sh, then the gh line it prints), install it from a directory (WA_DEPLOY_COMPONENT_SOURCE=<dir> holding <name>.wasm and <name>.json for every pinned name), or give this node a toolchain (cargo and rustup) and let the deploy build them." ;;
    esac
  fi
fi

# Arm the checkout's git hooks by default (CRLF, main guard, generated prompt docs). Advisory: a
# config write cannot dirty the tree, and a failure here never stops a deploy.
[ -f "$ROOT/scripts/setup-hooks.sh" ] && bash "$ROOT/scripts/setup-hooks.sh" "$ROOT" || true
# From here a failure is drawn as a failed build: the rules below (clean, current, not a downgrade, the
# port, the toolchain) are the build's preflight, and each phase after it says how long it took.
if command -v wa_build_env >/dev/null 2>&1; then
  # THE SAME AUDIT fast.sh RUNS (item 8 of the node-ops round). wa_build_env APPLIES a record; the audit
  # is what says a key nothing reads. Without it here, a deploy silently ignored WA_BUILT_PATH or any
  # other misspelling while fast.sh on the same node refused it by name - one record, two answers.
  if command -v wa_build_env_audit >/dev/null 2>&1; then
    if ! build_env_note="$(wa_build_env_audit 2>&1)"; then
      printf '%s\n' "$build_env_note" >&2
      fail "refused(build_env_key_unknown): the build record names a setting no build reads (the refusal above names it); remove that line or add it to WA_BUILD_ENV_KEYS with the face that consumes it"
    fi
  fi
  if ! wa_build_env; then
    fail "refused(build_env_incomplete): the build record names a directory that is not there (the refusal above names it and the one line that fixes it)"
  fi
fi
if command -v wa_status_begin >/dev/null 2>&1; then
  wa_status_begin "$ROOT" "$(git rev-parse HEAD 2>/dev/null)"
  wa_phase preflight
fi

# Protocol identity must be safe before any refusal writes per-request evidence.
if [ -n "$REQUEST_ID" ]; then
  case "$REQUEST_ID" in *[!a-zA-Z0-9-]*) REQUEST_ID=""; fail "invalid protocol request id" ;; esac
fi

# 0b. A canonical checkout that is mid-landing is not a tree to read. Measured on wasm_the_first
#     (2026-11-10/11): a deploy asked to install while the landing queue's holder had merged and not yet
#     pushed, so HEAD was a merge commit that was not on origin/main, and the deploy refused with "this
#     tree's commit ... is not on origin/main" - correct, and useless: the next attempt met the next
#     landing. The deploy now WAITS (bounded) for the tree to be exactly origin/main and clean, saying
#     what it is waiting for, instead of racing the queue. The pin below then takes the lease and cannot
#     be moved by a landing at all.
WA_TREE_WAIT="${WA_DEPLOY_TREE_WAIT:-600}"
case "$WA_TREE_WAIT" in ''|*[!0-9]*) WA_TREE_WAIT=600 ;; esac
TREE_WAITED=0
git fetch -q origin 2>/dev/null || true
while :; do
  HEAD_NOW="$(git rev-parse HEAD 2>/dev/null || true)"
  MAIN_NOW="$(git rev-parse origin/main 2>/dev/null || true)"
  DIRT_NOW="$(git status --porcelain | wc -l | tr -d ' ')"
  # A detached worktree is a build pin, and no landing ever moves one. Waiting the whole bound for it to
  # become origin/main was 600 s spent on an answer that cannot change (wasm_the_first 2026-11-11, where
  # the cause was WA_DEPLOY_ROOT inherited by the watcher from the deploy that started it). Say it once.
  # ANCESTRY DECIDES FIRST (Fable 30/11): a detached tree at a commit that IS on main is a main commit (the rule just
  # below), and deploying a proven artifact means exactly such a tree. Only a detached tree OFF main is stale.
  # "On main" means on ANY main this checkout deploys from - origin and each wa.deployRemote (the rule below asks
  # the same set): a detached tree on host/main is not stale.
  PIN_ON_MAIN=no
  for PIN_REMOTE in origin $(git config --get-all wa.deployRemote 2>/dev/null); do
    git merge-base --is-ancestor "$HEAD_NOW" "$PIN_REMOTE/main" 2>/dev/null && { PIN_ON_MAIN=yes; break; }
  done
  if [ "$HEAD_NOW" != "$MAIN_NOW" ] && [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" = "HEAD" ] \
    && [ "$PIN_ON_MAIN" = no ]; then
    fail "refused(source_pin_stale): $SOURCE_ROOT is a detached worktree at ${HEAD_NOW:0:12}, which is not on origin/main (${MAIN_NOW:0:12}): a deploy installs main commits only, and a landing never fast-forwards a detached tree, so this wait could only time out after ${WA_TREE_WAIT}s. Unset WA_DEPLOY_ROOT (a deploy exports it for the processes it starts and a watcher started by one inherits it), or point it at the canonical checkout. Nothing was built."
  fi
  # IS THIS TREE ON MAIN, OR IS IT THE TIP? (P0, 27/11: a peer's update waited the full 600 s and refused
  # `canonical_busy` while the factory landed every ~10 minutes - with HEAD == origin/main as the test, a tree whose
  # deploy fetches can never install, because origin/main never stops moving.) Ancestry answers the question the
  # deploy actually needs: a tree on a main commit that has since moved forward IS main. A clean tree is still
  # required, and a commit that is NOT an ancestor still waits and then refuses by name.
  # Any main this checkout deploys from counts (PIN_ON_MAIN above: origin and each wa.deployRemote).
  if [ "$DIRT_NOW" = "0" ] && [ -n "$HEAD_NOW" ] && [ -n "$MAIN_NOW" ] && [ "$PIN_ON_MAIN" = yes ]; then
    [ "$HEAD_NOW" = "$MAIN_NOW" ] || note "the tree is on ${HEAD_NOW:0:12}, which is on $PIN_REMOTE/main but not origin/main's tip (${MAIN_NOW:0:12}): deploying the tree as it is, which is a main commit"
    break
  fi
  if [ "$TREE_WAITED" -ge "$WA_TREE_WAIT" ]; then
    fail "refused(canonical_busy): $SOURCE_ROOT is not on origin/main after waiting ${WA_TREE_WAIT}s (HEAD ${HEAD_NOW:0:12} is not an ancestor of origin/main ${MAIN_NOW:0:12}, ${DIRT_NOW} uncommitted change(s)); a landing that never stops is not a reason to wait, so this is refusal after the bound, not a rule about the tip"
  fi
  [ "$TREE_WAITED" = "0" ] && note "waiting for the canonical tree to be exactly origin/main: HEAD ${HEAD_NOW:0:12}, origin/main ${MAIN_NOW:0:12}, ${DIRT_NOW} uncommitted change(s) - a landing is in progress"
  sleep 5
  TREE_WAITED=$((TREE_WAITED + 5))
  [ $((TREE_WAITED % 60)) -eq 0 ] && note "still waiting for a quiet canonical tree after ${TREE_WAITED}s"
done
[ "$TREE_WAITED" = "0" ] || note "canonical tree is quiet after ${TREE_WAITED}s (origin/main ${MAIN_NOW:0:12}); continuing"

# 0c. The canonical runtime binding is decided HERE, before the build (item 9, 18/11). It used to be resolved in
#     the installing phase, after ~4 minutes of build and prove, so a second worktree on branch main cost the
#     whole build to learn one fact. The same script decides it in both places, and its message names every
#     candidate path. With WA_RUNTIME_WORKTREE set explicitly the operator has chosen, so nothing is decided.
#
#     The answer is kept in WA_RUNTIME_PREFLIGHT and NOT exported as WA_RUNTIME_WORKTREE (review of 18/11,
#     item 9). Exporting it made the install-time check below read a value that was already set and skip
#     itself - the "clean and equal to main" re-check after the build, which is the half that catches a second
#     worktree appearing while cargo ran. Step 6 asks the question again and compares the two answers.
WA_RUNTIME_PREFLIGHT=""
if [ -z "${WA_RUNTIME_WORKTREE:-}" ]; then
  BINDING_PREFLIGHT_SCRIPT="${SOURCE_ROOT:-$ROOT}/scripts/runtime-install-binding.mjs"
  BINDING_PREFLIGHT_REPO="${SOURCE_ROOT:-$ROOT}"
  if command -v cygpath >/dev/null 2>&1; then
    BINDING_PREFLIGHT_SCRIPT="$(cygpath -w "$BINDING_PREFLIGHT_SCRIPT")"
    BINDING_PREFLIGHT_REPO="$(cygpath -w "$BINDING_PREFLIGHT_REPO")"
  fi
  if ! WA_RUNTIME_PREFLIGHT="$("$NODE_BIN" "$BINDING_PREFLIGHT_SCRIPT" "$BINDING_PREFLIGHT_REPO" 2>&1)"; then
    fail "canonical runtime binding refused before anything was built: $WA_RUNTIME_PREFLIGHT"
  fi
  note "runtime worktree resolved before the build: $WA_RUNTIME_PREFLIGHT"
  # WHAT THE PREFLIGHT VERIFIED, kept for the install-time question (Victor on work, 27/11: the deploy passed
  # here, compiled for 1961 s, then refused with `deploy source must be the exact fetched origin/main` - a
  # sentence that cannot be acted on because it does not say WHAT moved). Both shas are recorded now, so the
  # late refusal names the difference instead of repeating the rule.
  WA_RUNTIME_PREFLIGHT_HEAD="$(git -C "$BINDING_PREFLIGHT_REPO" rev-parse HEAD 2>/dev/null || true)"
  WA_RUNTIME_PREFLIGHT_MAIN="$(git -C "$BINDING_PREFLIGHT_REPO" rev-parse "${WA_DEPLOY_MAIN_REF:-origin/main}" 2>/dev/null || true)"
fi

# 1. Clean. A build from a half-edited tree is not reproducible, and the file being edited is often the one
#    that matters.
DIRTY="$(git status --porcelain | wc -l | tr -d ' ')"
[ "$DIRTY" = "0" ] || fail "the tree has $DIRTY uncommitted change(s); commit or stash them first"

# 2. Current. Behind main is the failure this project has paid for repeatedly.
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
# Which main. origin/main always; and a checkout may name another remote as a source of main with
# `git config wa.deployRemote <remote>` - the laptop sandbox does (29/10): its operator's main arrives as a
# git bundle (remote `host`) before it is pushed anywhere, and the sentinel deploys it. The rules are the
# same against every named main: behind ANY of them refuses, and HEAD must be ON one of them. A tree behind
# origin/main is still refused when the other remote is ahead, so a stale laptop cannot undo GitHub's main.
# THE RULE IS STATED ONCE, in docs/DEPLOY-TARGET.md, and the sentinel's recorded target
# (rust/wa-sentinel/src/deploy_protocol.rs, target_commit_at) follows that statement: a change to it
# belongs in both places in one commit. Measured 24/11: the sentinel recorded a host bundle's main
# seven days behind because it read the named remote instead of the rule below, while this loop
# installed HEAD - and every text that spoke by the record named the stale commit.
MAIN_REFS=""
for MAIN_REMOTE in origin $(git config --get-all wa.deployRemote 2>/dev/null); do
  case " $MAIN_REFS " in *" $MAIN_REMOTE/main "*) continue ;; esac
  git fetch -q "$MAIN_REMOTE" 2>/dev/null || true
  git rev-parse --verify -q "$MAIN_REMOTE/main" >/dev/null && MAIN_REFS="$MAIN_REFS $MAIN_REMOTE/main"
done
MAIN_REFS="${MAIN_REFS# }"
DEPLOY_MAIN_REF=origin/main
for MAIN_REF in $MAIN_REFS; do
  # THE FOURTH ANSWER, JOINED (work retry 4): this picked the main ref only when HEAD EQUALLED it, so a tree that was
  # on main but behind its tip selected no ref at all and the checks below read an empty one. Ancestry is the rule.
  git merge-base --is-ancestor HEAD "$MAIN_REF" 2>/dev/null && { DEPLOY_MAIN_REF="$MAIN_REF"; break; }
done
export WA_DEPLOY_MAIN_REF="$DEPLOY_MAIN_REF"
if [ -n "$MAIN_REFS" ]; then
  for MAIN_REF in $MAIN_REFS; do
    BEHIND="$(git rev-list --count "HEAD..$MAIN_REF" 2>/dev/null || echo 0)"
  # THE THIRD ANSWER TO "IS THIS TREE MAIN", JOINED TO THE ONE OWNER (work retry 4, 27/11: the deploy said "the tree
  # is on 27b99c8ee9ec, which is on origin/main ... deploying the tree as it is" and then refused two lines later with
  # "this tree is 23 commit(s) behind origin/main; merge main first"). Step 0b decides that question by ancestry, and a
  # remote update deliberately fast-forwards the tree to a NAMED commit that may sit behind a moving tip. So being
  # behind is a fact to say, never a refusal: only a commit that is not on main at all is refused, at 0b.
  [ "$BEHIND" = "0" ] || note "the tree is $BEHIND commit(s) behind $MAIN_REF; deploying it as it is (it is a main commit, which is the rule at 0b)"
  done
  # ... and a tree AHEAD of main is the other half of the same failure. An unmerged `change/`
  # branch deploys fine, and then main lags the live binary, so the next main-side deploy is
  # refused as a downgrade - measured twice in one day (8c13f19, 4d4753f). The live install
  # must be a commit that is on main: merge the change first.
  #
  # This check used to be waived by `WA_INSTALL_DIR` being set ("a scratch directory is a test, not the
  # operator's node"), which made the rule switchable off with an environment variable - so the very
  # deploy that needed it most, one into some other directory, was the one that skipped it (finding F5 of
  # the review of change/deploy-unbound). It is unconditional now. `--require-main` is still accepted, as a
  # no-op kept for callers that pass it; the *rule* has its own test (scripts/test-deploy-on-main.sh)
  # rather than an exemption any caller can take.
  ON_MAIN=0
  for MAIN_REF in $MAIN_REFS; do git merge-base --is-ancestor HEAD "$MAIN_REF" 2>/dev/null && ON_MAIN=1; done
  [ "$ON_MAIN" = 1 ] \
    || fail "this tree's commit $(git rev-parse --short HEAD) is not on $(printf '%s' "$MAIN_REFS" | sed 's/ / or /g'); merge it to main and deploy from there - an unmerged deploy leaves main behind the live node"
fi
COMMIT="$(git rev-parse --short HEAD)"
# THE ALIVE RECORD NAMES THE COMMIT AS SOON AS THERE IS ONE (25/11, measured during the rc-cover install): the record
# is written as the deploy's first act, before COMMIT is resolved, so it said "commit":"unknown" - and a worker turn
# held during that install was told it was "waiting for the install of unknown". Same pid, same start time: only the
# commit changes, and the write still refuses a holder that is not us.
if command -v wa_deploy_alive_write >/dev/null 2>&1 && [ -n "${DEPLOY_ALIVE_DIR:-}" ]; then
  wa_deploy_alive_write "$DEPLOY_ALIVE_DIR" "${WA_DEPLOY_IDLE_BOUND:-1800}" "$COMMIT" >/dev/null 2>&1 || true
fi
# THE FULL ID, for the record (24/11): `COMMIT` is a display id (12 hex) and installed.txt names ids a reader
# compares - a covering install records commit= as the TREE it installed, and a 12-hex value there is refused
# by the record's own 40-hex rule.
COMMIT_FULL="$(git rev-parse HEAD)"
# The release this commit IS, when it is one. Recorded at install so the node can answer "am I behind?"
# without resolving a tag back to a commit over the network: `lua/core/release.lua` compares tags, and
# an install with no tag answers `unknown` rather than "up to date". Empty is a fact (a commit that was
# never released), so the line is omitted rather than written as `release=`.
RELEASE="$(git describe --tags --exact-match "$COMMIT" 2>/dev/null | sed 's/^v//' || true)"
if [ -n "$EXPECTED_SHA" ]; then
  case "$REQUEST_ID" in ''|*[!a-zA-Z0-9-]*) fail "invalid protocol request id" ;; esac
  [ "$(git rev-parse HEAD)" = "$EXPECTED_SHA" ] || fail "source changed from expected SHA before build"
  # On main, not the tip (Fable 30/11, (iv)): step 0a proved it, and checks it again here against the fetched main.
  git merge-base --is-ancestor "$EXPECTED_SHA" origin/main 2>/dev/null || fail "expected SHA is not on origin/main"
fi

# 2b. The port this deploy will be restarted onto, and who is holding it right now.
#
# A node that cannot bind the port it is restarted onto does not fail visibly: on 2026-09-29 the unit's own
# process started, printed `[serve] bind 127.0.0.1:8799 failed: Address already in use (os error 98)`, and
# *exited 0* - a stray node (pid 644564, ppid 1, running for 3h10m) held :8799 and :8800 - so systemd saw a
# clean exit and restarted it every three seconds: 61,117 times. The deploy in that window reported success,
# because the pid answering /health was the stray's, not the one it had installed. This asks the question
# before anything is built or replaced: is the process on the port the one this deploy is about to restart?
# If it is not, the deploy stops and names the process, its parent and its image instead of installing beside
# it. Waiting until after the swap is what made the earlier version read someone else's outcome.
if command -v wa_port_pid >/dev/null 2>&1; then
  LISTENER_PID="$(wa_port_pid "$PORT")"
  # WHICH PID IS THE NODE: one answer (02/12), shared with verify-install.sh and upgrade.sh. Under a unit it
  # is systemd's MainPID and the file beside the install is not read at all; without a unit the file counts
  # only when it names the process holding the port, and a disagreement is SAID, not trusted.
  WA_NODE_PID=""; WA_NODE_PID_SOURCE=none; WA_NODE_PID_CLAIM=""; WA_NODE_UNIT=""
  if command -v wa_read_node_pid >/dev/null 2>&1; then
    wa_read_node_pid
  else
    WA_NODE_PID="$( { tr -d '[:space:]' < "$INSTALL_DIR/serve.pid"; } 2>/dev/null)"
    WA_NODE_PID_SOURCE="$( [ -n "$WA_NODE_PID" ] && echo file || echo none )"
    WA_NODE_PID_CLAIM="serve.pid $INSTALL_DIR/serve.pid names ${WA_NODE_PID:-nothing}; no service-target helper beside this script, so nothing asked the machine which pid is the node"
  fi
  # THE PORT HOLDER IS NOT "NAMED" (Fable 02/12 14:40Z). wa_read_node_pid answers source=port with the pid of
  # whoever holds the port, so an EXPECTED_PID taken from it would make "this is the node the deploy will
  # restart" true for ANY process there - a foreign one included - and the refusal below could never fire.
  # Only a unit, or a file that names the holder (the library guarantees it did), names the node; a bare port
  # goes down the "whose install is it" path.
  case "$WA_NODE_PID_SOURCE" in
    unit|file) SERVICE_PID="$WA_NODE_PID"; RECORDED_PID="$WA_NODE_PID"; EXPECTED_PID="$WA_NODE_PID" ;;
    *) SERVICE_PID=""; RECORDED_PID=""; EXPECTED_PID="" ;;
  esac
  LISTENER_IMAGE=""
  [ -n "$LISTENER_PID" ] && LISTENER_IMAGE="$(wa_pid_image "$LISTENER_PID")"
  LISTENER_DIR=""
  [ -n "$LISTENER_IMAGE" ] && LISTENER_DIR="${LISTENER_IMAGE%/*}"
  [ "$LISTENER_DIR" = "$LISTENER_IMAGE" ] && LISTENER_DIR=""
  # TWO INSTALLS, ONE PORT - kept from the 29/09 incident and moved to where it can fire: when the process on
  # the port runs from a different install, no restart this deploy asks for can land on it.
  if [ -n "$LISTENER_DIR" ] && ! wa_same_dir "$LISTENER_DIR" "$INSTALL_DIR"; then
    fail "the node holding :$PORT runs $LISTENER_IMAGE, but this deploy would install into $INSTALL_DIR - two installs, one port; installing here would leave the running node untouched and the install that answers unrecorded"
  fi
  if [ -z "$LISTENER_PID" ]; then
    echo "deploy: nothing is listening on :$PORT; the restart will be the only node on it"
  elif [ -n "$EXPECTED_PID" ] && [ "$EXPECTED_PID" = "$LISTENER_PID" ]; then
    echo "deploy: :$PORT is held by $(wa_pid_label "$LISTENER_PID"), the node this deploy will restart ($WA_NODE_PID_CLAIM)"
  elif [ -n "$LISTENER_DIR" ] && wa_same_dir "$LISTENER_DIR" "$INSTALL_DIR"; then
    # The install is the right one, but nothing on this machine names that pid: a service that is not running
    # it, a serve.pid that names a process that is gone, or a unit this probe could not ask. Say which, and
    # carry on rather than refusing on a bookkeeping gap.
    note ":$PORT is held by $(wa_pid_label "$LISTENER_PID"), whose install is this one, and nothing names it: $WA_NODE_PID_CLAIM"
  else
    fail "cannot bind the port this node will be restarted onto: :$PORT is held by $(wa_pid_label "$LISTENER_PID")${LISTENER_IMAGE:+ (install ${LISTENER_DIR:-unknown})}, and this deploy installs into $INSTALL_DIR: $WA_NODE_PID_CLAIM. Stop that process, or deploy the install it belongs to"
  fi
else
  note "no service-target helper beside this script, so nothing asked who holds :$PORT"
fi

echo "deploy: $BRANCH@$COMMIT -> $INSTALL_DIR (port $PORT)"

# 2d. IS THIS TREE'S COMMIT ON A BRANCH THE REMOTE HAS? (scripts/lib/shared-commit.sh - the same answer every
# publisher asks, and `git ls-remote` is what answers it: a local refs/remotes/* ref is a memory of a fetch, not
# something anybody else can see.) MEASURED 18/11: a node ran a build of 8 commits that were on no landed branch,
# shipped from a detached HEAD; the artifact looked landed and the next deploy of main removed the features.
# Asked here, BEFORE the build, so a refusal leaves the node untouched instead of stopping halfway through an
# install (the wave ship step runs after the files are placed).
. "$ROOT/scripts/lib/commit-id.sh"  # wa_same_commit: the installed binary is judged by commit, not by spelling
UNSHARED_COMMIT=0
if [ -f "$ROOT/scripts/lib/shared-commit.sh" ]; then
  . "$ROOT/scripts/lib/shared-commit.sh"
  SHARED_BRANCHES="$(wa_commit_shared "$ROOT" "$COMMIT" "${WA_DEPLOY_REMOTE:-origin}")"; SHARED_RC=$?
  case "$SHARED_RC" in
    0) note "commit ${COMMIT:0:12} is on a pushed branch: $(printf '%s' "$SHARED_BRANCHES" | head -1)" ;;
    *)
      UNSHARED_COMMIT=1
      if [ "${FORCE:-0}" = 1 ] && [ -n "${REASON:-}" ]; then
        note "commit_not_on_pushed_branch accepted with --force --reason: ${COMMIT:0:12} is on no branch the remote has ($([ "$SHARED_RC" = 1 ] && echo 'the remote says no' || echo 'the remote could not be asked')); by=$(id -un 2>/dev/null || echo unknown)"
      else
        fail "refused(commit_not_on_pushed_branch): ${COMMIT:0:12} is on no branch the remote has ($([ "$SHARED_RC" = 1 ] && echo "git ls-remote --heads ${WA_DEPLOY_REMOTE:-origin} answers: no branch contains it" || echo 'the remote could not be asked, and an unanswerable question is a refusal')). Installing it would put a build on a node that no landed branch can reproduce or review - the 18/11 shape - and the next deploy of main would silently remove whatever it carries. Nothing was built and nothing was installed. Push the branch (git push ${WA_DEPLOY_REMOTE:-origin} $BRANCH), or pass --force --reason <text> and the override is recorded."
      fi ;;
  esac
else
  note "scripts/lib/shared-commit.sh is not beside this script, so nothing asked whether $COMMIT is shared"
fi
# 3. Never replace something better with something worse.
#
# The gap this closes, and it was not hypothetical. Rules 1 and 2 ask about *this* tree - is it clean, does
# it see main - and neither had any opinion about the install being replaced, so "deploy the newer thing" and
# "deploy the older thing" were the same command. A deploy from main then replaced an install built from a
# branch that was ahead of main, and silently undid three fixes: the in-turn refusal, installed.txt's
# via=/upgrade_sha256=/source_provenance=, and the sentinel's capture of the upgrade's own output. Nothing
# failed, nothing was recorded, and the only way to see it was to compare hashes by hand.
#
# The rule is ancestry, not equality. A deploy may move the install forward, or install the same commit
# again, but not to a commit that does not contain what is running. A deliberate rollback is still possible,
# and it is now a recorded act: `wa update <node> --rollback` restores the previous pair and writes a pin
# (lua/core/pins.lua), so the intent is on the record instead of being inferred from whichever branch is
# checked out.
#
# WHAT IS RUNNING IS ASKED OF THE RUNNING BINARY, NOT READ OUT OF installed.txt.
#
# MEASURED 18/11: the node on `work` ran a build of 8 commits that were on no landed branch, and its
# installed.txt said commit=14963b6f - a record written by the party that MEANT to install. A sentinel deploy
# of main compared this tree against that record, saw an ancestor, and replaced the node, removing features
# that had been working. The record was never the witness; the binary is (`wa --build-info`, compiled in by
# rust/wa-host/build.rs). So the question is asked of the binary, and the record is only a fallback for an
# install older than --build-info - named as such, never silently trusted.
wa_running_identity "$INSTALL_DIR"
RUNNING_BIN="$WA_RUNNING_BIN"
RUNNING_COMMIT="$WA_RUNNING_COMMIT"
RUNNING_DIRTY="$WA_RUNNING_DIRTY"
RUNNING_SOURCE="$WA_RUNNING_SOURCE"
RUNNING_WHY="$WA_RUNNING_WHY"
RECORD_IS_THESE_BYTES="$WA_RUNNING_RECORD_IS_BYTES"
INSTALLED_COMMIT="$WA_RUNNING_RECORD_COMMIT"
if [ "$RUNNING_SOURCE" = binary ]; then
  note "running binary: commit ${RUNNING_COMMIT:0:12} (tree $(wa_build_field "$(wa_build_info "$RUNNING_BIN" 2>/dev/null)" tree | cut -c1-12), dirty $RUNNING_DIRTY) - asked of the binary, not read from installed.txt"
elif [ "$RUNNING_SOURCE" = record ]; then
  note "the running binary cannot name its own commit; the install record names commit ${RUNNING_COMMIT:0:12} for THESE bytes (its sha256 is the binary's) - recorded as a fallback, not as the witness"
fi
# ...AND THE RECORD IS ONLY EVIDENCE IF IT IS ABOUT THESE BYTES. A record that names another sha256 is
# provably not this binary's: its commit= says nothing about what is running, and reading it as if it did is
# exactly how a deploy of main replaced a build of 8 unlanded commits on this machine and on work (18/11):
# the record said 14963b6f, an ancestor of main, and the bytes were something else entirely.
if [ "$RUNNING_SOURCE" = record_mismatch ]; then
  if [ "${FORCE:-0}" != 1 ] || [ -z "${REASON:-}" ]; then
    fail "downgrade_unprovable(record_not_this_binary): $INSTALL_DIR/installed.txt names sha256 $(sed -n 's/^sha256=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1 | cut -c1-12) but the binary at $RUNNING_BIN is $(sha256sum < "$RUNNING_BIN" 2>/dev/null | cut -c1-12), so the record's commit=$(printf '%s' "${INSTALLED_COMMIT:-unknown}" | cut -c1-12) describes bytes that are no longer here and nothing can say whether this tree $COMMIT contains what IS running. Nothing was built and nothing was installed. Ask the node what it runs (wa --build-info needs a binary that has it: rebuild or roll it back first), or pass --force --reason <text> and the override is recorded."
  fi
  note "the install record is not these bytes (recorded sha256 != the binary's); its commit= is not evidence, and --force --reason was given: ancestry_unverified=yes"
  note "ancestry_unverified=yes overrode=record_not_this_binary ancestry_replaced=$(printf '%s' "${INSTALLED_COMMIT:-unknown}" | cut -c1-40) ancestry_target=$COMMIT ancestry_by=$(id -un 2>/dev/null || echo unknown)"
  RUNNING_COMMIT=""
  ANCESTRY_UNVERIFIED=yes
fi
# A BINARY IS INSTALLED AND NOTHING PROVES WHICH COMMIT IT IS (round-3 item 1). This used to fall through to
# the "first install" branch below, because the identity was empty - so an install whose binary predates
# --build-info, or whose record named a commit and no sha256=, was replaceable with no ancestry question at all.
# "Nothing is running here" and "nothing can say what is running here" are different answers, and only the first
# is free: a machine that never had an install has nothing to lose, while an install nobody can identify may
# carry work that exists nowhere else.
if [ "$RUNNING_SOURCE" = unprovable ]; then
  if [ "${FORCE:-0}" = 1 ] && [ -n "${REASON:-}" ]; then
    ANCESTRY_UNVERIFIED=yes
    note "ancestry_unverified=yes overrode=running_commit_unprovable ancestry_target=$COMMIT ancestry_by=$(id -un 2>/dev/null || echo unknown) ancestry_note=$(printf '%s' "$RUNNING_WHY" | tr '\r\n' '  ')"
    note "OVERRIDE, recorded: nothing here can prove which commit is installed ($RUNNING_WHY); the deploy goes on because --force --reason says so"
  else
    fail "refused(running_commit_unprovable): $RUNNING_WHY, so nothing can show whether this tree $COMMIT contains what is installed - replacing it could remove work that exists nowhere else. Nothing was built and nothing was installed. Make it answerable (rebuild or roll back the node first, ask it directly with wa --build-info, or write a record whose sha256= is the binary's: sha256sum < $INSTALL_DIR/wa), or pass --force --reason <text> and the override is recorded in deploy.log and installed.txt."
  fi
fi
# A --force that is used is recorded with everything a reader needs: who, when, why, and what it overrode.
# It is written before the decision, so a deploy that dies between here and the record step still answers
# "who let this through" (deploy.log is append-only and survives the swap).
if [ "${FORCE:-0}" = 1 ]; then
  note "force_requested reason=$(printf '%s' "${REASON:-}" | tr '\r\n' '  ') by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
fi
if [ -z "$RUNNING_COMMIT" ]; then
  # A FIRST INSTALL IS THE ONE CASE THAT IS NOT IGNORANCE, and it is the only case that reaches this line now:
  # nothing is installed in $INSTALL_DIR at all. An install that exists but cannot name its commit was refused
  # (or overridden, and recorded) above - it is not a first install (round-3 item 1).
  if wa_running_first_install; then
    echo "deploy: nothing is installed in $INSTALL_DIR - this is a first install, not a downgrade"
  elif [ "${ANCESTRY_UNVERIFIED:-no}" = yes ]; then
    # ONLY WHEN AN OVERRIDE WAS GIVEN (round-4 item 1). This sentence used to be printed for every empty running
    # commit that was not a first install, and the one path that reached it with no override was the round-4 hole
    # in wa_running_identity (a record about these bytes naming no commit answered source=none): the deploy
    # installed and claimed "the override above was recorded as ancestry_unverified=yes" with nothing above it.
    # The identity function no longer answers that way, and this line no longer claims an override it cannot see.
    echo "deploy: nothing here names the commit that is installed ($RUNNING_WHY); the override above was recorded as ancestry_unverified=yes, and no ancestry question can be asked"
  else
    # A GUARD, NOT A PATH: an empty running commit with no recorded override is a deploy that would replace bytes
    # nobody can name while telling the operator the override was recorded. It refuses rather than deciding for them.
    fail "refused(ancestry_override_unrecorded): nothing here names the commit that is installed ($RUNNING_WHY) and no override was recorded, so no ancestry question can be asked and no record could say why this deploy went on. Nothing was built and nothing was installed. This is a hole in the callers' bookkeeping, not something to work around: make the running bytes name themselves (wa --build-info, or a record whose sha256= is the binary's), or pass --force --reason <text> and the override is recorded in deploy.log and installed.txt."
  fi
else
  # A RUNNING BINARY THAT WAS BUILT FROM A DIRTY TREE. Its bytes are a commit PLUS uncommitted changes, and no
  # commit anywhere contains those changes - so replacing it loses work that exists on that machine only. The
  # commit-level ancestry question cannot see that at all (the target contains the commit, and the local edits
  # go anyway), which is why it is asked here, before the verdict, and refuses on its own ground.
  if [ "$RUNNING_DIRTY" = true ]; then
    if [ "${FORCE:-0}" != 1 ] || [ -z "${REASON:-}" ]; then
      fail "downgrade refused(dirty_running_binary): the binary at $RUNNING_BIN reports commit $RUNNING_COMMIT with dirty=true - it was built from a tree with uncommitted changes, so those bytes are that commit PLUS edits that no commit contains. Replacing it destroys them, and no rollback can bring them back. Nothing was built and nothing was installed. Commit the changes in that tree and rebuild (then the ancestry question is answerable), or pass --force --reason <text> to lose them on purpose (recorded in deploy.log and installed.txt)."
    fi
    note "dirty_running_binary accepted with --force --reason: ancestry_unverified=yes running_dirty=true ancestry_replaced=$RUNNING_COMMIT ancestry_target=$COMMIT"
    ANCESTRY_UNVERIFIED=yes
  elif [ "$RUNNING_DIRTY" = unknown ] && [ "$RUNNING_SOURCE" = binary ]; then
    # The binary answered --build-info but not the dirty field: a partial answer is not a clean one.
    if [ "${FORCE:-0}" != 1 ] || [ -z "${REASON:-}" ]; then
      fail "refused(ancestry_unknown): the running binary at $RUNNING_BIN reports commit $RUNNING_COMMIT but cannot say whether it was built from a clean tree (dirty=unknown), so nothing can say whether replacing it loses uncommitted work. Nothing was built and nothing was installed. Ask it directly (wa --build-info), or pass --force --reason <text> and the deploy goes on (recorded)."
    fi
    note "ancestry_unverified=yes overrode=running_dirty_unknown ancestry_running=$RUNNING_COMMIT ancestry_target=$COMMIT ancestry_by=$(id -un 2>/dev/null || echo unknown)"
    ANCESTRY_UNVERIFIED=yes
  fi
  WA_ANCESTRY_TARGET="$COMMIT"
  wa_ancestry_verdict "$ROOT" "$WA_ANCESTRY_TARGET" "$RUNNING_COMMIT" "" "$RUNNING_BIN"
  ANCESTRY_VERDICT=$?
  # A checkout that does not carry the running commit is the 18/11 shape: this deployer's clone had never seen
  # the node's build. One bounded fetch is cheaper than a refusal, and the verdict is asked again afterwards; a
  # fetch that cannot reach the commit leaves the answer exactly as unknown as it was.
  if [ "$ANCESTRY_VERDICT" = 2 ] && ! git -C "$ROOT" cat-file -e "$RUNNING_COMMIT^{commit}" 2>/dev/null; then
    if wa_ancestry_fetch_missing "$ROOT" "$RUNNING_COMMIT"; then
      note "this checkout did not carry running commit $RUNNING_COMMIT; fetched its history and asked the verdict again"
      wa_ancestry_verdict "$ROOT" "$WA_ANCESTRY_TARGET" "$RUNNING_COMMIT" "" "$RUNNING_BIN"
      ANCESTRY_VERDICT=$?
    else
      note "running commit $RUNNING_COMMIT is not in $ROOT and could not be fetched; the verdict is asked of what is here"
    fi
  fi
  case "$ANCESTRY_VERDICT" in
    0) : ;;
    1)
      # A KNOWN loss, and the refusal names it: which commit is running, which tree is the target, and the
      # commits the target does not have - the list an operator needs to decide whether they mean it.
      if [ "${FORCE:-0}" = 1 ]; then
        if [ -z "${REASON:-}" ]; then
          fail "refused(override_reason_required): --force replaces running commit $RUNNING_COMMIT with $COMMIT, which does not contain it, and the commits that would be lost are printed above - say why with --reason <text>; nothing was built and nothing was installed"
        fi
        ANCESTRY_OVERRIDE="$REASON"
        # Recorded here as well as in installed.txt, because a deploy that dies before its record step still
        # has to answer "who let this through, and why" - deploy.log is append-only and survives the swap.
        note "ancestry_override=$(printf '%s' "$REASON" | tr '\r\n' '  ') ancestry_replaced=$RUNNING_COMMIT ancestry_target=$COMMIT ancestry_by=$(id -un 2>/dev/null || echo unknown)"
        note "OVERRIDE, recorded: $COMMIT does not contain running commit $RUNNING_COMMIT; the deploy goes on because --force --reason says so"
      else
        fail "downgrade refused(node_not_contained): the running binary is commit $RUNNING_COMMIT ($RUNNING_WHY; ${WA_ANCESTRY_LOST_COUNT:-?} commit(s) would be lost; ${WA_ANCESTRY_WHY:-no detail}) and this tree $COMMIT does not contain it - replacing would remove work that is running now. Lost commits, newest first:
${WA_ANCESTRY_LOST:-  (the lost commits could not be listed)}
Nothing was built and nothing was installed. To go back on purpose use 'wa update <node> --rollback' (it restores the previous pair and records a pin), or pass --force --reason <text> to deploy this tree anyway (recorded in installed.txt)."
      fi ;;
    *)
      # UNKNOWN REFUSES. This used to be a note and the deploy went on - which is exactly the 18/11 hole: the
      # running commit was absent from this checkout, the verdict was "cannot tell", and main was installed
      # over a build of 8 commits that nothing here had ever seen. A deploy that cannot show what it would
      # lose does not get to lose it.
      if [ "${FORCE:-0}" = 1 ] && [ -n "${REASON:-}" ]; then
        ANCESTRY_UNVERIFIED=yes
        note "ancestry_unverified=yes overrode=ancestry_unknown ancestry_running=$RUNNING_COMMIT ancestry_target=$COMMIT ancestry_by=$(id -un 2>/dev/null || echo unknown) ancestry_note=$(printf '%s' "${WA_ANCESTRY_WHY:-unknown}" | tr '\r\n' '  ')"
        note "OVERRIDE, recorded: nothing here could establish what this deploy would lose (${WA_ANCESTRY_WHY:-unknown}); the deploy goes on because --force --reason says so"
      else
        fail "refused(ancestry_unknown): nothing here can establish whether this deploy would go backwards: ${WA_ANCESTRY_WHY:-the verdict answered nothing}. The running commit is ${RUNNING_COMMIT:-unknown} ($RUNNING_WHY) and this tree is $COMMIT. An unknown is refused, not assumed away: nothing was built and nothing was installed. Make it answerable (fetch the history that carries the running commit: git -C $ROOT fetch --unshallow; or ask the node: wa --build-info on $RUNNING_BIN), or pass --force --reason <text> and the override is recorded in deploy.log and installed.txt."
      fi ;;
  esac
fi

# 3b. THE NODE'S OWN PIN, BEFORE THE BUILD.
#
# A pin is the record an operator wrote when they put this node somewhere on purpose (lua/core/pins.lua),
# and a rollback writes the same record into THIS node's own store. It is read here, before anything is
# built, because the order is the difference between a refusal and an hour of compilation followed by a
# refusal: upgrade.sh reads the same pin (scripts/lib/node-pins.sh) but it runs after the build. Only a
# target that IS the pinned commit, IS the awaited commit, or CONTAINS an awaited commit this pin names
# releases it - a pin with no awaited commit never releases by a deploy, and that is said, not implied.
if command -v wa_node_pin_gate >/dev/null 2>&1; then
  WA_PIN_NODE="$(wa_node_name)"
  PIN_STATE=0; PIN_REPORT="$(wa_node_pin_gate "$WA_PIN_NODE" "" "$COMMIT" "$ROOT" 2>&1)" || PIN_STATE=$?
  [ -n "$PIN_REPORT" ] && note "$PIN_REPORT"
  if [ "$PIN_STATE" != 0 ]; then
    if [ "${FORCE:-0}" = 1 ] && [ -n "${REASON:-}" ]; then
      pin_override="$(printf '%s' "$REASON" | tr '\r\n' '  ')"
      note "OVERRIDE, recorded: $WA_PIN_NODE is pinned and this deploy does not release it; going on because --force --reason says so"
      note "force_requested rule=node_pinned reason=$pin_override by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      PIN_OVERRIDDEN=yes
    else
      fail "node_pinned: $WA_PIN_NODE carries an active pin, so this deploy was refused before it built anything - a pin is a record that the node was put somewhere on purpose, and an ordinary deploy is exactly what undoes it (measured 18/11: three hand-made rollbacks did not survive the next one). Nothing was built and nothing was installed. $(wa_pin_escape "$WA_PIN_NODE")"
    fi
  fi
else
  fail "refused(node_pin_reader_missing): scripts/lib/node-pins.sh is not beside this deploy, so nothing can read this node's own pin and a deploy could walk over a rollback nobody can see. Nothing was built and nothing was installed. Install this deploy from a tree that ships the lib, or set WA_NODE_PINS_LIB_OVERRIDE to it."
fi

# 3c. Lua fast path (docs/KERNEL.md, 05/11). Half of all changes touch only files nothing compiles
#     (Lua core, docs, scripts, tests, UI). Those keep the installed binary - built by an earlier
#     deploy and verified then - and install only the Lua tree beside it (lua-core/, every file pinned,
#     plus the binary's capability digest; the binary refuses a tree whose digest differs from its own).
#     Anything compiled - rust/, wit/ (host bindings are generated from it), Cargo files, code-mode build
#     inputs - takes the full build below. WA_DEPLOY_FULL=1 forces the full build.
#
#     "Which paths are compiled inputs" is NOT spelled here: scripts/lib/node-binaries.sh's
#     wa_compiled_input is the one definition, and the same function digests a published release's
#     compiled inputs (job relmatch), so "this change needs no new binary" and "that release IS this
#     commit's binary" can never disagree about the same file.
LUA_FAST=0
# WHICH COMMIT THE BINARY THIS DEPLOY KEEPS IS A BUILD OF (21/11). The Lua fast path installs no binary: it
# keeps $INSTALL_DIR/wa and replaces the Lua tree beside it, so its record has to name BOTH - the tree it
# installed (that is `commit=`, written by record_installed below) and the commit the kept bytes are
# (binary_commit=). The evidence order is this file's own doctrine (scripts/lib/install-record.sh): the binary
# first, then whatever a record says about it.
#
#   1. the binary itself, whenever it answers `wa --build-info`. It is the very file this deploy keeps, so its
#      own answer cannot be stale - and WA_RUNNING_SOURCE=record is the same evidence, because
#      wa_running_identity only says `record` after wa_record_describes proved the record's sha256= IS these
#      bytes. Neither of the other two sources is a witness for a binary that can answer.
#   2. binary_commit=, what a previous fast-path deploy wrote about those same bytes.
#   3. nothing: binary_commit= is then written as `unknown` with binary_commit_why= (record_installed below).
#      NOT the record's commit=: since 21/11 a fast-path record puts the LUA TREE there, so reading that as the
#      binary's commit would be this same bug with the opposite sign.
#
# MEASURED 21/11 on avell, twice (land254 de2c755f, land257 93168d96). This block used to be
#   INSTALLED_COMMIT="$WA_RUNNING_RECORD_COMMIT"  -> "" whenever the binary can answer, because
# wa_running_identity returns as soon as the binary names its commit and never reads the record. So a Lua-only
# deploy after a full install expected $COMMIT, kept the binary, installed the tree, restarted the node, and
# then refused its own install as refused(build_commit_mismatch) - leaving the previous record in place and
# failing the deploy unit. The install was right and the record said otherwise.
# (scripts/test-deploy-luafast-record.sh extracts this block - from the LUA_FAST=0 above to the INSTALLED_BIN=
#  below - and runs it, so keep it runnable with only INSTALL_DIR, note and the RUNNING_* variables set.)
INSTALLED_BINARY_COMMIT=""
case "${RUNNING_SOURCE:-}" in
  binary|record) INSTALLED_BINARY_COMMIT="${RUNNING_COMMIT:-}" ;;
esac
RECORD_BINARY_COMMIT="$(sed -n 's/^binary_commit=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
# `unknown` is a value every reader of this file blanks (the same convention as wa_running_identity's read), not
# a commit id: it must never be compared with a binary's answer.
[ "$RECORD_BINARY_COMMIT" = unknown ] && RECORD_BINARY_COMMIT=""
RECORD_LUA_FAST="$(sed -n 's/^lua_fast_path=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
if [ "$RECORD_LUA_FAST" = 1 ] && [ "${RUNNING_SOURCE:-}" = record ]; then
  # A record that describes a fast-path install names the LUA TREE in commit=, so its commit= is not evidence
  # about the binary beside it; only binary_commit= speaks for the bytes. Reached when the kept binary stopped
  # answering after that record was written (a bounded probe that timed out), which is exactly the moment a
  # guess taken from the record would be worst.
  INSTALLED_BINARY_COMMIT=""
fi
if [ -n "$INSTALLED_BINARY_COMMIT" ] && [ -n "$RECORD_BINARY_COMMIT" ] && [ "$INSTALLED_BINARY_COMMIT" != "$RECORD_BINARY_COMMIT" ]; then
  # Nothing is replaced on a fast path, so there is nothing to refuse here: the bytes are the witness and the
  # record is a claim that disagrees with them. It is recorded, because a record that stopped matching the
  # binary is a fact about this machine (a hand-placed binary, a pair restored by hand) that the next reader
  # should not have to rediscover.
  note "the install record says binary_commit=${RECORD_BINARY_COMMIT:0:12} but the binary kept here reports ${INSTALLED_BINARY_COMMIT:0:12}; the binary is the witness and the record below is written from its answer"
fi
[ -n "$INSTALLED_BINARY_COMMIT" ] || INSTALLED_BINARY_COMMIT="$RECORD_BINARY_COMMIT"
INSTALLED_BIN="$INSTALL_DIR/wa"; [ -f "$INSTALLED_BIN.exe" ] && INSTALLED_BIN="$INSTALLED_BIN.exe"
# The fast path needs a binary that *runs* a staged Lua tree, not one that only verifies it. `--lua-tree`
# proves the bytes are complete and compatible; the property the fast path depends on is that the runtime
# then prefers those bytes over its compiled-in copy, because the deploy's own embedded check compares
# `EMBEDDED` against the tree. Measured 10/11 on wasm_the_first: the installed `a408c11b` verified a staged
# `67724745` tree with `--lua-tree` and then ran its own copy, so the check failed on the first differing
# module (`stale embedded module: lua/core/server.lua`) and the fast path could never install a Lua change
# there - the deploy refused, correctly, and the node stayed behind. This probe makes that decision in the
# one place it can still change the outcome: before the binary is chosen. Read-only, a throwaway tree.
lua_tree_mode() { # <binary> -> 0 when it runs the Lua tree it is given
  local binary="$1" dir home name out digest
  dir="$(mktemp -d)" || return 1
  home="$(mktemp -d)" || { rm -rf "$dir"; return 1; }
  mkdir -p "$dir/lua/core" "$dir/lua/vendor" 2>/dev/null || { rm -rf "$dir" "$home"; return 1; }
  cp "$ROOT/lua/core/init.lua" "$dir/lua/core/init.lua" 2>/dev/null || { rm -rf "$dir" "$home"; return 1; }
  name="lua/vendor/json.lua"
  { cat "$ROOT/$name" 2>/dev/null; printf '\n-- wa-lua-tree-mode-probe\n'; } > "$dir/$name" || { rm -rf "$dir" "$home"; return 1; }
  digest="$("$binary" --capability-digest 2>/dev/null | tr -d '[:space:]')"
  {
    printf 'capabilities %s\ncommit probe\n' "$digest"
    for name in lua/core/init.lua lua/vendor/json.lua; do
      printf '%s  %s\n' "$(sha256sum < "$dir/$name" | awk '{print $1}')" "$name"
    done
  } > "$dir/manifest.txt" || { rm -rf "$dir" "$home"; return 1; }
  local dir_arg="$dir" home_arg="$home" script_arg="$ROOT/scripts/probe-lua-tree-mode.lua"
  if command -v cygpath >/dev/null 2>&1; then
    dir_arg="$(cygpath -w "$dir")"; home_arg="$(cygpath -w "$home")"; script_arg="$(cygpath -w "$script_arg")"
  fi
  out="$(WA_LUA_TREE="$dir_arg" WASM_AGENT_LUA_ROOT='' WASM_AGENT_HOME="$home_arg" WA_SCRIPT="$script_arg" \
    timeout 60 "$binary" --db "$home_arg/probe.db" 2>&1)"
  rm -rf "$dir" "$home"
  case "$out" in *"lua tree mode ok"*) return 0 ;; esac
  return 1
}

# THE DECISION IS NOT SPELLED HERE. `wa_node_binary_reuse` (scripts/lib/node-binaries.sh) answers it,
# content-addressed first: the record's `binary_inputs=` digest against this commit's compiled-inputs
# digest, and only for a record that carries none, the changed-path diff this block used to compute
# itself. One definition of "compiled input" (wa_compiled_input) feeds the fast path, the release's
# digest fallback and the publisher, so "this change needs no new binary" and "that release IS this
# commit's binary" cannot disagree about the same file. A deploy that no longer holds the lib still
# builds: no decision, no reuse.
# THE PIN DIRECTORY IS NAMED HERE, ON EVERY PATH. The pin step itself (3c below) is inside the build
# branch, so a Lua fast-path deploy pins nothing - and it still prunes the pins of earlier deploys (step 8b),
# which is the whole point of that step (22/11: 19 pins / 2.5 GB filled the 16 G /tmp and the next install
# refused). Measured 23/11: with this line inside the build branch instead, EVERY Lua fast-path deploy died
# at step 8b - `deploy.sh: line 2422: PIN_DIR: unbound variable` - after a finished install, and its
# wa-deploy-* unit was marked failed. The declaration belongs where both paths pass.
PIN_DIR="${WA_DEPLOY_PIN_DIR:-${TMPDIR:-/tmp}/wa-deploy-pins}"
# THE BUILD LOCK'S NAMES, ON EVERY PATH. The claim itself belongs to the build branch below (only a build
# needs it), but step 8b has to know WHICH lock would prove "no other build can be running", and a Lua
# fast-path deploy reaches 8b without ever entering that branch. Naming it here is what lets that step take
# the lock for its own few hundred milliseconds rather than guess.
DEPLOY_LOCK="$INSTALL_DIR/.deploy.lock"
DEPLOY_LOCK_LOG="$INSTALL_DIR/deploy-lock.log"
DEPLOY_LOCK_HELD=0
DEPLOY_LOCK_LIB="$SOURCE_ROOT/scripts/lib/deploy-lock.sh"
[ -f "$DEPLOY_LOCK_LIB" ] || DEPLOY_LOCK_LIB="$(dirname "$0")/lib/deploy-lock.sh"
[ -f "$DEPLOY_LOCK_LIB" ] || fail "refused(deploy_lock_lib_missing): $DEPLOY_LOCK_LIB is not in this tree, so the build lock cannot tell a dead holder from a live one; nothing was built and nothing was installed"
. "$DEPLOY_LOCK_LIB"
LUA_FAST=0
if [ "${WA_DEPLOY_FULL:-0}" != 1 ] && [ -n "$INSTALLED_BIN" ] && [ -x "$INSTALLED_BIN" ] && command -v wa_node_binary_reuse >/dev/null 2>&1; then
  INSTALLED_DIGEST="$("$INSTALLED_BIN" --capability-digest 2>/dev/null | tr -d '[:space:]')"
  if ! printf '%s' "$INSTALLED_DIGEST" | grep -qE '^[0-9a-f]{64}$'; then
    echo "deploy: the installed binary answers no capability digest, so it cannot verify a staged Lua tree; installing a binary"
  elif BINARY_REUSE_REASON="$(wa_node_binary_reuse "$ROOT" "$(git rev-parse HEAD)" "$INSTALL_DIR" 2>&1)"; then
    LUA_FAST=1
    echo "deploy: Lua fast path - $BINARY_REUSE_REASON; keeping the installed binary"
    if ! lua_tree_mode "$INSTALLED_BIN"; then
      LUA_FAST=0
      echo "deploy: the installed binary does not run a staged Lua tree (it predates that mode, so its own copy would answer); installing a binary instead of reusing it"
    fi
  else
    echo "deploy: $BINARY_REUSE_REASON"
  fi
fi

if [ "$LUA_FAST" = 1 ]; then
  wa_phase fetching
  wa_phase compiling
  WA_STATUS_DONE=0
  NEW="$INSTALLED_BIN"
  NEW_SENTINEL="$INSTALL_DIR/wa-sentinel"; [ -f "$NEW_SENTINEL.exe" ] && NEW_SENTINEL="$NEW_SENTINEL.exe"
  [ -x "$NEW_SENTINEL" ] || fail "Lua fast path: no installed sentinel at $NEW_SENTINEL"
  case "$(echo "$NEW_SENTINEL" | tr '[:upper:]' '[:lower:]')" in *.exe) SENTINEL_NAME="wa-sentinel.exe" ;; *) SENTINEL_NAME="wa-sentinel" ;; esac
  # THE KEPT BINARY KEEPS ITS PROGRAMS (29/11): upgrade.sh looks for wa-term and the supervisor beside its candidate, and
  # the candidate is a hash-named copy under rust/target/release, where neither stands - so every Lua-only deploy
  # refused term_program_missing (MEASURED: the laptop's deploy of fb1f6dc7f). The installed ones are the right ones.
  NEW_TERM="$INSTALL_DIR/wa-term"; [ -f "$NEW_TERM.exe" ] && NEW_TERM="$NEW_TERM.exe"
  NEW_SUPERVISOR="$INSTALL_DIR/wa-operations-supervisor"; [ -f "$NEW_SUPERVISOR.exe" ] && NEW_SUPERVISOR="$NEW_SUPERVISOR.exe"
  [ -x "$NEW_TERM" ] || fail "refused(term_program_missing): Lua fast path: no installed wa-term at $NEW_TERM; deploy with WA_DEPLOY_FULL=1 to build it"
  [ -x "$NEW_SUPERVISOR" ] || fail "refused(supervisor_program_missing): Lua fast path: no installed wa-operations-supervisor at $NEW_SUPERVISOR; deploy with WA_DEPLOY_FULL=1 to build it"
  WA_UPGRADE_TERM="$NEW_TERM"; export WA_UPGRADE_TERM
  WA_UPGRADE_SUPERVISOR="$NEW_SUPERVISOR"; export WA_UPGRADE_SUPERVISOR
  BUILD_LOGS="${WASM_AGENT_DATA:-${WASM_AGENT_HOME:-$HOME}/.wasm-agent}/build-logs"
  echo "deploy: compiled 0 crate(s) (Lua fast path)"
else
# 3d. The binary: a published build of THIS commit and this target, when there is one
#     (docs/COMPONENTS.md "The node binary itself", scripts/lib/node-binaries.sh). Two outcomes differ:
#     a refusal - node_hash_mismatch, node_size_mismatch, node_machine_mismatch, node_manifest_commit_mismatch
#     - means the bytes that claim to be this commit's are not, and the deploy stops with nothing
#     installed. Only "nothing is published for this commit and this target" reaches the build below, and
#     only when the disk can pay for one: a node that cannot afford a rebuild is the reason this path
#     exists (openclaw: 2 cores, 99% disk, and the wasmtime 50 upgrade is a full rebuild of ~600 crates).
#
#     The prove gate below is NOT skipped for a published binary. A release is a claim made by a script
#     on another machine; this deploy still proves the bytes on a scratch port, against the staged Lua
#     tree and the staged component, and records where they came from.
# wa-deploy-prebuilt-branch: begin
PREBUILT_BINARIES=0
BINARY_PROVENANCE="clean-built-by-deploy"
BINARY_RELEASE=""
# The commit the installed bytes are a build of, when that is not this tree's commit: a commit that
# changes no compiled input is installed from the newest published release of the same compiled inputs
# (scripts/lib/node-binaries.sh, wa_node_release_digest_search), so installed.txt must be able to name
# both the release and its source commit beside this tree's own commit=. Empty means "this tree's".
BINARY_SOURCE_COMMIT=""
# The directory the manifest verified (and its triple), from the `binary_verified:` line below: the
# sentinel install step reads the prebuilt supervisor back out of it. Empty on the build path.
BINARY_DIR=""
BINARY_TRIPLE=""
SENTINEL_SOURCE=""
BINARY_STAGE="$INSTALL_DIR/node-binary.next"

# NOTHING THAT CAN REFUSE RUNS AFTER THE SWAP (24/11). upgrade.sh restarts the node; from that moment the
# new bytes SERVE, so a refusal there leaves a node running bytes nobody recorded - which is what work hit
# at 22:17Z (an interim installed.txt, no lua_tree=, no binary_commit=, the scripts never shipped). Every
# post-swap problem is therefore RECORDED and named, and the deploy exits 3 (installed, with problems) at
# the end: the exit code says "do not trust this as a clean success" without pretending nothing happened.
if [ "${WA_DEPLOY_BUILD_ONLY:-0}" = 1 ]; then
  echo "deploy: WA_DEPLOY_BUILD_ONLY=1 - this tree builds its own binary; no published one is installed"
elif ! command -v wa_node_binaries_prepare >/dev/null 2>&1; then
  note "no node-binaries helper beside this deploy (scripts/lib/node-binaries.sh), so no published binary was tried"
elif [ -z "$(wa_node_target_triple 2>/dev/null)" ]; then
  # A host with no published target (Windows, an architecture this channel does not ship) is not a node
  # that fell back: it builds, exactly as it always did, and the disk floor is not even asked - refusing
  # it there would be a refusal about a channel that was never meant for it (scripts/test-deploy-
  # preconditions.sh: a machine without cargo must still be refused as cargo_unavailable, not as this).
  note "this host ($(uname -s 2>/dev/null)/$(uname -m 2>/dev/null)) has no published node-binary target (Linux aarch64 and x86_64 only); building this tree"
else
  rm -rf "$BINARY_STAGE"
  wa_phase fetching
  echo "deploy: looking for a published binary for $(git rev-parse --short HEAD) ($(wa_node_target_triple 2>/dev/null || echo 'no published target for this host'))"
  BINARY_PLAN="$(wa_node_binaries_prepare "$ROOT" "$(git rev-parse HEAD)" "$BINARY_STAGE" "$INSTALL_DIR" 2>&1)"; BINARY_RC=$?
  while IFS= read -r binary_line; do
    [ -n "$binary_line" ] || continue
    case "$binary_line" in
      binary_source:*) echo "deploy: $binary_line" ;;
      binary_release:*)
        # `<tag> <40-hex source commit>`: the bytes are a published release's build of a DIFFERENT commit
        # than this tree's, which the digest fallback accepts because this commit changes no compiled
        # input. Both facts are recorded; neither is inferred later.
        BINARY_VERIFIED="${binary_line#binary_release: }"
        BINARY_RELEASE="${BINARY_VERIFIED%% *}"
        BINARY_SOURCE_COMMIT="${BINARY_VERIFIED##* }"
        ;;
      binary_verified:*)
        # `<triple> <dir> <sha12>`, read by field so a directory with a space in it survives: the last
        # space separates the sha12, and what is to the left of it is the directory.
        BINARY_VERIFIED="${binary_line#binary_verified: }"
        BINARY_TRIPLE="${BINARY_VERIFIED%% *}"
        BINARY_VERIFIED="${BINARY_VERIFIED#* }"
        BINARY_DIR="${BINARY_VERIFIED% *}"
        ;;
      *) note "binary: $binary_line" ;;
    esac
  done <<BINARY_LINES
$BINARY_PLAN
BINARY_LINES
  # A COVERING RELEASE PUBLISHED BEFORE THE PROGRAM EXISTED has no `wa-term`: it was built when the node
  # drew its own terminal and nothing was installed beside it. That release is still the right bytes for
  # this tree's compiled inputs, and refusing it would make an update IMPOSSIBLE that worked yesterday -
  # the pair rule is about what gets INSTALLED, never about refusing to update. So a set without the
  # program is not used: this tree is built instead, which produces both, and the note says why.
  if [ "$BINARY_RC" = 0 ] && command -v wa_node_set_has_program >/dev/null 2>&1      && ! wa_node_set_has_program "$BINARY_STAGE"; then
    note "the covering release has no wa-term (published before the program shipped with the node): building this tree instead, so the node and its program are installed together"
    BINARY_RC=8
  fi
  case "$BINARY_RC" in
    0)
      PREBUILT_BINARIES=1
      NEW="$BINARY_STAGE/wa"
      NEW_SENTINEL="$BINARY_STAGE/wa-sentinel"
      # Presence, not the exec bit: a filesystem where `chmod` is a no-op (this checkout's /c mount) would
      # refuse a good binary, and the prove gate below executes it anyway - a file that cannot run fails there.
      NEW_TERM="$BINARY_STAGE/wa-term"
      [ -f "$NEW_TERM" ] || NEW_TERM="$BINARY_STAGE/wa-term.exe"
      # THE SUPERVISOR SHIPS WITH wa TOO (P0, 27/11): since 03579b19 `wa` runs it for every bash/operations call, so a
      # set staged without it installs a node that answers nothing. Same refusal shape as wa-term above.
      NEW_SUPERVISOR="$BINARY_STAGE/wa-operations-supervisor"
      [ -f "$NEW_SUPERVISOR" ] || NEW_SUPERVISOR="$BINARY_STAGE/wa-operations-supervisor.exe"
      [ -f "$NEW" ] && [ -f "$NEW_SENTINEL" ] && [ -f "$NEW_TERM" ] && [ -f "$NEW_SUPERVISOR" ] || fail "refused(prebuilt_binary_incomplete): the staged set is missing $NEW, $NEW_SENTINEL or $NEW_TERM. The program that draws the terminal ships WITH the node - both, or neither - so nothing was installed."
      SENTINEL_NAME="wa-sentinel"
      if [ -n "${WA_DEPLOY_BINARY_SOURCE:-}" ]; then
        BINARY_PROVENANCE="prebuilt-source"
        BINARY_COMMIT="$(git rev-parse HEAD)"
        # A LOCAL DIRECTORY IS WHERE THE BYTES CAME FROM, NOT WHAT THEY ARE CALLED (item 6, Fable 03/12 12:32Z).
        # This used to write binary_release=<the path>, so `wa --version` and /health printed
        # "wasm-agent v0.1.4 . v/var/tmp/node-7507789-rehearsed" - a scratch directory read as a release name,
        # on a label a person reads. The label is set from the STAGED BINARY'S OWN COMMIT a few lines below
        # (it is read there), and the directory is recorded as binary_source_dir=.
        BINARY_RELEASE=""
        BINARY_SOURCE_DIR="$WA_DEPLOY_BINARY_SOURCE"
        BINARY_SOURCE_COMMIT=""
      else
        BINARY_PROVENANCE="prebuilt-release"
        # BINARY_COMMIT IS THIS TREE'S COMMIT, AND BINARY_SOURCE_COMMIT IS THE RELEASE'S (24/11). They are
        # the same id for a release of this commit and DIFFERENT for a covering release - the newest
        # published build whose compiled inputs digest matches, which is what a scripts-only landing
        # installs. The bytes are a build of BINARY_SOURCE_COMMIT; the tree this deploy installs is
        # BINARY_COMMIT. Conflating the two made deploy.sh expect the bytes to report HEAD, refuse the
        # install AFTER the swap (refused(build_commit_mismatch) on work, 22:17Z) and leave the interim
        # record - a node running new bytes with nothing recorded about them.
        BINARY_COMMIT="$(git rev-parse HEAD)"
        BINARY_RELEASE="${BINARY_RELEASE:-$(wa_node_release_tag "$BINARY_SOURCE_COMMIT" 2>/dev/null || wa_node_release_tag "$BINARY_COMMIT")}"
        BINARY_SOURCE_COMMIT="${BINARY_SOURCE_COMMIT:-$BINARY_COMMIT}"
      fi
      # THE COMMIT THE STAGED BYTES MUST REPORT, AND THE PROOF OF IT, HERE - BEFORE ANYTHING IS REPLACED.
      # A check that can refuse belongs on this side of the swap: after upgrade.sh has restarted the node,
      # a refusal leaves the half state this rule exists to prevent (new bytes running, the interim record
      # as the install's last word). The staged binary is executed, exactly as the prove gate below executes
      # it, and it must name the commit it was taken for: the release's own source commit for a prebuilt
      # install (which is HEAD when the release is this commit's build), never the deployed tree when that
      # differs - the tree is recorded as commit=, the bytes as binary_commit=.
      BINARY_EXPECT_COMMIT="${BINARY_SOURCE_COMMIT:-${BINARY_COMMIT:-$COMMIT}}"
      if command -v wa_build_info >/dev/null 2>&1; then
        STAGED_INFO="$(wa_build_info "$NEW")" || STAGED_INFO=""
        STAGED_COMMIT="$(wa_build_field "$STAGED_INFO" commit 2>/dev/null)"
        if [ -n "$STAGED_COMMIT" ] && [ "$STAGED_COMMIT" != unknown ] && ! wa_same_commit "$STAGED_COMMIT" "$BINARY_EXPECT_COMMIT"; then
          fail "refused(build_commit_mismatch): the staged binary at $NEW reports commit ${STAGED_COMMIT:0:12} but this deploy took it for ${BINARY_EXPECT_COMMIT:0:12} (release ${BINARY_RELEASE:-unknown}) - the bytes are not the commit they were taken for (a stale cache entry, a mislabelled release, or a manifest whose source_commit is not the build's). Nothing has been replaced and nothing was recorded."
        fi
        [ "$STAGED_COMMIT" = unknown ] && note "the staged binary cannot report its own build; the record below will say binary_commit=unknown and why"
        # WHAT A LOCAL SOURCE IS CALLED (item 6): the bytes' own build commit, never the directory. A staged
        # binary that cannot name itself answers `unknown`, which is honest and is also what binary_commit=
        # says beside it - a path is neither.
        if [ -n "${BINARY_SOURCE_DIR:-}" ]; then
          BINARY_RELEASE="$(wa_binary_release_label "${STAGED_COMMIT:-}")"
          [ "$BINARY_RELEASE" = unknown ] || note "the bytes came from ${BINARY_SOURCE_DIR} and are a build of ${STAGED_COMMIT:0:12}: the record names that commit as the release and the directory as binary_source_dir"
        fi
      fi
      # The supervisor comes from the SAME verified directory, and it must still be the bytes the manifest
      # pins. WHY (openclaw, 06/11, the first prebuilt deploy of 75ac2964): the node installed and the
      # deploy then refused - `could not install wa-sentinel - it is still the old build; the node and its
      # supervisor would disagree` - because this script removes the staging directory (below, once the
      # proved node has been copied to its hash-named candidate) while the sentinel step was still reading
      # `$BINARY_STAGE/wa-sentinel` out of it. A prebuilt deploy has to install the prebuilt supervisor, so
      # that step takes it from the directory the manifest verified, and re-reads the pin here rather than
      # trusting the fetch: a cache entry is a directory on disk like any other.
      SENTINEL_SOURCE=""
      # Which commit's names the verified directory carries: the release's own when the bytes came from an
      # older commit's release (BINARY_SOURCE_COMMIT), this tree's otherwise. A prebuilt directory names its
      # files after the commit they were verified against, and that is the release's.
      BINARY_ASSET_COMMIT="${BINARY_SOURCE_COMMIT:-$BINARY_COMMIT}"
      if [ -n "$BINARY_DIR" ] && command -v wa_node_sentinel_file >/dev/null 2>&1; then
        if ! SENTINEL_SOURCE="$(wa_node_sentinel_file "$BINARY_DIR" "$BINARY_ASSET_COMMIT" "$BINARY_TRIPLE" 2>&1)"; then
          fail "refused(prebuilt_sentinel_missing): $SENTINEL_SOURCE; nothing installed"
        fi
        # The cache entry is a download, not a staged file: the staging copy this deploy used to install was
        # the one wa_node_binary_stage chmod'ed, and it is gone by now. A supervisor nobody can execute is
        # not an install, so set the bit here, on the same rule the staging step uses (best effort: a
        # filesystem without exec bits - a Windows mount - has nothing to set).
        chmod +x "$SENTINEL_SOURCE" 2>/dev/null || true
        if SENTINEL_PIN="$(wa_node_sentinel_pin "$BINARY_DIR" "$BINARY_ASSET_COMMIT" "$BINARY_TRIPLE" 2>/dev/null)"; then
          SENTINEL_SHA="$(wa_node_sha256 "$SENTINEL_SOURCE")" \
            || fail "refused(prebuilt_sentinel_unverifiable): no sha256sum or shasum here, so $SENTINEL_SOURCE cannot be checked against the manifest; nothing installed"
          [ "$SENTINEL_SHA" = "$SENTINEL_PIN" ] \
            || fail "refused(prebuilt_sentinel_mismatch): $SENTINEL_SOURCE is $SENTINEL_SHA and the manifest pins $SENTINEL_PIN, so this is not the supervisor that belongs to $BINARY_ASSET_COMMIT; nothing installed"
          echo "deploy: the prebuilt sentinel is the manifest's pinned bytes ($SENTINEL_SHA)"
        else
          note "$BINARY_DIR carries no manifest row for $BINARY_TRIPLE (WA_DEPLOY_BINARY_SOURCE), so the prebuilt sentinel is installed on the node's own proof below and not on a pin"
        fi
      else
        note "the prebuilt step named no verified directory, so the supervisor is taken from the staging copy"
      fi
      echo "deploy: installing the published binary; the prove gate below runs on it, then upgrade.sh"
      ;;
    8)
      # Nothing published for this commit/target (or this host has no published target), and - since the
      # resolver also asks whether the newest release of the same compiled inputs exists - nothing published
      # matches this commit's compiled inputs either. Building is the answer only if the disk can pay for a
      # run: the same floor scripts/test.sh refuses below - and never at all when the caller installed
      # WA_DEPLOY_PREBUILT_ONLY=1, which is how `wa update <node> --binary` says "this node has no
      # toolchain; install the release or say why not" (a binary-only aarch64 node would otherwise spend
      # an hour failing a build it can never finish).
      if [ "${WA_DEPLOY_PREBUILT_ONLY:-0}" = 1 ]; then
        fail "refused(no_prebuilt_binary): nothing is published for $(git rev-parse --short HEAD) on $(wa_node_target_triple 2>/dev/null || echo 'this host') and this deploy was asked for a published binary only (WA_DEPLOY_PREBUILT_ONLY=1); nothing was built and nothing installed. Publish it (bash scripts/publish-node-binaries.sh --ensure --publish on the building host) or run the deploy without that variable"
      fi
      if command -v wa_node_disk_floor_ok >/dev/null 2>&1 && wa_node_disk_floor_ok "$ROOT"; then
      # THE SHELF NOTE (Victor on work, 27/11). "no published binary for this commit" is true and useless alone: it
      # does not say whether the shelf holds anything, or how stale it is - and the operator had to infer "the factory
      # is behind" from a screenshot afterwards. The sentence is built by wa_node_shelf_note so it can be proven
      # without a build (scripts/test-node-shelf-note.sh), and it never invents a distance it cannot measure.
      PUBLISHED_REPO="${WA_NODE_BINARIES_REPO:-$(git remote get-url origin 2>/dev/null | sed -n 's|.*[:/]\([^/]\{1,\}/[^/]\{1,\}\)$|\1|p')}"
      PUBLISHED_REPO="${PUBLISHED_REPO%.git}"
      PUBLISHED_NEWEST="$(wa_node_release_list "$PUBLISHED_REPO" 1 2>/dev/null | head -1)"
      echo "deploy: $(wa_node_shelf_note "$PUBLISHED_NEWEST" "$(git rev-parse HEAD)")"
        echo "deploy: no published binary for this commit; building this tree (disk floor ok)"
      else
        fail "refused(no_prebuilt_binary_and_disk_floor): no published binary for $(git rev-parse --short HEAD) on $(wa_node_target_triple 2>/dev/null || echo 'this host'), and this machine is below the disk floor a build needs - so neither path can install this commit. Publish it (bash scripts/publish-node-binaries.sh on a machine with cargo, then the printed gh command), pass WA_DEPLOY_BINARY_SOURCE=<dir>, or free space (scripts/reclaim-disk.sh). Nothing installed."
      fi
      ;;
    *)
      fail "refused(prebuilt_binary_refused): $BINARY_PLAN; nothing installed"
      ;;
  esac
fi
# wa-deploy-prebuilt-branch: end
if [ "$PREBUILT_BINARIES" = 0 ]; then
# 4. Build.
echo "deploy: building"
# NO RELEASE PROOF IS CONSULTED HERE, and that is the default. A deploy and a release are two stages,
# not one gate: `scripts/wave-release.mjs` is what runs the full gate and names the exact tree it
# certified, and this deploy is how a change that has landed becomes the installed one - the operator
# asks for it and wants to see it now. Tying the two together made the fast path wait on a
# certification it does not need, and it read the relation backwards: a deploy is evidence ABOUT a
# release, never the licence to make one. Nothing in this script asks a release for permission, and
# with the knob below unset the tree is not even handed to the proof lookup - no lookup, no refusal
# about a receipt nobody asked for, and the deploy decision cannot be changed by the presence or
# absence of gate evidence.
#
# What still guards this path is state, not paperwork: the tree must be clean (step 1), its HEAD must
# be on origin/main with nothing behind it (step 2), it may not be a downgrade of what is installed
# (step 3), the port it will be restarted onto must not be someone else's node (step 2b), and the
# install it writes must be the one the machine runs the node from (step 0).
#
# WA_DEPLOY_REQUIRE_RELEASE_PROOF=1 restores the strict behaviour for anyone who wants it - a
# release-only machine, or an operator who will not install without an exact-tree receipt: the proof
# is then looked up, and a tree without one is refused BY NAME. It is OFF by default because speed is
# the default path, and nothing selects it automatically.
#
# The knob is read by VALUE, not by emptiness (finding F5 of the review of change/deploy-unbound):
# `-n "${WA_DEPLOY_REQUIRE_RELEASE_PROOF:-}"` made `WA_DEPLOY_REQUIRE_RELEASE_PROOF=0` truthy, so an
# operator who wrote 0 to say "off" got the strict path and a refusal about a receipt they had just
# switched off. Only the values below are ON; unset, empty, 0, false, no and off are OFF.
REQUIRE_PROOF=0
case "$(printf '%s' "${WA_DEPLOY_REQUIRE_RELEASE_PROOF:-}" | tr '[:upper:]' '[:lower:]')" in
  1|true|yes|on) REQUIRE_PROOF=1 ;;
esac
if [ "$REQUIRE_PROOF" = "1" ] && [ -f "$ROOT/rust/Cargo.toml" ]; then
  echo "deploy: WA_DEPLOY_REQUIRE_RELEASE_PROOF is set - this deploy refuses a tree without a release proof"
  SOURCE_TREE="$(git rev-parse HEAD^{tree})"
  PROOF_REPO="$ROOT"; PROOF_SCRIPT="$ROOT/scripts/lib/full-gate-proof.mjs"
  if command -v cygpath >/dev/null 2>&1; then
    PROOF_REPO="$(cygpath -w "$PROOF_REPO")"; PROOF_SCRIPT="$(cygpath -w "$PROOF_SCRIPT")"
  fi
  # 2 is "no complete identical-tree receipt", and on this path that is a refusal, not a note.
  GATE_PROOF="$("$NODE_BIN" "$PROOF_SCRIPT" "$PROOF_REPO" "$SOURCE_TREE" 2>&1)" || true
  if printf '%s' "$GATE_PROOF" | grep -q '"verified":true'; then
    note "release proof: this tree carries complete exact-tree verification for $SOURCE_TREE: $GATE_PROOF"
  else
    fail "complete gate proof required for source tree $SOURCE_TREE (WA_DEPLOY_REQUIRE_RELEASE_PROOF is set): $GATE_PROOF"
  fi
fi

# The toolchain this step needs, refused BY NAME before anything is compiled. It is checked here rather
# than at the top of the script on purpose: a machine without cargo should still be told about the dirty
# tree, the tree behind main, the downgrade or the held port that this run would also have to refuse, and
# those questions are about this tree and are answered before the build. A machine without cargo used to
# reach the build and fail there with a build error that named no cause.
#
# Written as a one-line guard because `scripts/test-deploy-gate-policy.sh` reads the proof block above out
# of this file by its markers, and the `fi` of an unindented `if` here would close that block early.
case "${WA_DEPLOY_SENTINEL_SUDO:-0}" in
  0) ;;
  1) command -v sudo >/dev/null 2>&1 && sudo -n true || fail 'explicit sentinel sudo restart requested but noninteractive authority is unavailable; nothing installed' ;;
  *) fail 'WA_DEPLOY_SENTINEL_SUDO must be 0 or 1; nothing installed' ;;
esac
CARGO_REFUSAL="refused(cargo_unavailable): cargo is not on PATH (PATH=${PATH:-unset}); this step builds the tree with 'cargo build --release --offline --manifest-path rust/Cargo.toml', so a deploy without it cannot build what it would install. Install Rust (https://rustup.rs), or run the deploy on the tree that has the toolchain (the cloud tree builds this repository). Nothing was built and nothing was installed. To build or test without installing, use the gate's own command instead: bash scripts/test.sh."
# Every requirement of the build, from the files the toolchains leave behind - no cargo run, no network
# (scripts/lib/build-requirements.sh; ~40 ms when all is present). A missing one is provisioned when it can
# be (the code-mode assets always, as before; cargo and node when WA_BUILD_PROVISION=1 says this machine
# wants the sentinel to fetch them), and otherwise refused by the name a caller already reads.
deploy_requirements() {
  local check id detail
  if ! command -v wa_build_check >/dev/null 2>&1; then
    command -v cargo >/dev/null 2>&1 || fail "$CARGO_REFUSAL"
    return 0
  fi
  check="$(wa_build_check "$ROOT")" && { printf '%s\n' "$check" | grep '^low' | sed 's/^/deploy: requirement /'; return 0; }
  printf '%s\n' "$check" | grep -v '^ok' | sed 's/^/deploy: requirement /'
  WA_BUILD_MISSING="$(printf '%s\n' "$check" | awk '$1 == "missing" { printf " %s", $2 }')"
  for id in $WA_BUILD_MISSING; do
    detail="$(printf '%s\n' "$check" | sed -n "s/^missing $id *//p" | head -1)"
    case "$id:${WA_BUILD_PROVISION:-0}" in
      cargo:1|node:1|assets:*)
        [ "$id" = assets ] && note "code-mode assets not prepared; provisioning the pinned, checksum-verified packages"
        wa_phase provisioning "$id"
        wa_build_provision "$ROOT" "$id" || case "$id" in
          assets) fail "codemode_assets_unprovisioned: scripts/provision-codemode-assets.mjs could not prepare $(wa_codemode_assets_dir "$ROOT") (network to the npm registry?); nothing installed" ;;
          *) fail "refused(${id}_unprovisioned): $detail, and fetching it failed; nothing installed" ;;
        esac ;;
      cargo:*) fail "$CARGO_REFUSAL" ;;
      node:*) fail "codemode_build:node_build_tool_unavailable; nothing installed" ;;
      *) fail "refused(${id}_unavailable): $detail; nothing installed" ;;
    esac
  done
  wa_build_check "$ROOT" >/dev/null || fail "refused(requirements_unmet): still missing after provisioning:$WA_BUILD_MISSING; nothing installed"
  wa_phase preflight
}
deploy_requirements

# A deploy and onStale both build into rust/target/release. They must not do it at the same time:
# on 2026-10-22 onStale's build overwrote the deploy's proved candidate between proof and install, and
# the deploy correctly refused an installed binary that was not the proved one. The lock itself - and the
# reclaim of a dead holder's lock, with its evidence - is scripts/lib/deploy-lock.sh, tested by
# scripts/test-deploy-lock.sh. A live holder refuses; a holder whose pid is gone is moved aside and logged.
if ! wa_deploy_lock_claim "$DEPLOY_LOCK" "$DEPLOY_LOCK_LOG" "$SOURCE_ROOT"; then
  fail "${WA_DEPLOY_LOCK_REASON:-another deploy/onStale build holds $DEPLOY_LOCK; nothing built}"
fi
DEPLOY_LOCK_HELD=1
# THE LOCK AND THE ALIVE RECORD ARE CLEARED TOGETHER FROM HERE (25/11, Fable's G). The WRITE happens at the top of this
# script, before any network; what this line adds is the lock release, so one trap owns both from the moment the lock
# is held. Clearing the alive file is a no-op unless this process wrote it (scripts/lib/deploy-alive.sh).
DEPLOY_BUILD_HELD=
deploy_build_cleanup() {
  if [ -n "$DEPLOY_BUILD_HELD" ]; then wa_build_hold_clear "$DEPLOY_BUILD_HELD"; fi
  command -v wa_deploy_alive_clear >/dev/null 2>&1 && wa_deploy_alive_clear "$DEPLOY_ALIVE_DIR"
  wa_deploy_lock_release "$DEPLOY_LOCK" "$DEPLOY_LOCK_LOG"
}
trap deploy_build_cleanup EXIT

# 3c. PIN THE COMMIT THE BUILD READS. The build used to read the tree this command was pointed at, and on
#     wasm_the_first a landing merged into the canonical checkout while a deploy was staging it: the staged
#     tree named one commit's server.lua and the check read another's (`stale embedded module:
#     lua/core/server.lua`), three deploys failed in one night, and commit 2231fc6f could only make the
#     race retryable. Here the deploy takes the landing queue's own lease (so it waits for a landing in
#     progress, and a landing waits for it), creates a DETACHED worktree at the exact commit, and releases
#     the lease. Every later step - cargo, codemode, the Lua stage, the components, the shipped scripts -
#     reads only the pinned tree, which no landing can move because it is not the canonical checkout.
WA_DEPLOY_PIN="${WA_DEPLOY_PIN:-1}"
BUILD_PIN=""
BUILD_PIN_ROOT=""
# PIN_DIR is named further up, before the Lua fast-path branch: this block is only reached by a deploy that
# builds, and step 8b - which every path reaches - must not depend on that.
if [ "$WA_DEPLOY_PIN" = "1" ]; then
  PIN_COMMIT="$(git rev-parse HEAD)"
  PIN_WAIT="${WA_DEPLOY_PIN_WAIT:-600}"
  PIN_OUT="$(mktemp 2>/dev/null || echo "$INSTALL_DIR/.deploy-pin.$$.json")"
  PIN_ERR="$(mktemp 2>/dev/null || echo "$INSTALL_DIR/.deploy-pin.$$.err")"
  if ! command -v node >/dev/null 2>&1; then
    rm -f "$PIN_OUT" "$PIN_ERR"
    fail "refused(pin_tool_unavailable): node is not on PATH, so this deploy cannot take the landing queue's lease and pin the commit it would build. A deploy never builds from the live canonical tree, because a landing can move it under the build. Install node, or set WA_DEPLOY_ALLOW_UNPINNED=1 as an explicit exception. Nothing was built."
  fi
  if ! ( cd "$SOURCE_ROOT" && node scripts/landing-queue.mjs pin --commit "$PIN_COMMIT" --pin-dir "$PIN_DIR" \
        --install-dir "$INSTALL_DIR" --builds-excluded-by "$DEPLOY_LOCK" --wait-timeout "$PIN_WAIT" --json ) > "$PIN_OUT" 2> "$PIN_ERR"; then
    PIN_REASON="$(tail -3 "$PIN_ERR" 2>/dev/null | tr '\n' ' ')"
    rm -f "$PIN_OUT" "$PIN_ERR"
    if [ "${WA_DEPLOY_ALLOW_UNPINNED:-0}" = "1" ]; then
      note "WA_DEPLOY_ALLOW_UNPINNED=1: building from $SOURCE_ROOT although the pin failed: $PIN_REASON"
    else
      fail "refused(deploy_pin_failed): could not pin $PIN_COMMIT for the build: ${PIN_REASON:-the queue gave no reason}. A deploy never builds from the live canonical tree, because a landing can move it under the build. Nothing was built. 'node scripts/landing-queue.mjs status' names the holder, if a landing is in progress."
    fi
  else
    BUILD_PIN_ROOT="$(node -e 'const fs=require("fs");const j=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));process.stdout.write(j.pin||"")' "$PIN_OUT" 2>/dev/null)"
    rm -f "$PIN_OUT" "$PIN_ERR"
    if [ -z "$BUILD_PIN_ROOT" ] || [ ! -d "$BUILD_PIN_ROOT" ]; then
      fail "refused(deploy_pin_unreadable): the queue answered but named no pinned worktree; nothing was built"
    fi
    BUILD_PIN="$PIN_COMMIT"
    ROOT="$BUILD_PIN_ROOT"
    export WA_DEPLOY_ROOT="$ROOT"
    cd "$ROOT" || fail "cannot enter the pinned worktree $ROOT"
    echo "deploy: building $PIN_COMMIT from pinned worktree $ROOT (the source checkout $SOURCE_ROOT stays free for landings)"
  fi
fi

# A queued/running upgrade and a deploy both install the same binary and record. Refuse a deploy
# while an upgrade is active; onStale stands down on the shared lock for the build phase.
QUEUE_DIR="${WA_SENTINEL_DIR:-$HOME/.wasm-agent/sentinel}/queue"
UPGRADE_ACTIVE=0
for qf in "$QUEUE_DIR"/*.json; do
  [ -f "$qf" ] || continue
  grep -q '"verb":"upgrade"' "$qf" 2>/dev/null || continue
  if grep -q '"state":"running"' "$qf" 2>/dev/null || grep -q '"state":"queued"' "$qf" 2>/dev/null; then
    UPGRADE_ACTIVE=1; break
  fi
done
[ "$UPGRADE_ACTIVE" = "0" ] || fail "an upgrade request is active; refusing a second install"

# Where the compile writes: the node's ONE build root (docs/ONEROOT.md), under the commit being
# deployed - `<root>/build/target/deploy-<commit>`. A deploy pins a fresh worktree per commit, so a
# target dir inside the pin is cold on every deploy (measured 336 s of a 481 s deploy on wasm_the_first,
# 2026-11-11, for a landing that changed no Rust). The old answer was ONE shared dir for every deploy
# (`<root>/build-cache/target`); it is not reused here, and that is deliberate: two checkouts of this
# workspace give a member the same metadata hash, so a dir last written by another commit hands this
# deploy that commit's library and cargo calls it fresh (measured on this node 13/11, 30 s,
# scripts/test-onebuild.mjs). Keying the directory by the COMMIT keeps the reuse where it is safe -
# the same commit deployed again, retried or re-run - and makes a different commit a different
# directory, which the build cap then evicts oldest-first if it is old. WA_DEPLOY_BUILD_TARGET still
# names another directory; one that cannot be written falls back to the pin's own target, which never
# fails a deploy.
DEPLOY_DATA="${WASM_AGENT_DATA:-${WASM_AGENT_HOME:-$HOME}/.wasm-agent}"
DEPLOY_COMMIT="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null | cut -c1-12)"
DEPLOY_BUILD_TARGET="${WA_DEPLOY_BUILD_TARGET:-$DEPLOY_DATA/build/target/deploy-${DEPLOY_COMMIT:-unknown}}"
# A POSIX path handed to a native Windows process is silently unusable (AGENTS.md): cargo would write to
# C:\c\Users\... and this deploy would then look for the binary where it is not. Measured 2026-11-11: a
# build under /c/... created a stray C:\c tree. Convert once, here, and hand every consumer the same string.
if command -v cygpath >/dev/null 2>&1; then DEPLOY_BUILD_TARGET="$(cygpath -m "$DEPLOY_BUILD_TARGET" 2>/dev/null || printf '%s' "$DEPLOY_BUILD_TARGET")"; fi
if mkdir -p "$DEPLOY_BUILD_TARGET" 2>/dev/null && [ -w "$DEPLOY_BUILD_TARGET" ]; then
  DEPLOY_BUILD_TARGET="$(cd "$DEPLOY_BUILD_TARGET" && pwd)"
  # The deploy lock excludes other deploys, not another tree's build cap. Hold
  # through staging too: a cap pass can otherwise unlink Cargo's out/ mid-write.
  . "$ROOT/scripts/lib/build-target.sh" || fail "cannot load build target protection"
  wa_build_hold_write "$DEPLOY_BUILD_TARGET" deploy >/dev/null || fail "cannot hold $DEPLOY_BUILD_TARGET against build cleanup"
  DEPLOY_BUILD_HELD=$DEPLOY_BUILD_TARGET
  export WA_CODEMODE_TARGET_DIR="$DEPLOY_BUILD_TARGET"
  printf 'deploy: compiling into %s (%s)\n' "$DEPLOY_BUILD_TARGET" \
    "${WA_DEPLOY_BUILD_TARGET:+named by WA_DEPLOY_BUILD_TARGET}${WA_DEPLOY_BUILD_TARGET:-the one build root, keyed by this commit}"
else
  DEPLOY_BUILD_TARGET="$ROOT/rust/target"
  unset WA_CODEMODE_TARGET_DIR
  note "the reusable build target is not writable ($WA_DEPLOY_BUILD_TARGET); compiling into the pin's own cold target"
fi

# The builds below are --offline --locked on purpose: exactly the lockfile, no network while building. A
# machine that never built these crates has nothing in its cargo cache for them, so the lockfile's exact
# crates are fetched first (--locked: no resolution, no newer version). No network is not fatal here: the
# offline build then proves whether the cache already holds them. 28/10, openclaw: "failed to download
# cc v1.4.7" for the sentinel.
wa_phase fetching
for manifest in rust/Cargo.toml rust/wa-sentinel/Cargo.toml; do
  ( cd "$ROOT" && cargo fetch --locked --manifest-path "$manifest" >/dev/null 2>&1 ) \
    || note "cargo fetch for $manifest did not complete; the offline build uses what the cache already has"
done

# BEGIN native code-mode shipping build (also exercised without any installer).
CODEMODE_BUILD_SCRIPT="$ROOT/scripts/codemode-build.mjs"; CODEMODE_BUILD_ROOT="$ROOT"
if command -v cygpath >/dev/null 2>&1; then
  CODEMODE_BUILD_SCRIPT="$(cygpath -w "$CODEMODE_BUILD_SCRIPT")"; CODEMODE_BUILD_ROOT="$(cygpath -w "$CODEMODE_BUILD_ROOT")"
fi
# The assets a tree that never built a shipping binary lacks (openclaw 26/10 and 28/10: a missing
# receipt.json, so that node could not update itself) are provisioned by deploy_requirements above.
# cargo's stderr goes to a file this deploy follows (WA_BUILD_CARGO_LOG), so `Compiling <crate>` reaches
# build-status.json while it happens; the last build's log stays in <data>/build-logs for a failure.
BUILD_LOGS="${WASM_AGENT_DATA:-${WASM_AGENT_HOME:-$HOME}/.wasm-agent}/build-logs"
mkdir -p "$BUILD_LOGS" 2>/dev/null || BUILD_LOGS="$(mktemp -d)"
: > "$BUILD_LOGS/wa-host.log"
CARGO_LOG_ARG="$BUILD_LOGS/wa-host.log"; command -v cygpath >/dev/null 2>&1 && CARGO_LOG_ARG="$(cygpath -w "$CARGO_LOG_ARG")"
wa_phase compiling
wa_status_follow "$BUILD_LOGS/wa-host.log" compiling
WA_BUILD_CARGO_LOG="$CARGO_LOG_ARG" "$NODE_BIN" "$CODEMODE_BUILD_SCRIPT" build "$CODEMODE_BUILD_ROOT" > "$BUILD_LOGS/wa-host.receipt.json" \
  || { tail -25 "$BUILD_LOGS/wa-host.log" 2>/dev/null | sed 's/^/  cargo: /' >&2; fail "native code-mode shipping build/readiness failed; nothing installed"; }
# END native code-mode shipping build.
wa_status_unfollow
WA_STATUS_DONE="$(wa_status_compiled "$BUILD_LOGS/wa-host.log")"
# The sentinel is its own crate, outside the `rust/` workspace (which lists only `wa-host`), so it is
# built with its own manifest. Asking the workspace for `-p wa-sentinel` fails - "package ID
# specification did not match any packages" - and that is how it came to be installed by hand at all.
: > "$BUILD_LOGS/wa-sentinel.log"
wa_status_follow "$BUILD_LOGS/wa-sentinel.log" compiling
( cd rust && CARGO_TARGET_DIR="$DEPLOY_BUILD_TARGET" cargo build --release --offline --locked --manifest-path wa-sentinel/Cargo.toml ) 2> "$BUILD_LOGS/wa-sentinel.log" \
  || { tail -25 "$BUILD_LOGS/wa-sentinel.log" 2>/dev/null | sed 's/^/  cargo: /' >&2; fail "the sentinel build failed"; }
wa_status_unfollow
echo "deploy: compiled $WA_STATUS_DONE + $(wa_status_compiled "$BUILD_LOGS/wa-sentinel.log") crate(s) (logs in $BUILD_LOGS)"
NEW="$DEPLOY_BUILD_TARGET/release/wa.exe"
[ -f "$NEW" ] || NEW="$DEPLOY_BUILD_TARGET/release/wa"
[ -x "$NEW" ] || fail "no built binary at $NEW"

# The supervisor is part of what this installs, and leaving it out is how the node and the thing that
# restarts it drifted apart: `deploy.sh` replaced `wa.exe` while `wa-sentinel.exe` stayed at whatever
# version was last placed by hand, so a fixed stop/start path sat in the repo uninstalled and the
# e2e test refused to run - "the installed sentinel is the one just built" is a check the test makes
# and the gate did not. The sentinel is the only process that can replace the node; shipping the node
# without shipping it is shipping half a node.
NEW_SENTINEL="$DEPLOY_BUILD_TARGET/release/wa-sentinel.exe"
[ -f "$NEW_SENTINEL" ] || NEW_SENTINEL="$DEPLOY_BUILD_TARGET/release/wa-sentinel"
[ -x "$NEW_SENTINEL" ] || fail "no built sentinel at $NEW_SENTINEL"
NEW_SENTINEL_LOWER="$(echo "$NEW_SENTINEL" | tr '[:upper:]' '[:lower:]')"
case "$NEW_SENTINEL_LOWER" in
  *.exe) SENTINEL_NAME="wa-sentinel.exe" ;;
  *)     SENTINEL_NAME="wa-sentinel" ;;
esac

# AND THE PROGRAM THAT DRAWS THE TERMINAL (wa-term-own-program). `wa` runs `wa-term` from beside itself,
# so a deploy that installs one and not the other leaves a node that starts and cannot open a prompt -
# the refusal below is that bug, caught before anything is staged, sealed or swapped. (The FIRST landing
# of this work was reverted for exactly this: the installed `wa` had no `wa-term` beside it.)
NEW_TERM="$DEPLOY_BUILD_TARGET/release/wa-term.exe"
[ -f "$NEW_TERM" ] || NEW_TERM="$DEPLOY_BUILD_TARGET/release/wa-term"
# AND THE SUPERVISOR (P0, 27/11): `wa` runs `wa-operations-supervisor` for every bash/operations call; a deploy that
# builds one and not the other installs a node whose commands all refuse (operations_supervisor_missing).
NEW_SUPERVISOR="$DEPLOY_BUILD_TARGET/release/wa-operations-supervisor.exe"
[ -f "$NEW_SUPERVISOR" ] || NEW_SUPERVISOR="$DEPLOY_BUILD_TARGET/release/wa-operations-supervisor"
[ -x "$NEW_TERM" ] || fail "refused(term_program_missing): no built program at $NEW_TERM. The workspace builds it (cargo build --release --manifest-path rust/Cargo.toml produces wa-term beside wa) and the node cannot draw a prompt without it; nothing was built into the install and nothing was installed."
[ -x "$NEW_SUPERVISOR" ] || fail "refused(supervisor_program_missing): no built program at $NEW_SUPERVISOR. wa runs wa-operations-supervisor for every command and every periodic backup, so a node installed without it refuses them all (operations_supervisor_missing); scripts/codemode-build.mjs builds it beside wa. Nothing was installed."
WA_UPGRADE_TERM="$NEW_TERM"; export WA_UPGRADE_TERM
WA_UPGRADE_SUPERVISOR="$NEW_SUPERVISOR"; export WA_UPGRADE_SUPERVISOR
fi

# 5. Prove it answers before it goes near the running node. A build that cannot start must not replace one
#    that is serving.
fi

# THE BYTES AGAINST THIS HOST'S LIBC, before they are EXECUTED, proved, swapped or recorded - here, right
# after NEW and NEW_SENTINEL are final on all three paths (Lua fast, published binary, built here) and
# before the first line that runs either of them. A binary whose symbol versions name a newer glibc than
# this host runs cannot start here at all: 18/11, mail (glibc 2.35) ran a published binary built against
# 2.39, the sentinel retried 424 times on "GLIBC_2.39 not found", and the node was down for two days with no
# channel left to fix it. This deploy can be the one that INSTALLS such a binary - from a release another
# machine published - so it asks the question the release's manifest promises (`glibc_floor=`) but cannot
# prove for THIS host, in the bytes, before anything is replaced. The supervisor is checked too: a node whose
# sentinel cannot start cannot be rolled back either.
#
# WHY HERE AND NOT AFTER THE PROOFS (found in the review of a9b60cc9): the checks below RUN the candidate -
# `--capability-digest` a few lines down, then `--lua-tree`, then the graph proof - and a binary that needs a
# newer glibc dies at the first of them with "the binary being installed cannot state its capability digest".
# That sentence is true and useless: it reports a broken artifact where the cause is a host that is too old,
# and it hides the one refusal an operator can act on (publish this commit with a lower floor). The guard
# answers first, so `glibc_floor_exceeded` is what a too-new binary gets.
# wa-deploy-glibc-guard: begin
if command -v wa_glibc_guard >/dev/null 2>&1; then
  for glibc_candidate in "$NEW" "${NEW_SENTINEL:-}"; do
    [ -n "$glibc_candidate" ] || continue
    [ -f "$glibc_candidate" ] || continue
    if ! glibc_refusal="$(wa_glibc_guard "$glibc_candidate" "$(basename "$glibc_candidate")")"; then
      fail "refused(glibc_floor_exceeded): $glibc_refusal"
    fi
  done
else
  note "scripts/lib/glibc-floor.sh is not beside this deploy, so the artifact's glibc floor was not measured against this host; the scratch proof below still refuses a binary this host cannot run"
fi
# wa-deploy-glibc-guard: end

# 3d. The Lua tree, on every deploy (fast or full): lua/core + lua/vendor (.lua, .sql) and the two
#     embedded AGENTS docs, pinned, with the capability digest of the binary being installed. The binary
#     prefers it over its compiled-in copy only when everything verifies; installing it on full builds
#     too keeps it equal to HEAD, so a stale tree can never shadow a newer binary.
LUA_STAGE="$INSTALL_DIR/lua-core.next"
NEW_DIGEST="$("$NEW" --capability-digest 2>/dev/null | tr -d '[:space:]')"
printf '%s' "$NEW_DIGEST" | grep -qE '^[0-9a-f]{64}$' || fail "the binary being installed cannot state its capability digest"
# Staging copies from a checkout another session can be landing into at the same moment, and the check
# below used to re-read that checkout later. Measured 10/11 on wasm_the_first: landing #28 merged
# 3bea7b97 - which rewrites lua/core/server.lua (87 lines) - into the canonical tree and rolled it back
# while a deploy was running; the staged tree named 67724745's server.lua, the check read 3bea7b97's, and
# the deploy refused with `stale embedded module: lua/core/server.lua` although nothing was wrong with
# either tree. Staging is only meaningful from a tree that holds still, so the source is recorded before
# and after the copy: one retry, and then a refusal that names the race instead of blaming the binary.
# WHICH FILES the shipped Lua tree is, is `wa_lua_tree_files` (scripts/lib/lua-tree.sh) and not a list spelled
# here: the release record a Lua-only round signs describes the same set, and two spellings of it would let the
# record certify a tree this deploy does not install. Sourced next to the node-binaries lib for the same reason
# (an installed copy needs it beside it, and the deploy ships it).
if ! command -v wa_lua_tree_stage >/dev/null 2>&1; then
  . "$ROOT/scripts/lib/lua-tree.sh" 2>/dev/null || true
fi
stage_lua_tree() {
  local head_before dirty_before head_after dirty_after
  head_before="$(git rev-parse HEAD 2>/dev/null)"; dirty_before="$(git status --porcelain 2>/dev/null)"
  # ONE STAGER (07/12, ARCHITECTURE.md law 18): scripts/lib/lua-tree.sh wa_lua_tree_stage writes the tree, its
  # manifest and the identity rows the rollback reads (03/12: without those rows scripts/rollback-node.sh restored
  # the tree and then refused it as unverifiable, exit 5 - avell update rehearsal, RED 2). A proof stages a branch's
  # Lua beside a kept binary with the same call (scripts/lib/fast-binary.sh), so what a proof ran and what a deploy
  # installs cannot become two layouts.
  local stage_rc=0
  wa_lua_tree_stage "$ROOT" "$LUA_STAGE" "$COMMIT" "$NEW_DIGEST" || stage_rc=$?
  if [ "$stage_rc" = 3 ]; then
    echo "deploy: the staged Lua tree cannot say what it is (no digest from $LUA_STAGE/manifest.txt), so a rollback could not prove it - staging failed" >&2
    return 1
  fi
  [ "$stage_rc" = 0 ] || return 1
  head_after="$(git rev-parse HEAD 2>/dev/null)"; dirty_after="$(git status --porcelain 2>/dev/null)"
  [ "$head_before" = "$head_after" ] && [ "$dirty_before" = "$dirty_after" ] || return 2
  return 0
}
stage_lua_tree; STAGE_RC=$?
if [ "$STAGE_RC" = 2 ]; then
  echo "deploy: the source tree moved while the Lua tree was staged ($(git rev-parse --short HEAD 2>/dev/null)); staging it again"
  stage_lua_tree; STAGE_RC=$?
fi
case "$STAGE_RC" in
  0) ;;
  2) fail "the Lua tree cannot be staged from a tree that holds still: $ROOT moved twice while it was copied. A deploy stages from its pinned worktree (step 3c), so this means the pin itself is being written to - nothing was installed; inspect $ROOT, then deploy again." ;;
  *) fail "cannot write the Lua tree" ;;
esac
STAGE_CHECK="$(WA_LUA_TREE="$LUA_STAGE" "$NEW" --lua-tree 2>&1)"
case "$STAGE_CHECK" in "installed lua tree: commit $COMMIT"*) echo "deploy: $STAGE_CHECK" ;; *) fail "the staged Lua tree does not verify against the binary: $STAGE_CHECK" ;; esac
# Only the two proving runs below see the staged tree (WA_LUA_TREE on their command lines); upgrade.sh
# and the restarted node must not inherit it - after the swap the node reads <install>/lua-core.

# 3e. Pinned components, the thing the core cannot run without (stream C of docs/KERNEL.md). A `wa`
#     built from this tree serves every `host.graph_*` call from the `graph` component, so a node that
#     gets this core and no `graph.wasm` answers every graph verb with
#     `graph_component_unavailable: component_not_installed:graph` while /health stays green. The core
#     and its components are one install: the bytes are taken from components.lock (never guessed),
#     verified by sha256 AND size, and the candidate binary then proves the pair answers before either
#     replaces what is running.
#
#     The set is every name components.lock pins - not just `graph` - because a component that is
#     built and tested but never shipped is a component whose `WA_*_COMPONENT` flag silently falls back
#     to the native path (the 08/11 finding, docs/FEATURES.md). Installing it here does not enable it:
#     what a node routes to is `policy.json`'s `features` section, and this file pins what a node has.
#
#     Where the bytes come from (docs/COMPONENTS.md "Distributing components"): the copy this node
#     already has, the bundle it fetched for the same lock before, or the release
#     `components-<short sha of components.lock>` that scripts/publish-components.sh uploads once from
#     the machine that has wasi-sdk - so a node with no wasm toolchain deploys main with no manual step
#     at all. Every fetched bundle is verified against components.lock before it is cached or staged and
#     cached under the lock's sha (repeated deploys do not refetch). WA_DEPLOY_COMPONENT_SOURCE=<dir>
#     installs what another machine built by hand; with no pinned bytes reachable this tree builds the
#     component, which needs wasi-sdk because tree-sitter and SQLite are C, and a deploy that builds must
#     say WA_DEPLOY_COMPONENT_REPIN=1 because the bytes it just built are not the pinned ones.
if ! command -v wa_component_stage >/dev/null 2>&1; then
  fail "refused(component_installer_missing): scripts/lib/deploy-components.sh is not beside this deploy, so the shipped components cannot be pinned and installed; a core installed without them answers their calls with component_not_installed:<name>. Nothing installed."
fi
COMPONENT_DIR="$(wa_components_dir)"
COMPONENT_STAGE="$INSTALL_DIR/components.next"
# The shipped set is the lock's own list, read once: no name is guessed here, and a component added to
# components.lock is installed by the next deploy without editing this stage.
COMPONENT_NAMES="$(wa_components_shipped "$ROOT")" || fail "refused(component_lock_unreadable): components.lock is not readable beside this deploy; the shipped components cannot be pinned, so nothing installed."
[ -n "$COMPONENT_NAMES" ] || fail "refused(component_lock_empty): components.lock pins no component; nothing installed."
case " $(echo $COMPONENT_NAMES) " in *" graph "*) ;; *) fail "refused(component_lock_incomplete): components.lock does not pin graph, which every host.graph_* call runs; nothing installed." ;; esac
COMPONENT_COUNT="$(printf '%s\n' "$COMPONENT_NAMES" | wc -l | tr -d '[:space:]')"
rm -rf "$COMPONENT_STAGE" && mkdir -p "$COMPONENT_STAGE" || fail "cannot stage components in $COMPONENT_STAGE"
if ! COMPONENT_ERROR="$(wa_components_prepare "$ROOT" "$COMPONENT_STAGE" "$INSTALL_DIR" $COMPONENT_NAMES 2>&1)"; then
  fail "refused(component_not_installable): $COMPONENT_ERROR; nothing installed. Either let the deploy fetch the pinned bytes from the release that components.lock names (default; WA_COMPONENT_RELEASE_REPO=<owner/repo> if the release is not in origin's repo), install them from a directory (WA_DEPLOY_COMPONENT_SOURCE=<dir> holding <name>.wasm and <name>.json for every pinned name from the machine that built them), or accept a local build of this tree with WA_DEPLOY_COMPONENT_REPIN=1."
fi
# One line per component, either `component_source:` (which bytes and why) or a staging note. Read
# without a pipe, so the resolved source can name what the staged bytes are in the line below.
while IFS= read -r component_line; do
  [ -n "$component_line" ] || continue
  case "$component_line" in
    component_source:*)
      echo "deploy: $component_line"
      case "$component_line" in
        *" this tree ("*) COMPONENT_SOURCE_SAID="this tree" ;;
        *) COMPONENT_SOURCE_SAID="${component_line#component_source: }"; COMPONENT_SOURCE_SAID="${COMPONENT_SOURCE_SAID% (*}"; COMPONENT_SOURCE_SAID="${COMPONENT_SOURCE_SAID#* }" ;;
      esac ;;
    *) note "component: $component_line" ;;
  esac
done <<COMPONENT_LINES
$COMPONENT_ERROR
COMPONENT_LINES
COMPONENT_SHA="$(cat "$COMPONENT_STAGE/graph.wasm.sha256")"
COMPONENT_SOURCE_SAID="${COMPONENT_SOURCE_SAID:-unrecorded}"
[ -z "${WA_DEPLOY_COMPONENT_SOURCE:-}" ] || COMPONENT_SOURCE_SAID="$WA_DEPLOY_COMPONENT_SOURCE"
echo "deploy: graph component staged from $COMPONENT_SOURCE_SAID (sha256 $COMPONENT_SHA, $(wc -c < "$COMPONENT_STAGE/graph.wasm" | tr -d '[:space:]') bytes)"
# What the set is, in one line, so a deploy log says which components this install placed.
COMPONENT_SET=""
for component_name in $COMPONENT_NAMES; do
  COMPONENT_SET="$COMPONENT_SET $component_name:$(cut -c1-12 "$COMPONENT_STAGE/$component_name.wasm.sha256")"
done
echo "deploy: $COMPONENT_COUNT pinned component(s) staged:$COMPONENT_SET"
[ "${WA_DEPLOY_COMPONENTS_DRY_RUN:-0}" != 1 ] || echo "deploy: WA_DEPLOY_COMPONENTS_DRY_RUN=1 - the component will be proved but not installed"
# The pair has to answer, not merely load: a component built for another engine, or a core whose
# graph path is broken, fails here with nothing installed.
COMPONENT_PROOF_HOME="$(mktemp -d)"
# TWO PROPERTIES, AND NEITHER DEPENDS ON AN OPTIONAL FEATURE (Fable, 24/11). The proof asks: (1) does the
# candidate binary answer a call through a STAGED component - through `memory`, whose feature is on by
# default on every node and whose bytes `components.lock` pins for every install kind, so no switch is ever
# set here; and (2) does a DORMANT feature refuse BY NAME - the graph is off by default (docs/GRAPH.md) and
# the proof asserts `graph_dormant` comes back from THIS binary, which is the state every node ships in.
# scripts/check-component-proof.lua holds both; a proof that had to switch a feature on could not prove the
# state a node is actually in.
if ! WA_COMPONENTS_DIR="$COMPONENT_STAGE" WASM_AGENT_HOME="$COMPONENT_PROOF_HOME" WASM_AGENT_MANAGED=0 \
  WA_SCRIPT="$ROOT/scripts/check-component-proof.lua" \
  env -u WASM_AGENT_RENDEZVOUS -u WASM_AGENT_RELAY -u WA_GRAPH_ROOT -u WA_GRAPH_DB \
  "$NEW" --db "$COMPONENT_PROOF_HOME/proof.db" >"$COMPONENT_PROOF_HOME/proof.log" 2>&1; then
  tail -5 "$COMPONENT_PROOF_HOME/proof.log" 2>/dev/null | sed 's/^/  component: /' >&2
  # WHICH COMPONENT, WHICH CALL (P0, 27/11: work's update refused with the sentence below and nothing else, so the
  # operator could not tell memory from graph, or a call from a dormant refusal). The proof prints a step before each
  # check; the last one it reached is the answer, and when it printed none the refusal says that too instead of
  # guessing.
  PROOF_STEP="$(grep 'component proof step:' "$COMPONENT_PROOF_HOME/proof.log" 2>/dev/null | tail -1 | sed 's/^component proof step: //')"
  rm -rf "$COMPONENT_PROOF_HOME"
  [ -n "$PROOF_STEP" ] || PROOF_STEP="the proof printed no step, so it failed before the first check"
  fail "refused(component_proof_failed): $PROOF_STEP - the staged components were:$COMPONENT_SET; nothing installed"
fi
COMPONENT_PROOF="$(grep -c 'component proof ok' "$COMPONENT_PROOF_HOME/proof.log" 2>/dev/null)"
rm -rf "$COMPONENT_PROOF_HOME"
[ "$COMPONENT_PROOF" = "1" ] || fail "refused(component_proof_failed): the component proof did not print its verdict; nothing installed"
echo "deploy: the candidate binary answers through the staged component, and its dormant graph refuses by name"

wa_phase proving
SCRATCH=$((PORT + 40))
SCRATCH_HOME="$(mktemp -d)"
# The binary is checked against the bytes it is about to install, not against the checkout they were
# copied from: that checkout can move between the staging and this line (the race named above), and the
# staged tree's own manifest already pins every file's sha256 and the binary's capability digest. A
# deploy must never refuse because another session landed while it ran.
EMBEDDED_ROOT="$LUA_STAGE"; EMBEDDED_SCRIPT="$ROOT/scripts/check-embedded-runtime.lua"; EMBEDDED_HOME="$SCRATCH_HOME"
if command -v cygpath >/dev/null 2>&1; then
  EMBEDDED_ROOT="$(cygpath -w "$EMBEDDED_ROOT")"; EMBEDDED_SCRIPT="$(cygpath -w "$EMBEDDED_SCRIPT")"
  EMBEDDED_HOME="$(cygpath -w "$EMBEDDED_HOME")"
fi
# The shipping build (codemode-build.mjs) already ran this check, stricter, on these exact bytes; its receipt
# names their hash. Run once, not three times (here and upgrade.sh 1b took ~1.5 s each; 29/10).
NEW_HASH="$(sha256sum < "$NEW" 2>/dev/null | awk '{print $1}')"
EMBEDDED_PROVEN=""
if [ "$LUA_FAST" != 1 ] && [ -n "$NEW_HASH" ] && grep -q '"native_checked":true' "${BUILD_LOGS:-/nonexistent}/wa-host.receipt.json" 2>/dev/null \
  && grep -q "\"binary_sha256\":\"$NEW_HASH\"" "$BUILD_LOGS/wa-host.receipt.json" 2>/dev/null; then
  EMBEDDED_PROVEN="$NEW_HASH"
  echo "deploy: embedded native code mode proven by the shipping build on these bytes (${NEW_HASH:0:12})"
elif ! WA_LUA_TREE="$LUA_STAGE" WASM_AGENT_HOME="$EMBEDDED_HOME" WASM_AGENT_LUA_ROOT='' \
  WA_EMBEDDED_SOURCE_ROOT="$EMBEDDED_ROOT" WA_SCRIPT="$EMBEDDED_SCRIPT" \
  "$NEW" --db "$EMBEDDED_HOME/embedded.db"; then
  rm -rf "$SCRATCH_HOME"
  fail "embedded runtime check failed; not installing it"
fi
# The proof node is a throwaway: it must not announce itself to the fleet. Inheriting the rendezvous
# made every deploy register a fresh key that no one could ever remove (the stale-node pile, 04/11).
# Its own --db too: the default database follows HOME, not WASM_AGENT_HOME, so without it the proof
# node opened the live node's memory.db, where its startup recovery could touch live sessions.
env -u WASM_AGENT_RENDEZVOUS -u WASM_AGENT_RELAY WA_LUA_TREE="$LUA_STAGE" WASM_AGENT_MANAGED=0 WASM_AGENT_HOME="$SCRATCH_HOME" "$NEW" --db "$SCRATCH_HOME/scratch.db" serve --port "$SCRATCH" --client-port "$((SCRATCH + 1))" --ui "$ROOT/ui" >"$SCRATCH_HOME/out.log" 2>&1 &
SCRATCH_PID=$!
ANSWERED=0
for _ in $(seq 1 100); do
  if ! kill -0 "$SCRATCH_PID" 2>/dev/null; then break; fi
  if curl -fsS -o /dev/null -m 2 "http://127.0.0.1:$SCRATCH/health" 2>/dev/null && curl -fsS -o /dev/null -m 2 "http://127.0.0.1:$SCRATCH/" 2>/dev/null; then ANSWERED=1; break; fi
  sleep 0.1
done
kill "$SCRATCH_PID" 2>/dev/null
wait "$SCRATCH_PID" 2>/dev/null
rm -rf "$SCRATCH_HOME"
[ "$ANSWERED" = "1" ] || fail "the new binary did not answer /health on the scratch port; not installing it"
echo "deploy: the new binary answers on a scratch port"
# upgrade.sh skips its own scratch proof for a hash in this file (its cache of builds that answered): this one did.
if [ -n "$NEW_HASH" ]; then
  { tail -19 "$INSTALL_DIR/.upgrade-proof" 2>/dev/null; echo "$NEW_HASH"; } > "$INSTALL_DIR/.upgrade-proof.tmp" 2>/dev/null \
    && mv -f "$INSTALL_DIR/.upgrade-proof.tmp" "$INSTALL_DIR/.upgrade-proof" 2>/dev/null
fi

# The proved bytes are copied to an immutable, hash-named candidate before upgrade.sh sees them.
# A concurrent build can overwrite rust/target/release/wa.exe, but it cannot overwrite this file.
CANDIDATE_HASH="$(sha256sum < "$NEW" 2>/dev/null | awk '{print $1}')"
[ -n "$CANDIDATE_HASH" ] || fail "cannot hash the proved binary"
CANDIDATE="$ROOT/rust/target/release/wa-deploy-$CANDIDATE_HASH"
case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) CANDIDATE="$CANDIDATE.exe" ;; esac
# A node that installs a published binary may never have built here, so the directory cargo would have
# made for its output does not exist yet (openclaw after this change: no target dir at all).
mkdir -p "$(dirname "$CANDIDATE")" || fail "cannot create the candidate directory $(dirname "$CANDIDATE")"
cp -f "$NEW" "$CANDIDATE" || fail "cannot preserve the proved candidate"
chmod +x "$CANDIDATE" 2>/dev/null || true
# THE CANDIDATE CARRIES ITS PROGRAMS (29/11). upgrade.sh installs wa-term and wa-operations-supervisor from
# WA_UPGRADE_TERM / WA_UPGRADE_SUPERVISOR, or from beside its candidate. Only the build path exported them; the
# prebuilt-release path set NEW_TERM/NEW_SUPERVISOR inside its staging directory, exported nothing, and deletes
# that directory on the next line - so every install of a published release refused term_program_missing
# (MEASURED: the laptop's deploy of afa07cfd4 from node-afa07cfd4130). Whatever path chose them, the two programs
# are copied here, beside this immutable candidate, and named to upgrade.sh from here.
CANDIDATE_PROGRAMS="$CANDIDATE.programs"
mkdir -p "$CANDIDATE_PROGRAMS" || fail "cannot create $CANDIDATE_PROGRAMS for the candidate's programs"
for program in "${NEW_TERM:-}" "${NEW_SUPERVISOR:-}"; do
  [ -n "$program" ] && [ -f "$program" ] || fail "refused(candidate_programs_missing): wa-term or wa-operations-supervisor was not chosen for this candidate ('${NEW_TERM:-}', '${NEW_SUPERVISOR:-}'); the node is installed with both or not at all"
  cp -f "$program" "$CANDIDATE_PROGRAMS/$(basename "$program")" || fail "cannot keep $(basename "$program") beside the candidate"
  chmod +x "$CANDIDATE_PROGRAMS/$(basename "$program")" 2>/dev/null || true
done
WA_UPGRADE_TERM="$CANDIDATE_PROGRAMS/$(basename "$NEW_TERM")"; export WA_UPGRADE_TERM
WA_UPGRADE_SUPERVISOR="$CANDIDATE_PROGRAMS/$(basename "$NEW_SUPERVISOR")"; export WA_UPGRADE_SUPERVISOR
# The staged published binary has been copied to the hash-named candidate: the stage is not install state.
[ "${PREBUILT_BINARIES:-0}" = 1 ] && rm -rf "$BINARY_STAGE"

# 5e. The pair this install replaces is kept by THE SWAP'S OWNER, scripts/upgrade.sh (C1 read fix 2, Fable 03/12).
#
# `wa update --rollback` restores <install>/rollback/ (scripts/lib/rollback-pair.sh writes it). This deploy used
# to keep it here AND hand the install to upgrade.sh, which kept it again (TARGET_DIR = INSTALL_DIR) and rewrote
# kept.txt with the candidate's own commit - two callers of one fact. upgrade.sh is the one that swaps the pair on
# every path that swaps through it, so it keeps it; this deploy tells it which commit is being installed
# (WA_UPGRADE_INSTALL_COMMIT on the invocation below), so kept.txt's replaced_by= is the deploy's commit, written
# once. The ONE path that swaps without upgrade.sh is the version-folder install (WA_VERSION_FOLDERS=1): there the
# pointer move in scripts/version-install.sh replaces the pair (step 3 below) and upgrade.sh only restarts, so the
# keep call lives in that branch, immediately before the pointer moves, and upgrade.sh is told it was done.

# 6. Install and restart, through the script that owns that job.
UPGRADE="$ROOT/scripts/upgrade.sh"
# every upgrade.sh call below (the version-folder stage and restart, the live install) writes its seconds afresh
wa_update_times_reset "$INSTALL_DIR"
[ -f "$UPGRADE" ] || fail "no scripts/upgrade.sh to perform the install"
if [ -n "$EXPECTED_SHA" ]; then
  [ "$(git rev-parse HEAD)" = "$EXPECTED_SHA" ] && [ -z "$(git status --porcelain)" ] || fail "source changed from expected SHA before install"
fi
# THE VERSION-FOLDER INSTALL: ONE SWITCH, OFF AT LANDING (Fable 25/11, condition b). It is turned on per node, on
# Fable's word, the laptop first - so nothing in this branch changes how any node installs until someone sets it.
# With it off, this file is byte-for-byte the install path it was.
#
# WHAT THE SWITCH DOES, in the order the case runs it (the sequence is immediately below, not somewhere else):
#   1 convert    scripts/versions-adopt.sh converts an in-place node ONCE, verifies it, and rolls itself back if
#                the verification fails - the deploy stops there with the in-place install untouched;
#   2 stage      upgrade.sh runs with WA_VERSION_STAGING: it writes the program, itself and the record into the
#                staging tree and exits 0 (no swap, no restart); the deploy adds lua-core, scripts and ui, and
#                REFUSES BY NAME if any of them is missing - a version sealed without them would be incomplete
#                while looking complete;
#   3 seal+point scripts/version-install.sh seals the tree (one folder, one rename) and moves the pointer BEFORE
#                any restart, so a restart can only ever run a complete, immutable version;
#   4 restart    upgrade.sh runs again through the pointer: the installed program is already the new bytes, so it
#                takes its own already-the-installed-one branch and only restarts and verifies;
#   5 sentinel   scripts/lib/sentinel-move.sh moves the sentinel LAST, only once the node answered on the new
#                version, and a failed start leaves the previous version supervising.
# If the restart fails, current is moved BACK by one rename (no copy, no reinstall) and the sentinel makes the next
# restart. NOT here: retiring upgrade.sh own $BACKUP copy, and the other two record writers guard calls.
case "${WA_VERSION_FOLDERS:-0}" in
  0) : ;;
  1)
    # THE SEQUENCE, in the order Fable approved. Nothing here runs unless the switch is on, and every step fails
    # the deploy by name rather than continuing.
    . "$ROOT/scripts/lib/versions.sh"
    . "$ROOT/scripts/lib/sentinel-move.sh"
    VF_SHARE="$(wa_share_root)"
    VF_ID="$(wa_version_id "$EXPECTED_SHA")" || fail "version_folders_id: cannot name the version for $EXPECTED_SHA"
    VF_PREV="$(wa_version_current 2>/dev/null || true)"

    # 1. THE CONVERSION, first and verified: convert an in-place node once, or say it is already on a folder.
    #    If it fails, its own rollback has already put the in-place install back and the deploy stops here.
    bash "$ROOT/scripts/versions-adopt.sh" --install "$INSTALL_DIR" --share "$VF_SHARE" \
      || fail "version_folders_adopt_failed: the conversion step failed; the in-place install is untouched"

    # 2. STAGE the new version: upgrade.sh writes the program, itself and the record into the staging tree and
    #    stops (no swap, no restart). It is the same invocation the live path uses, with one variable more.
    [ -n "$VF_SHARE" ] && [ -n "$VF_ID" ] \
      || fail "version_folders_names: an empty share root or version id (share='$VF_SHARE' id='$VF_ID') - refusing before anything is removed"
    VF_STAGE="$VF_SHARE/versions/.stage-$VF_ID"
    rm -rf "$VF_STAGE"; mkdir -p "$VF_STAGE" || fail "version_folders_stage_unwritable: $VF_STAGE"
    WA_VERSION_STAGING="$VF_STAGE" \
      WA_UPGRADE_FORCE_REASON="$([ "${FORCE:-0}" = 1 ] && printf '%s' "${REASON:-}")" \
      WA_INSTALL_DIR="$INSTALL_DIR" WA_PORT="$PORT" WA_CLIENT_PORT="$CLIENT_PORT" \
      WA_UPGRADE_REASON="$REASON" WA_UPGRADE_VIA=deploy.sh WA_UPGRADE_EMBEDDED_PROVEN="$EMBEDDED_PROVEN" \
      bash "$UPGRADE" "$CANDIDATE" >> "$INSTALL_DIR/deploy-upgrade.log" 2>&1 \
      || fail "version_folders_stage_failed: see $INSTALL_DIR/deploy-upgrade.log"
    #    the trees the version also holds (the program and the record were staged by upgrade.sh). EACH ONE IS
    #    REQUIRED: a version folder missing lua-core, scripts or ui is INCOMPLETE but would look complete once
    #    sealed, so a missing or uncopyable member fails the deploy by name instead of being skipped (Fable 25/11
    #    fix c - the first version wrote "cp -a ... || true" here).
    [ -d "$LUA_STAGE" ] || fail "version_folders_member_missing: lua-core ($LUA_STAGE is not there)"
    cp -a "$LUA_STAGE" "$VF_STAGE/lua-core" \
      || fail "version_folders_member_failed: lua-core ($LUA_STAGE -> $VF_STAGE/lua-core)"
    [ -d "$ROOT/scripts" ] || fail "version_folders_member_missing: scripts ($ROOT/scripts is not there)"
    #    The scripts member is the commit's DECLARED PARTS (wa_shipped_copy_scripts, scripts/lib/shipped-manifest.sh):
    #    the list upgrade.sh installs and a release carries, not every test and bench under scripts/.
    . "$ROOT/scripts/lib/shipped-manifest.sh"
    wa_shipped_copy_scripts "$ROOT" "$VF_STAGE" "$NODE_BIN" \
      || fail "version_folders_member_failed: scripts (the declared parts of $ROOT -> $VF_STAGE/scripts)"
    [ -d "$ROOT/ui" ] || fail "version_folders_member_missing: ui ($ROOT/ui is not there)"
    cp -a "$ROOT/ui" "$VF_STAGE/ui" \
      || fail "version_folders_member_failed: ui ($ROOT/ui -> $VF_STAGE/ui)"

    # 2b. KEEP THE PAIR THE POINTER IS ABOUT TO REPLACE. This is the one deploy path that swaps without upgrade.sh
    #     (scripts/version-install.sh moves the pointer in step 3; upgrade.sh in step 4 finds the new bytes already
    #     installed), so the keep is here, and step 4 tells upgrade.sh (WA_UPGRADE_PAIR_KEPT) not to keep the NEW pair
    #     over it. Same writer as every other path: scripts/lib/rollback-pair.sh.
    for candidate in "$(dirname "$0")/lib/rollback-pair.sh" "$ROOT/scripts/lib/rollback-pair.sh"; do
      [ -f "$candidate" ] && . "$candidate" && break
    done
    if command -v wa_rollback_pair_keep >/dev/null 2>&1; then
      wa_rollback_pair_keep "$INSTALL_DIR" "$COMMIT"; KEPT_RC=$?
      case "$KEPT_RC" in
        0) echo "deploy: kept the current pair for a rollback in $INSTALL_DIR/rollback (replaced_by=$COMMIT)${WA_ROLLBACK_PAIR_UNVERIFIED:+ - kept UNVERIFIED, there was no pair to protect: $WA_ROLLBACK_PAIR_UNVERIFIED}" ;;
        3) : ;;
        6|7) echo "deploy: kept pair untouched: ${WA_ROLLBACK_PAIR_WHY:-rc=$KEPT_RC}" ;;
        *) note "could not keep the pair the pointer replaces (rc=$KEPT_RC; --rollback will say rollback_incomplete)" ;;
      esac
    else
      note "scripts/lib/rollback-pair.sh is not beside this deploy, so the pair the pointer replaces was not kept"
    fi

    # 3. SEAL it and MOVE THE POINTER - before any restart, so the restart runs a complete, immutable version.
    bash "$ROOT/scripts/version-install.sh" --staging "$VF_STAGE" --commit "$EXPECTED_SHA" --install "$INSTALL_DIR" \
      || fail "version_folders_seal_failed: the staged version could not be sealed or pointed at"

    # 4. RESTART through the pointer. The installed program is now the new bytes, so upgrade.sh takes its own
    #    "already the installed one" branch: it restarts and verifies, and its existing rollback is untouched - the
    #    rollback BECOMING a pointer move is the next hunk, not a reason to change the swap today.
    WA_UPGRADE_FORCE_REASON="$([ "${FORCE:-0}" = 1 ] && printf '%s' "${REASON:-}")" \
      WA_INSTALL_DIR="$INSTALL_DIR" WA_PORT="$PORT" WA_CLIENT_PORT="$CLIENT_PORT" \
      WA_UPGRADE_REASON="$REASON" WA_UPGRADE_VIA=deploy.sh WA_UPGRADE_EMBEDDED_PROVEN="$EMBEDDED_PROVEN" \
      WA_UPGRADE_PAIR_KEPT=version-folders WA_UPGRADE_INSTALL_COMMIT="$COMMIT" \
      bash "$UPGRADE" "$CANDIDATE" >> "$INSTALL_DIR/deploy-upgrade.log" 2>&1 \
      || {
        # THE ROLLBACK IS THE POINTER (Fable 25/11: rollback = a pointer move + a restart, zero operator steps).
        # The restart failed with the pointer on the new version; move it back to the one that was running, so the
        # NEXT restart - and the sentinel is always there to make one - brings the node up on the version that
        # worked. No file is copied, nothing is reinstalled, and the deploy says exactly what it did.
        if [ -n "$VF_PREV" ]; then
          wa_version_point "$VF_PREV" >/dev/null \
            && note "version folders: the restart failed, so current is back on $VF_PREV (a pointer move, no reinstall); the sentinel brings the node up on it"
        fi
        fail "version_folders_restart_failed: see $INSTALL_DIR/deploy-upgrade.log (current ${VF_PREV:+is back on $VF_PREV; }the new version $VF_ID is sealed and kept)"
      }

    # 5. THE SENTINEL moves last, only now that the node answered on the new version; a failed start leaves the
    #    previous version supervising (scripts/lib/sentinel-move.sh).
    if [ -n "$VF_PREV" ]; then
      WA_SENTINEL_NODE_HEALTHY=1 wa_sentinel_move "$INSTALL_DIR" "$VF_SHARE/versions/$VF_PREV" || \
        note "the sentinel did not move cleanly (see above); the node is on $VF_ID"
    fi
    note "version folders: current -> $VF_ID (previous ${VF_PREV:-none}); the deploy continues with its own checks"
    ;;
  *) fail "version_folders_switch: WA_VERSION_FOLDERS must be 0 or 1, not $WA_VERSION_FOLDERS" ;;
esac

echo "deploy: installing through upgrade.sh"
wa_phase installing
# No log to follow: the heartbeat keeps the row alive through upgrade.sh's wait for an idle node.
wa_status_follow /dev/null installing
# Default runtime source is canonical main, not the producer/integration lane that
# happened to build this release. Selection is read-only and refuses dirty/stale
# canonical state; explicit overrides remain deliberate active-wave knobs.
if [ -z "${WA_RUNTIME_WORKTREE:-}" ]; then
  BINDING_SCRIPT="${SOURCE_ROOT:-$ROOT}/scripts/runtime-install-binding.mjs"; BINDING_REPO="${SOURCE_ROOT:-$ROOT}"
  if command -v cygpath >/dev/null 2>&1; then
    BINDING_SCRIPT="$(cygpath -w "$BINDING_SCRIPT")"; BINDING_REPO="$(cygpath -w "$BINDING_REPO")"
  fi
  WA_RUNTIME_WORKTREE="$("$NODE_BIN" "$BINDING_SCRIPT" "$BINDING_REPO" 2>&1)" \
    || fail "canonical runtime binding refused: $WA_RUNTIME_WORKTREE$(wa_runtime_binding_moved_note "$BINDING_REPO" "$WA_RUNTIME_PREFLIGHT_HEAD" "$WA_RUNTIME_PREFLIGHT_MAIN")"
  # The same question asked again, now that the build is done, and compared with the preflight answer: the
  # binding must still be clean and equal to main, and it must still be the tree step 0c chose. Comparison
  # lives in scripts/lib/runtime-binding.sh so it can be tested without a build (review of 18/11, item 9).
  BINDING_RECHECK="$(wa_runtime_binding_recheck "$WA_RUNTIME_PREFLIGHT" "$WA_RUNTIME_WORKTREE")" \
    || fail "$BINDING_RECHECK"
fi
[ -d "$WA_RUNTIME_WORKTREE" ] || fail "runtime worktree does not exist"
RUNTIME_PATH="$(cd "$WA_RUNTIME_WORKTREE" && pwd)"
command -v cygpath >/dev/null 2>&1 && RUNTIME_PATH="$(cygpath -w "$RUNTIME_PATH")"
if [ -f "$INSTALL_DIR/runtime-worktree.txt" ]; then
  cp -f "$INSTALL_DIR/runtime-worktree.txt" "$INSTALL_DIR/runtime-worktree.txt.pre-upgrade" || fail "cannot back up runtime location"
fi
RUNTIME_RECORD="$INSTALL_DIR/.runtime-worktree.txt.$$"
printf '%s\n' "$RUNTIME_PATH" > "$RUNTIME_RECORD" && mv -f "$RUNTIME_RECORD" "$INSTALL_DIR/runtime-worktree.txt" \
  || fail "could not atomically record runtime worktree"
export WA_RUNTIME_WORKTREE="$RUNTIME_PATH"

# The verified Lua tree replaces the previous one right before the restart. The running node read its
# Lua once at start, so the swap is invisible to it; a failed upgrade puts the previous tree back.
rm -rf "$INSTALL_DIR/lua-core.prev"
# The tree this swap replaces is the tree of the install upgrade.sh keeps a pair of (scripts/lib/rollback-pair.sh
# stamps its digest into rollback/kept.txt), so it is named to upgrade.sh: "none" when the replaced install had none.
REPLACED_LUA_TREE=none
[ ! -d "$INSTALL_DIR/lua-core" ] || REPLACED_LUA_TREE="$INSTALL_DIR/lua-core.prev"
{ [ ! -d "$INSTALL_DIR/lua-core" ] || mv "$INSTALL_DIR/lua-core" "$INSTALL_DIR/lua-core.prev"; } && mv "$LUA_STAGE" "$INSTALL_DIR/lua-core" \
  || fail "cannot swap the Lua tree into $INSTALL_DIR/lua-core"
restore_lua_tree() {
  rm -rf "$INSTALL_DIR/lua-core"
  [ ! -d "$INSTALL_DIR/lua-core.prev" ] || mv "$INSTALL_DIR/lua-core.prev" "$INSTALL_DIR/lua-core"
}
# block swapped in next to the Lua tree swap
# The component set goes in with the same rule as the tree: the previous set is recorded and every
# previous triple kept, a failed upgrade puts the whole set back, and a first install is removed again
# rather than left half-done. WA_COMPONENTS_DIR is the directory the core reads
# (components::component_dir()) and it is NOT under the install directory, because it holds components
# that are not this core's (wa-whatsapp and friends): this deploy replaces the pinned set and leaves the
# rest alone. Installing is not enabling - `wa features` says which of them the node routes to.
wa_components_record_set "$COMPONENT_DIR" $COMPONENT_NAMES || note "component: could not record the previous component set in $COMPONENT_DIR/.prev (the rollback still restores each component from its own previous triple)"
if ! COMPONENT_INSTALL="$(wa_components_install_set "$COMPONENT_STAGE" "$COMPONENT_DIR" $COMPONENT_NAMES 2>&1)"; then
  rm -rf "$COMPONENT_STAGE"
  wa_components_restore_set "$COMPONENT_DIR" $COMPONENT_NAMES >/dev/null 2>&1 || true
  fail "refused(component_install_failed): $COMPONENT_INSTALL; the Lua tree is installed but the component set is not, so this node must not be restarted"
fi
[ -z "$COMPONENT_INSTALL" ] || note "component: $COMPONENT_INSTALL"
rm -rf "$COMPONENT_STAGE"
restore_components() {
  wa_components_restore_set "$COMPONENT_DIR" $COMPONENT_NAMES || echo "deploy: could not restore the previous component set in $COMPONENT_DIR" >&2
}

# 6a. The grant policy is installed BEFORE the restart, not after it.
#
# The production bug of 06/11: a deploy installed `policy.json` 24 s after the node had started, so the
# running node kept the policy it had loaded at start-up and refused every WhatsApp send with a rule
# the operator had just written - "node started 14:55:13, file written 14:55:37". The install block
# lived at the end of this script, after `upgrade.sh` had already restarted the node, and nothing said
# so. Two fixes, both needed and both tested: this ordering here, and the running node's own reload
# (`node_policy::reload` watches the file's mtime and sha256 and swaps the policy atomically, so a
# policy written by any means is enforced within a second without a restart). The second fix is the
# safety net; the order is the contract, because a node should not have to be running on the wrong
# policy for even a second. `scripts/test-deploy-policy-order.sh` reads this file and fails when the
# install drifts back below the restart.
POLICY_INSTALLER="$ROOT/scripts/lib/install-default-policy.sh"
[ -f "$POLICY_INSTALLER" ] || POLICY_INSTALLER="$(dirname "$0")/lib/install-default-policy.sh"
WA_POLICY_DEST="$SENTINEL_CONFIG/policy.json"
if [ -f "$POLICY_INSTALLER" ]; then
  . "$POLICY_INSTALLER"
  install_default_policy "$ROOT/policies/default.json" "$WA_POLICY_DEST"
  case $? in
    0) ;; # installed, merged, or an operator's file kept - every line is on stdout above
    2) note "no policies/default.json in $ROOT: policy.json was not installed; the node runs in manifest mode (the manifest grant is the only gate)" ;;
    *) note "policy.json could not be installed at $WA_POLICY_DEST; the node runs in manifest mode (the manifest grant is the only gate)" ;;
  esac
  # What the per-rule merge could NOT bring into the node's file: a rule both sides changed (the node's
  # version was kept) or a file with no provable base, where the release's new entries were named instead
  # of added. `note` puts it in deploy.log; `record_installed` carries the same sentence into installed.txt,
  # because a warning only a log reader sees is the kind nobody reads - which is how the 07/11 index writes
  # were refused release after release with nothing on the node saying the rule had never arrived.
  WA_POLICY_WARNINGS="$(policy_merge_warnings "$WA_POLICY_DEST")"
  [ -z "$WA_POLICY_WARNINGS" ] || note "policy: $WA_POLICY_WARNINGS"
else
  note "scripts/lib/install-default-policy.sh is not in this tree: policy.json was not installed"
fi

# 6b. THE FEATURE REGISTRY (config/features/features.json), installed with the policy and for the same
# reason: `wa features`, the /status line and the release step's canary collect read it LIVE, so a node
# whose file is missing answers with a NAMED refusal ("the feature registry is not readable") instead of
# pretending everything is fine - and a node that answers that at release time is red by name. It is a
# generated list, not operator state, so it is copied whole; nothing is merged.
WA_FEATURES_SRC="$ROOT/config/features/features.json"
WA_FEATURES_DEST="$SENTINEL_CONFIG/features.json"
if [ -f "$WA_FEATURES_SRC" ]; then
  if install -m 0644 "$WA_FEATURES_SRC" "$WA_FEATURES_DEST" 2>/dev/null; then
    note "features: registry installed at $WA_FEATURES_DEST"
  else
    note "features: the registry could not be installed at $WA_FEATURES_DEST; wa features will refuse by name"
  fi
else
  note "features: config/features/features.json is not in $ROOT; wa features will refuse by name"
fi

# wa-deploy-upgrade-invocation: begin
# Everything upgrade.sh is told goes on the command's own lines, and the COMMENTS LIVE ABOVE IT on purpose.
# That is not style. bash drops a simple command's whole `VAR=value ` prefix when a comment line sits
# inside the continuation, and MEASURED on 2026-10-02 (`FOO=1 ` / `# comment` / `bash -c 'echo "[$FOO]"'`
# printed `[]`) it drops it silently while still running the command - so comment lines that were once
# between the assignments and `bash "$UPGRADE"` here meant upgrade.sh never received WA_UPGRADE_VIA,
# WA_UPGRADE_REASON or WA_INSTALL_DIR. The install record of a deploy then said `via=upgrade.sh` and
# `reason=upgrade requested` (the values that mean "someone ran upgrade.sh by hand"), which is exactly what
# installed.txt held on 2026-10-02 19:30 - the deploy's caller identity was erased by a comment.
#
# upgrade.sh writes to a *file*, not into a pipe. A deploy runs detached, and a detached process's stdout
# belongs to whoever spawned it - so when that parent went away, a write into the pipe raised SIGPIPE and
# upgrade.sh died with exit 141 before it could say what it was doing. That transcript is also the evidence
# that was missing: the failure was reported and nothing could say why.
#
# AND A FORCE REACHES THE SCRIPT THAT INSTALLS. Every gate in this script that --force --reason opens
# (the ancestry question, the pin, a record that is not these bytes) is asked AGAIN by upgrade.sh, which is
# the process that actually swaps the pair. Handing it the reason is what carries the operator's decision
# across that boundary: without it, a deploy accepted with --force --reason was refused by the next line -
# "refused(node_pinned)" in the log of an install the operator had just authorised (round-3 item 3).
WA_UPGRADE_FORCE_REASON="$([ "${FORCE:-0}" = 1 ] && printf '%s' "${REASON:-}")" \
  WA_INSTALL_DIR="$INSTALL_DIR" WA_PORT="$PORT" WA_CLIENT_PORT="$CLIENT_PORT" \
  WA_UPGRADE_REASON="$REASON" WA_UPGRADE_VIA=deploy.sh WA_UPGRADE_EMBEDDED_PROVEN="$EMBEDDED_PROVEN" \
  WA_UPGRADE_INSTALL_COMMIT="$COMMIT" WA_UPGRADE_REPLACED_LUA_TREE="${REPLACED_LUA_TREE:-}" \
  bash "$UPGRADE" "$CANDIDATE" > "$INSTALL_DIR/deploy-upgrade.log" 2>&1
# wa-deploy-upgrade-invocation: end
UPGRADE_STATUS=$?
wa_status_unfollow
# Reporting must never fail the deploy: with stdout gone, `sed` dies of EPIPE and pipefail would then report
# its status instead of upgrade.sh's.
sed "s/^/  upgrade: /" "$INSTALL_DIR/deploy-upgrade.log" 2>/dev/null | tail -20 || true
if [ "$UPGRADE_STATUS" != "0" ] && [ "$UPGRADE_STATUS" != "3" ]; then
  restore_lua_tree
  restore_components
fi
if [ "$UPGRADE_STATUS" = "3" ]; then
  fail "the node upgraded, but its script or install record failed (exit 3); inspect the live pid and installed.txt"
fi
# THE INSTALLER'S OWN SENTENCE MUST SURVIVE (D-36, measured 07/12): upgrade.sh refuses BY NAME
# ("refused(parts_other_commit: binary ..., parts ...)"), and a generic "upgrade.sh failed (exit 2)" hid the reason from
# every reader - including the sentinel rule that settles a refused effect, which matches a result detail beginning
# with 'refused(' (settle_refused). A refusal was therefore recorded as an unexplained failure and left the
# reservation admitted, which refuses every later deploy: exactly the shape of the thirteen-hour stall.
if [ "$UPGRADE_STATUS" != "0" ]; then
  REFUSAL="$(sed -n 's/^[[:space:]]*//;/^refused(/p' "$INSTALL_DIR/deploy-upgrade.log" 2>/dev/null | head -1)"
  [ -n "$REFUSAL" ] || REFUSAL="upgrade.sh failed (exit $UPGRADE_STATUS)"
  fail "$REFUSAL; upgrade.sh exit $UPGRADE_STATUS (its own output is in $INSTALL_DIR/deploy-upgrade.log)"
fi
# FROM HERE THE NEW BYTES SERVE: every failure below is recorded, never a refusal (see fail()).
SWAPPED=1

# 7. Verify that the node answering is *this* install: the listener's pid must be the pid the install
#    recorded. Without this, a second node on the port answers /health and the deploy reports success for
#    work it did not do.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    LISTENER="$(netstat -ano -p TCP 2>/dev/null | awk -v p=":$PORT" '$1=="TCP" && $2 ~ p"$" && $4=="LISTENING" { print $5; exit }' | tr -d '\r')" ;;
  *)
    # The shared probe (ss, netstat, then /proc): `ss` alone is missing from slim images, where this read
    # "pid " and failed a deploy that had worked (28/10).
    LISTENER="$(wa_port_pid "$PORT")" ;;
esac
# Who started the node is who recorded it: the sentinel (sentinel/node.json) when it supervises, else
# upgrade.sh's own serve.pid.
# A watching sentinel is not always the node's owner (openclaw: wa-serve.service owns it and upgrade.sh
# records the new pid in serve.pid), so the listener must match whichever record names it.
WA_NODE_PID=""; WA_NODE_PID_SOURCE=none; WA_NODE_PID_CLAIM=""; WA_NODE_UNIT=""
wa_read_node_pid
# AFTER A RESTART ONLY A UNIT, OR A FILE THAT NAMES THE LISTENER, NAMES THE NEW NODE (Fable 02/12 14:40Z):
# with source=port the answer is whoever holds the port, so RECORDED=LISTENER would hold by construction and
# the check below could never fail. Port alone means "nothing named the node that came up", which is exactly
# the red this check exists for (a second node answering on the port for work this deploy did not do).
case "$WA_NODE_PID_SOURCE" in
  unit|file) RECORDED="$WA_NODE_PID" ;;
  *) RECORDED="" ;;
esac
if [ "$WA_NODE_PID_SOURCE" != "unit" ] && sentinel_supervises "$INSTALL_DIR"; then
  SENTINEL_RECORDED="$(sed -n 's/.*"pid":\([0-9]*\).*/\1/p' "${WASM_AGENT_HOME:-$HOME}/.wasm-agent/sentinel/node.json" 2>/dev/null | head -1)"
  [ -n "$SENTINEL_RECORDED" ] && [ "$SENTINEL_RECORDED" = "$LISTENER" ] && RECORDED="$SENTINEL_RECORDED"
fi
if [ -z "$RECORDED" ] || [ -z "$LISTENER" ] || [ "$RECORDED" != "$LISTENER" ]; then
  fail "the node answering on $PORT is pid ${LISTENER:-none}, not pid ${RECORDED:-none} the install named - two nodes, one port ($WA_NODE_PID_CLAIM)"
fi
# An accumulated node.log can contain a bind error from a previous deployment.
# The recorded child owning this listener is the current startup verdict; a
# historical string is not evidence about that process. Also verify its artifact.
INSTALLED_NODE="$INSTALL_DIR/$(basename "$NEW")"
cmp -s "$CANDIDATE" "$INSTALLED_NODE" || fail "installed binary differs from the proved build"

# 8. Record what is installed, so "what is running" is answerable.
HASH="$(sha256sum < "$INSTALLED_NODE" 2>/dev/null | awk '{print $1}')"
[ -n "$HASH" ] || HASH="$(shasum -a 256 < "$INSTALLED_NODE" 2>/dev/null | awk '{print $1}')"

# The supervisor, installed *after* the node is confirmed answering - so a failed upgrade leaves a
# sentinel that still matches the node it supervises, rather than one rebuilt ahead of a node that
# rolled back. A running sentinel holds its own image open on Windows, so the copy is attempted and
# its failure is reported rather than fatal: the swap is completed by the one-shot restart below.
#
# WHERE THE BYTES COME FROM is one variable. The build path and the Lua fast path hand over the tree's own
# artifact ($NEW_SENTINEL, unchanged); a prebuilt install hands over the file the release's manifest pins
# (SENTINEL_SOURCE, resolved and sha-checked in the prebuilt branch above). The guard at the end of this
# block - "the installed file is the bytes this deploy meant to install" - therefore compares against the
# prebuilt supervisor's own bytes, not against a staging path that the same run may already have removed.
# wa-deploy-sentinel-install: begin
SENTINEL_SOURCE="${SENTINEL_SOURCE:-${NEW_SENTINEL:-}}"
[ -f "$SENTINEL_SOURCE" ] \
  || fail "refused(sentinel_source_missing): there is no supervisor to install at ${SENTINEL_SOURCE:-<unset>}; nothing installed"
SENTINEL_HASH="(none)"
SENTINEL_SWAP_STARTED=0
if [ -f "$INSTALL_DIR/$SENTINEL_NAME" ]; then
  cp -f "$SENTINEL_SOURCE" "$INSTALL_DIR/$SENTINEL_NAME" 2>/dev/null || true
  if cmp -s "$SENTINEL_SOURCE" "$INSTALL_DIR/$SENTINEL_NAME"; then
    echo "deploy: sentinel $SENTINEL_NAME updated"
  else
    # The file is locked by the running supervisor on Windows, and there the stop/replace/start dance below is
    # the way through it. On POSIX it is not locked at all: `cp` over a running image fails with ETXTBSY ("text
    # file busy"), while a *rename* over it succeeds - the running process keeps the inode it already mapped and
    # the new image is picked up by the restart below. The rename is not a shortcut, it is the shorter path than
    # stop/replace/start for the watcher nothing outside owns (a `nohup`) - and the `Restart=always` flap that
    # argument used to name is gone: a deploy under a supervisor now runs in a unit of its own, outside the
    # watcher's control group (`role::placement`, `rust/wa-sentinel/src/role.rs`).
    if [ -f "$INSTALL_DIR/$SENTINEL_NAME" ]; then
      case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*)
          # A Windows SCM stop is authoritative and synchronous. Never copy/start
          # after an access-denied/mismatched stop, or manufacture updated bytes.
          "$INSTALL_DIR/$SENTINEL_NAME" stop || fail "sentinel stop refused; installed supervisor left intact"
          sleep 2
          cp -f "$SENTINEL_SOURCE" "$INSTALL_DIR/$SENTINEL_NAME" \
            || fail "sentinel stopped but replacement failed; inspect before recovery"
          "$INSTALL_DIR/$SENTINEL_NAME" start || fail "sentinel replacement placed but manager start failed"
          SENTINEL_SWAP_STARTED=1
          ;;
        *)
          cp -f "$SENTINEL_SOURCE" "$INSTALL_DIR/$SENTINEL_NAME.new.$$" 2>/dev/null || true
          mv -f "$INSTALL_DIR/$SENTINEL_NAME.new.$$" "$INSTALL_DIR/$SENTINEL_NAME" 2>/dev/null || true
          ;;
      esac
    fi
    if cmp -s "$SENTINEL_SOURCE" "$INSTALL_DIR/$SENTINEL_NAME"; then
      echo "deploy: sentinel $SENTINEL_NAME updated (the running watcher keeps its old image until the restart below)"
    else
      # Do not leave the staged image behind for a failure that is about to be reported: it is a whole
      # binary. What a SIGKILL here would leave is swept by sweep_stale_staging() on the next deploy.
      rm -f "$INSTALL_DIR/$SENTINEL_NAME.new.$$" 2>/dev/null || true
      fail "could not install $SENTINEL_NAME from $SENTINEL_SOURCE - it is still the old build; the node and its supervisor would disagree"
    fi
  fi
  SENTINEL_HASH="$(sha256sum < "$INSTALL_DIR/$SENTINEL_NAME" 2>/dev/null | awk '{print $1}')"
  [ -n "$SENTINEL_HASH" ] || SENTINEL_HASH="$(shasum -a 256 < "$INSTALL_DIR/$SENTINEL_NAME" 2>/dev/null | awk '{print $1}')"
else
  cp -f "$SENTINEL_SOURCE" "$INSTALL_DIR/$SENTINEL_NAME" 2>/dev/null || fail "could not place $SENTINEL_NAME"
  echo "deploy: sentinel $SENTINEL_NAME installed"
  SENTINEL_HASH="$(sha256sum < "$INSTALL_DIR/$SENTINEL_NAME" 2>/dev/null | awk '{print $1}')"
fi
# The installer records who serves this home (see sentinel_owner_elsewhere above); the binary refuses every other one.
if [ -n "$SENTINEL_OWNER_FILE" ]; then
  mkdir -p "$(dirname "$SENTINEL_OWNER_FILE")" \
    && printf '%s\nwritten by deploy.sh at %s%s\n' "$SENTINEL_OWNER_NEW" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
         "$([ "${SENTINEL_OWNER_WAS:-$SENTINEL_OWNER_NEW}" = "$SENTINEL_OWNER_NEW" ] || echo " (moved from ${SENTINEL_OWNER_WAS}, WA_DEPLOY_SENTINEL_OWNER_MOVE=1)")" > "$SENTINEL_OWNER_FILE" \
    || fail "could not record this home's sentinel in $SENTINEL_OWNER_FILE"
  echo "deploy: this home's sentinel is $SENTINEL_OWNER_NEW (recorded in $SENTINEL_OWNER_FILE)"
fi
# THE MODE IS SET, NOT INHERITED (24/11, Fable). `cp -f` over an existing file keeps the DESTINATION's
# mode and a fresh copy takes the source's, so what ends up installed depended on what happened to be at
# the destination - a supervisor left 0644 by an older path would be "installed" un-runnable, and the only
# thing that noticed was a test that happened to build its fixture at 0644. Every install is executable
# now, whatever was there before or arrives in the asset. `chmod` is a no-op on the Windows shell this
# block also runs in, hence the guard.
if [ -f "$INSTALL_DIR/$SENTINEL_NAME" ] && command -v chmod >/dev/null 2>&1; then
  chmod 0755 "$INSTALL_DIR/$SENTINEL_NAME" 2>/dev/null || true
fi
# wa-deploy-sentinel-install: end
# wa-deploy-sentinel-parts: begin
# THE PARTS LIST NAMES THE SUPERVISOR IT NOW HOLDS (GATE 1, Fable 03/12). upgrade.sh wrote <install>/shipped.txt
# (install_parts) BEFORE the block above replaced wa-sentinel, so the manifest kept the previous sentinel's digest and
# verify-install failed a clean update: "changed: install wa-sentinel (94bbdc6aba33 is not 4a527f9f0d7c)" (avell
# rehearsal 2, run C). The bytes are the ones this deploy meant (cmp against SENTINEL_SOURCE above), so the one owner
# of the parts list re-reads that one part; a manifest it cannot update is recorded, not hidden.
if [ -f "$INSTALL_DIR/shipped.txt" ] && [ -f "$ROOT/scripts/lib/shipped-manifest.sh" ]; then
  command -v wa_shipped_part_reread >/dev/null 2>&1 || . "$ROOT/scripts/lib/shipped-manifest.sh"
  if wa_shipped_part_reread "$INSTALL_DIR" "$(wa_config_dir)" install "$SENTINEL_NAME"; then
    echo "deploy: the parts list names the installed $SENTINEL_NAME (${SENTINEL_HASH:0:12})"
  else
    post_swap_problem "recording: $INSTALL_DIR/shipped.txt could not be updated with the installed $SENTINEL_NAME, so it still names the previous supervisor's digest"
  fi
fi
# wa-deploy-sentinel-parts: end

# The install's facts are true HERE - the node's bytes, the sentinel's bytes, the shipped upgrade.sh - so the
# record is written here, before the sentinel proof below, which can refuse entirely on its own. Measured
# 2026-10-20: six deploys installed correctly and every one of them left an `interim` record naming the
# PREVIOUS commit, because this step sat forty lines under a proof that kept failing; `verify-deployed.sh`
# then refused an install that was right, and the notice could only say "this does not establish what is
# installed". The record describes the install; the sentinel proof has its own verdict in deploy-result.json.
UPGRADE_HASH="$(sha256sum < "$INSTALL_DIR/scripts/upgrade.sh" 2>/dev/null | awk '{print $1}')"
[ -n "$UPGRADE_HASH" ] || UPGRADE_HASH=missing
# The install record, in one place, called twice - once here and once as this deploy's last write (step 8).
# It is a function because the record must exist the moment the facts it names are true, and because two
# copies of a record format drift apart.
#
# `record_role=final` is what separates this record from upgrade.sh's. upgrade.sh installs bytes and can
# only certify the hash it placed (`source_provenance=unverified-binary`); when THIS script calls it, its
# record says `record_role=interim` and `via=deploy.sh`, because the deploy is the owner of the install's
# record - it is the only party that knows the commit the binary was built from. So a reader who finds an
# interim record as the LAST one is looking at a deploy that did not finish its record step. That state was
# reached on 2026-10-02 19:30 and nothing could name it: installed.txt said `commit=unknown` while the node
# served 2f02b4c's build, and the only trace of the death was a line on a detached process's stdout. What
# killed that run is at the ship_file rule below.
record_installed() {
  local record_tmp reason_line record_commit record_tree record_dirty record_build record_expected
  record_tmp="$INSTALL_DIR/.installed.txt.deploy.$$"
  reason_line="$(printf '%s' "$REASON" | tr '\r\n' '  ')"
  # WHICH COMMIT THE RECORD NAMES IS THE INSTALLED BINARY'S OWN ANSWER.
  #
  # `wa --build-info` reports the commit, the tree and the dirtiness the binary was compiled from
  # (rust/wa-host/build.rs), so the record is written from the bytes rather than from this deploy's
  # intention. MEASURED 18/11: installed.txt said commit=14963b6f for bytes built from 8 commits that were on
  # no landed branch - the record named what the caller meant, and every reader downstream believed it.
  #
  # Which id this deploy EXPECTS is still a fact worth checking, so it is stated and compared: this commit for
  # a build, the release manifest's source commit for a prebuilt install, and the binary's existing commit
  # for a Lua fast-path deploy (which installs no binary at all).
  # THE BYTES ARE THE RELEASE'S BUILD, NOT THIS TREE'S (24/11): for a prebuilt install the id the binary
  # must report is the RELEASE's source commit (BINARY_SOURCE_COMMIT), which equals this tree's commit when
  # the release is that commit's own build and differs when the release covers it. Expecting HEAD here is
  # what refused a correct covering install on work at 22:17Z, after the swap.
  record_expected="$COMMIT"
  case "${BINARY_PROVENANCE:-}" in
    prebuilt-*) record_expected="${BINARY_SOURCE_COMMIT:-${BINARY_COMMIT:-$COMMIT}}" ;;
  esac
  [ "${LUA_FAST:-0}" = 1 ] && [ -n "${INSTALLED_BINARY_COMMIT:-}" ] && record_expected="$INSTALLED_BINARY_COMMIT"
  record_commit=""; record_tree=unknown; record_dirty=unknown; record_build=absent
  INSTALLED_BIN_FOR_RECORD="$INSTALL_DIR/wa"
  [ -f "$INSTALL_DIR/wa.exe" ] && INSTALLED_BIN_FOR_RECORD="$INSTALL_DIR/wa.exe"
  if RECORD_INFO="$(wa_build_info "$INSTALLED_BIN_FOR_RECORD")"; then
    record_build=yes
    record_commit="$(wa_build_field "$RECORD_INFO" commit)"
    record_tree="$(wa_build_field "$RECORD_INFO" tree)"
    record_dirty="$(wa_build_field "$RECORD_INFO" dirty)"
  fi
  [ "$record_commit" = unknown ] && record_commit=""
  if [ -z "$record_commit" ]; then
    # No guess: a binary that cannot say what it is, is recorded as unknown, and the record says why. On a
    # fast-path install commit= is the Lua tree (below), so the unknown belongs to binary_commit= alone.
    if [ "${LUA_FAST:-0}" != 1 ]; then
      record_commit=unknown
      note "the installed binary cannot report its own build (build_info=absent): installed.txt records commit=unknown, not this deploy's intention"
    fi
  elif ! wa_same_commit "$record_commit" "$record_expected"; then
    # BEFORE THE SWAP IT IS STILL A REFUSAL; AFTER IT, A RECORDED PROBLEM (24/11). A build whose bytes are not
    # the commit they were taken for must never be installed, and this step is reached before the install on
    # that path - scripts/test-install-record.sh pins it by name. Once upgrade.sh has restarted the node the
    # bytes serve, so a refusal there would leave the state this check exists to prevent (new bytes running
    # under an INTERIM record): the disagreement is then recorded, with the bytes' own answer as
    # binary_commit= and record_expected= naming what was proved.
    if [ "${SWAPPED:-0}" = 1 ]; then
      post_swap_problem "recording: the installed binary reports commit ${record_commit:0:12} but this deploy proved ${record_expected:0:12}"
    else
      fail "refused(build_commit_mismatch): the binary at $INSTALLED_BIN_FOR_RECORD reports commit ${record_commit:0:12} but this deploy meant to install ${record_expected:0:12} - the bytes are not the commit they were taken for (a stale build artifact, a reused target directory, or a mislabelled release). Nothing was recorded over the previous record."
    fi
  fi
  # COMMIT= IS THE LUA TREE'S ON A FAST-PATH INSTALL (21/11), and that is not a belief: the tree at $COMMIT is
  # what this deploy installed beside the binary it kept, and commit= is what every reader of this record asks
  # about the INSTALL - lua/core/update.lua and wa update compare it with origin/main to answer "is this node
  # current", verify-deployed.sh compares it with the commit it was asked to verify, and wa_node_binary_reuse
  # uses it as the commit a later diff starts from. Written as the BINARY's commit (what this field held
  # before), a Lua-only install was invisible to all three: the node reported itself N commits behind main on
  # every later wave - so a Lua deploy would be repeated forever - and verify-deployed.sh failed the node that
  # had just been installed correctly. What the BYTES are is binary_commit=, written below from the binary's
  # own answer.
  if [ "${LUA_FAST:-0}" = 1 ]; then
    record_commit="$COMMIT"
  fi
  # A COVERING PREBUILT INSTALL IS TWO FACTS, and commit= is the one every reader asks about the INSTALL
  # (24/11): the tree this deploy installed, exactly as a Lua fast-path deploy records it, while the bytes
  # are binary_commit= below. Written as the bytes' commit instead, a node that installed a covering build
  # of a later scripts-only commit reported itself behind main on every update check - the same defect the
  # fast path fixed on 21/11, one path over.
  if [ "${BINARY_PROVENANCE:-}" = prebuilt-release ] && [ -n "${BINARY_SOURCE_COMMIT:-}" ] && [ "$BINARY_SOURCE_COMMIT" != "$COMMIT_FULL" ]; then
    record_commit="$COMMIT_FULL"
  fi
  # A prebuilt record's commit= is the manifest's 40-hex identity or it is not a record of a verified
  # install: a short id is a name that can collide, and it would be the id the checks downstream compare.
  # Checked BEFORE the write, so a record no reader can act on is never the one that lands.
  case "${BINARY_PROVENANCE:-}" in
    prebuilt-*)
      if [ "${#record_commit}" != 40 ] || [ -n "$(printf '%s' "$record_commit" | tr -d '0123456789abcdef')" ]; then
        # ONE ARGUMENT (25/11, Fable's C): the label and the sentence were two arguments, so the record kept
        # the word "recording" and lost what went wrong. The label belongs in the sentence.
        post_swap_problem "recording: commit=$record_commit is not a 40-hex commit id, so the record names it as unknown with record_id_why="
        record_id_why="commit=$record_commit is not a 40-hex commit id"
        record_commit=unknown
      fi
      # ...and the commit the BYTES are a build of, when that is another one (the digest fallback): it is
      # the id a later fast-path deploy reads back as binary_commit=, so it is held to the same rule.
      if [ -n "${BINARY_SOURCE_COMMIT:-}" ] && { [ "${#BINARY_SOURCE_COMMIT}" != 40 ] || [ -n "$(printf '%s' "$BINARY_SOURCE_COMMIT" | tr -d '0123456789abcdef')" ]; }; then
        post_swap_problem "recording: binary_source_commit=$BINARY_SOURCE_COMMIT is not a 40-hex commit id, so binary_commit= is recorded as unknown with binary_id_why="
        BINARY_ID_WHY="binary_source_commit=$BINARY_SOURCE_COMMIT is not a 40-hex commit id"
        BINARY_SOURCE_COMMIT=""
      fi ;;
  esac
  # `install_dir=` is the record's own statement of where it was written, and of which directory the machine
  # runs the node from. A record that cannot say that is a record a later reader has to guess about - and
  # `~/.wasm-agent/installed.txt`, empty on the node this rule was written for, is what guessing looks like.
  printf 'commit=%s\nbranch=%s\ndirty=%s\nsha256=%s\nsentinel_sha256=%s\nupgrade_sha256=%s\ninstall_dir=%s\nservice_install_dir=%s\nsource_provenance=clean-built-by-deploy\nrecord_role=final\nvia=deploy.sh\nsource_worktree=%s\nbuild_pin=%s\nat=%s\nreason=%s\nproven=%s\n' \
    "$record_commit" "$BRANCH" "$record_dirty" "$HASH" "$SENTINEL_HASH" "$UPGRADE_HASH" "$INSTALL_DIR" "${WA_SERVICE_DIR:-unverified}" \
    "${SOURCE_ROOT:-$ROOT}" "${BUILD_PIN:-unpinned}" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$reason_line" "${DEPLOY_PROVEN:-unchecked}" \
    > "$record_tmp" || fail "node installed, but installed.txt could not be written"
  # The identity the binary reported, beside the ids above: with build_info=yes a reader can see that commit=
  # is the bytes' own answer rather than this deploy's intention, and an ancestry override is a record instead
  # of a verbal agreement (tree= is the git tree of that build, and it is what a re-built record compares).
  {
    printf 'tree=%s\nbuild_info=%s\n' "$record_tree" "$record_build"
    if [ -n "${ANCESTRY_OVERRIDE:-}" ]; then
      printf 'ancestry_override=%s\nancestry_override_by=%s\nancestry_override_at=%s\nancestry_replaced=%s\n' \
        "$(printf '%s' "$ANCESTRY_OVERRIDE" | tr '\r\n' '  ')" "$(id -un 2>/dev/null || echo unknown)" \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${RUNNING_COMMIT:-unknown}"
    fi
    if [ "${ANCESTRY_UNVERIFIED:-}" = yes ]; then
      printf 'ancestry_unverified=yes\nancestry_note=%s\n' "$(printf '%s' "${WA_ANCESTRY_WHY:-}" | tr '\r\n' '  ')"
    fi
    true
  } >> "$record_tmp" || fail "node installed, but the ancestry and build-identity lines could not be written"
  # `source_provenance=clean-built-by-deploy` keeps its meaning - the bytes are a clean build of exactly
  # this commit, verified by this deploy (pinned, hashed, proved on a scratch port), never an unverified
  # hand-placed binary - and WHERE the build ran is a separate fact, because a reader that conflates the
  # two would have to guess, and a node that installs a published binary must be able to say so.
  if [ -n "${BINARY_RELEASE:-}" ]; then
    # A PREBUILT RECORD NAMES BOTH FACTS (24/11, Fable): commit= above is the TREE this deploy installed (and
    # lua_tree= says the same, as the fast path does), while binary_commit= is the commit the installed BYTES
    # are a build of - the release's source commit, which differs from commit= exactly when the release covers
    # a later scripts-only tree. record_expected= is what was proved against the staged binary BEFORE the
    # swap, kept in the record so a reader can see the proof and not only its outcome. A malformed id is
    # named in a *_why= line rather than substituted with a plausible one.
    if [ -n "${BINARY_ID_WHY:-}" ]; then binary_commit_said=unknown; else binary_commit_said="${BINARY_SOURCE_COMMIT:-${BINARY_COMMIT:-$COMMIT}}"; fi
    {
      printf 'binary_source=%s\nbinary_release=%s\nbinary_commit=%s\n' \
        "${BINARY_PROVENANCE:-prebuilt-release}" "$BINARY_RELEASE" "$binary_commit_said"
      [ -z "${BINARY_ID_WHY:-}" ] || printf 'binary_id_why=%s\n' "$BINARY_ID_WHY"
      printf 'binary_source_commit=%s\n' "$binary_commit_said"
      # WHERE a local build came from, as what it is. Kept OUT of binary_release=, which a person reads as a
      # version (`wa --version`, /health) and which a rollout compares between nodes.
      [ -z "${BINARY_SOURCE_DIR:-}" ] || printf 'binary_source_dir=%s\n' "$BINARY_SOURCE_DIR"
      printf 'record_expected=%s\n' "$record_expected"
      [ -z "${record_id_why:-}" ] || printf 'record_id_why=%s\n' "$record_id_why"
    } >> "$record_tmp" || fail "node installed, but the binary source lines could not be written"
  fi
  # Appended as its own line, only when this commit is a release: a command substitution would strip the
  # newline and leave `reason=` and `release=` sharing a line, which no reader parses.
  if [ -n "$RELEASE" ]; then
    printf 'release=%s\n' "$RELEASE" >> "$record_tmp" || fail "node installed, but the release line could not be written"
  fi
  # The Lua tree this install runs (lua-core/), and for a fast-path deploy the commit whose build the
  # binary is: the binary was clean-built by that earlier deploy; this one installed only the tree.
  printf 'lua_tree=%s\nlua_fast_path=%s\n' "$COMMIT" "$LUA_FAST" >> "$record_tmp" || fail "node installed, but the Lua tree line could not be written"
  # The digest of the compiled inputs the installed binary is built from - the identity the NEXT deploy
  # compares against (wa_node_binary_reuse, scripts/lib/node-binaries.sh). It is the commit's own digest
  # (`record_commit`: this commit for a build, the release's source commit for a prebuilt, and on a fast-path
  # install the Lua tree $COMMIT, whose compiled inputs ARE the kept binary's - by the very decision that
  # allowed the reuse), so a fast-path
  # deploy writes the digest that justified reusing the binary, and the next one reads the same number
  # instead of re-deriving a diff. A tree that cannot digest it writes no line: an absent record is a known
  # gap the caller falls back from, never a wrong digest.
  if command -v wa_compiled_inputs_digest >/dev/null 2>&1; then
    # BOTH ROWS, EACH FROM ITS OWN FUNCTION, ONE MEANING PER NAME (2026-12-03): compiled_inputs= answers
    # "does a later commit need a build?" and binary_inputs= answers "is this the same program?" (compiled
    # inputs AND the files the binary embeds: lua/ and the AGENTS notes). wa_node_binary_reuse reads the row
    # its node kind needs; a record that carried one digest under both names made a staged node compare a
    # compiled digest with a full one - never equal - and answer "needed" for every Lua-only landing.
    # WHICH COMMIT THE DIGEST ROWS DESCRIBE (2026-12-03): the binary's own report when it can give one, else
    # this deploy's tree - a Lua-fast install records the tree it installs, and record_commit is EMPTY on that
    # path by design (there the binary is the kept one and commit= is the Lua tree). Without this the rows
    # were simply not written, and a reader saw a record with no digest at all.
    _digest_commit="${record_commit:-${COMMIT:-}}"
    for _row in compiled_inputs binary_inputs; do
      case "$_row" in
        compiled_inputs) _want="$(wa_compiled_inputs_digest "${SOURCE_ROOT:-${ROOT:-}}" "$_digest_commit" 2>/dev/null | tr -d '[:space:]')" ;;
        binary_inputs) _want="$(wa_binary_inputs_digest "${SOURCE_ROOT:-${ROOT:-}}" "$_digest_commit" 2>/dev/null | tr -d '[:space:]')" ;;
      esac
      case "$_want" in
        *[!0-9a-f]*|"") _want="" ;;
      esac
      if [ "${#_want}" = 64 ]; then
        printf '%s=%s\n' "$_row" "$_want" >> "$record_tmp" || fail "node installed, but the $_row line could not be written"
      fi
    done
  fi

  # Which component bytes this install placed, and where: the core answers every `host.graph_*` call
  # from them, so "what is running" includes them (a node whose graph component is missing answers
  # every graph call with component_not_installed:graph and looks healthy otherwise). `component_set=`
  # names the whole pinned set with the first 12 hex of each sha, so one line answers "which components
  # did this deploy install" - and `wa features` answers which of them the node routes to.
  printf 'components_dir=%s\ncomponent_graph_sha256=%s\ncomponent_set=%s\n' "${COMPONENT_DIR:-unrecorded}" "${COMPONENT_SHA:-unrecorded}" "${COMPONENT_SET:-unrecorded}" >> "$record_tmp" || fail "node installed, but the component lines could not be written"
  if [ "$LUA_FAST" = 1 ]; then
    # `unknown` is written as a VALUE, never as an empty one: `binary_commit=` with nothing after it reads as a
    # fact and names none (measured 21/11 - this line wrote exactly that whenever the kept binary could not name
    # its own build). Every reader blanks `unknown` (the convention of wa_running_identity's own read), so the
    # next deploy treats it as absent instead of comparing a binary's answer with the word. Nothing is guessed:
    # binary_commit_why= says what could not be established, and no check downstream is passed by it.
    if [ -n "${INSTALLED_BINARY_COMMIT:-}" ]; then
      printf 'binary_commit=%s\n' "$INSTALLED_BINARY_COMMIT" >> "$record_tmp" || fail "node installed, but the binary commit line could not be written"
    else
      printf 'binary_commit=unknown\nbinary_commit_why=%s\n' \
        "$(printf 'nothing names the commit the kept binary %s is a build of (%s; running_source=%s), and this install record carried no binary_commit=' \
             "${INSTALLED_BIN_FOR_RECORD:-$INSTALL_DIR/wa}" "${RUNNING_WHY:-no reason recorded}" "${RUNNING_SOURCE:-none}" | tr '\r\n' '  ')" \
        >> "$record_tmp" || fail "node installed, but the binary commit line could not be written"
    fi
  fi
  # The policy step's own warnings (6a), on one line: the rules this deploy could not bring into the
  # node's file because both sides had changed them, or a file with no provable base. installed.txt is what
  # a reader trusts for "what does this install do", so a conflict is named here and not only in deploy.log.
  if [ -n "${WA_POLICY_WARNINGS:-}" ]; then
    printf 'policy_warnings=%s\n' "$(printf '%s' "$WA_POLICY_WARNINGS" | tr '\r\n' '  ')" >> "$record_tmp" \
      || fail "node installed, but the policy warning line could not be written"
  fi
  mv -f "$record_tmp" "$INSTALL_DIR/installed.txt" \
    || fail "node installed, but installed.txt could not be committed atomically"
  # A record nobody can act on is worse than no record: `unknown` is exactly what a staleness check reads
  # as "nothing to do". Measured 2026-10-22 - the install succeeded and the record said commit=unknown, so
  # nothing downstream could tell what was running. Refuse to commit such a record instead.
  local recorded_commit
  recorded_commit="$(sed -n 's/^commit=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1)"
  case "$recorded_commit" in
    # RECORDED, NOT REFUSED (review 27/11): this step is reached AFTER the swap and deploy.sh's own rule is a
    # refusal BEFORE it and a recorded problem after it - a fail here leaves the new bytes running under the
    # interim record, the state that rule exists to prevent. The why is already on the record (record_id_why)
    # from the non-40-hex path above; this line names the consequence for a reader.
    ''|unknown) post_swap_problem "recording: installed.txt names commit=unknown, which a staleness check reads as nothing to do" ;;
  esac
}
# EXPORTED: upgrade.sh runs as a CHILD process (bash "$UPGRADE") and its staging path calls this writer,
# so "the same writer as the live path" is only true when the child inherits it. Without this the staging path
# staged the program and then died on "record_installed: command not found".
export -f record_installed

# Record what is installed HERE, not only at the end. Every fact this record names - the exact commit, the
# binary hash, the sentinel hash, the install directory - is already true at this point, and the steps that
# follow (shipping scripts, putting job definitions) can still refuse or die. Writing it now means a deploy
# that dies after the node is installed leaves the deploy's own exact-commit record, not upgrade.sh's
# interim one - which is the state that made `verify-install.sh` report `installed unknown is not an
# ancestor of tree ...` on 2026-10-02. The write at step 8 confirms the same content as the deploy's last
# act, so "the final record is deploy.sh's" holds whichever of the two the run reaches.
record_installed
# Defined and called here, not a hundred lines down: 7d026c71 (22/10) fixed a call that ran above the
# definition (`command not found`, commit=unknown) by moving both below the sentinel proof, which undid
# 44af0cc9's rule above - a refused proof again left the interim record (found by test-deploy-record.sh on the
# v0.1.0-alpha.12 gate, 30/10).

ship_file() { # source destination what
  local source="$1" destination="$2" what="$3" staged
  cmp -s "$source" "$destination" && return 0
  mkdir -p "$(dirname "$destination")" || fail "node installed, but could not create $(dirname "$destination")"
  staged="$destination.ship.$$"
  cp -f "$source" "$staged" || { rm -f "$staged"; fail "node installed, but could not stage $what"; }
  if mv -f "$staged" "$destination" && cmp -s "$source" "$destination"; then
    return 0
  fi
  rm -f "$staged"
  fail "node installed, but could not ship $what"
}

# Ship this script BEFORE the sentinel proof, not after it. The comment that used to sit beside this block
# says a deploy "has to leave the next one able to run with no human at a shell" - and it was placed thirty
# lines below the one step that can refuse. MEASURED 2026-10-20: the installed copy read the status line by
# field position (`$2=="watching"`), the line grew an `up`, so the proof found no pid and refused AFTER the
# node was installed; the parser that reads the line by meaning was already in the tree (7f1300df) and could
# never arrive, because shipping it was the step the refusal skipped. Nine deploys, one afternoon. A deploy
# that fails its proof still leaves the next one able to read the line.
DEPLOY_SRC="$ROOT/scripts/deploy.sh"
if [ ! -f "$DEPLOY_SRC" ]; then
  # THE INSTALLED COPY IS NEVER ITS OWN SOURCE (mission an-install-is-one-commit, Fable 02/12). When the sentinel
  # runs <install>/scripts/deploy.sh, `$0` IS the installed copy, and the old fallback `DEPLOY_SRC="$0"` then
  # compared that copy with itself: `cmp -s` said equal, the ship returned 0, and the one script that decides what
  # a deploy ships could never be refreshed by a deploy. Measured consequence on avell: the install kept 29/11's
  # deploy.sh for three days while installed.txt named a later commit. A deploy that cannot name its own commit's
  # deploy.sh REFUSES here; the tree being installed, or the release, is the only source.
  DEPLOY_SELF_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
  DEPLOY_INSTALLED_DIR="$(cd "$INSTALL_DIR/scripts" 2>/dev/null && pwd)"
  if [ -n "$DEPLOY_SELF_DIR" ] && [ "$DEPLOY_SELF_DIR" != "$DEPLOY_INSTALLED_DIR" ] && [ -f "$0" ]; then
    DEPLOY_SRC="$0"
  fi
fi
[ -f "$DEPLOY_SRC" ]   || fail "refused(deploy_source_missing): $ROOT/scripts/deploy.sh is not in the tree this deploy builds from (ROOT=$ROOT), and this deploy is running the INSTALLED copy ($0). The source of a deploy's scripts is the release being installed, never <install>/scripts - a deploy that shipped the installed copy would ship whatever drift it found. Nothing was built and nothing was installed."
ship_file "$DEPLOY_SRC" "$INSTALL_DIR/scripts/deploy.sh" "deploy.sh beside the binary"
# The rollback the install above makes possible, beside the install: `wa update <node> --rollback` runs
# THIS copy through the node's own sentinel, so the verb still works on a node whose tree is behind or
# broken - which is the state a rollback is for.
ROLLBACK_SRC="$ROOT/scripts/rollback-node.sh"
[ -f "$ROLLBACK_SRC" ] || ROLLBACK_SRC="$(dirname "$0")/rollback-node.sh"
if [ -f "$ROLLBACK_SRC" ]; then
  ship_file "$ROLLBACK_SRC" "$INSTALL_DIR/scripts/rollback-node.sh" "rollback-node.sh beside the binary"
else
  note "no scripts/rollback-node.sh to ship; --rollback will refuse on this node by name"
fi
# The release install, beside the binary for the same reason: a node installed FROM a release has no
# checkout to run it from, and `wa update <node> --release` runs THIS copy through its own Sentinel
# (item 28). Without it the one mode that exists for a treeless node would refuse on that node by name.
RELEASE_INSTALL_SRC="$ROOT/scripts/release-install.sh"
[ -f "$RELEASE_INSTALL_SRC" ] || RELEASE_INSTALL_SRC="$(dirname "$0")/release-install.sh"
if [ -f "$RELEASE_INSTALL_SRC" ]; then
  ship_file "$RELEASE_INSTALL_SRC" "$INSTALL_DIR/scripts/release-install.sh" "release-install.sh beside the binary"
else
  note "no scripts/release-install.sh to ship; --release will refuse on this node by name"
fi

# Replacing an executable file does not replace the already-running process.
# Even when the copy succeeds on Windows, a watcher can keep executing the old
# image indefinitely. Respect an intentionally stopped watcher; restart only
# one that was already watching, then prove its pid changed.
SENTINEL_WATCH_PID="$("$INSTALL_DIR/$SENTINEL_NAME" status 2>/dev/null \
  | awk '/^[ 	]*sentinel:/ && /watching/ && match($0, /pid[ 	]+[0-9]+/) { s = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", s); print s; exit }')"
if [ "$SENTINEL_SWAP_STARTED" = "1" ]; then
  # The Windows swap already loaded the candidate. A second restart would kill
  # work admitted by the fresh service for no installation benefit.
  [ -n "$SENTINEL_WATCH_PID" ] || fail "sentinel swap start answered but no watcher is proven"
  SENTINEL_NEW_PID="$SENTINEL_WATCH_PID"
  echo "deploy: sentinel swap already started the installed image (pid $SENTINEL_NEW_PID)"
elif [ -n "$SENTINEL_WATCH_PID" ] && [ -r "/proc/$SENTINEL_WATCH_PID/exe" ] \
  && cmp -s "/proc/$SENTINEL_WATCH_PID/exe" "$INSTALL_DIR/$SENTINEL_NAME"; then
  # The watcher already runs these exact bytes (a node-only change): a restart would load nothing (29/10).
  SENTINEL_NEW_PID="$SENTINEL_WATCH_PID"
  echo "deploy: the watching sentinel (pid $SENTINEL_WATCH_PID) already runs the installed image - not restarting it"
elif [ -n "$SENTINEL_WATCH_PID" ]; then
  echo "deploy: restarting the watching sentinel to load the installed image"
  sentinel_restart || fail "node installed, but the sentinel could not restart"
  SENTINEL_NEW_PID=""
  for _ in $(seq 1 50); do
    SENTINEL_NEW_PID="$("$INSTALL_DIR/$SENTINEL_NAME" status 2>/dev/null \
      | awk '/^[ 	]*sentinel:/ && /watching/ && match($0, /pid[ 	]+[0-9]+/) { s = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", s); print s; exit }')"
    [ -n "$SENTINEL_NEW_PID" ] && [ "$SENTINEL_NEW_PID" != "$SENTINEL_WATCH_PID" ] && break
    sleep 0.1
  done
  [ -n "$SENTINEL_NEW_PID" ] && [ "$SENTINEL_NEW_PID" != "$SENTINEL_WATCH_PID" ] \
    || fail "node installed, but the sentinel did not start as a new watcher"
  echo "deploy: sentinel pid $SENTINEL_WATCH_PID -> $SENTINEL_NEW_PID"
elif [ ! -f "$SENTINEL_CONFIG/sentinel/stop" ]; then
  # No watcher, and no stop file, means nothing is left that can perform a request - a fresh install, a
  # reboot, or a watcher that died. Start one. The stop file is what `wa-sentinel stop` writes, so an
  # intentional stop is respected: this only fixes the case where there was never one, or it crashed.
  echo "deploy: no sentinel watching - starting one"
  # WHICH ONE COMMAND STARTS IT, and whether this machine gets a supervisor at all (scripts/lib/
  # sentinel-unit.sh). A `wa-sentinel start` from inside this deploy's own transient unit cannot produce a
  # watcher here: with nothing outside owning the role it either refuses ("which cannot be shown to own this
  # watcher") or spawns a child of this deploy, and the deploys of 21-22/11 all ended there after installing
  # the node correctly. A systemd --user unit is the shape the servers already run (deploy/wa-sentinel.service),
  # so a user-local install gets one - written, reloaded and enabled here - and the watcher is started by
  # asking that unit's manager, which is what `wa-sentinel start` does when the unit's own supervisor is named
  # (role::stated_owner). The supervisor check is untouched: nothing here overrides a role the machine states,
  # and a unit that cannot be installed leaves the old path exactly as it was.
  WATCHER_COMMAND="$INSTALL_DIR/$SENTINEL_NAME start"
  WATCHER_SUPERVISOR=""
  if command -v wa_sentinel_watcher_prepare >/dev/null 2>&1; then
    WATCHER_PLAN="$(wa_sentinel_watcher_prepare "$INSTALL_DIR/$SENTINEL_NAME" "$INSTALL_DIR" "$SENTINEL_CONFIG" "$PORT" "$CLIENT_PORT" 2>/dev/null)"
    WATCHER_UNIT="$(printf '%s\n' "$WATCHER_PLAN" | sed -n 's/^unit=//p' | tail -1)"
    WATCHER_SUPERVISOR="$(printf '%s\n' "$WATCHER_PLAN" | sed -n 's/^supervisor=//p' | tail -1)"
    WATCHER_ASKED="$(printf '%s\n' "$WATCHER_PLAN" | sed -n 's/^watcher=//p' | tail -1)"
    [ -n "$WATCHER_ASKED" ] && WATCHER_COMMAND="$WATCHER_ASKED"
    [ -n "$WATCHER_UNIT" ] && echo "deploy: sentinel unit: $WATCHER_UNIT"
  fi
  if [ -n "$WATCHER_SUPERVISOR" ]; then
    echo "deploy: starting the sentinel through its unit: $WATCHER_COMMAND"
    env -u WA_DEPLOY_ROOT -u WA_DEPLOY_PIN -u WA_DEPLOY_PIN_DIR -u WA_DEPLOY_BUILD_TARGET \
      -u WA_CODEMODE_TARGET_DIR WA_SENTINEL_SUPERVISOR="$WATCHER_SUPERVISOR" WA_INSTALL_DIR="$INSTALL_DIR" \
      "$INSTALL_DIR/$SENTINEL_NAME" start || fail_installed "node installed, but the sentinel would not start" "$WATCHER_COMMAND"
  else
    env -u WA_DEPLOY_ROOT -u WA_DEPLOY_PIN -u WA_DEPLOY_PIN_DIR -u WA_DEPLOY_BUILD_TARGET \
      -u WA_CODEMODE_TARGET_DIR WA_INSTALL_DIR="$INSTALL_DIR" "$INSTALL_DIR/$SENTINEL_NAME" start || fail_installed "node installed, but the sentinel would not start" "$WATCHER_COMMAND"
  fi
  SENTINEL_NEW_PID=""
  for _ in $(seq 1 50); do
    SENTINEL_NEW_PID="$("$INSTALL_DIR/$SENTINEL_NAME" status 2>/dev/null \
      | awk '/^[ 	]*sentinel:/ && /watching/ && match($0, /pid[ 	]+[0-9]+/) { s = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", s); print s; exit }')"
    [ -n "$SENTINEL_NEW_PID" ] && break
    sleep 0.1
  done
  if [ -z "$SENTINEL_NEW_PID" ]; then
    # This proof has failed on every deploy since 2026-10-20 14:56 while a watcher was demonstrably alive
    # (pid unchanged, `start` answering "already watching" in the same second). A refusal that names no
    # evidence cost five deploys their diagnosis, so print what the proof actually saw: the status line it
    # could not read, and the pid file the status binary resolved - which is `$HOME/.wasm-agent/sentinel`,
    # the one input that can differ between the watcher's environment and this deploy's.
    echo "deploy: the watcher proof saw no pid - last status from $INSTALL_DIR was:"
    "$INSTALL_DIR/$SENTINEL_NAME" status 2>&1 | head -6 | sed 's/^/    /'
    echo "    HOME=${HOME:-unset} -> ${HOME:-<unset>}/.wasm-agent/sentinel/sentinel.pid"
    echo "    USERPROFILE=${USERPROFILE:-unset}"
    echo "    on disk: $(cat "${HOME:-}/.wasm-agent/sentinel/sentinel.pid" 2>/dev/null || echo 'no pid file at that path')"
    fail_installed "node installed, but the sentinel did not start watching" "$WATCHER_COMMAND"
  fi
  echo "deploy: sentinel started (pid $SENTINEL_NEW_PID)"
else
  echo "deploy: sentinel stopped by request (stop file present) - not starting it"
fi

cmp -s "$UPGRADE" "$INSTALL_DIR/scripts/upgrade.sh" || fail "the node is installed but the sentinel's upgrade.sh differs from this release"
UPGRADE_HASH="$(sha256sum < "$INSTALL_DIR/scripts/upgrade.sh" 2>/dev/null | awk '{print $1}')"
[ -n "$UPGRADE_HASH" ] || fail "the node is installed but upgrade.sh could not be hashed"


# Ship one file beside the binary without ever rewriting a file in place.
#
# WHY (measured, 2026-10-02 19:30). This script ships its own copy into the install - the sentinel's `deploy`
# verb resolves `<install>/scripts/deploy.sh`, so a deploy has to leave the next one able to run - and the
# running script IS that path when the sentinel starts it. `cp -f` over it rewrites the very file bash is
# reading, and bash tracks its position by BYTE OFFSET into the file: rewrite it under a running script and
# the next read lands in the middle of a line. MEASURED in that run: the deploy printed
# `deploy: sentinel pid 16712 -> 2904`, then `/…/deploy.sh: line 534: syntax error near unexpected token '('`,
# and the shell exited there - silently, because a parse error reaches none of this script's own `fail`
# paths and deploy.log therefore got no line at all. Everything after it was skipped: the pipeline and the
# wave scripts were never shipped (two of them stayed at the 5b1ffdc build while the tree was 2f02b4c),
# installed.txt kept upgrade.sh's interim record, the recorded sentinel_sha256 was the pre-replacement
# sentinel's, deploy-result.json kept the previous deploy's verdict, and the session waiting for the wake
# was never told. MEASURED in the regression fixture (scripts/test-deploy-self-ship.sh): over a running
# script the `cp` form stops the run at that line - sometimes with status 0, which is worse.
#
# Staging beside the destination and renaming is the fix, and it is the pattern this project already uses
# for a running binary (upgrade.sh's sentinel swap): the interpreter keeps the bytes it already opened, the
# install gets the new file, and no reader is interrupted. MEASURED on this machine (Git bash on Windows),
# the rename form runs the rest of the script.

# Ship this script beside the binary too. The sentinel's `deploy` verb resolves `scripts/deploy.sh`
# beside the installed binary first - that is where an install keeps the scripts it is allowed to run -
# but `upgrade.sh` ships only itself, so a `request deploy` from an installed node found no deploy.sh
# and failed before it reached the gate, then fell back to the watcher's cwd (a checkout it should not
# need). Installing from the checkout's copy here is the only chance to close that: a deploy has to
# leave the next one able to run with no human at a shell.
# The self-ship that used to live here moved above the sentinel proof: a deploy that cannot prove its
# watcher still has to install the script that reads the line. See the block before that proof.

# ...and the helper that answers "where does this machine's node live", beside the copy of this script that
# will run the next deploy. Without it the installed copy would fall back to the old expression and lose
# exactly the check this rule added - the same way `request deploy` found no deploy.sh at all until that one
# was shipped.
LIB_SRC="$WA_LIB"
[ -f "$LIB_SRC" ] || LIB_SRC="$ROOT/scripts/lib/service-target.sh"
if [ -f "$LIB_SRC" ]; then
  ship_file "$LIB_SRC" "$INSTALL_DIR/scripts/lib/service-target.sh" "scripts/lib/service-target.sh beside deploy.sh"
fi
# deploy.sh and upgrade.sh source it: an installed copy run by the sentinel needs it beside them.
# The one writer of installed.txt and the one ancestry verdict, beside deploy.sh AND beside
# rollback-node.sh: a rollback runs on a node with no checkout, no network and possibly no healthy node, and it
# still has to write a record that is the restored binary's own answer.
ship_file "$ROOT/scripts/lib/install-record.sh" "$INSTALL_DIR/scripts/lib/install-record.sh" "scripts/lib/install-record.sh beside deploy.sh and rollback-node.sh (the record written from the binary, and the ancestry verdict)"
# ...and the TWO libs rollback-node.sh cannot run without (item 5 of the rollback brief, 03/12). MEASURED in
# the avell update rehearsal: rollback-node.sh was shipped and scripts/lib/rollback-verify.sh was not, so the
# installed copy refused `rollback_verify_lib_missing` (exit 4) on exactly the node class it exists for - one
# with no checkout, no network and possibly no healthy node. scripts/lib/lua-tree.sh (which says which Lua
# tree a directory holds) is shipped above, beside deploy.sh; it is the same file the rollback reads.
ship_file "$ROOT/scripts/lib/rollback-verify.sh" "$INSTALL_DIR/scripts/lib/rollback-verify.sh" "scripts/lib/rollback-verify.sh beside rollback-node.sh (which bytes the serving node executes, read from /proc)"
ship_file "$ROOT/scripts/lib/rollback-pair.sh" "$INSTALL_DIR/scripts/lib/rollback-pair.sh" "scripts/lib/rollback-pair.sh beside upgrade.sh (the pair an install replaces is kept by the install that replaces it)"
# THE PARTS OF ONE COMMIT (mission an-install-is-one-commit): the one list of what a commit ships
# (scripts/lib/shipped-set.mjs) and the manifest that makes installed.txt true of every part
# (scripts/lib/shipped-manifest.sh). upgrade.sh sources the lib from beside itself, so an upgrade without these two
# beside the binary is an upgrade that cannot ship or record the parts of its commit.
ship_file "$ROOT/scripts/lib/shipped-manifest.sh" "$INSTALL_DIR/scripts/lib/shipped-manifest.sh" "scripts/lib/shipped-manifest.sh beside deploy.sh and upgrade.sh (the parts manifest)"
ship_file "$ROOT/scripts/lib/shipped-set.mjs" "$INSTALL_DIR/scripts/lib/shipped-set.mjs" "scripts/lib/shipped-set.mjs beside deploy.sh and upgrade.sh (the declared parts of a commit, expanded)"
ship_file "$ROOT/scripts/lib/node-pins.sh" "$INSTALL_DIR/scripts/lib/node-pins.sh" "scripts/lib/node-pins.sh beside deploy.sh (this node's own pin, read before anything is built)"
ship_file "$ROOT/scripts/lib/turn-guard.sh" "$INSTALL_DIR/scripts/lib/turn-guard.sh" "scripts/lib/turn-guard.sh beside deploy.sh"
# ...and the build's progress file and requirement check, which it sources too (29/10).
ship_file "$ROOT/scripts/lib/build-status.sh" "$INSTALL_DIR/scripts/lib/build-status.sh" "scripts/lib/build-status.sh beside deploy.sh"
ship_file "$ROOT/scripts/lib/update-times.sh" "$INSTALL_DIR/scripts/lib/update-times.sh" "scripts/lib/update-times.sh beside deploy.sh and upgrade.sh (where an update's seconds went)"
ship_file "$ROOT/scripts/lib/deploy-lock.sh" "$INSTALL_DIR/scripts/lib/deploy-lock.sh" "scripts/lib/deploy-lock.sh beside deploy.sh (the build lock a dead holder cannot block)"
ship_file "$ROOT/scripts/lib/deploy-signal.sh" "$INSTALL_DIR/scripts/lib/deploy-signal.sh" "scripts/lib/deploy-signal.sh beside deploy.sh (the deploy-pending signal)"
ship_file "$ROOT/scripts/lib/deploy-alive.sh" "$INSTALL_DIR/scripts/lib/deploy-alive.sh" "scripts/lib/deploy-alive.sh beside deploy.sh (the deploy runs for minutes before it writes the deploy-pending signal)"
# ...and the unit a deploy installs when the machine has nothing outside owning the watcher: the NEXT deploy
# runs the copy beside the binary, and without this file the branch that gives a fresh install a supervisor
# would quietly fall back to the path that cannot start one.
ship_file "$ROOT/scripts/lib/sentinel-unit.sh" "$INSTALL_DIR/scripts/lib/sentinel-unit.sh" "scripts/lib/sentinel-unit.sh beside deploy.sh (the systemd --user unit a deploy installs and starts)"
ship_file "$ROOT/scripts/lib/build-requirements.sh" "$INSTALL_DIR/scripts/lib/build-requirements.sh" "scripts/lib/build-requirements.sh beside deploy.sh"
# ...and the runtime-binding re-check: an installed copy of this script is what the sentinel runs, and it has to
# be able to ask the binding question a second time (review of 18/11, item 9).
ship_file "$ROOT/scripts/lib/runtime-binding.sh" "$INSTALL_DIR/scripts/lib/runtime-binding.sh" "scripts/lib/runtime-binding.sh beside deploy.sh (the install-time binding re-check)"
# ...and the node resolver: an installed copy of this script runs as the sentinel's neighbour, with the
# service's PATH - the PATH that carried no user node and made step 0c die with "node: command not found" on
# mail and nextcloud (21/11). Without this line the installed copy refuses(node_runtime_lib_missing) by name,
# which is the right answer but leaves a tree-less node with no way to install at all.
ship_file "$ROOT/scripts/lib/node-runtime.sh" "$INSTALL_DIR/scripts/lib/node-runtime.sh" "scripts/lib/node-runtime.sh beside deploy.sh (which node, and a named refusal when there is none)"

ship_file "$ROOT/scripts/lib/deploy-components.sh" "$INSTALL_DIR/scripts/lib/deploy-components.sh" "scripts/lib/deploy-components.sh beside deploy.sh"
ship_file "$ROOT/scripts/lib/release-completeness.sh" "$INSTALL_DIR/scripts/lib/release-completeness.sh" "scripts/lib/release-completeness.sh beside deploy.sh (the question about a published components bundle, asked before anything is touched)"
# ...and the node-binary resolver, for the same reason the component lib is shipped: `request deploy` runs the
# INSTALLED copy of this script, and a copy with no resolver beside it does not refuse - it notes "no
# node-binaries helper" and builds the tree, which is the one thing a node without a toolchain (openclaw, 2
# cores, no disk for ~600 crates) cannot do. Measured 06/11: the prebuilt path was reached only from the tree.
ship_file "$ROOT/scripts/lib/node-binaries.sh" "$INSTALL_DIR/scripts/lib/node-binaries.sh" "scripts/lib/node-binaries.sh beside deploy.sh"
# ...and the shared transfer both resolvers source (scripts/lib/download-asset.sh). The installed copy is what
# the sentinel runs: without this line a tree-less node refuses every asset by name
# (node_download_lib_missing / component_download_lib_missing) - correct, and useless for installing.
ship_file "$ROOT/scripts/lib/download-asset.sh" "$INSTALL_DIR/scripts/lib/download-asset.sh" "scripts/lib/download-asset.sh beside deploy.sh (the one asset transfer)"
# ...AND THE LIB THE SHIPPED VERIFIER READS (24/11). scripts/verify-install.sh looks for
# scripts/lib/health-wakes.sh BESIDE ITSELF to judge the self-wake loop, and a deploy shipped the verifier
# without it - so on every installed node that check said `scripts/lib/health-wakes.sh is missing from this
# tree` and the loop was never actually judged (measured in the covering-release row; it would have been
# skipped on work the same way). One line, and the verifier can answer.
ship_file "$ROOT/scripts/lib/health-wakes.sh" "$INSTALL_DIR/scripts/lib/health-wakes.sh" "scripts/lib/health-wakes.sh beside the verifier that reads it (the self-wake loop check)"
# ...and the glibc floor, which both deploy.sh and upgrade.sh source (scripts/lib/glibc-floor.sh): an
# installed copy that cannot measure the artifact's floor against this host's libc is the copy that would
# install a binary the node cannot start.
ship_file "$ROOT/scripts/lib/glibc-floor.sh" "$INSTALL_DIR/scripts/lib/glibc-floor.sh" "scripts/lib/glibc-floor.sh beside deploy.sh (the artifact's glibc floor against this host's)"
# ...and the shipped-Lua-tree definition, which the staging above uses: an installed deploy without it would
# stage no tree at all (lua-tree.sh is where "which files" lives now).
ship_file "$ROOT/scripts/lib/lua-tree.sh" "$INSTALL_DIR/scripts/lib/lua-tree.sh" "scripts/lib/lua-tree.sh beside deploy.sh (which files the Lua tree is)"
# ...and the release-signature gate it now sources: without it an installed deploy cannot verify a release and
# refuses every prebuilt binary by name (fail closed), which would leave a node that cannot compile with
# nothing to install.
ship_file "$ROOT/scripts/lib/release-signing.sh" "$INSTALL_DIR/scripts/lib/release-signing.sh" "scripts/lib/release-signing.sh beside deploy.sh (signed releases)"
ship_file "$ROOT/scripts/lib/release_verify.py" "$INSTALL_DIR/scripts/lib/release_verify.py" "scripts/lib/release_verify.py beside deploy.sh (the verifier the shell paths run)"
# ...and the keys a release is verified AGAINST, because the install directory is not a checkout: an
# installed `upgrade.sh --release` takes its root from its own location, so without this file the shell
# verifiers there have no anchor and refuse every release by name (`does not trust (...)`, "no trusted key
# is configured"). Fail-closed, but a binary-only node that can never verify installs nothing - and the
# binary's own embedded list only answers once that binary has the `wa release verify` verb.
ship_file "$ROOT/config/release-keys.txt" "$INSTALL_DIR/config/release-keys.txt" "config/release-keys.txt beside deploy.sh (the release keys this node trusts)"
# ...and the PRICES the paid route is metered and gated by (lua/core/spend.lua). The binary carries the Lua
# and not config/, so a binary node had no price file at all and refused every request on that route BEFORE
# the model (measured 02/12: model_prices_unreadable: no price file at config/model-prices.json, 0/10 on a
# published binary). It ships beside the release keys, at the path the tree carries, because the file is the
# operator own: a reprice is one dated edit of a data file, never a rebuild of the binary. Declared in
# scripts/deploy-shipped.json, so the one-commit manifest of an upgrade covers it too.
ship_file "$ROOT/config/model-prices.json" "$INSTALL_DIR/config/model-prices.json" "config/model-prices.json beside deploy.sh (the prices the paid route is gated by)"
# The command that SIGNS a release, for the node whose vault listener is reachable: `wa land` asks that node
# to sign the sums of a release built elsewhere and brings the signature back (`lua/core/land.lua`, the `sign`
# step). A signing host without this file refuses by name (`signer_script_missing`), which is a deployment
# gap and not a silent unsigned release.
ship_file "$ROOT/scripts/sign-release.sh" "$INSTALL_DIR/scripts/sign-release.sh" "scripts/sign-release.sh beside the binary (release signing on the vault's host)"
# ...and the rule that retires a script this release no longer ships: it runs at the end of THIS deploy, from
# the copy beside deploy.sh, so an installed `request deploy` prunes exactly as the checkout deploy does.
ship_file "$ROOT/scripts/lib/retire-unshipped.sh" "$INSTALL_DIR/scripts/lib/retire-unshipped.sh" "scripts/lib/retire-unshipped.sh beside deploy.sh"
# The disk-reclaim job's own files. The job is installed below, and a run step is only useful if the install
# has the pass AND the floor it is compared with: measured 2026-11-11, the install held a `reclaim-disk.sh`
# from an older era and no `reclaim-disk.mjs` at all, so enabling the job would have run a script that could
# not start - a job that is on and never works, which reads exactly like a disk with nothing to report.
ship_file "$ROOT/scripts/reclaim-disk.sh" "$INSTALL_DIR/scripts/reclaim-disk.sh" "disk-reclaim job entry point"
ship_file "$ROOT/scripts/reclaim-disk.mjs" "$INSTALL_DIR/scripts/reclaim-disk.mjs" "the disk reclaim report pass"
ship_file "$ROOT/scripts/check-disk-floor.sh" "$INSTALL_DIR/scripts/check-disk-floor.sh" "the build floor the reclaim report compares against"
ship_file "$ROOT/scripts/lib/proc-use.mjs" "$INSTALL_DIR/scripts/lib/proc-use.mjs" "the reclaim pass's process evidence"
ship_file "$ROOT/components.lock" "$INSTALL_DIR/components.lock" "components.lock beside deploy.sh (the pins this install verified)"
ship_file "$ROOT/scripts/codemode-build.mjs" "$INSTALL_DIR/scripts/codemode-build.mjs" "offline native shipping build contract"
ship_file "$ROOT/scripts/check-component-proof.lua" "$INSTALL_DIR/scripts/check-component-proof.lua" "the component proof the deploy runs"
ship_file "$ROOT/scripts/check-graph-component.lua" "$INSTALL_DIR/scripts/check-graph-component.lua" "the graph component answer check an operator (and scripts/test-deploy-component-proof.lua) can run"
ship_file "$ROOT/scripts/check-embedded-runtime.lua" "$INSTALL_DIR/scripts/check-embedded-runtime.lua" "embedded source and native asset readiness checker"
ship_file "$ROOT/scripts/verify-install.sh" "$INSTALL_DIR/scripts/verify-install.sh" "installation verifier"
ship_file "$ROOT/scripts/sentinel-install-proof.mjs" "$INSTALL_DIR/scripts/sentinel-install-proof.mjs" "request-bound installation proof"
ship_file "$ROOT/scripts/sentinel-historical-proof.mjs" "$INSTALL_DIR/scripts/sentinel-historical-proof.mjs" "verification-only historical generation proof"
ship_file "$ROOT/scripts/measure-sentinel-io.ps1" "$INSTALL_DIR/scripts/measure-sentinel-io.ps1" "bounded read-only Windows idle measurement"
ship_file "$ROOT/scripts/install-sentinel-service.ps1" "$INSTALL_DIR/scripts/install-sentinel-service.ps1" "explicit external Windows SCM installer"
ship_file "$ROOT/scripts/web-core.mjs" "$INSTALL_DIR/scripts/web-core.mjs" "read-only web adapter core"
ship_file "$ROOT/scripts/web-http-outcomes.mjs" "$INSTALL_DIR/scripts/web-http-outcomes.mjs" "recoverable web HTTP evidence and pending handles"
# The MCP runtime also lives in <data>/scripts, where scripts/install.sh puts it and where a node started
# without its install dir in the environment looks. A deploy that refreshed only the install copy left that
# one stale - mcp-client.mjs without web-core.mjs - and every web_search died at import (28/10).
MCP_RUNTIME="mcp-client.mjs mcp-client-core.mjs mcp-server-core.mjs mcp-session.mjs mcp-web.mjs mcp-mail.mjs web-core.mjs web-http-outcomes.mjs"
MCP_DATA_SCRIPTS="${WASM_AGENT_HOME:-$HOME}/.wasm-agent/scripts"
if [ -d "$MCP_DATA_SCRIPTS" ]; then
  for MCP_FILE in $MCP_RUNTIME; do
    ship_file "$ROOT/scripts/$MCP_FILE" "$MCP_DATA_SCRIPTS/$MCP_FILE" "MCP runtime ($MCP_FILE) in the data directory"
  done
fi

# 6b. After the restart: which *installed* components the node's policy file does not name. The file
# itself was installed before the restart (step 6a), because a policy written after a node started used
# to leave that node on the old policy for its whole life (the 06/11 bug). This listing has to come
# after the restart only because it reads the component directory the upgrade just populated; a
# component it names has its sensitive capabilities (kv.write, net.dial, http.request,
# credentials.read, whatsapp.send, exec.run) refused with `no_policy` until a rule is added.
if [ -f "$WA_POLICY_DEST" ]; then
  UNRULED_COMPONENTS="$(policy_unlisted_components "$WA_POLICY_DEST" "$SENTINEL_CONFIG/components" | tr '\n' ' ')"
  if [ -n "$UNRULED_COMPONENTS" ]; then
    note "installed component(s) with no rule in $WA_POLICY_DEST: $UNRULED_COMPONENTS - their sensitive capabilities (kv.write, net.dial, http.request, credentials.read, whatsapp.send, exec.run) are refused with no_policy; add a rule for each"
  fi
fi

# Ship the WhatsApp pipeline with the node it belongs to. `upgrade.sh` installs the binary, the UI and the
# self-update skill, and has never carried these: the scripts that read the inbox, the job files that
# schedule and trigger them, and the entry point that says "emit" were placed in <install>/scripts by hand.
# That is how the ingest came to emit on a topic (`app.message`) that no job listened for, with the mismatch
# invisible because nothing ever shipped the two together - the reply job's history was a wall of "waiting
# for explicit event ingress" and nothing could say why. A pipeline that exists on one machine's install
# directory is not deployed, so it is deployed here.
if [ -d "$ROOT/jobs" ] && [ -d "$ROOT/scripts" ]; then
  PIPELINE=0
  for source in "$ROOT"/scripts/whatsapp-* "$ROOT"/scripts/mcp-*.mjs; do
    [ -f "$source" ] || continue
    cp -f "$source" "$INSTALL_DIR/scripts/" || fail "node installed, but could not ship $(basename "$source")"
    PIPELINE=$((PIPELINE + 1))
  done
  # ...and the modules those scripts import, *derived from the imports* rather than listed by hand.
  #
  # The glob above ships `scripts/whatsapp-*` and nothing else, and that is how the install came to hold a
  # reader whose own import was absent: `5cc38d1` moved the WebSocket runtime into
  # `scripts/lib/websocket-runtime.mjs`, the install got the new reader (`whatsapp-read.mjs`, deleted 10/11
  # with the Node bridge) and no `lib/`, and every
  # delivery then failed at step 2 - the transcribe step, which runs the same reader - with
  # `{"step":"read","error":"process_output_unreadable: ... ERR_MODULE_NOT_FOUND"}`, one per 30 s tick,
  # while the deploy reported success. A pipeline that cannot start is not a deployed pipeline, and a
  # hand-written list would have been wrong in exactly the same way one commit later. So the list is the
  # imports.
  MODULES=""
  for source in "$ROOT"/scripts/whatsapp-* "$ROOT"/scripts/mcp-*.mjs; do
    [ -f "$source" ] || continue
    MODULES="$MODULES$(grep -o '\./lib/[A-Za-z0-9._-]*' "$source" 2>/dev/null | sed 's|^\./lib/||')
"
  done
  MODULES="$(printf '%s' "$MODULES" | sed '/^$/d' | sort -u)"
  for module in $MODULES; do
    [ -f "$ROOT/scripts/lib/$module" ] \
      || fail "a shipped script imports scripts/lib/$module, which is not in this tree"
    mkdir -p "$INSTALL_DIR/scripts/lib" || fail "node installed, but could not create $INSTALL_DIR/scripts/lib"
    cp -f "$ROOT/scripts/lib/$module" "$INSTALL_DIR/scripts/lib/" \
      || fail "node installed, but could not ship scripts/lib/$module"
    PIPELINE=$((PIPELINE + 1))
  done
  # A file this tree no longer ships must not stay in the install. The proof below reads the *install*, so a
  # script deleted from the tree kept its import and failed every later deploy with "imports ..., which this
  # deploy did not install": the Node bridge went on 10/11, `whatsapp-reply.mjs` stayed in the install from an
  # older deploy importing the `whatsapp-mcp-client.mjs` that went with it, and the deploy that installed an
  # unrelated fix recorded `ok=false` (2026-11-11). Only the two globs this block ships are pruned, and a file
  # is removed only when the tree does not have it, so nothing this deploy means to install can be deleted.
  # ...and the same rule for EVERY shipped family, not only the two globs above: a `scripts/lib/*` import, a
  # wave script, a hook script or a job definition whose tree file is gone is exactly as stale as
  # `whatsapp-reply.mjs` was. Moved to <install>/scripts/.retired/<utc>/, never deleted, so the old bytes stay
  # recoverable (scripts/lib/retire-unshipped.sh owns the list and the proof).
  if command -v retire_unshipped >/dev/null 2>&1; then
    retire_unshipped "$INSTALL_DIR" "$ROOT" || fail "could not retire the shipped scripts this tree no longer has"
  else
    note "no scripts/lib/retire-unshipped.sh beside this deploy: a script main deleted can survive in $INSTALL_DIR/scripts"
  fi
  # And prove the install is import-closed, so a script that cannot load is a refused deploy instead of a
  # silent run of failing deliveries: every relative import of a shipped script must resolve inside
  # <install>/scripts, next to the script that names it.
  for source in "$INSTALL_DIR"/scripts/whatsapp-* "$INSTALL_DIR"/scripts/mcp-*.mjs; do
    [ -f "$source" ] || continue
    for relative in $(grep -o '\./[A-Za-z0-9._/-]*' "$source" 2>/dev/null | sort -u); do
      [ -f "$INSTALL_DIR/scripts/${relative#./}" ] \
        || fail "$(basename "$source") imports $relative, which this deploy did not install"
    done
  done
  INSTALL_MIXED="$(cygpath -m "$INSTALL_DIR" 2>/dev/null || printf '%s' "$INSTALL_DIR")"
  # The event hooks' own scripts (sentinel-return, on-stale), shipped beside the job that names them and before that job
  # is put: a definition installed ahead of its script is a job that fails on the machine it was installed
  # on. They import only Node builtins, so there is no `./lib/...` closure to derive here - unlike the
  # WhatsApp pipeline above, whose modules are found from the imports it writes.
  for source in "$ROOT"/scripts/sentinel-return-* "$ROOT"/scripts/on-stale.sh "$ROOT"/scripts/deploy-shipped.json; do
    [ -f "$source" ] || continue
    cp -f "$source" "$INSTALL_DIR/scripts/" \
      || fail "node installed, but could not ship $(basename "$source")"
    PIPELINE=$((PIPELINE + 1))
  done
  for source in "$ROOT"/jobs/whatsapp-*.json "$ROOT"/jobs/on-sentinel-return.json "$ROOT"/jobs/sentinel-return-observe.json "$ROOT"/jobs/on-stale.json "$ROOT"/jobs/disk-reclaim.json "$ROOT"/jobs/disk-reclaim-live.json; do
    [ -f "$source" ] || continue
    JOB_NAME="$(basename "$source" .json)"
    # The job files name their script as PREPARED_BY_INSTALL/... so one file works from a checkout and from
    # an install: this substitution is what that placeholder was written for.
    sed "s|PREPARED_BY_INSTALL|$INSTALL_MIXED|g" "$source" > "$INSTALL_DIR/scripts/$JOB_NAME.job.json" \
      || fail "node installed, but could not prepare job $JOB_NAME"
    # Skip an unchanged definition, and this is not an optimisation. `job put` and `job enable` both
    # increment the job's revision, and a delivery is pinned to a revision - so re-putting a job that did
    # not change *cancels every pending delivery* for it. On 2026-09-21 that turned eight freshly ingested
    # messages into `definition changed`/`cancelled` rows: the pipeline was connected and the deploy's own
    # bookkeeping dropped the first events through it.
    if cmp -s "$INSTALL_DIR/scripts/$JOB_NAME.job.json" "$INSTALL_DIR/scripts/$JOB_NAME.job.json.shipped" 2>/dev/null; then
      echo "deploy: job $JOB_NAME unchanged"
      continue
    fi
    # The sentinel is told which install it is (Fable 01/12, foreign_home): it acts only on the home it is installed in.
    if WA_INSTALL_DIR="$INSTALL_DIR" "$INSTALL_DIR/$SENTINEL_NAME" job put "$INSTALL_DIR/scripts/$JOB_NAME.job.json" >/dev/null 2>&1; then
      PIPELINE=$((PIPELINE + 1))
      # The store disables a job whose definition changed, and that is deliberate: editing invalidates
      # approval. So the deploy must not quietly re-enable it from the file - the operator's checkbox is the
      # switch, and a deploy that flips it back is a deploy fighting the person. It says so instead.
      if grep -q '"enabled"[[:space:]]*:[[:space:]]*true' "$source"; then
        echo "deploy: job $JOB_NAME changed; it is installed DISABLED (a changed definition needs re-approval)"
        note "job $JOB_NAME changed and was installed disabled - enable it to run it"
      fi
      cp -f "$INSTALL_DIR/scripts/$JOB_NAME.job.json" "$INSTALL_DIR/scripts/$JOB_NAME.job.json.shipped" \
        || echo "deploy: WARNING could not record the shipped revision of job $JOB_NAME"
    else
      echo "deploy: WARNING could not put job $JOB_NAME into the store"
    fi
  done
  # Durable, not only stdout: a deploy runs detached and its stdout belongs to nobody afterwards.
  note "shipped $PIPELINE pipeline file(s) into $INSTALL_DIR/scripts"
fi

# Ship wave continuation/entry scripts with their literal module closure.
WAVE_SHIP="$ROOT/scripts/ship-wave.mjs"; WAVE_ROOT="$ROOT"; WAVE_INSTALL="$INSTALL_DIR"
if command -v cygpath >/dev/null 2>&1; then
  WAVE_SHIP="$(cygpath -w "$WAVE_SHIP")"; WAVE_ROOT="$(cygpath -w "$WAVE_ROOT")"; WAVE_INSTALL="$(cygpath -w "$WAVE_INSTALL")"
fi
# The ship step asks the same shared-commit question (scripts/ship-wave.mjs). This deploy has already answered it
# above, with --force --reason if the operator gave one, so its own decision travels as this variable - the check
# is not skipped, it is the same answer.
WA_SHIP_REQUIRE_SHARED=1 WA_ALLOW_UNSHARED_SHIP="$([ "$UNSHARED_COMMIT" = 1 ] && [ "${FORCE:-0}" = 1 ] && [ -n "${REASON:-}" ] && echo 1 || echo 0)" \
  "$NODE_BIN" "$WAVE_SHIP" "$WAVE_ROOT" "$WAVE_INSTALL" || fail "node installed, but wave continuation scripts are not import-closed"

record_installed
echo "deploy: installed $COMMIT ($HASH)"
echo "deploy: recorded in $INSTALL_DIR/installed.txt"
# wa-deploy-pin-prune: begin
# 8b. This step is reached on every path, so it may depend on nothing the build branch alone sets
#     (`${PIN_DIR:-}`, `${DEPLOY_LOCK_HELD:-0}`), and it never removes a pin it cannot rule a build out of.
#
#     CANNOT TELL = KEEP. A pinned tree is removed only when this step can exclude a build running from it.
#     The exclusion is the deploy's own build lock, which deploy.sh and onStale both claim for their build
#     phase: a build-path deploy holds it already, and a Lua fast-path deploy takes it for these few hundred
#     milliseconds (and gives it back). Without it nothing is removed and the line says which lock was busy.
case "${PIN_DIR:-}" in
  '')
    note "pin prune: this path names no pin directory (WA_DEPLOY_PIN_DIR is not set and PIN_DIR is empty), so nothing under it was removed - the deploy's pin step and this one disagree about WA_DEPLOY_PIN_DIR, which is a hole in this script, not a machine state"
    ;;
  *)
    if [ -d "$PIN_DIR" ]; then
      if ! command -v node >/dev/null 2>&1; then
        note "pin prune: node is not on PATH, so this deploy cannot tell which pins under $PIN_DIR are still wanted; nothing was removed"
      else
        PIN_PRUNE_PROOF=""
        PIN_PRUNE_TOOK_LOCK=0
        if [ "${DEPLOY_LOCK_HELD:-0}" = "1" ]; then
          PIN_PRUNE_PROOF="$DEPLOY_LOCK (this deploy holds it, so no other deploy or onStale build is running)"
        elif wa_deploy_lock_claim "$DEPLOY_LOCK" "$DEPLOY_LOCK_LOG" "$SOURCE_ROOT" 2>/dev/null; then
          PIN_PRUNE_TOOK_LOCK=1
          PIN_PRUNE_PROOF="$DEPLOY_LOCK (taken for this prune alone, so no build is running from a pin)"
        fi
        if [ -z "$PIN_PRUNE_PROOF" ]; then
          note "pin prune: another build holds $DEPLOY_LOCK, so nothing was removed - a pin it may be building from is kept, and the next deploy prunes"
        else
          PIN_PRUNE_OUT="$INSTALL_DIR/.deploy-pin-prune.$$"
          if ( cd "$SOURCE_ROOT" && node scripts/landing-queue.mjs prune-pins --pin-dir "$PIN_DIR" --install-dir "$INSTALL_DIR" \
               --builds-excluded-by "$PIN_PRUNE_PROOF" ) > "$PIN_PRUNE_OUT" 2>&1; then
            grep -v '^$' "$PIN_PRUNE_OUT" || true
          else
            note "pin prune: $(tail -3 "$PIN_PRUNE_OUT" 2>/dev/null | tr '\n' ' ') - the install stands; the trees under $PIN_DIR are left as they are"
          fi
          rm -f "$PIN_PRUNE_OUT"
        fi
        if [ "$PIN_PRUNE_TOOK_LOCK" = "1" ]; then
          wa_deploy_lock_release "$DEPLOY_LOCK" "$DEPLOY_LOCK_LOG"
        fi
      fi
    fi
    ;;
esac
# wa-deploy-pin-prune: end
echo "deploy: /health -> $(curl -s -m 5 "http://127.0.0.1:$PORT/health" | head -c 260)"
if [ -n "$EXPECTED_SHA" ]; then
  [ "$(git rev-parse HEAD)" = "$EXPECTED_SHA" ] && [ -z "$(git status --porcelain)" ] \
    && { REMOTE_MAIN_NOW="$(git ls-remote origin refs/heads/main | awk '{print $1}')"; [ "$REMOTE_MAIN_NOW" = "$EXPECTED_SHA" ] \
         || { git fetch -q origin 2>/dev/null; git merge-base --is-ancestor "$EXPECTED_SHA" "$REMOTE_MAIN_NOW" 2>/dev/null; }; } \
    || fail "source changed before final installation record"
fi
PROOF_NODE_SCRIPT="$ROOT/scripts/sentinel-install-proof.mjs"; PROOF_NODE_ROOT="$ROOT"; PROOF_NODE_INSTALL="$INSTALL_DIR"
if command -v cygpath >/dev/null 2>&1; then
  PROOF_NODE_SCRIPT="$(cygpath -w "$PROOF_NODE_SCRIPT")"; PROOF_NODE_ROOT="$(cygpath -w "$PROOF_NODE_ROOT")"; PROOF_NODE_INSTALL="$(cygpath -w "$PROOF_NODE_INSTALL")"
fi
if [ -n "$EXPECTED_SHA" ]; then
  "$NODE_BIN" "$PROOF_NODE_SCRIPT" record "$PROOF_NODE_ROOT" "$PROOF_NODE_INSTALL" \
    || fail "final source/artifact/script/UI/process identity recording failed"
fi
# An old scripts/install.ps1 seeded <config>/AGENTS.md with the repo's own file, which the node now
# reads as the user's global instructions. Retire an unedited seed (moved, never deleted; an edited one
# is kept with a warning). Advisory: it never fails a deploy that already installed.
if [ -f "$ROOT/scripts/lib/seeded-agents-md.sh" ]; then
  . "$ROOT/scripts/lib/seeded-agents-md.sh"
  retire_seeded_agents_md "$SENTINEL_CONFIG" "$ROOT/scripts/lib/seeded-agents-md.sha256" || true
fi
if [ "$POST_SWAP_PROBLEMS" -gt 0 ]; then
  # The install happened; the problems are named in the record and in this result, and the exit code says
  # the difference between "installed cleanly" and "installed, with N things wrong".
  record_post_swap_problems
  record_installed_with_problems
  echo "deploy: INSTALLED WITH $POST_SWAP_PROBLEMS PROBLEM(S) - the node runs $COMMIT and installed.txt records each one as post_swap_problem=: $POST_SWAP_LOG" >&2
  exit 3
fi
write_result true "installed $COMMIT; watcher ${SENTINEL_NEW_PID:-${SENTINEL_WATCH_PID:-none}}"
wa_phase ""
wa_status installed done "" "$(( $(wa_status_now 2>/dev/null || date +%s) - ${WA_STATUS_STARTED:-0} ))s"
VERDICT="[deploy result] ok commit=$COMMIT node_sha=$HASH sentinel_sha=$SENTINEL_HASH watcher=${SENTINEL_WATCH_PID:-none}->${SENTINEL_NEW_PID:-none}. Evidence: $INSTALL_DIR/deploy-result.json and installed.txt; run scripts/verify-install.sh for the checks."

# The result is written; the notice is not sent from here. `write_result` above is the durable verdict - it
# names the request id it was run for - and the sentinel that spawned this script settles the session's report
# from it (`deploy_outcome`: the wait on this process, this file, or its watchdog). The wake used to be queued
# here, after the swap, and that is the defect the watchdog exists for: this process is the one the swap
# stops, the restart signals and the sentinel replacement outlives, so a report written only by its last lines
# is a report that arrives only when nothing went wrong. Nothing to do here now, and no WARNING that implies
# the session was told.
echo "deploy: result recorded (request ${REQUEST_ID:-hand-run}); the sentinel reports it to ${SESSION:-nobody}"
echo "$VERDICT"
