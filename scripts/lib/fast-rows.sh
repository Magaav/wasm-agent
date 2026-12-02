#!/usr/bin/env bash
# Which Lua rows a NARROWED fast-path run executes, and which rows it may never drop.
#
# WHY. `wa land` plans a round from the paths that changed: a round that touches two Lua modules does not
# need all ~140 Lua rows, and a round that touches a document needs almost none of them. The narrowing is a
# request the planner makes, so it must not be able to weaken the run by accident - three rules, all
# enforced here rather than trusted from the caller:
#
#   * the ALWAYS-ON core rows run whatever the request says (`wa_fast_core_rows`): the row-environment probe,
#     which is the one row that can say whether the variables the runner sets arrive inside the node, and
#     the TEN parts of the landing machine's own row (`scripts/test-land-*.lua`). A narrowed run that dropped
#     the probe - or one land part - could go green saying less than a full run, which is the failure the
#     fast path's own header exists to prevent;
#   * a requested row that is not a candidate (excluded by scripts/fast-path.exclude, misspelled, or gone) is
#     a REFUSAL by name, never a silent omission: a plan that asks for a row the runner cannot run has to be
#     fixed, not quietly obeyed;
#   * the contract checks inside `scripts/fast.sh` (`prompt-docs`, `instructions`, `landing-queue`,
#     `landing-baseline`, `fast-binary`, `fast-environment`, `fast-result`, `install-front-door`, the
#     component-provisioning assertions) are not narrowable at all - they are lines in the runner, so a
#     narrowed run still executes every one of them.
#
# Sourced by scripts/fast.sh; exercised by scripts/test-fast-rows.sh (no node, no cargo, seconds).
# THE NEVER-DROPPED ROWS. Two kinds, and a third entry is only added with the evidence for it:
#
#   * the row-environment probe and the land rows (`test-land-*.lua`: the ten parts of the landing machine's
#     own row, and the quick row's five by subject since 23/11): the run's own correctness and the landing
#     machine's own row. A narrowed run that lost any of them would go green saying less than a full one;
#   * WHOLE-TREE ROWS: a row whose verdict depends on files it does not name, because the set it judges is
#     enumerated from the repository - "every reachable module's refusal codes", "every tool's declared
#     schema". Path-based narrowing cannot map such a row to a change made somewhere else in its set, so a
#     round that adds one member never selects it, and main goes red in a row that round did not run: 21/11,
#     change/wa-fonts added lua/core/agent_control.lua and its refusal codes, its gate ran "121 of 294 Lua
#     rows", scripts/test-refusal-contract.lua was not one of them, and main was red from bfad4f8f - the
#     next innocent mission whose rows included that row paid for it twice (855 s) and then sat stopped.
#
# HOW THESE WERE FOUND, so the list can be extended the same way (21/11): the Lua rows were scanned for the
# two shapes that enumerate the tree rather than a named file - (1) a shell/directory listing of the repo
# (`ls lua`, `find lua`, `rg --files`, `git ls-files` without a pathspec, a `%w+/*` glob over lua/), which
# found scripts/test-refusal-contract.lua reading the generated lua/core/refusal_codes.lua; and (2) a check
# quantified over a NAMESPACE whose members other rounds add ("every tool", "each tool", "the whole
# catalogue"), which found scripts/test-tool-schema-fidelity.lua and scripts/test-codemode-parity.lua.
#   * scripts/test-wit-deps.lua is the third kind, added 22/11: it judges every WIT package this tree
#     vendors, and the set it judges is the manifest in scripts/gen-wit-deps.lua, not a path a planner
#     can map a change to - a round that adds a copy under some component's `wit/deps/` never selects
#     it, and that copy then compiles against a contract nobody compared.
#     The two connector rows are here for the same reason and arrived with it: test-email-connector.lua
#     and test-whatsapp-send.lua already compare wa-email's and wa-whatsapp's snapshots with the published
#     contract, byte for byte, and those snapshots are now a generator's output - a round that edits the
#     canonical WIT never selects them, and the merge's regenerate would change what they judge.
#   * scripts/test-host-capability-names.lua is the fourth kind and arrived 24/11 with the check itself: its
#     verdict is over EVERY file under lua/ - it refuses a `host.<name>` the registry does not have, as r4b's
#     `host.delete_file` was nil on every live tick - so a round that WRITES a lua/ file is the round that can
#     make it red, and path-based narrowing maps an edit to the file it touched, not to this row. That is the
#     21/11 shape exactly: a round adds a module, its narrowed run never selects the row, and main goes red in
#     a row that round did not run. scripts/test-fast-rows.sh names it, as it names the other three.
# scripts/test-bash-field-parity.lua is here by that same rule (mission adoption-carries-every-field,
# 23/11): it compares a LOCAL, a PEER and an ADOPTED (budget_ms) bash call field by field, and it fails when
# a field bash declares has no case or is not declared by `operation` - so a round that adds a field to bash
# has to run it, or the field lands carried by the schema and meaningless on the adoption path.
# scripts/test-fast-rows.sh proves the pairing in the other direction too: any row that reads a path
# scripts/generators.txt declares as generated MUST be in this list, or the row fails and names it.
wa_fast_core_rows() {
  # THE LAND ROW IS TEN rows since 22/11 (mission main-green-2, item 2): it was 655 checks and 55 s in ONE
  # row, which the fast path may never drop, so every narrowed run paid it - and on a busy machine it grew
  # past the 120 s watchdog ("no verdict within 120s", land261 and main-health, 8 rows in parallel). The
  # cases were already independent fixtures, so they are ten rows by subject now (the harness they share is
  # scripts/lib/land-row.lua), each under 11 s alone. EVERY part is listed: dropping one would go green
  # saying less than a full run, which is the failure this list exists to prevent - and the same rule put
  # scripts/test-land-quick.lua here on 22/11: the landing (`wa land <branch>`, FACTORY.md rule 10) is what
  # every round now ends with, so a narrowed run that dropped its row would never see a landing break.
  # AND THAT SAME ROW IS FIVE PARTS BY SUBJECT SINCE 23/11 (mission land-quick-row-not-hung), for exactly the
  # reason above and with the measurement this time: one row of 178 checks and ~3,200 `host.exec` calls took
  # 112 s alone at load 12.8 and 145 s when eight copies ran at once - over the 120 s deadline, so the runner
  # reported a row that had NOT deadlocked as HUNG, in four main-health runs on four different trees. The
  # harness they share is scripts/lib/land-quick.lua; the five counts add up to the one row's 178, and every
  # part is listed here for the reason every land part is.
  # scripts/test-event-ledger.lua is here for the same reason: it is the feed every other row and every
  # outside agent reads (docs/EVENTS.md).
  # scripts/test-land-health-program.lua too: it is the one row that proves the health step can START its
  # measurement after an install replaced this process's binary (22/11: every landing that installed stopped
  # at `health` with program_not_found), and it can only prove it by running that binary as its own process.
  # scripts/test-land-fresh.lua is here because a release now ends by INSTALLING its own published bundle: the
  # row drives the real `fresh` step against a prover stand-in, so it is fast, offline and names every refusal -
  # and the step it covers is the one a release must not skip (a landing runs no release steps, so this is the
  # only place the step is exercised except a real cut).
  # scripts/test-release-channel-e2e.lua is here because it dofiles the land harness (scripts/lib/land-row.lua)
  # AND because it is the only row that runs the real `linux` step of a release end to end -
  # scripts/release-linux.sh, the build receipt, the signature, the index commit - which is the row release F
  # needed and none of the land parts runs (scripts/test-fast-rows.sh judges this list against the tree for
  # exactly this reason). Its stand-ins live in the row, so it is ~15 s and needs nothing set up for it.
  printf '%s\n' scripts/test-fast-row-environment.lua \
    scripts/test-land-plan.lua scripts/test-land-resume.lua scripts/test-land-sign.lua \
    scripts/test-land-review.lua scripts/test-land-rows.lua scripts/test-land-resume-19-11.lua \
    scripts/test-land-marks.lua scripts/test-land-release.lua scripts/test-land-gate-rows.lua \
    scripts/test-land-until.lua scripts/test-land-quick.lua scripts/test-land-quick-tests.lua \
    scripts/test-land-quick-components.lua scripts/test-land-quick-main.lua \
    scripts/test-land-quick-install.lua scripts/test-land-health-program.lua \
    scripts/test-land-linux.lua \
    scripts/test-land-fresh.lua \
    scripts/test-release-channel-e2e.lua \
    scripts/test-event-ledger.lua scripts/test-product-version.lua \
    scripts/test-refusal-contract.lua scripts/test-tool-schema-fidelity.lua scripts/test-codemode-parity.lua \
    scripts/test-tool-args-parity.lua \
    scripts/test-bash-field-parity.lua \
    scripts/test-edit-aliases.lua \
    scripts/test-wit-deps.lua \
    scripts/test-email-connector.lua scripts/test-whatsapp-send.lua \
    scripts/test-host-capability-names.lua
}

