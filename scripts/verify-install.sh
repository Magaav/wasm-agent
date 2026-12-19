#!/usr/bin/env bash
# Verify that what is installed is what was built, and that the supervisor is watching it.
#
# This exists because verifying a deploy was a reasoning exercise: eight round-trips reading
# installed.txt, hashing two binaries, diffing scripts, asking /health, reading serve.pid and the
# sentinel status, every single time. None of those steps needs a model - they are comparisons. One
# command, one verdict, so a run (or an operator) reads PASS/FAIL instead of re-deriving it.
#
#   bash scripts/verify-install.sh [--json]
#
# Exit 0 when nothing failed. `skip` is not `ok`: with no worktree to compare against, the hash checks
# cannot run, and this says so rather than printing the sentence a passing run prints.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# The one file that answers "where does this machine's node live", shared with deploy.sh so the verifier and
# the deploy cannot disagree about which directory they are talking about. If it is missing (an install
# older than this rule), fall back to the expression that was here and say so in the checks below.
WA_LIB="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/lib/service-target.sh"
[ -f "$WA_LIB" ] && . "$WA_LIB"
PORT="${WA_PORT:-8799}"
# THE SELF-WAKE RULE (r8c item G, approved 24/11): /health.wakes judged in ONE place, so this checker, the
# watchdog and upgrade.sh cannot disagree about what a dead loop is. See scripts/lib/health-wakes.sh.
HAVE_WAKE_RULE=0
if [ -f "$ROOT/scripts/lib/health-wakes.sh" ]; then
  . "$ROOT/scripts/lib/health-wakes.sh"
  HAVE_WAKE_RULE=1
fi
if command -v wa_install_target >/dev/null 2>&1; then
  INSTALL_DIR="$(wa_install_target)"
  CONFIG="$(wa_config_dir)"
  wa_read_service_claim || true
  HAD_SERVICE_LIB=1
else
  INSTALL_DIR="${WA_INSTALL_DIR:-$HOME/AppData/Local/wasm-agent}"
  [ -d "$INSTALL_DIR" ] || INSTALL_DIR="${WA_INSTALL_DIR:-$HOME/.local/share/wasm-agent}"
  CONFIG="${WASM_AGENT_HOME:-${USERPROFILE:-$HOME}}"; CONFIG="$CONFIG/.wasm-agent"
  WA_SERVICE_DIR=""; WA_SERVICE_CLAIM=""; HAD_SERVICE_LIB=0
fi

JSON=0
[ "${1:-}" = "--json" ] && JSON=1

checks=0; failed=0; skipped=0
results=()

record() { # status name detail
  checks=$((checks + 1))
  case "$1" in
    ok) ;;
    skip) skipped=$((skipped + 1)) ;;
    fail) failed=$((failed + 1)) ;;
  esac
  results+=("$(printf '%s\t%s\t%s' "$1" "$2" "${3:-}")")
  if [ "$JSON" = "0" ]; then
    case "$1" in
      ok)   printf '  ok   %s%s\n' "$2" "${3:+ - $3}" ;;
      skip) printf '  skip %s%s\n' "$2" "${3:+ - $3}" ;;
      fail) printf '  FAIL %s%s\n' "$2" "${3:+ - $3}" ;;
    esac
  fi
}

sha() { # file -> hash, empty when unreadable
  [ -f "$1" ] || return 0
  if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1" 2>/dev/null | awk '{print $1}'
  else shasum -a 256 < "$1" 2>/dev/null | awk '{print $1}'; fi
}

sed_field() { sed -n "s/^$1=//p" "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]'; }
# Pure shell serialization: no sed/tr/cut subprocess per field/check.
# Escapes remain JSON, not lossy summaries; keep tab/newline detail bytes.
json_escape() {
  JSON_ESCAPED="$1"
  JSON_ESCAPED="${JSON_ESCAPED//\\/\\\\}"
  JSON_ESCAPED="${JSON_ESCAPED//\"/\\\"}"
  JSON_ESCAPED="${JSON_ESCAPED//$'\b'/\\b}"
  JSON_ESCAPED="${JSON_ESCAPED//$'\f'/\\f}"
  JSON_ESCAPED="${JSON_ESCAPED//$'\n'/\\n}"
  JSON_ESCAPED="${JSON_ESCAPED//$'\r'/\\r}"
  JSON_ESCAPED="${JSON_ESCAPED//$'\t'/\\t}"
}

# The tree the install was built from: WA_DEPLOY_ROOT, else `..` when it really is a work tree, else the
# runtime worktree upgrade.sh records. Same order deploy.sh uses; a check that cannot run is a skip.
resolve_root() {
  if [ -n "${WA_DEPLOY_ROOT:-}" ]; then printf '%s' "$WA_DEPLOY_ROOT"; return; fi
  if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then printf '%s' "$ROOT"; return; fi
  if [ -f "$INSTALL_DIR/runtime-worktree.txt" ]; then tr -d '\r\n' < "$INSTALL_DIR/runtime-worktree.txt"; return; fi
  printf ''
}

# 0. This run is verifying the install the machine actually runs. Without this, every check below can pass
#    while the service keeps running a different directory - which is what happened on 2026-09-29: the unit
#    ran a ten-day-old install, the deploy wrote a newer one elsewhere, and the node restarted 61,117 times
#    under a verifier that had no opinion about which of them was the node.
if [ "$HAD_SERVICE_LIB" = "0" ]; then
  record skip "the install is where the service runs it" "no scripts/lib/service-target.sh beside this script: nothing asked the machine where its node lives"
elif [ -n "${WA_SERVICE_DIR:-}" ] && ! wa_same_dir "$WA_SERVICE_DIR" "$INSTALL_DIR"; then
  record fail "the install is where the service runs it" \
    "the service runs the node from $WA_SERVICE_DIR (${WA_SERVICE_CLAIM:-no source named}), and this run read $INSTALL_DIR - they are different installs"
elif [ -n "${WA_SERVICE_DIR:-}" ]; then
  record ok "the install is where the service runs it" "$WA_SERVICE_DIR (${WA_SERVICE_CLAIM:-named by the machine})"
else
  record ok "the install is where the service runs it" "no service definition and no node on :$PORT that this can name; nothing on this machine contradicts $INSTALL_DIR"
fi

# 1. the install record
if [ -f "$INSTALL_DIR/installed.txt" ]; then
  RECORD_COMMIT="$(sed_field commit)"
  record ok "installed.txt present" "commit=${RECORD_COMMIT:-?} via=$(sed_field via)"
  # A record that names a different directory is a record about another install - the shape of a file copied
  # or written beside the node instead of in it, which is how `~/.wasm-agent/installed.txt` came to exist,
  # empty, while the node that looped was reading neither.
  RECORD_DIR="$(sed_field install_dir)"
  if [ -n "$RECORD_DIR" ]; then
    record "$(wa_same_dir "$RECORD_DIR" "$INSTALL_DIR" && echo ok || echo fail)" \
      "the record was written for this install" "installed.txt names install_dir=$RECORD_DIR, read from $INSTALL_DIR"
  fi
  # 1a. WHOSE record is it? `record_role=final` says its writer owned the install's record - deploy.sh, the
  #     only party that knows the commit the binary was built from. `record_role=interim` says upgrade.sh
  #     recorded bytes it cannot attribute and a deploy was expected to replace that record with its
  #     exact-commit one; an interim record that is still the LAST one is a deploy that did not finish its
  #     record step. That is a failure, not a skip: the install is then serving a build no record names, and
  #     on 2026-10-02 19:30 exactly that state existed - the verifier's only words for it were "installed
  #     unknown is not an ancestor of tree 2f02b4c", which names the symptom and hides the cause (a deploy
  #     that died after installing the node; scripts/deploy.sh's ship_file rule has the measurement).
  #     A record with no `record_role` is one written before this rule, and this says so rather than
  #     inventing a role for it.
  RECORD_ROLE="$(sed_field record_role)"
  case "$RECORD_ROLE" in
    final) record ok "the install record is its owner's final one" "record_role=final, via=$(sed_field via)" ;;
    interim) record fail "the install record is its owner's final one" \
      "the last record is an INTERIM one (record_role=interim, via=$(sed_field via)): a deploy was installing this node and did not reach its own record step, so installed.txt does not name the commit the node serves" ;;
    "") record skip "the install record is its owner's final one" \
      "installed.txt has no record_role - a record written before that field existed, so its role cannot be read" ;;
    *) record skip "the install record is its owner's final one" "unrecognized record_role=$RECORD_ROLE" ;;
  esac

  # 1b. AND THE RECORD IS NOT THE DEPLOY'S OUTCOME. `record_role=final` says the deploy reached its record
  #     step, not that it finished: the record is written as soon as its facts are true (before the pipeline,
  #     the wave scripts and the job definitions are shipped), so a deploy that dies in those steps leaves a
  #     `final` record behind. The deploy's own verdict is `<install>/deploy-result.json`, written by
  #     write_result on BOTH sides of the outcome - and nothing read it (finding F1 of the review of
  #     change/deploy-unbound). So a final record with a missing, stale or failing verdict read as a healthy
  #     install. This check names which of the three it found; it is scoped to a record the DEPLOY wrote, so
  #     a hand-run upgrade (which writes no verdict, and is not trying to) is not judged by it.
  if [ "$(sed_field via)" = "deploy.sh" ] && [ "$RECORD_ROLE" = "final" ]; then
    RECORD_AT="$(sed_field at)"
    RESULT_FILE="$INSTALL_DIR/deploy-result.json"
    if [ ! -f "$RESULT_FILE" ]; then
      record fail "the deploy's verdict matches the record" \
        "the record was written by a deploy (via=deploy.sh, record_role=final) and $RESULT_FILE does not exist: the deploy that wrote this record never wrote a verdict, so the record does not establish that it finished"
    else
      RESULT_OK="$(sed -n 's/.*"ok":\([a-z]*\).*/\1/p' "$RESULT_FILE" 2>/dev/null | head -1)"
      # THE THIRD VERDICT (25/11, Fable's B): a deploy that installed the node and could not finish writes
      # verdict=installed_with_problems with ok=false. Calling that "a deploy that did not succeed" is false - the
      # node serves the new build - and calling it ok is false too. It is named, with its problems, and not counted
      # as a clean check.
      RESULT_VERDICT="$(sed -n 's/.*"verdict":"\([a-z_]*\)".*/\1/p' "$RESULT_FILE" 2>/dev/null | head -1)"
      RESULT_PROBLEMS="$(sed -n 's/.*"problems":\([0-9]*\).*/\1/p' "$RESULT_FILE" 2>/dev/null | head -1)"
      RESULT_AT="$(sed -n 's/.*"at":"\([^"]*\)".*/\1/p' "$RESULT_FILE" 2>/dev/null | head -1)"
      RESULT_DETAIL="$(sed -n 's/.*"detail":"\([^"]*\)".*/\1/p' "$RESULT_FILE" 2>/dev/null | head -1)"
      if [ "$RESULT_VERDICT" = "installed_with_problems" ]; then
        record skip "the deploy's verdict matches the record" \
          "installed ${RESULT_AT:+at $RESULT_AT}, with $RESULT_PROBLEMS problem(s): $RESULT_DETAIL - the node serves the new build and each problem is recorded in installed.txt as post_swap_problem="
      elif [ "$RESULT_OK" != "true" ]; then
        record fail "the deploy's verdict matches the record" \
          "the deploy's last verdict is ok=$RESULT_OK (at=$RESULT_AT, \"$RESULT_DETAIL\"): the record names a deploy that did not succeed"
      elif [ -z "$RESULT_AT" ] || [ -z "$RECORD_AT" ]; then
        record fail "the deploy's verdict matches the record" "missing outcome or installed timestamp"
      elif [ "$RESULT_AT" \> "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ] || [ "$RECORD_AT" \> "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ]; then
        record fail "the deploy's verdict matches the record" "future outcome or installed timestamp"
      elif [ "$RESULT_AT" \< "$RECORD_AT" ]; then
        record fail "the deploy's verdict matches the record" \
          "the record was written at $RECORD_AT and the newest verdict at $RESULT_AT: the verdict is OLDER than the record, so it belongs to an earlier deploy and this one did not finish"
      else
        record ok "the deploy's verdict matches the record" \
          "verdict ok at $RESULT_AT, record at $RECORD_AT"
      fi
    fi
  else
    record skip "the deploy's verdict matches the record" \
      "the record is not a deploy's own final one (record_role=${RECORD_ROLE:-absent}, via=$(sed_field via)) - a hand-run upgrade writes no deploy verdict"
  fi
else
  record fail "installed.txt present" "no $INSTALL_DIR/installed.txt - nothing to verify against"
  RECORD_COMMIT=""
fi

# 1b. A record in the node's config directory is not a record of the node. `<install>/installed.txt` is
#     where the deploy writes it and where this verifier reads it; a second one under the config directory
#     is bookkeeping that cannot be compared with anything, which is the state the cloud node was found in.
STRAY_RECORD="$CONFIG/installed.txt"
if [ -f "$STRAY_RECORD" ] && ! wa_same_dir "$CONFIG" "$INSTALL_DIR"; then
  record fail "there is no second install record" \
    "$STRAY_RECORD exists but the node's install is $INSTALL_DIR - a record beside the config verifies nothing (it is $(wc -c < "$STRAY_RECORD" | tr -d ' ') byte(s))"
elif [ -f "$STRAY_RECORD" ]; then
  record ok "there is no second install record" "$STRAY_RECORD is the install directory itself"
fi

# 2. THE INSTALL AGAINST THE COMMIT IT NAMES (mission an-install-is-one-commit, Fable 02/12).
# The block that stood here compared the install with a WORKTREE (WA_DEPLOY_ROOT / runtime-worktree.txt), which
# asked the wrong question and could not answer at all on a node with no checkout: on avell 02/12 it reported
# "shipped scripts/deploy.sh == repo" red against every candidate tree, while what was actually true was that the
# install held the previous commit's script and installed.txt named a newer one. What an install must satisfy is
# its OWN record: <install>/shipped.txt lists every part of the commit installed.txt names, with the digest of the
# bytes that were installed (scripts/lib/shipped-manifest.sh). So this reads no tree and no git, and a treeless
# node answers the same question. "Behind main" is a SEPARATE row below and a note, never a failure here.
SHIPPED_LIB=""
for shipped_lib in "$INSTALL_DIR/scripts/lib/shipped-manifest.sh" "$(dirname "$0")/lib/shipped-manifest.sh"; do
  [ -f "$shipped_lib" ] && { . "$shipped_lib"; SHIPPED_LIB="$shipped_lib"; break; }
done
SHIPPED_COMMIT=""; SHIPPED_PARTS_FROM=""
if [ -z "$SHIPPED_LIB" ] || ! command -v wa_shipped_manifest_verify >/dev/null 2>&1; then
  record fail "the install is one commit" "scripts/lib/shipped-manifest.sh is not in this install, so the parts it holds cannot be compared with the commit it names"
else
  SHIPPED_COMMIT="$(wa_shipped_commit "$INSTALL_DIR")"
  SHIPPED_PARTS_FROM="$(wa_shipped_parts_from "$INSTALL_DIR")"
  SHIPPED_OUT="$(wa_shipped_manifest_verify "$INSTALL_DIR" "$CONFIG" 2>&1)"; SHIPPED_RC=$?
  SHIPPED_BAD="$(printf '%s\n' "$SHIPPED_OUT" | grep -v '^ok ' | grep -v '^$' || true)"
  part_row() { # <scope> <rel> <label>
    local line
    line="$(printf '%s\n' "$SHIPPED_BAD" | grep -F "$1 $2" | head -1)"
    if [ -z "$line" ]; then
      record ok "shipped $3 == the install record" "$SHIPPED_COMMIT"
    else
      record fail "shipped $3 == the install record" "$line"
    fi
  }
  for rel in scripts/deploy.sh scripts/upgrade.sh scripts/measure-sentinel-io.ps1 scripts/codemode-build.mjs scripts/check-embedded-runtime.lua; do
    part_row install "$rel" "$rel"
  done
  SKILL_BAD="$(printf '%s\n' "$SHIPPED_BAD" | grep -c ' config skills/' || true)"
  if [ "$SKILL_BAD" = "0" ]; then
    record ok "shipped skills == the install record" "every skill part matches what $SHIPPED_COMMIT lists"
  else
    record fail "shipped skills == the install record" "$SKILL_BAD skill part(s) are not the bytes this install shipped"
  fi
  if [ "$SHIPPED_RC" = "0" ]; then
    record ok "the install is one commit" "$SHIPPED_COMMIT - $(printf '%s' "$SHIPPED_OUT" | sed -n 's/^ok //p') parts, from ${SHIPPED_PARTS_FROM:-an unnamed source}"
  else
    record fail "the install is one commit" "$(printf '%s\n' "$SHIPPED_OUT" | grep -v '^ok ' | grep -v '^$' | head -6 | tr '\n' ';')"
  fi
  # THE RECORD AND THE MANIFEST ARE ONE CLAIM, so they must be the same claim: installed.txt names the commit, the
  # manifest names the commit of every part. (installed.txt may name it short, so either may be the prefix.)
  #
  # TWO TRUTHS, ONE SHAPE (GATE 1, Fable 03/12). A staged-tree node (scripts/lib/node-binaries.sh wa_node_kind) can run
  # a release binary built from an earlier commit with the same compiled inputs, while its scripts and Lua are the
  # tree's: `wa --version` says "node-896df3244557 · tree e449e58a". The manifest then names the parts' commit as
  # `commit` and the programs' as `programs_commit` (scripts/lib/shipped-manifest.sh), and the record names the same
  # two (commit= and binary_commit=). That shape is accepted when BOTH halves agree and the node really reads its own
  # tree; anything else is a real mismatch and fails, naming the half that disagrees. An embedded node runs the Lua
  # its binary carries, so a split there is accepted only where the install proved the two Lua trees equal
  # (cover_lua_verified=yes, scripts/upgrade.sh).
  one_commit() { case "$1" in "$2"*) return 0 ;; esac; case "$2" in "$1"*) return 0 ;; esac; return 1; }
  SHIPPED_PROGRAMS=""
  command -v wa_shipped_programs_commit >/dev/null 2>&1 && SHIPPED_PROGRAMS="$(wa_shipped_programs_commit "$INSTALL_DIR")"
  if [ -n "${RECORD_COMMIT:-}" ] && [ -n "$SHIPPED_COMMIT" ] && [ -z "$SHIPPED_PROGRAMS" ]; then
    record "$(one_commit "$SHIPPED_COMMIT" "$RECORD_COMMIT" && printf 'ok' || printf 'fail')" \
      "the parts and the record name one commit" "installed.txt ${RECORD_COMMIT:0:12}, the parts ${SHIPPED_COMMIT:0:12}"
  elif [ -n "${RECORD_COMMIT:-}" ] && [ -n "$SHIPPED_COMMIT" ]; then
    RECORD_BINARY="$(sed_field binary_commit)"
    [ -n "$RECORD_BINARY" ] && [ "$RECORD_BINARY" != unknown ] || RECORD_BINARY="$(sed_field binary_source_commit)"
    NODE_KIND=""
    if ! command -v wa_node_kind >/dev/null 2>&1; then
      for nb_lib in "$INSTALL_DIR/scripts/lib/node-binaries.sh" "$(dirname "$0")/lib/node-binaries.sh"; do
        [ -f "$nb_lib" ] && { . "$nb_lib" >/dev/null 2>&1; break; }
      done
    fi
    command -v wa_node_kind >/dev/null 2>&1 && NODE_KIND="$(wa_node_kind "$INSTALL_DIR")"
    RELEASE_SAID="$(sed_field binary_release)"
    TWO_TRUTHS="tree ${SHIPPED_COMMIT:0:12} (installed.txt commit=${RECORD_COMMIT:0:12}), programs ${SHIPPED_PROGRAMS:0:12} (installed.txt binary_commit=${RECORD_BINARY:-none}${RELEASE_SAID:+, $RELEASE_SAID})"
    if ! one_commit "$SHIPPED_COMMIT" "$RECORD_COMMIT"; then
      record fail "the parts and the record name one commit" "the tree half disagrees: installed.txt commit=${RECORD_COMMIT:0:12}, the parts ${SHIPPED_COMMIT:0:12} (programs ${SHIPPED_PROGRAMS:0:12})"
    elif [ -z "$RECORD_BINARY" ] || [ "$RECORD_BINARY" = unknown ] || ! one_commit "$SHIPPED_PROGRAMS" "$RECORD_BINARY"; then
      record fail "the parts and the record name one commit" "the programs half disagrees: the parts say programs ${SHIPPED_PROGRAMS:0:12}, installed.txt binary_commit=${RECORD_BINARY:-none}"
    elif [ "$NODE_KIND" = staged-tree ]; then
      record ok "the parts and the record name one commit" "$TWO_TRUTHS - a staged-tree node: binary and programs from ${SHIPPED_PROGRAMS:0:12}, scripts and Lua from ${SHIPPED_COMMIT:0:12}"
    elif [ "$NODE_KIND" = embedded ] && [ "$(sed_field cover_lua_verified)" = yes ]; then
      record ok "the parts and the record name one commit" "$TWO_TRUTHS - an embedded node whose release Lua was proven equal to the tree's (cover_lua_verified=yes)"
    else
      record fail "the parts and the record name one commit" "$TWO_TRUTHS, on a ${NODE_KIND:-node of unknown kind (scripts/lib/node-binaries.sh not found)} that runs the Lua its binary carries and never proved it equal to the tree's - the install is two commits"
    fi
  else
    record skip "the parts and the record name one commit" "no commit in installed.txt or in the parts manifest"
  fi
fi
true

# 2b. THE BUILD TREE, when this machine has one. These compare the install with the tree that built it, which needs a
# checkout; none of them decides whether the install is one commit (2 does), and a node with no checkout skips them
# by name. TREE is the tree this verifier runs from or the runtime worktree - never a candidate commit.
TREE="$(resolve_root)"
if [ -n "$TREE" ] && git -C "$TREE" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  HEAD_COMMIT="$(git -C "$TREE" rev-parse --short HEAD 2>/dev/null)"
  if [ -n "$RECORD_COMMIT" ]; then
    if [ "$RECORD_COMMIT" = "$HEAD_COMMIT" ]; then
      record ok "installed commit is the tree HEAD" "$HEAD_COMMIT"
    elif git -C "$TREE" merge-base --is-ancestor "$RECORD_COMMIT" HEAD 2>/dev/null; then
      record skip "installed commit is the tree HEAD"         "tree is ahead by $(git -C "$TREE" rev-list --count "$RECORD_COMMIT"..HEAD 2>/dev/null) - deploy pending"
    else
      record fail "installed commit is the tree HEAD"         "installed $RECORD_COMMIT is not an ancestor of tree $HEAD_COMMIT (the install is ahead - a downgrade)"
    fi
    # BEHIND MAIN IS A NOTE, NOT A FAILURE (Fable 02/12): an install one commit behind origin/main is an install
    # that is ONE COMMIT, which is what this verifier is about. Calling it a failure sent a reader hunting a drift
    # that did not exist - measured on avell 02/12, where the real fault was parts of two commits in one install.
    if git -C "$TREE" rev-parse -q --verify origin/main >/dev/null 2>&1; then
      BEHIND="$(git -C "$TREE" rev-list --count "$RECORD_COMMIT..origin/main" 2>/dev/null || true)"
      case "$BEHIND" in ''|0) record ok "behind origin/main" "the installed commit contains origin/main" ;; *)
        record skip "behind origin/main" "$BEHIND commits behind origin/main - a note, not a failure: the install is still one commit" ;; esac
    else
      record skip "behind origin/main" "this checkout has no origin/main to compare with"
    fi
  fi
  if [ -n "$(git -C "$TREE" status --porcelain 2>/dev/null)" ]; then
    record fail "the tree is clean" "uncommitted changes in $TREE - an install from here is not reproducible"
  else
    record ok "the tree is clean"
  fi
  INSTALLED_WA="$INSTALL_DIR/wa.exe"; [ -x "$INSTALLED_WA" ] || INSTALLED_WA="$INSTALL_DIR/wa"
  BUILT_WA="$TREE/rust/target/release/wa.exe"; [ -f "$BUILT_WA" ] || BUILT_WA="$TREE/rust/target/release/wa"
  if [ -f "$BUILT_WA" ]; then
    record "$([ "$(sha "$INSTALLED_WA")" = "$(sha "$BUILT_WA")" ] && echo ok || echo fail)"       "installed node == built node" "installed $(sha "$INSTALLED_WA" | head -c 12) built $(sha "$BUILT_WA" | head -c 12)"
    record "$([ "$(sha "$INSTALLED_WA")" = "$(sed_field sha256)" ] && echo ok || echo fail)"       "installed node == installed.txt sha256"
  else
    record skip "installed node == built node" "no built node at $BUILT_WA"
  fi
  BUILT_SENT="$TREE/rust/wa-sentinel/target/release/wa-sentinel.exe"
  [ -f "$BUILT_SENT" ] || BUILT_SENT="$TREE/rust/wa-sentinel/target/release/wa-sentinel"
  INSTALLED_SENT="$INSTALL_DIR/wa-sentinel.exe"; [ -x "$INSTALLED_SENT" ] || INSTALLED_SENT="$INSTALL_DIR/wa-sentinel"
  if [ -f "$BUILT_SENT" ]; then
    record "$([ "$(sha "$INSTALLED_SENT")" = "$(sha "$BUILT_SENT")" ] && echo ok || echo fail)"       "installed sentinel == built sentinel" "installed $(sha "$INSTALLED_SENT" | head -c 12) built $(sha "$BUILT_SENT" | head -c 12)"
    record "$([ "$(sha "$INSTALLED_SENT")" = "$(sed_field sentinel_sha256)" ] && echo ok || echo fail)"       "installed sentinel == installed.txt sentinel_sha256"
  else
    record skip "installed sentinel == built sentinel" "no built sentinel at $BUILT_SENT"
  fi