# The rows this tree's fast path would run, one repo-relative path per line, cwd = the tree root: every
# scripts/test-*.lua except the ones scripts/fast-path.exclude declares not run. This is the ONE row
# inventory - scripts/fast.sh builds its lua.list with it, and wa land's planner (lua/core/land.lua,
# M.row_inventory) draws every row it requests from it. A planner that keeps its own idea of "runnable" asks
# for a row this runner refuses, which is a whole round gated on zero tests (fast_narrow:unknown_row,
# measured land-20261118T172243Z-666a59cf and land-20261118T173351Z-2a481142).
wa_fast_row_candidates() {
  local excluded f
  excluded=$(sed -n 's/^\(scripts\/test-[^ #]*\.lua\).*/\1/p' scripts/fast-path.exclude 2>/dev/null)
  for f in scripts/test-*.lua; do
    [ -f "$f" ] || continue
    # A HERE-STRING, NOT A PIPE (measured 19/11: under `set -o pipefail` this read is a race - `grep -q`
    # exits at the first match, the printf on the other end of the pipe dies of SIGPIPE, and the PIPELINE
    # then reports failure, so an excluded row was printed as a CANDIDATE. It fired in 4 of 12 concurrent
    # runs and read as a corrupt inventory; the inventory was correct all along. `<<<` gives grep the same
    # words with no second process to signal.
    grep -qxF "$f" <<< "$excluded" || printf '%s\n' "$f"
  done
}