else
  record skip "the build tree" "no worktree resolvable (WA_DEPLOY_ROOT / runtime-worktree.txt): the tree comparisons cannot be asked, and whether the install is one commit was answered above without one"
fi

# The current writer and runtime reader share wa_config_dir. Legacy <home>/skills
# may be unrelated user content; actual shipped skills above must match the tree.
WRITER_CONFIG="$(wa_config_dir)"
record "$(wa_same_dir "$WRITER_CONFIG" "$CONFIG" && echo ok || echo fail)" \
  "the skills a deploy writes are the skills the node reads" \
  "upgrade and runtime use $WRITER_CONFIG/skills"

# 3. the node answers, and the pid answering is the pid the install recorded
HEALTH="$(curl -s -m 6 "http://127.0.0.1:$PORT/health" 2>/dev/null || true)"
record "$([ -n "$HEALTH" ] && echo ok || echo fail)" "the node answers /health on $PORT"
# 3b. THE NODE'S OWN SELF-WAKE LOOP (r8c item G). MEASURED 24/11: this node delivered ZERO self-wakes for
# 2.5 hours (15:15Z-17:55Z) and nothing said so - /health answered, and the loopback canary stayed green the
# whole time because it runs a CHILD node with a fresh ledger. An install is judged on the node's OWN state
# here, one FAIL line per red, by name: the tick raised, the publisher stopped, a due row nobody can dispatch
# is older than 120 s with no turn running, or the node cannot say what its wake state is (UNKNOWN IS NOT YES).
#
# WAIT, THEN JUDGE (Fable 24/11): this check runs at the moment the node has JUST started, when rows that came
# due during the install are minutes old and the first tick has not published yet - so the verdict WAITING (no
# tick yet) is not a red. The reader polls /health up to WA_WAKES_WAIT_SECONDS (default 30 s, sized against the
# placement tick's own 2 s interval in rust/wa-capabilities/src/serve.rs: fifteen ticks, because a first tick on a
# loaded node with a large ledger can take much longer than a scratch node's) and only what it finds after that
# bound is judged; a node that never publishes is a FAILURE, not a pass.
if [ "$HAVE_WAKE_RULE" = "0" ]; then
  record fail "the self-wake loop" "scripts/lib/health-wakes.sh is missing from this tree"
elif [ -z "$HEALTH" ]; then
  record skip "the self-wake loop" "the node did not answer /health"
else
  WAKE_LINES="$(wa_health_wakes_wait "$PORT" "${WA_WAKES_WAIT_SECONDS:-30}")"; WAKE_RC=$?
  case "$WAKE_RC" in
    0) record ok "the self-wake loop" "$WAKE_LINES" ;;
    1) while IFS= read -r wake_line; do [ -n "$wake_line" ] && record fail "the self-wake loop" "$wake_line"; done <<< "$WAKE_LINES" ;;
    *) record fail "the self-wake loop" "$WAKE_LINES" ;;
  esac
fi
# WHO LISTENS ON THE PORT IS ASKED OF WHATEVER THIS MACHINE HAS, NOT OF `ss` ALONE (lesson les-f74ed81fd1cd).
# `ss` is an optional utility - a slim image ships no iproute2, a container no netstat, a PATH may carry
# neither - and this line used to read its absence as "nothing is listening", so a healthy install came back
# FAILED because a program nobody promised was not installed. The question goes through the shared probe
# instead (ss, then netstat, then the kernel's own /proc/net/tcp: the same expression deploy.sh reads), and
# the probe also says whether this machine could be asked at all. A machine with none of the three is
# "not checked", never a failure: an install is not judged on tools it does not require.
LISTENER=""; LISTEN_VIA=""
if command -v wa_port_pid >/dev/null 2>&1 && command -v wa_port_probe >/dev/null 2>&1; then
  LISTEN_VIA="$(wa_port_probe)"
  [ -n "$LISTEN_VIA" ] && LISTENER="$(wa_port_pid "$PORT")"