# The complement of wa_fast_row_candidates as 'row<TAB>why': every row scripts/fast-path.exclude keeps out of
# the run, with the comment that says why (the same sed pattern, so the two lists cannot disagree). wa land
# prints these in its plan as "not a gate row: <reason>" instead of requesting them.
wa_fast_row_skips() {
  local row line
  while IFS= read -r line; do
    row="${line%%	*}"
    [ -f "$row" ] || continue
    printf '%s\n' "$line"
  done < <(sed -n 's/^\(scripts\/test-[^ #]*\.lua\)[[:space:]]*\(#\)\{0,1\}[[:space:]]*\(.*\)$/\1	\3/p' scripts/fast-path.exclude 2>/dev/null)
}

# <candidate-list-file> <request-file> -> the rows to run, one per line, core first, on stdout.
# 2 with `fast_narrow:<what>` on stderr when the request asks for a row this run cannot execute.
wa_fast_row_filter() {
  local candidates="${1:-}" request="${2:-}" row want
  [ -f "$candidates" ] || { printf 'fast_narrow:candidates_unreadable: %s\n' "$candidates" >&2; return 2; }
  [ -f "$request" ] || { printf 'fast_narrow:request_unreadable: %s\n' "$request" >&2; return 2; }
  if [ "$(grep -c . "$request" 2>/dev/null || true)" = 0 ]; then
    printf 'fast_narrow:empty_request: %s names no row, which would run nothing at all\n' "$request" >&2; return 2
  fi
  local selected=" "
  # The core rows first, and only when this tree actually has them (a fork of this runner may not) - except for a run
  # that CONFIRMS a row alone (WA_FAST_ALONE=1, factory-health's row_at): it asks one question about one row, and the
  # 32 core rows made each confirmation 5-10 min at the background lane's priority (30/11: 27.5 of a 47 min verdict).
  [ "${WA_FAST_ALONE:-0}" = 1 ] || while IFS= read -r row; do
    [ -n "$row" ] || continue
    grep -qxF "$row" "$candidates" || continue
    case "$selected" in *" $row "*) continue ;; esac
    selected="$selected$row "; printf '%s\n' "$row"
  done < <(wa_fast_core_rows)
  while IFS= read -r want; do
    want="$(printf '%s' "$want" | tr -d '[:space:]')"
    [ -n "$want" ] || continue
    # "none": an EXPLICIT request for no Lua row beyond the core ones - a run that confirms one CHECK alone (health's
    # row_at, ship-check's confirmation). Measured 30/11: those callers wrote an empty request, this function refused
    # it (empty_request, nothing ran), and the missing result was read as RED - health called esc-stops-pty "main's
    # own" from three runs that never ran it.
    [ "$want" = none ] && continue
    grep -qxF "$want" "$candidates" || {
      printf 'fast_narrow:unknown_row: %s is not a row this run can execute (not a scripts/test-*.lua, or listed in scripts/fast-path.exclude)\n' "$want" >&2
      return 2
    }
    case "$selected" in *" $want "*) continue ;; esac
    selected="$selected$want "; printf '%s\n' "$want"
  done < "$request"
  return 0
}

# -----------------------------------------------------------------------------------------------------------
# THE MAP: a changed file or directory -> the rows that EXERCISE or RENDER it.
#
# WHY THE NAMING RULE IS NOT ENOUGH. The landing planner has always narrowed by NAME: a changed path pulls in
# the rows whose text names it (lua/core/agent.lua -> every row that greps that path). That is a real
# dependency, but it is the DECLARED one, and the rows that draw what a change changed often do not name it: a
# row that renders a transcript does so through a shared double (scripts/replay-events.lua dofiles
# lua/core/cli_view.lua, one hop away), a row that exercises the landing machine goes through
# scripts/lib/land-row.lua to lua/core/land.lua, and the pty rows drive the built binary and name no source
# file at all.
#
# MEASURED (23/11 ~20:20Z; the bisect is _orch/bisect-reds.out). change/chat-view-round-2 changed
# lua/core/cli_view.lua and rust/wa-term/src/transcript.rs; the rows that NAMED the changed paths ran, and
# scripts/test-cli-flow.lua, scripts/test-raw-view-stream.lua and scripts/test-run-live.lua were not among
# them, so main was red from b79da519 for hours. The same shape put scripts/test-land-until.lua behind
# change/features-never-break-silently (dc2a60ce, lua/core/land.lua) and scripts/test-turn-signal.lua behind
# change/tool-args-honest (793d910f, lua/core/tools.lua).
#
# A RULE IS `<patterns>|<link>|<rows>|<why>`. patterns is a space separated list of shell globs matched with
# `case` (`*` crosses `/`, so `rust/wa-term/*` is that crate's tree), and a token that starts with `!` is a
# path the rule does NOT cover (the broad rule's exception, so a new file under the broad pattern is still
# covered); rows is a space separated list of ROW paths, or the single word `*` for "the whole suite is
# required, and this rule says why"; link is empty, `via:<file>` (the rows reach <file> one hop away AND <file> touches the area - a
# caller chain), or `mirror:<file>` (the rows reach <file>, and <file> is the same rules in another language:
# that the two are the same rules is a human judgement, the reachability is not). A rule may name a row the
# naming rule already finds - the two lists UNION - and the map is the place that says WHY the row is
# required.
#
# THE TABLE IS DERIVED, AND IT STAYS DERIVED: scripts/test-required-rows.sh re-computes it from the tree (every
# row must reach its area by name, one hop, or through the rule's link; every row must be one this fast path
# runs; every pattern must still match a tracked file), so a stale or invented rule fails a row instead of
# quietly narrowing less.
wa_fast_row_map() {
  cat <<'MAP'
lua/core/cli_view.lua||scripts/test-cli-flow.lua scripts/test-raw-view-stream.lua scripts/test-run-live.lua scripts/test-cli-view.lua scripts/test-twin-render.lua scripts/test-markdown.lua scripts/test-tool-progress.lua scripts/test-script-writes-show-diff.lua|The transcript the CLI prints: every row that draws one. cli-flow reaches it ONE HOP (it renders with scripts/replay-events.lua, which dofiles lua/core/cli_view.lua); the rest name it.
lua/core/codemode_block.lua||scripts/test-raw-view-stream.lua scripts/test-codemode-blocks.lua scripts/test-cli-view.lua scripts/test-cli-resize.lua|The block a streamed script is drawn in (all four name it).
lua/core/run_stream.lua||scripts/test-run-live.lua|The decoder scripts/test-run-live.lua asserts on (it names it).
scripts/replay-events.lua||scripts/test-cli-flow.lua scripts/test-raw-view-stream.lua scripts/test-run-live.lua|The transcript double the three render with (all three name it).
rust/wa-term/*|mirror:lua/core/cli_view.lua|scripts/test-cli-flow.lua scripts/test-raw-view-stream.lua scripts/test-run-live.lua scripts/test-cli-view.lua scripts/test-twin-render.lua scripts/test-markdown.lua scripts/test-codemode-blocks.lua scripts/test-cli-resize.lua scripts/test-keybindings.lua scripts/test-opening.lua scripts/test-hotreload.lua scripts/test-cli-wake-row.lua|The shipped transcript/terminal rules. lua/core/cli_view.lua is the same rules in Lua, and the three transcript rows reach it (cli-flow one hop through scripts/replay-events.lua); the rest name rust/wa-term itself.
lua/core/tools.lua||scripts/test-turn-signal.lua scripts/test-remote-pending.lua scripts/test-codemode-pending.lua scripts/test-tool-args-parity.lua scripts/test-tool-arguments.lua scripts/test-file-tool-node.lua scripts/test-node-dispatch-wiring.lua scripts/test-tool-schema-fidelity.lua|The dispatch itself: these judge a tool call's arguments, its receipt or its refusal. The naming rule pulls the ~140 rows that merely load it.
lua/core/tool_*.lua||scripts/test-tool-args-parity.lua scripts/test-tool-arguments.lua scripts/test-file-tool-node.lua scripts/test-turn-signal.lua scripts/test-remote-pending.lua scripts/test-tool-schema-fidelity.lua scripts/test-tool-call-projection.lua|The argument/result shape a tool call carries (each row names one of them).
lua/core/server.lua||scripts/test-turn-signal.lua scripts/test-remote-pending.lua scripts/test-node-dispatch-wiring.lua scripts/test-tool-args-parity.lua scripts/test-served-binding-control.lua|The server dispatch a tool call lands in.
lua/core/federation.lua||scripts/test-federation.lua scripts/test-mcp-share.lua scripts/test-mcp-command.lua scripts/test-remote-field-support.lua scripts/test-whatsapp-one-surface.lua scripts/test-node-dispatch-wiring.lua|The federation's view of a tool call and of a peer.
lua/core/feature_*.lua lua/core/features*.lua lua/core/canaries/* config/features/*|via:lua/core/land.lua|scripts/test-feature-canary.lua scripts/test-feature-health.lua scripts/test-feature-notice.lua scripts/test-land-canary-step.lua scripts/test-land-until.lua scripts/test-features-defaults.lua scripts/test-features-gate.lua|The features registry and its readers. scripts/test-land-until.lua exercises the landing's canary one hop away (scripts/lib/land-row.lua -> lua/core/land.lua, which dofiles lua/core/feature_canary.lua).
lua/core/land.lua scripts/lib/land-*.lua scripts/lib/land*.mjs||scripts/test-land-plan.lua scripts/test-land-resume.lua scripts/test-land-sign.lua scripts/test-land-review.lua scripts/test-land-rows.lua scripts/test-land-resume-19-11.lua scripts/test-land-marks.lua scripts/test-land-release.lua scripts/test-land-gate-rows.lua scripts/test-land-gate-log.lua scripts/test-land-until.lua scripts/test-land-quick.lua scripts/test-land-quick-tests.lua scripts/test-land-quick-components.lua scripts/test-land-quick-main.lua scripts/test-land-quick-install.lua scripts/test-land-health-program.lua scripts/test-land-linux.lua scripts/test-land-canary-step.lua scripts/test-release-channel-e2e.lua scripts/test-event-ledger.lua scripts/test-no-silent-stops.lua scripts/test-graph-crash-recovery.lua scripts/test-hotreload.lua scripts/test-speed-board.lua|The landing machine: its steps, its ready box, its journal, and the rows that run a landing end to end.
rust/* !rust/wa-term/* !rust/wa-sentinel/*||*|A Rust crate with no derived row list: every row this fast path starts IS the shipped binary (`WA_SCRIPT=<row> wa`), and the pty rows drive it, so no list of rows can be proved to cover a change here - the whole suite runs. rust/wa-term/* has its own derived list above, and it is the one crate whose drawing rules the transcript rows judge directly. rust/wa-sentinel/* is NOT the node binary (a separate program no Lua row runs; ship-select.mjs NOT_THE_NODE agrees): its rows are the ones that name its files (test-seamless reads src/main.rs) and its checks are the deploy area's (Fable 01/12: every sentinel ship ran all 633 checks).
scripts/release* scripts/lib/release*||scripts/test-release-channel-e2e.lua scripts/test-release-sign.lua scripts/test-land-release.lua scripts/test-update-release-updater.lua|The release path a landing's linux step and a cut run.
scripts/fast.sh scripts/lib/fast-rows.sh scripts/lib/fast-row-exec.sh scripts/fast-path.exclude|mirror:scripts/lib/fast-rows.sh|scripts/test-fast-row-environment.lua scripts/test-land-rows.lua scripts/test-land-gate-rows.lua scripts/test-release-sign.lua|The runner and its row inventory: the rows that read those files.
MAP
}

# <path> -> the map's rules that match it, one "<rows>|<why>" per line, cwd = the tree root.
wa_fast_row_map_rules() {
  local path="${1:-}" rowmap patterns link rows why pat hit veto
  rowmap=$(wa_fast_row_map)
  while IFS='|' read -r patterns link rows why; do
    [ -n "$patterns" ] || continue
    hit=0; veto=0
    # `read -ra`, NOT `for pat in $patterns`: an unquoted expansion GLOBS, so `rust/*` would arrive as the
    # crate directories that exist today and match no file inside them (measured: the rule matched nothing,
    # and rust/wa-capabilities/src/host.rs narrowed to the one row that only names it).
    read -ra pats <<< "$patterns"
    for pat in "${pats[@]}"; do
      case "$pat" in
        # A NEGATED TOKEN IS THE ALLOW-LIST'S EXCEPTION (`rust/* !rust/wa-term/*`): the rule covers the crate
        # tree except the one crate that has its own derived rule. An exception on the broad rule, not 47
        # directory names, so a NEW crate is covered by the broad rule the day it appears.
        '!'*) case "$path" in ${pat#!}) veto=1 ;; esac ;;
        *) case "$path" in $pat) hit=1 ;; esac ;;
      esac
    done
    if [ "$hit" = 1 ] && [ "$veto" = 0 ]; then printf '%s|%s\n' "$rows" "$why"; fi
  done <<< "$rowmap"
}

# <file> -> 0 when scripts/fast.sh runs it as one of its CHECKS. A check line is not narrowable: a narrowed run
# executes every one of them, so a test the runner runs that way exercises a change whether the request names it
# or not. Read from the runner itself rather than from a list here, so the two cannot disagree.
wa_fast_runs_as_check() {
  [ -n "${1:-}" ] && [ -f scripts/fast.sh ] || return 1
  awk -v f="$1" '{ for (i = 1; i <= NF; i++) if ($i == f) found = 1 } END { exit(found ? 0 : 1) }' scripts/fast.sh
}

# <path> -> 0 when it is a document: no Lua row reads a document, and what a document needs are CHECKS
# (docs/HOST.md -> prompt-docs, an instructions file -> instructions), never rows. Kept as its own function so
# the default is one stated rule rather than a hole in the map.
wa_fast_is_document() {
  case "${1:-}" in
    *.md|*.txt|*.rst|*.adoc) return 0 ;;
    docs/*) return 0 ;;
    # A MEASUREMENT (measure/): run by hand to produce a number for a report, never by a row - a row that reads
    # one still claims it through the naming rule, which runs before this (30/11: batch-d's
    # measure/files-move-between-nodes.lua made a 17-path ship run all 617 checks).
    measure/*) return 0 ;;
    *) return 1 ;;
  esac
}

# <path>... -> THE REQUIRED ROWS of a narrowed run, one tagged line per fact, on stdout (cwd = the tree root):
#
#   row<TAB><row><TAB><why>    a row this change requires (the map's rule, the naming rule, or the changed row
#                              itself)
#   full<TAB><path><TAB><why>  nothing accounts for <path>: the whole suite is required
#   none<TAB><path><TAB><why>  nothing needs to run for <path>, and the reason (a document)
#   skip<TAB><row><TAB><why>   a row an area requires that this fast path cannot run (scripts/fast-path.exclude)
#
# EXIT 3 WHEN ANY `full` LINE WAS PRINTED, 0 OTHERWISE, 2 on a caller bug (no path, an empty path). The status
# is the contract: a caller that ignored it would narrow a run on an unaccounted change, which is exactly the
# failure this map exists to stop, so the answer "run everything" cannot be missed by reading stdout.
# REACH THROUGH CARRIERS: a path no row or test names may still be read by a SCRIPT that one does - a helper sourced
# by a script a check runs. Follow the files that name it (scripts/, verify/, factory/; never a test file, never the
# path itself) up to three steps, and answer with what reaches the end of each chain:
#   row   <row>    a Lua row names a carrier: it runs (as if it named the path)
#   none  <path>   a check names a carrier: checks always run, so the change is exercised (named in the why)
#   full  <path>   the runner itself (scripts/fast.sh) carries it: every row runs through it, so the whole suite
# Empty output = no chain reaches a row or a check (the caller keeps its default: the whole suite).
wa_fast_reach_through_carriers() {
  local path="$1" candidates="$2" other_tests="$3" depth=0 frontier next p c carriers out="" seen_c=" "
  frontier="$path"
  while [ "$depth" -lt 3 ] && [ -n "$frontier" ]; do
    next=""
    for p in $frontier; do
      # A carrier USES the path: a line that names it and is not a comment (a mention in prose is not a read).
      carriers=$(git grep -nF -- "$p" -- 'scripts/*' 'verify/*' 'factory/*' 2>/dev/null \
        | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|--|//|\*)' | cut -d: -f1 | sort -u | grep -vE '^scripts/test-' | grep -vxF -- "$path" || true)
      for c in $carriers; do
        case "$seen_c" in *" $c "*) continue ;; esac
        seen_c="$seen_c$c "
        if [ "$c" = scripts/fast.sh ]; then
          out="$out$(printf 'full\t%s\tscripts/fast.sh (the runner every row goes through) uses it via %s' "$path" "$p")"$'\n'; continue
        fi
        local r t
        for r in $(grep -lF -- "$c" $candidates 2>/dev/null < /dev/null || true); do
          out="$out$(printf 'row\t%s\tthe row names %s, which uses %s' "$r" "$c" "$p")"$'\n'
        done
        for t in $(grep -lF -- "$c" $other_tests 2>/dev/null < /dev/null || true); do
          wa_fast_runs_as_check "$t" && out="$out$(printf 'none\t%s\tcheck %s runs %s, which uses %s' "$path" "$t" "$c" "$p")"$'\n'
        done
        next="$next $c"
      done
    done
    frontier="$next"; depth=$((depth + 1))
  done
  printf '%s' "$out"
}

wa_fast_required_rows() {
  local path
  if [ $# -eq 0 ]; then
    printf 'fast_narrow:no_paths: wa_fast_required_rows needs at least one changed path\n' >&2
    return 2
  fi
  local candidates excluded other_tests f
  candidates=$(wa_fast_row_candidates)
  # every test file this fast path does NOT run as a Lua row: a .sh or .mjs row, a row the ledger excludes, and
  # the reason a path can still be accounted for without a Lua row to request (see the branch below).
  other_tests=""
  for f in scripts/test-*; do
    [ -f "$f" ] || continue
    grep -qxF -- "$f" <<< "$candidates" || other_tests="$other_tests $f"
  done
  excluded=$(sed -n 's/^\(scripts\/test-[^ #]*\.lua\).*/\1/p' scripts/fast-path.exclude 2>/dev/null)
  local full=0 seen=" " rows_out named one why r
  for path in "$@"; do
    path="${path#./}"
    if [ -z "$path" ]; then
      printf 'fast_narrow:empty_path: a changed path was empty, which names nothing\n' >&2
      return 2
    fi
    rows_out=""
    local whole=0
    while IFS='|' read -r one why; do
      [ -n "$one" ] || continue
      # `*` IN A RULE'S ROW FIELD IS THE WHOLE SUITE, stated by the rule that knows why (a change no row list
      # can cover). It is not a row name and is never added to a request.
      if [ "$one" = '*' ]; then
        printf 'full\t%s\t%s\n' "$path" "$why"; full=1; whole=1; continue
      fi
      read -ra rs <<< "$one"; for r in "${rs[@]}"; do rows_out="$rows_out$r|$why"$'\n'; done
    done < <(wa_fast_row_map_rules "$path")
    if [ "$whole" = 1 ]; then continue; fi
    # THE NAMING RULE (the planner's own, kept): a row whose own text carries the path reads it. Deleted paths
    # and documents keep the old behaviour for the same reason the map states its default: fewer rows must
    # never be an accident.
    named=$(grep -lF -- "$path" $candidates 2>/dev/null < /dev/null || true)
    if [ -n "$named" ]; then
      for r in $named; do rows_out="$rows_out$r|the row names $path"$'\n'; done
    fi
    # NAMED AFTER THE MODULE (the plan's second rule, kept): a row whose FILE NAME carries `test-<module>` belongs
    # to that module even when its text never says the path - lua/core/canaries/whatsapp-index.lua ->
    # scripts/test-whatsapp-index.lua, lua/core/telemetry.lua -> scripts/test-telemetry-lock-holder.lua. Dropping
    # it narrowed LESS than the plan it replaced (found by measuring the ten landings, 23/11).
    case "$path" in
      lua/*.lua)
        local base_name file_name
        base_name="${path##*/}"; base_name="${base_name%.lua}"
        for one in $(grep -F -- "test-$base_name" <<< "$candidates"); do
          file_name="${one##*/}"
          case "$file_name" in *"test-$base_name"*) rows_out="$rows_out$one|the row is named after $path"$'\n' ;; esac
        done ;;
    esac
    # A CHANGED ROW IS ITS OWN REQUIREMENT: its text never names itself, and it is the row that must pass.
    if grep -qxF -- "$path" <<< "$candidates"; then
      rows_out="$rows_out$path|the round changed this row, so it runs"$'\n'
    fi
    if [ -n "$rows_out" ]; then
      while IFS='|' read -r one why; do
        [ -n "$one" ] || continue
        case "$seen" in *" $one "*) continue ;; esac
        seen="$seen$one "
        if grep -qxF -- "$one" <<< "$candidates"; then
          printf 'row\t%s\t%s\n' "$one" "$why"
        elif grep -qxF -- "$one" <<< "$excluded"; then
          printf 'skip\t%s\tdeclared not run in scripts/fast-path.exclude (%s)\n' "$one" "$why"
        else
          printf 'skip\t%s\tno such row in this tree (%s)\n' "$one" "$why"
        fi
      done <<< "$rows_out"
    elif case "$path" in scripts/test-*) true ;; *) false ;; esac; then
      # A TEST FILE THIS RUNNER DOES NOT RUN AS A LUA ROW: a changed .mjs or .sh row, or a .lua row in
      # scripts/fast-path.exclude. The whole suite would not run it either - a .sh row wired as a check in
      # scripts/fast.sh already runs here (checks are not narrowable), and the nightly gate runs the rest - so
      # naming the whole suite would cost the run and still leave the change unexercised.
      printf 'skip\t%s\ta test file this fast path does not run as a Lua row (the full gate runs it)\n' "$path"
    elif [ -n "$(grep -lF -- "$path" $other_tests 2>/dev/null < /dev/null | head -1)" ]; then
      # NOTHING THIS RUN CAN EXECUTE NAMES THE PATH, BUT A TEST THAT NAMES IT EXISTS. Two facts, both by name:
      # a test the runner runs as a CHECK is never dropped by narrowing, so the change is exercised here; a test
      # only the full gate runs means the change is exercised there and never here - stated, not assumed.
      for one in $(grep -lF -- "$path" $other_tests 2>/dev/null < /dev/null || true); do
        if wa_fast_runs_as_check "$one"; then
          printf 'none\t%s\t%s names it and this run always executes that file as a check (checks are not narrowable)\n' "$path" "$one"
        else
          printf 'skip\t%s\tonly %s names it, and a narrowed run does not execute that test (the full gate does)\n' "$path" "$one"
        fi
      done
    elif [ -n "${WA_REQUIRED_BASE:-}" ] && [ ! -e "$path" ] && git cat-file -e "${WA_REQUIRED_BASE}:$path" 2>/dev/null; then
      # A PATH THE CHANGE DELETED, AND NOTHING LEFT IN THE TREE NAMES IT (Fable 01/12: #230's revert removed
      # scripts/deploy-proven-run.sh and the whole suite ran for it). A DELETION IS A FACT OF THE DIFF - the path is
      # in the base and not in the tree - so only a diff run (required-rows.sh exports its base) can say it; a
      # --paths what-if that names a missing path is still the stated default below. Every row and test was searched
      # above by name and none names it, so no row can read its absence: what named it was deleted with it, or is a
      # check that changed with it (the ship's check selection sees that change by its own rule).
      printf 'none\t%s\tdeleted, and nothing left in the tree names it - no row can read its absence\n' "$path"
    elif reach=$(wa_fast_reach_through_carriers "$path" "$candidates" "$other_tests") && [ -n "$reach" ]; then
      # REACHED THROUGH WHAT USES IT (Fable 01/12: #236's helpers - scripts/lib/node-process.sh, lua-swap.sh,
      # verify/gate-home-liveness.sh - held the lease 1791 s as "unaccounted" while the scripts that source them were
      # each run by a check). See wa_fast_reach_through_carriers.
      while IFS=$'\t' read -r kind one why; do
        [ -n "$kind" ] || continue
        if [ "$kind" = row ]; then
          case "$seen" in *" $one "*) continue ;; esac
          seen="$seen$one "
        fi
        printf '%s\t%s\t%s\n' "$kind" "$one" "$why"
      done <<< "$reach"
      grep -q '^full' <<< "$reach" && full=1
    elif wa_fast_is_document "$path"; then
      printf 'none\t%s\tno row names this document and no rule covers it: what it needs are checks (docs/HOST.md -> prompt-docs), not rows\n' "$path"
    else
      printf 'full\t%s\tno rule in the map matches it and no row names it, so nothing proves a narrowed run covers it\n' "$path"
      full=1
    fi
  done
  [ "$full" = 1 ] && return 3
  return 0
}