elif command -v powershell.exe >/dev/null 2>&1; then
  # An install older than scripts/lib/service-target.sh keeps the probes this file shipped with.
  LISTENER="$(powershell.exe -NoProfile -Command "Get-NetTCPConnection -State Listen -LocalPort $PORT -ErrorAction SilentlyContinue | Select-Object -First 1 | ForEach-Object { \$_.OwningProcess }" 2>/dev/null | tr -d '\r')"
  LISTEN_VIA="powershell.exe"
elif command -v ss >/dev/null 2>&1; then
  LISTENER="$(ss -ltnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" { if (match($0,/pid=[0-9]+/)) print substr($0,RSTART+4,RLENGTH-4) }' | head -1)"
  LISTEN_VIA="ss"
fi
# 3c. WHICH PID IS THE NODE (02/12): one answer, shared with deploy.sh and upgrade.sh through
#     scripts/lib/service-target.sh. Under a unit it is systemd's MainPID and serve.pid is NOT read - a copy
#     beside a unit goes stale the moment systemd restarts the node on its own (measured on avell 02/12: the
#     file named 2335382, the unit's MainPID was 1133); without a unit the file must name the process on the
#     port, and a disagreement is said by name, not trusted. OK means the machine's own answer names the pid
#     on the port; a file that names anything else is a stale RECORD, and the red says so with both pids.
WA_NODE_PID=""; WA_NODE_PID_SOURCE=none; WA_NODE_PID_CLAIM=""
if command -v wa_read_node_pid >/dev/null 2>&1; then
  wa_read_node_pid