# <root> <rows-out> <why-out> -> required-rows.sh's answer for this branch (its exit: 0, 3 whole suite, else unreadable),
# EXCEPT for a run about named rows alone (WA_FAST_ALONE=1: ship-check's confirmation, health's row_at, the queue's
# rejudge): that run asks about exactly its names, so nothing is required beyond them and the diff never widens it
# (Fable 01/12 20:49Z; measured: a 5-name confirmation ran the whole suite serially, one row_at ran 460 rows).
wa_fast_required_or_alone() {
  local root="$1" out="$2" why="$3"
  if [ "${WA_FAST_ALONE:-0}" = 1 ]; then : > "$out"; : > "$why"; return 0; fi
  bash "$root/scripts/required-rows.sh" > "$out" 2> "$why"
}

# <request-file> <required-report> -> the rows a run should execute, one per line on stdout: the request's own
# rows in their order, then every required row the request OMITTED, which is printed on stderr as
# `added<TAB><row><TAB><why>` - a narrowed run that leaves out a required row says so BY NAME. A row this fast
# path cannot run is printed as `skipped<TAB><row><TAB><why>` and never added (the filter would refuse it).
# Exit 3 when the report demands the whole suite, 2 when a file cannot be read.
wa_fast_row_merge() {
  local request="${1:-}" report="${2:-}" line kind one why seen=" " full=0
  if [ ! -f "$request" ]; then printf 'fast_narrow:request_unreadable: %s\n' "$request" >&2; return 2; fi
  if [ ! -f "$report" ]; then printf 'fast_narrow:required_unreadable: %s\n' "$report" >&2; return 2; fi
  while IFS= read -r line; do
    IFS="$(printf '\t')" read -r kind one why <<< "$line"
    case "${kind:-}" in
      full) printf 'fast_narrow:whole_suite: %s (%s)\n' "$one" "$why" >&2; full=1 ;;
      skip) printf 'skipped\t%s\t%s\n' "$one" "$why" >&2 ;;
    esac
  done < "$report"
  if [ "$full" = 1 ]; then return 3; fi
  while IFS= read -r one; do
    one="$(printf '%s' "$one" | tr -d '[:space:]')"
    [ -n "$one" ] || continue
    case "$seen" in *" $one "*) continue ;; esac
    seen="$seen$one "; printf '%s\n' "$one"
  done < "$request"
  while IFS= read -r line; do
    IFS="$(printf '\t')" read -r kind one why <<< "$line"
    [ "${kind:-}" = row ] || continue
    case "$seen" in *" $one "*) continue ;; esac
    seen="$seen$one "; printf '%s\n' "$one"; printf 'added\t%s\t%s\n' "$one" "$why" >&2
  done < "$report"
  return 0
}