else
  WA_NODE_PID="$(tr -d '[:space:]' < "$INSTALL_DIR/serve.pid" 2>/dev/null)"
  WA_NODE_PID_SOURCE="$( [ -n "$WA_NODE_PID" ] && echo file || echo none )"
  WA_NODE_PID_CLAIM="serve.pid $INSTALL_DIR/serve.pid names ${WA_NODE_PID:-nothing}; no service-target helper beside this script, so nothing asked the machine which pid is the node"
fi
if [ -z "$LISTEN_VIA" ]; then
  record skip "the pid on :$PORT is the node" \
    "not checked: ss, netstat and /proc/net/tcp are all absent, so this machine cannot name the process on :$PORT ($WA_NODE_PID_CLAIM)"
elif [ -n "$WA_NODE_PID" ] && [ "$WA_NODE_PID" = "$LISTENER" ] && [ "$WA_NODE_PID_SOURCE" != port ]; then
  record ok "the pid on :$PORT is the node" "$WA_NODE_PID_CLAIM (asked via $LISTEN_VIA)"
else
  record fail "the pid on :$PORT is the node" \
    "$WA_NODE_PID_CLAIM; listener ${LISTENER:-none} (asked via $LISTEN_VIA)"
fi

# 4. the supervisor
SENTINEL="$INSTALL_DIR/wa-sentinel.exe"; [ -x "$SENTINEL" ] || SENTINEL="$INSTALL_DIR/wa-sentinel"
if [ -x "$SENTINEL" ]; then
  STATUS="$("$SENTINEL" status 2>&1)"
  record "$(grep -q 'watching (pid' <<<"$STATUS" && echo ok || echo fail)" \
    "the sentinel is watching" "$(grep 'sentinel:' <<<"$STATUS" | head -1 | sed 's/^ *//')"
  record "$(grep -q 'requests:' <<<"$STATUS" && echo ok || echo fail)" \
    "the request box is readable" "$(grep 'requests:' <<<"$STATUS" | head -1 | sed 's/^ *//')"
else
  record fail "the sentinel is watching" "no wa-sentinel in $INSTALL_DIR"
fi

# 5. verdict
if [ "$JSON" = "1" ]; then
  printf '{"suite":"verify-install","checks":%d,"failed":%d,"skipped":%d,"ok":%s,"results":[' \
    "$checks" "$failed" "$skipped" "$([ "$failed" -eq 0 ] && echo true || echo false)"
  first=1
  for r in "${results[@]}"; do
    [ "$first" = "1" ] || printf ','
    first=0
    status="${r%%$'\t'*}"; remainder="${r#*$'\t'}"
    name="${remainder%%$'\t'*}"; detail="${remainder#*$'\t'}"
    json_escape "$status"; status="$JSON_ESCAPED"
    json_escape "$name"; name="$JSON_ESCAPED"
    json_escape "$detail"; detail="$JSON_ESCAPED"
    printf '{"status":"%s","name":"%s","detail":"%s"}' "$status" "$name" "$detail"
  done
  printf ']}\n'
else
  if [ "$failed" -eq 0 ]; then
    printf 'verify-install ok (%d checks, %d skipped)\n' "$checks" "$skipped"
  else
    printf 'verify-install FAILED (%d of %d, %d skipped)\n' "$failed" "$checks" "$skipped"
  fi
fi
[ "$failed" -eq 0 ] || exit 1
