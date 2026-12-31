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
#   * the contract checks inside `scripts/fast.sh` USED to be lines in the runner that narrowing could not
#     touch. Since 02/12 a check has the same kind of ROW a Lua test has - a name and a path rule, in
#     `wa_fast_core_checks` and `wa_fast_check_map` below: a narrowed run executes a ruled check only when the
#     diff reaches the files it tests and what those import, the short NAMED core runs always, and a check no
#     rule covers yet still runs on every narrowed run (`wa_fast_unruled_checks` says which). A FULL run still
#     executes every one of them.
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
#   * scripts/test-orchestration-mode.lua joined on 2026-12-10 with Phase 6 (orchestration = permission only):
#     it reads the GENERATED lua/core/refusal_codes.lua to assert the retired routing codes are absent from the
#     inventory, so the pairing scripts/test-fast-rows.sh enforces makes it a whole-tree row - a round that
#     regenerates the inventory elsewhere would never select the row that judges it. Its own run is seconds.
#   * scripts/test-host-capability-names.lua is the fourth kind and arrived 24/11 with the check itself: its
#     verdict is over EVERY file under lua/ - it refuses a `host.<name>` the registry does not have, as r4b's
#     `host.delete_file` was nil on every live tick - so a round that WRITES a lua/ file is the round that can
#     make it red, and path-based narrowing maps an edit to the file it touched, not to this row. That is the
#     21/11 shape exactly: a round adds a module, its narrowed run never selects the row, and main goes red in
#     a row that round did not run. scripts/test-fast-rows.sh names it, as it names the other three.
#   * scripts/test-subagent-single-module.lua is that same kind (subagent redesign step 8, the one-capability
#     gate): its verdict is over EVERY file under lua/ and rust/ - it reads the tree with git ls-files and
#     fails when any file outside the subagent module names one of its internals - so the round that WRITES
#     such a reference is the round that can turn it red, and no path rule maps that edit to this row. A
#     narrowed run that lost it would go green saying less than a full one (the 21/11 shape), and the
#     reference would be left for the next innocent mission to find. Its own run is seconds - it reads
#     sources and starts nothing (264 checks, measured 12/12) - which is why it is a core row.
# scripts/test-bash-field-parity.lua is here by that same rule (mission adoption-carries-every-field,
# 23/11; re-based by peer-is-local P1): it compares a LOCAL and a PEER bash call field by field, and it fails when
# a field bash declares has no case - so a round that adds a field to bash has to run it, or the field lands
# carried by the schema and meaningless on the peer path.
# scripts/test-fast-rows.sh proves the pairing in the other direction too: any row that reads a path
# scripts/generators.txt declares as generated MUST be in this list, or the row fails and names it.
wa_fast_core_rows() {
  # THE LAND ROW was split on 22/11 (mission main-green-2, item 2): it was 655 checks and 55 s in ONE
  # row, which the fast path may never drop, so every narrowed run paid it - and on a busy machine it grew
  # past the 120 s watchdog ("no verdict within 120s", land261 and main-health, 8 rows in parallel). The
  # cases were already independent fixtures, so they run as separate rows (the harness they share is
  # scripts/lib/land-row.lua). EVERY part is listed: dropping one would go green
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
    scripts/test-land-marks.lua scripts/test-land-release.lua \
    scripts/test-land-release-mixed.lua scripts/test-land-release-unknown.lua scripts/test-land-release-e2e.lua \
    scripts/test-land-gate-rows.lua \
    scripts/test-land-until.lua scripts/test-land-quick.lua scripts/test-land-quick-tests.lua \
    scripts/test-land-quick-components.lua scripts/test-land-quick-main.lua \
    scripts/test-land-quick-install.lua scripts/test-land-health-program.lua \
    scripts/test-land-linux.lua \
    scripts/test-land-fresh.lua \
    scripts/test-release-channel-e2e.lua \
    scripts/test-event-ledger.lua scripts/test-product-version.lua \
    scripts/test-refusal-contract.lua scripts/test-orchestration-mode.lua \
    scripts/test-subagent-single-module.lua \
    scripts/test-tool-schema-fidelity.lua scripts/test-codemode-parity.lua \
    scripts/test-tool-args-parity.lua \
    scripts/test-bash-field-parity.lua \
    scripts/test-edit-aliases.lua \
    scripts/test-wit-deps.lua \
    scripts/test-email-connector.lua scripts/test-whatsapp-send.lua \
    scripts/test-host-capability-names.lua
}
# -----------------------------------------------------------------------------------------------------------
# THE CHECKS ARE ROWS TOO (mission contract-checks-are-rows, 02/12): which of `scripts/fast.sh`'s named CHECKS a
# narrowed run executes, and which of them it may never drop.
#
# WHY. `scripts/fast.sh` runs 186 named checks beside its Lua rows, and the header above used to say they were
# "not narrowable at all": they were lines in the runner, so EVERY narrowed run executed EVERY one of them. The
# cost was measured on the door proofs of 01/12 (`.git/wa-landing-queue/door-proof-*.log`): `landing-queue` - a
# check that drives a whole landing - took 530-657 s in 13 of 15 of them, and a ship that changed ONE Lua path
# paid it because `scripts/test-landing-queue.mjs` MENTIONS that path. That is a dependency on a string, not on
# the code the check tests (measured on this tree: `lua/core/agent.lua` alone selects 14 checks and 548-660 s of
# them are `landing-queue`; `lua/core/land.lua` alone selects 10).
#
# SO A CHECK HAS A ROW - a name and a path rule - and the runner asks it (scripts/fast.sh, `check_now`) and the
# ship's selector asks it too (scripts/lib/ship-select.mjs), from this one table:
#
#   * `wa_fast_core_checks`: the short, NAMED, never-dropped core. Contract checks over the whole tree, seconds
#     each, whose verdict maps to no single path, so a narrowed run executes every one of them whatever the diff
#     says (and a full run executes them like everything else);
#   * `wa_fast_check_map`: `<checks>|<paths>|<why>`. A check listed here answers to ITS OWN paths - the files it
#     tests, and what those import (`wa_fast_check_imports`, read from the files) - and to nothing else: it runs
#     when the diff reaches one of them, and it does not run for a diff that merely mentions a path its test file
#     names. A check's OWN SCRIPT is always its requirement: a round that changed `scripts/test-queue-pin.mjs`
#     runs the check `queue-pin` (`wa_fast_check_script`, read from the runner);
#   * every other check is not a row yet and still runs on every narrowed run. `wa_fast_unruled_checks` prints
#     that remainder BY NAME: it is the worklist of the next conversion, never a silent default.
#
# A FULL RUN IS UNCHANGED (no WA_FAST_ROWS, no narrowing: every check runs), and the whole suite runs beside the
# train in main-health on every landing - a check this narrowing leaves out is guarded there, not gated here.
# `scripts/test-fast-rows.sh` judges both lists against the runner itself: every core and every ruled check is a
# check `scripts/fast.sh` really has, no name is in both, and each of the three answers (core, reached, not
# reached) is the one the diff earns.

# The never-dropped checks, one per line. Each is a contract over the WHOLE tree or over the runner's own
# machinery, so no path rule can map a change to it, and each is seconds - measured in the door proofs of 01/12:
# prompt-docs 0.1-0.2 s, features-registry 0.04-0.08 s, fast-binary 0.75 s, instructions 1.6 s, scratch-home
# 0.06 s, fast-result 0.1 s, cli-help 3.3 s, orphan-tests 7.6 s. The last three came with the ship's own
# selector (five-lanes step 1, 30/11) and stay for the same reason: a ship that dropped one would go green
# saying less than a full run.
wa_fast_core_checks() {
  # module-map and module-map-check-names (factory-unjam 15/12): ANY new tracked file can break the partition, so
  # they run in every proof - the map was red on main for 22 unmapped paths that only the nightly gate saw.
  printf '%s\n' prompt-docs instructions features-registry fast-binary scratch-home \
    fast-result cli-help orphan-tests fast-pin module-map module-map-check-names import-shadow trap-guards
}

# -> every check scripts/fast.sh runs against the binary itself (its line starts `WA_BIN="$bin"`), one per line. READ
# FROM THE RUNNER, like wa_fast_check_script: a check that starts to drive the binary is in this list the day its line
# says so. A WHOLE-SUITE PROOF OF A COMPILED CHANGE RUNS THESE BEFORE LANDING (scripts/ship-check.sh): measured 13/12,
# console-stream changed rust/wa-capabilities (a whole-suite path), its proof ran the 9 core checks only, piped-start
# was first run by main-health after the landing, and health reverted console-stream for it twice that day.
wa_fast_binary_checks() {
  grep -E '^[[:space:]]*WA_BIN="\$bin"[^#]*[[:space:]]check(_alone)?[[:space:]]' scripts/fast.sh 2>/dev/null \
    | grep -oE '[[:space:]]check(_alone)?[[:space:]]+[A-Za-z0-9_.-]+' | awk '{print $2}' | awk '!seen[$0]++'
}

# A NAME GOES HERE ONLY WHEN THE RUNNER HAS THE CHECK: scripts/test-fast-rows.sh fails, by name, on a ruled check
# scripts/fast.sh does not have - that is the reminder, not a silent entry. WHEN change/lander-fast-forwards-behind
# LANDS (amendment 02/12 09:52:51Z) its `lander-fast-forwards-behind` belongs on the line below: it tests
# scripts/lib/canonical-checkout.sh, which the rule already covers, and its own script, which is automatic.
# `<checks>|<paths>|<why>`, the same shape as `wa_fast_row_map` on purpose - a reader who has read one rule knows
# how to read the other. `paths` is a space separated list of shell globs (a directory matches nothing: name the
# files) or a queue token (`@landing-paths` or `@queue-code`), and the check's own script is added either way by
# `wa_fast_checks_for`, so it does not have to be repeated here; what those paths IMPORT and what they and these
# checks SPAWN is added the same way.
#
# `@landing-paths` IS A QUESTION FOR THE OWNER, NOT A LIST KEPT HERE (amendment 02/12 10:04Z): the queue already
# says what the landing path is - QUEUE_CODE (derived) and LANDING_PATH in scripts/landing-queue.mjs - so the
# token asks the queue itself (`node scripts/landing-queue.mjs landing-paths`, wa_fast_queue_paths) instead of a
# second, hand-written copy that goes stale the day the queue grows a file. Those paths' imports come next, and one
# hop of what the queue's own code and these checks SPAWN (ship-check.sh, scripts/lib/fast-rows.sh and
# lib/ship-select.mjs, low-priority.sh, no-progress-watchdog.sh, ...): read the file for the path names it uses, never
# typed. An answer the token cannot get makes the group RUN.
# @queue-code: these split checks run the checkout's queue against PRIVATE repositories. The scripts the queue
# spawns there (even fast.sh and ship-check.sh) are fixture data. Only the queue's snapshot closure and each
# check's own script/imports, including the shared fixture, come from here. Delta and deploy also read this tree.
wa_fast_check_map() {
  cat <<'MAP'
landing-queue-lane landing-queue-recovery landing-queue-ship landing-queue-train landing-queue-prove landing-queue-seat|@queue-code|The queue snapshot and the isolated repositories these checks create
release-tree|factory/release-tree.sh factory/test-release-tree.sh|The release tree's precondition command and its own test: a change to either runs that test and nothing else, the factory's x.sh -> test-x.sh rule.
landing-queue prove-budget queue-code-closure land-free-parallel land-free-owner-ended land-free-requeue land-free-machine-review land-free-flaky queue-journal queue-submit queue-policy queue-approval queue-resume queue-order queue-door queue-rework queue-pin sqlite-lease lander-fast-forwards-behind land-free-fleet-train land-free-fleet-cap land-free-fleet-remote|@landing-paths|The landing door and the queue behind it: the journal a submit writes, the policy that decides, the approval bound to (branch, sha, policy), the resume and the order of a crashed run, the door every caller knows, the rework a rejection carries, the sha the queue pins, the lease a lander takes, and the canonical checkout that is carried forward instead of called diverged. THE PATHS ARE THE QUEUE'S OWN (@landing-paths, `scripts/landing-queue.mjs landing-paths`: QUEUE_CODE, QUEUE_CODE_EXTRA and every file TRAIN_ALONE covers), plus what those import and what they and these checks SPAWN - one owner, so a path the queue starts to own reaches these checks without an edit here, and a why line names no path (a listed path drifts, and a mention of one reads as a use of it)
windows-compile|rust/Cargo.toml rust/Cargo.lock rust/*/Cargo.toml rust/*/build.rs rust/*/src/*.rs rust/*/src/*/*.rs rust/*/src/*/*/*.rs rust/*/src/bin/*.rs rust/wa-window/Dockerfile.windows scripts/test-windows-compile.sh|Whether main still compiles for Windows: any Rust source, manifest or lock can move a platform-specific item (a Linux-only module called without its cfg, a unix-only crate), so the row answers to the Rust tree, the image that compiles it and its own script
vault-mcp-route|vault/wa_vault.py|The vault's mcp entries: the door, the /mcp route and the admin delete all live in the vault's one file, and a change anywhere in it can move a token, so the row answers to the whole file (and to its own script)
MAP
}

# <file>... -> every local file those files import, transitively (a relative specifier, three hops), one
# repo-relative path per line, cwd = the tree root. WHAT THEY IMPORT IS DERIVED, so a module the queue starts to
# import reaches the checks that judge it the day it arrives, and a `node:` built-in or a bare package is not
# this tree's code and is not followed.
wa_fast_check_imports() {
  local depth=0 frontier="$*" seen=" " next f base spec p matches
  local -a files
  while [ "$depth" -lt 3 ] && [ -n "${frontier// /}" ]; do
    files=(); next=""
    for f in $frontier; do [ ! -f "$f" ] || files+=("$f"); done
    [ "${#files[@]}" -gt 0 ] || break
    # One scan per hop, not a pipeline per file in the Rust globs. Keep the
    # source beside each specifier so relative imports resolve in input order.
    matches=$(awk '
      /from|import|require/ {
        while (match($0, /(from|import|import[[:space:]]*\(|require\()[[:space:]]*["\047]\.[^"\047]*["\047]/)) {
          spec = substr($0, RSTART, RLENGTH - 1)
          sub(/^[^"\047]*["\047]/, "", spec)
          print FILENAME "\t" spec
          $0 = substr($0, RSTART + RLENGTH)
        }
      }' "${files[@]}") || return 2
    while IFS=$'\t' read -r f spec; do
      [ -n "$spec" ] || continue
      base=${f%/*}; [ "$base" != "$f" ] || base=.
      p=$(realpath -m --relative-to=. "$base/$spec" 2>/dev/null) || continue
      [ -f "$p" ] || continue
      case "$seen" in *" $p "*) continue ;; esac
      seen="$seen$p "; next="$next $p"; printf '%s\n' "$p"
    done <<< "$matches"
    frontier="$next"; depth=$((depth + 1))
  done
}

# <check> -> the script its line in scripts/fast.sh runs (repo-relative), or nothing. READ FROM THE RUNNER, so a
# check that is renamed or re-pointed is followed here too - a list of scripts kept beside this table would drift
# on the first rename (scripts/lib/ship-select.mjs reads the same lines, `checksOf`).
wa_fast_check_script() {
  awk -v want="${1:-}" '
    $1 ~ /^#/ { next }
    {
      for (i = 1; i < NF; i++) {
        if (($i != "check" && $i != "check_alone") || $(i + 1) != want) continue
        for (j = i + 2; j <= NF; j++) {
          t = $j
          gsub(/^[A-Za-z_][A-Za-z0-9_]*=[^ ]*\//, "", t)
          gsub(/^"/, "", t); gsub(/"$/, "", t)
          if (t ~ /^scripts\/[^ ]*\.(sh|mjs|js|lua|py|cjs)$/) { print t; exit }
        }
      }
    }' scripts/fast.sh 2>/dev/null | head -1
}

# -> every check `wa_fast_check_map` rules AND this tree's runner HAS, one per line. A name the runner does not have
# yet is skipped, never an error (amendment 02/12 10:04Z: `lander-fast-forwards-behind` is ruled in the map before
# its check line exists, so whichever of the two ships lands second needs no edit) - and skipped is not un-run: the
# moment the runner has the check, this list gives it its rule.
wa_fast_ruled_checks() {
  local checks patterns why c
  while IFS='|' read -r checks patterns why; do
    [ -n "$checks" ] || continue
    for c in $checks; do
      [ -n "$(wa_fast_check_script "$c")" ] || continue
      printf '%s\n' "$c"
    done
  done <<< "$(wa_fast_check_map)"
}

# -> the paths whose change the QUEUE itself calls a change to the landing path, one per line, printed by the ONE
# owner of that rule: `node scripts/landing-queue.mjs landing-paths` (QUEUE_CODE, derived, + every file
# LANDING_PATH covers). The check rule below takes its paths from here instead of keeping a second, hand-written copy
# of what the landing path is.
# EXIT 1 when the answer cannot be read - no node on this machine, no queue code in this tree - and the caller then
# RUNS the group: the safe direction, and what every narrowed run did before this table existed.
wa_fast_queue_paths() {
  [ -f scripts/landing-queue.mjs ] || return 1
  command -v node >/dev/null 2>&1 || return 1
  local listed
  listed=$(node scripts/landing-queue.mjs landing-paths 2>/dev/null) || return 1
  [ -n "$listed" ] || return 1
  printf '%s
' "$listed" | sed '/^$/d'
}

# -> the queue's OWN CODE (QUEUE_CODE, the derived closure), one per line: the files whose imports and spawns the check
# table follows as well. The rule over changed paths (LANDING_PATH) is not a reason to read every hub script it covers
# - scripts/fast.sh is on the landing path and names every row in the tree, so one hop from the WHOLE list would make
# the whole repository the landing path (measured: 467 paths, every test script among them) - where one hop from the
# queue's own code is 20 (ship-check.sh, the two selection files, low-priority.sh, factory-health.sh, ...).
wa_fast_queue_code() {
  [ -f scripts/landing-queue.mjs ] || return 1
  command -v node >/dev/null 2>&1 || return 1
  local listed
  listed=$(node scripts/landing-queue.mjs landing-paths --code 2>/dev/null) || return 1
  grep -qxF scripts/landing-queue.mjs <<< "$listed" || return 1
  printf '%s\n' "$listed" | sed '/^$/d'
}

# <file>... -> the repo paths those files NAME on a line that is not a comment: the row carriers' rule turned around
# (they ask which file names a path, this asks which paths a file names). ONE HOP ONLY - what it finds is not
# searched again, because scripts/fast.sh names every row in the tree and following that would make the whole
# repository the landing path.
wa_fast_check_spawns() {
  local f p
  for f in "$@"; do
    [ -f "$f" ] || continue
    while IFS= read -r p; do
      [ -n "$p" ] && [ -f "$p" ] && printf '%s
' "$p"
    done <<< "$(grep -vE '^[[:space:]]*(#|--|//|\*)' "$f" 2>/dev/null | grep -ohE '(scripts|verify|factory)/[A-Za-z0-9._/-]+' | sort -u)"
  done
}

# <path>... -> THE CHECK SELECTION of a narrowed run, one `<decision><TAB><check><TAB><why>` line per check this
# table has an answer for. Optional fourth field: `fixture` for skips safe even on the ship's Rust-to-Lua
# projection (only scripts matter), `fallback` for a conservative run that proves no path is covered.
#
#   run   <check>  <why>   a core check; a ruled check this diff reaches (its paths, what they import, or the
#                          check's own script); a check whose own script changed
#   skip  <check>  <why>   a ruled check this diff does not reach
#
# A check with NO line is not ruled and runs anyway - the caller must treat a missing name as RUN, and exit 2 (no
# path, no runner) as "run everything", never as "run nothing". cwd = the tree root.
wa_fast_checks_for() {
  if [ $# -eq 0 ]; then
    printf 'fast_checks:no_paths: wa_fast_checks_for needs at least one changed path\n' >&2
    return 2
  fi
  if [ ! -f scripts/fast.sh ]; then
    printf 'fast_checks:no_runner: scripts/fast.sh is not in %s, so no check can be named\n' "$(pwd)" >&2
    return 2
  fi
  local snapshot
  snapshot=$(wa_fast_check_snapshot) || return 2
  wa_fast_check_decisions "$snapshot" "$@"
}

# One immutable tree, many questions. Capture only the runner's facts, never a verdict.
# Keep the snapshot inside the caller: no file, exported cache or cross-worktree reuse.
# Lines are pipe-delimited like wa_fast_check_map; the last field holds ordered paths.
wa_fast_check_snapshot() {
  [ -f scripts/fast.sh ] || return 2
  local c checks patterns why f hit expanded code closure spawns checkscripts reached script own
  local queue_code
  queue_code=$(wa_fast_queue_code) || queue_code=""
  for c in $(wa_fast_core_checks); do
    printf 'core|%s\n' "$c"
  done
  while IFS='|' read -r checks patterns why; do
    [ -n "$checks" ] || continue
    expanded=""; code=""; reached=""; closure=""; spawns=""; checkscripts=""
    case "$patterns" in
      @queue-code)
        expanded="$queue_code"
        [ -n "$expanded" ] || reached=fallback
        ;;
      @*)
        if [ "$patterns" = @landing-paths ] && expanded=$(wa_fast_queue_paths) && [ -n "$expanded" ] && [ -n "$queue_code" ]; then
          code="$queue_code"
        else
          reached=fallback
        fi ;;
      *)
        # THE RULE'S OWN GLOBS, expanded against the tree.
        for f in $patterns; do for hit in $f; do [ -f "$hit" ] && expanded="$expanded $hit"; done; done ;;
    esac
    if [ -z "$reached" ]; then
      # ...AND WHAT THOSE PATHS REACH: their imports (JS, transitively) and what they and these checks SPAWN, one hop
      # of non-comment path names each - the shell scripts a check runs, and the ones the queue's own code runs.
      closure=""
      if [ "$patterns" != @queue-code ]; then
        closure=$(wa_fast_check_imports $expanded) || return 2
        spawns=$(wa_fast_check_spawns $code)
        for c in $checks; do script=$(wa_fast_check_script "$c"); [ -n "$script" ] && checkscripts="$checkscripts $script"; done
        spawns="$spawns $(wa_fast_check_spawns $checkscripts)"
      fi
    fi
    # Normalize whitespace once; the original rules walk these paths as shell words.
    printf 'group|%s|%s|%s|%s\n' "$patterns" "$why" "$reached" "${expanded//$'\n'/ } ${closure//$'\n'/ } ${spawns//$'\n'/ }"
    for c in $checks; do
      # EACH CHECK IS ALSO ITS OWN ROW: its script (the file the runner runs) and what that imports answer to that
      # ONE check, never to its siblings - a round that fixed scripts/test-queue-pin.mjs runs queue-pin and does not
      # drag the whole queue area with it.
      script=$(wa_fast_check_script "$c")
      [ -n "$script" ] || continue
      own=$(wa_fast_check_imports "$script") || return 2
      printf 'check|%s|%s|%s\n' "$c" "$script" "${own//$'\n'/ }"
    done
  done <<< "$(wa_fast_check_map)"
  printf 'end\n'
}

# Apply the same precedence to a single diff or one of many independent queries.
# Missing queue inputs and deleted dependencies must never authorize a skip.
wa_fast_check_decisions() {
  [ "$#" -gt 1 ] && [ -f scripts/fast.sh ] || return 2
  local snapshot=$1; shift
  case "$snapshot" in *$'\n'end) ;; *) return 2 ;; esac
  local paths=" $* " kind a b d edges c patterns= why reached via f script own decided deleted=''
  for f in "$@"; do case "$f" in scripts/*) [ -f "$f" ] || deleted=1 ;; esac; done
  while IFS='|' read -r kind a b d edges; do
    case "$kind" in
      core) printf 'run\t%s\tcore: a contract over the whole tree, seconds, and no path maps to it\n' "$a"; continue ;;
      group)
        patterns=$a; why=$b; reached=$d; via=''
        if [ "$patterns" = @queue-code ] && [ -n "$deleted" ]; then reached=fallback; fi
        if [ -z "$reached" ]; then
          for f in $edges; do case "$paths" in *" $f "*) reached=1; via="$f"; break ;; esac; done
        fi
        continue ;;
      check) [ -n "$patterns" ] || return 2; c=$a; script=$b; own=$d ;;
      end) return 0 ;;
      *) return 2 ;;
    esac
    decided=""
    for f in "$script" $own; do case "$paths" in *" $f "*) decided="$f"; break ;; esac; done
    # Each isolated script imports the shared fixture. An unreadable import walk cannot justify a skip.
    if [ "$reached" = fallback ] || { [ "$patterns" = @queue-code ] && [ -z "$own" ]; }; then
      printf 'run\t%s\tcould not read dependencies for %s\tfallback\n' "$c" "$patterns"
    elif [ -n "$reached" ]; then
      printf 'run\t%s\t%s (this change reaches %s)\n' "$c" "$why" "$via"
    elif [ -n "$decided" ]; then
      printf 'run\t%s\tthis round changed its own file %s\n' "$c" "$decided"
    elif [ "$patterns" = @queue-code ]; then
      printf 'skip\t%s\tthis change reaches neither the queue snapshot nor the fixture code\tfixture\n' "$c"
    else
      printf 'skip\t%s\t%s - and this change reaches none of the files it tests, or what those import\n' "$c" "$why"
    fi
  done <<< "$snapshot"
  return 2
}

# <path> -> the RULED checks (wa_fast_check_map) this path reaches, one per line; nothing when it reaches none -
# including when this tree has no runner to ask (wa_fast_checks_for exits 2), so a caller's default stands.
wa_fast_check_reached_by() {
  local snapshot=${2:-} decisions
  [ -n "${1:-}" ] || return 1
  if [ -z "$snapshot" ]; then snapshot=$(wa_fast_check_snapshot) || return 1; fi
  decisions=$(wa_fast_check_decisions "$snapshot" "$1") || return 1
  awk -F'\t' '$1 == "run" && $4 != "fallback" { print $2 }' <<< "$decisions" \
    | grep -xF -f <(awk -F'|' '$1 == "check" { print $2 }' <<< "$snapshot") || true
}

# -> the checks no rule covers and no core claims: the remainder that still runs on every narrowed run. DERIVED
# from the runner (every `check <name>` line) minus the two lists, so it cannot drift - it is the worklist of the
# next conversion, and a reader can see how much of the runner is still unconditional.
wa_fast_unruled_checks() {
  awk '$1 ~ /^#/ { next } { for (i = 1; i < NF; i++) if (($i == "check" || $i == "check_alone") && $(i + 1) ~ /^[A-Za-z0-9._-]+$/) print $(i + 1) }' scripts/fast.sh | sort -u |
    awk 'FILENAME == ARGV[1] { excluded[$0] = 1; next } !($0 in excluded)' \
      <(wa_fast_core_checks; wa_fast_ruled_checks) -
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
    # Exact line membership without a grep subprocess per file (or a SIGPIPE race).
    case $'\n'"$excluded"$'\n' in *$'\n'"$f"$'\n'*) continue ;; esac
    printf '%s\n' "$f"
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

# <path> -> THE FACT OF THE DIFF: this path is in the base and not in this tree, so this change DELETED it.
# A deletion is only a fact of a diff, so it is read against a base: WA_FAST_BASE when the caller knows one, else
# the merge base with main (then origin/main) - the same order wa_fast_changed_paths resolves, so the two cannot
# disagree about which paths a change removed. No base, an unreadable base, or a path that is still here answers
# "not a deletion" (1): a caller that must refuse has then to refuse for its own reason, never on a guess.
wa_fast_row_deleted_by_this_diff() {
  local path="${1:-}" base="${WA_FAST_BASE:-}"
  [ -n "$path" ] && [ ! -e "$path" ] || return 1
  if [ -z "$base" ]; then
    if git rev-parse --verify -q main >/dev/null 2>&1; then
      base=$(git merge-base HEAD main 2>/dev/null) || base=""
    elif git rev-parse --verify -q origin/main >/dev/null 2>&1; then
      base=$(git merge-base HEAD origin/main 2>/dev/null) || base=""
    fi
  fi
  [ -n "$base" ] || return 1
  git rev-parse --verify -q "$base^{commit}" >/dev/null 2>&1 || return 1
  git cat-file -e "$base:$path" 2>/dev/null
}

# <name> -> WHY A PLAN MUST DROP <name> FROM THE ROWS IT REQUESTS, on stdout (exit 0), or nothing (exit 1) when
# <name> is not a Lua row path at all (a check name, a file: left alone) or is a row this run can execute.
#
# THE PLAN IS DERIVED AND THE RUNNER IS THE AUTHORITY. A plan is built from a change's paths - the naming rule, the
# map, the record, and under the engine the module map's own checks - and every one of those tables can outlive a
# file: a row deleted by this change is still in factory/module-map.json and in the base, and one scripts/fast-
# path.exclude declares not run is still in the tree. Requesting either is a run that executes NOTHING
# (fast_narrow:unknown_row: measured 11/12, the orchestration-routing pair: the engine planned module
# row-orchestration-routing and its check - the excluded row itself - came back in required-rows.sh's answer, so
# the proof refused with "nothing ran" and a dead row could not be deleted at all). So the DERIVATION drops what
# the runner cannot execute, by name, and requests nothing for it.
#
# THIS IS NOT THE REFUSAL BEING WEAKENED: this function only says what a plan may ASK FOR. scripts/fast.sh's own
# filter (wa_fast_row_filter) still refuses a request that names an existing row it cannot run (the pinned
# land-20261118T172243Z refusal), and a name that is neither in the tree nor in any base.
wa_fast_plan_drop_reason() {
  local name="${1:-}" excluded
  # ONLY the shape a WA_FAST_ROWS file may carry: scripts/test-<name>.lua. A check name, a document or a nested
  # path is not this rule's business and is left exactly as it came.
  case "$name" in scripts/test-*.lua) ;; *) return 1 ;; esac
  case "$name" in */*/*) return 1 ;; esac
  if [ -f "$name" ]; then
    excluded=$(sed -n 's/^\(scripts\/test-[^ #]*\.lua\).*/\1/p' scripts/fast-path.exclude 2>/dev/null)
    if grep -qxF "$name" <<< "$excluded"; then
      printf 'declared not run in scripts/fast-path.exclude\n'
      return 0
    fi
    return 1
  fi
  if wa_fast_row_deleted_by_this_diff "$name"; then
    printf 'this change deleted it: it is in the base and not in this tree\n'
    return 0
  fi
  printf 'no such row in this tree\n'
  return 0
}

# <runner> <name> -> 0 when <runner> (scripts/fast.sh) declares a contract check named <name> (`check <name> ...` or
# `check_alone <name> ...`, env prefixes allowed - the same shape scripts/lib/health-row.sh reads).
wa_fast_is_check() {
  local runner="${1:-}" name="${2:-}"
  case "$name" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  awk -v n="$name" '/^[[:space:]]*#/ { next } { for (i = 1; i < NF; i++) if (($i == "check" || $i == "check_alone") && $(i + 1) == n) { found = 1; exit } } END { exit !found }' "$runner" 2>/dev/null
}

# <runner> <script path> -> the name of the check whose line runs <script path>, on stdout (exit 1 when none does).
wa_fast_check_named_by_path() {
  local runner="${1:-}" path="${2:-}"
  [ -n "$path" ] || return 1
  awk -v p="$path" '/^[[:space:]]*#/ { next } { for (i = 1; i < NF; i++) if (($i == "check" || $i == "check_alone") && index($0, " " p) > 0) { print $(i + 1); exit } }' "$runner" 2>/dev/null | grep .
}

# <WA_FAST_ROWS value> <runner> <rows-out> <checks-out> -> THE REQUEST, SPLIT INTO LUA ROWS AND CHECK NAMES
# (docs/missions/factory-boring.md item 15). Measured 13-14/12: `WA_FAST_ROWS=<file naming a shell check>` was refused
# (fast_narrow:unknown_row) and a check could not be run alone at all without knowing health's two-variable recipe
# (WA_FAST_ROWS=none + WA_FAST_CHECKS + WA_FAST_ALONE). The value is a request file, or the names themselves (one,
# or several separated by spaces or commas). A name is a Lua row (scripts/test-*.lua, or `none`), a check name
# (`check <name>` in the runner), or a check's script path (the check whose line runs it). Anything else stays a
# row name, so the row filter refuses it by name exactly as before.
wa_fast_request_split() {
  local value="${1:-}" runner="${2:-}" rows="${3:-}" checks="${4:-}" names one named
  : > "$rows" || return 2
  : > "$checks" || return 2
  case "$value" in
    scripts/test-*|*[[:space:],]*) names=$(printf '%s' "$value" | tr ', ' '\n\n') ;;
    *) if [ -f "$value" ]; then names=$(cat "$value"); else names=$value; fi ;;
  esac
  while IFS= read -r one; do
    one=$(printf '%s' "$one" | tr -d '[:space:]')
    [ -n "$one" ] || continue
    case "$one" in
      scripts/test-*.lua|none) printf '%s\n' "$one" >> "$rows" ;;
      */*) if named=$(wa_fast_check_named_by_path "$runner" "$one"); then printf '%s\n' "$named" >> "$checks"
           else printf '%s\n' "$one" >> "$rows"; fi ;;
      *) if wa_fast_is_check "$runner" "$one"; then printf '%s\n' "$one" >> "$checks"; else printf '%s\n' "$one" >> "$rows"; fi ;;
    esac
  done <<< "$names"
  return 0
}

# <candidate-list-file> <request-file> -> the rows to run, one per line, core first, on stdout.
# 2 with `fast_narrow:<what>` on stderr when the request asks for a row this run cannot execute - EXCEPT for a row
# this change DELETED, which is dropped by name (fast_narrow:dropped_deleted) and never a refusal: the file is gone,
# so the request is stale, and no answer of this runner would run it. A row that IS here and cannot run (declared
# not run, or not a scripts/test-*.lua) is refused exactly as before.
wa_fast_row_filter() {
  local candidates="${1:-}" request="${2:-}" row want asked=0 kept=0 dropped=" " excluded=""
  [ -f "$candidates" ] || { printf 'fast_narrow:candidates_unreadable: %s\n' "$candidates" >&2; return 2; }
  [ -f "$request" ] || { printf 'fast_narrow:request_unreadable: %s\n' "$request" >&2; return 2; }
  if [ "$(grep -c . "$request" 2>/dev/null || true)" = 0 ]; then
    printf 'fast_narrow:empty_request: %s names no row, which would run nothing at all\n' "$request" >&2; return 2
  fi
  local selected=" "
  # The core rows first, and only when this tree actually has them (a fork of this runner may not) - except for a run
  # that CONFIRMS a row alone (WA_FAST_ALONE=1, factory-health's row_at): it asks one question about one row, and the
  # 32 core rows made each confirmation 5-10 min at the background lane's priority (30/11: 27.5 of a 47 min verdict).
  # A CORE ROW THIS RUN CANNOT EXECUTE IS A REFUSAL, BY NAME (measured 12/12). "Only when this tree has it" above is
  # about a FORK that never had the row. Two other ways to lose one are ways to LOSE THE GUARANTEE, and both were
  # silent: a line in scripts/fast-path.exclude (the row is in the tree, is declared not run, and every narrowed run
  # would go green without it), and a change that DELETES the row (the file is gone, the core list still names it).
  # Neither is a path rule's business, and neither may be an omission: the run is refused and says which row and which
  # of the two facts, because the alternative is main going red in a row no run executes (the 21/11 shape).
  [ "${WA_FAST_ALONE:-0}" = 1 ] || while IFS= read -r row; do
    [ -n "$row" ] || continue
    if ! grep -qxF "$row" "$candidates"; then
      excluded=$(sed -n 's/^\(scripts\/test-[^ #]*\.lua\).*/\1/p' scripts/fast-path.exclude 2>/dev/null)
      if [ -f "$row" ] && grep -qxF "$row" <<< "$excluded"; then
        printf 'fast_narrow:core_row_excluded: %s is a never-dropped row (wa_fast_core_rows) and scripts/fast-path.exclude declares it not run: a narrowed run would then say less than a full one, which is the failure the core list exists to prevent\n' "$row" >&2
        return 2
      fi
      if [ ! -f "$row" ] && wa_fast_row_deleted_by_this_diff "$row"; then
        printf 'fast_narrow:core_row_deleted: %s is a never-dropped row and this change deleted it: every later run would go green without the row that judges the tree, so the deletion is refused by name\n' "$row" >&2
        return 2
      fi
      continue
    fi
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
    if ! grep -qxF "$want" "$candidates"; then
      # A ROW THIS CHANGE DELETED IS DROPPED, BY NAME, NOT REFUSED (measured 11/12: the orchestration-routing pair).
      # The refusal below is for a request that is WRONG (a row that exists and cannot run here, or a name that is
      # in no base at all): a request naming a row the diff REMOVED is not wrong, it is stale, and no answer of this
      # runner could run it - refusing it made deleting a dead row impossible, because the plan that derives the
      # request sees the deleted path in the diff.
      if wa_fast_row_deleted_by_this_diff "$want"; then
        printf 'fast_narrow:dropped_deleted: %s is not in this tree: this change deleted it (it is in the base), so the plan drops it and requests nothing for it\n' "$want" >&2
        dropped="$dropped$want "
        asked=$((asked + 1))
        continue
      fi
      printf 'fast_narrow:unknown_row: %s is not a row this run can execute (not a scripts/test-*.lua, or listed in scripts/fast-path.exclude)\n' "$want" >&2
      return 2
    fi
    asked=$((asked + 1))
    case "$selected" in *" $want "*) continue ;; esac
    kept=$((kept + 1))
    selected="$selected$want "; printf '%s\n' "$want"
  done < "$request"
  # AN EMPTY PLAN AFTER A DROP IS A GOVERNED ANSWER, NOT SILENCE: every row was named above with the reason it went,
  # and this line says the plan asks for nothing of its own - so the never-dropped core rows ARE the plan (a run of
  # named rows alone, WA_FAST_ALONE=1, then asks nothing, which its caller sees as its row not having run). It is
  # not the empty_request refusal above: that one is a plan that named no row at all, which is a plan bug.
  if [ "$asked" -gt 0 ] && [ "$kept" -eq 0 ]; then
    printf 'fast_narrow:empty_plan_after_drop: all %s requested row(s) are gone from this tree (%s); no requested row is left, so the never-dropped core rows are this run\n' \
      "$asked" "$(printf '%s' "$dropped" | sed 's/^ *//; s/ *$//')" >&2
  fi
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
lua/core/federation.lua||scripts/test-federation.lua scripts/test-mcp-share.lua scripts/test-mcp-command.lua scripts/test-whatsapp-one-surface.lua scripts/test-node-dispatch-wiring.lua|The federation's view of a tool call and of a peer.
lua/core/feature_*.lua lua/core/features*.lua lua/core/canaries/* config/features/*|via:lua/core/land.lua|scripts/test-feature-canary.lua scripts/test-feature-health.lua scripts/test-feature-notice.lua scripts/test-land-canary-step.lua scripts/test-land-until.lua scripts/test-features-defaults.lua scripts/test-features-gate.lua|The features registry and its readers. scripts/test-land-until.lua exercises the landing's canary one hop away (scripts/lib/land-row.lua -> lua/core/land.lua, which dofiles lua/core/feature_canary.lua).
lua/core/land.lua scripts/lib/land-*.lua scripts/lib/land*.mjs||scripts/test-land-plan.lua scripts/test-land-resume.lua scripts/test-land-sign.lua scripts/test-land-review.lua scripts/test-land-rows.lua scripts/test-land-resume-19-11.lua scripts/test-land-marks.lua scripts/test-land-release.lua scripts/test-land-release-mixed.lua scripts/test-land-release-unknown.lua scripts/test-land-release-e2e.lua scripts/test-land-gate-rows.lua scripts/test-land-gate-log.lua scripts/test-land-until.lua scripts/test-land-quick.lua scripts/test-land-quick-tests.lua scripts/test-land-quick-components.lua scripts/test-land-quick-main.lua scripts/test-land-quick-install.lua scripts/test-land-health-program.lua scripts/test-land-linux.lua scripts/test-land-canary-step.lua scripts/test-release-channel-e2e.lua scripts/test-event-ledger.lua scripts/test-no-silent-stops.lua scripts/test-graph-crash-recovery.lua scripts/test-hotreload.lua scripts/test-speed-board.lua scripts/test-health-confirmed-record.lua|The landing machine: its steps, its ready box, its journal, and the rows that run a landing end to end.
rust/* !rust/wa-term/* !rust/wa-sentinel/*||*|A Rust crate with no derived row list: every row this fast path starts IS the shipped binary (`WA_SCRIPT=<row> wa`), and the pty rows drive it, so no list of rows can be proved to cover a change here - the whole suite runs. rust/wa-term/* has its own derived list above, and it is the one crate whose drawing rules the transcript rows judge directly. rust/wa-sentinel/* is NOT the node binary (a separate program no Lua row runs; ship-select.mjs NOT_THE_NODE agrees): its rows are the ones that name its files (test-seamless reads src/main.rs) and its checks are the deploy area's (Fable 01/12: every sentinel ship ran all 633 checks).
scripts/release* scripts/lib/release*||scripts/test-release-channel-e2e.lua scripts/test-release-sign.lua scripts/test-land-release.lua scripts/test-land-release-mixed.lua scripts/test-land-release-unknown.lua scripts/test-land-release-e2e.lua scripts/test-update-release-updater.lua|The release path a landing's linux step and a cut run.
config/model-prices.json vault/* scripts/lib/anthropic-api-key-*.lua||scripts/test-anthropic-api-key.lua|The price DATA the api-key route is spent and gated by, and the vault route that carries its key: the row reads both, and a reprice or a route change has to run it. (Its end-to-end half is the anthropic-api-key check, ruled below.)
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

# <file> -> 0 when scripts/fast.sh runs it as one of its CHECKS. A check is a row too since 02/12 (see the check
# map below): this asks only whether the runner NAMES the file at all, which is what the carrier answer needs - a
# ruled check may then narrow it away, and that is the check map's business, not this function's. Read from the
# runner itself rather than from a list here, so the two cannot disagree.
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

# An installer bridge is a one-letter root path. A substring search for i picked every
# Lua row. Keep quoted names and path components ("i", ./w, "$ROOT/i"), not parts
# of words. Apply the same boundary to Lua rows, other tests and indirect readers.
wa_fast_path_mentions() { # tests|carriers <path> [test files...]
  local kind=$1 path=$2
  shift 2
  local -a pattern=(-F -e "$path")
  case "$path" in
    i|w)
      # Match bare script arguments too, without treating a loop variable (local i = ...)
      # as a path. Shell operators can touch either end, e.g. sh <i|cat or sh ./i; exit.
      local launcher='(^|[^[:alnum:]_.-])((ba|da|k|z)?sh|(pwsh|powershell)([.]exe)?|source|cat|[.])'
      local bare="$launcher([[:space:]]+-[^[:space:]]+)*([[:space:]]+|[[:space:]]*<[[:space:]]*)"
      pattern=(-E -e "([/\\\\\"']|$bare)$path([\"'[:space:];|&<>()]|$)")
      ;;
  esac
  if [ "$kind" = carriers ]; then
    git grep -n "${pattern[@]}" -- 'scripts/*' 'verify/*' 'factory/*'
  else
    grep -l "${pattern[@]}" -- "$@" < /dev/null
  fi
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
      # THIS FILE IS A TABLE, NOT A CALLER (mission contract-checks-are-rows, 02/12): the row map and the check
      # map NAME paths - a rule says which rows or checks a path reaches - and naming is not using. Counting it
      # as one turned every path a rule names into "used by scripts/lib/fast-rows.sh, which scripts/fast.sh uses",
      # i.e. the whole suite for a path the tables had just mapped (measured: scripts/lib/deploy-gate.mjs, whose
      # only mention here is the check map, answered `*`).
      carriers=$(wa_fast_path_mentions carriers "$p" 2>/dev/null \
        | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|--|//|\*)' | cut -d: -f1 | sort -u | grep -vE '^(scripts|factory)/test-' \
        | grep -vxF -- "$path" | grep -vxF -- scripts/lib/fast-rows.sh || true)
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
  local candidates excluded other_tests f check_facts=
  candidates=$(wa_fast_row_candidates)
  # every test file this fast path does NOT run as a Lua row: a .sh or .mjs row, a row the ledger excludes, and
  # the reason a path can still be accounted for without a Lua row to request (see the branch below).
  # Subtract candidates in one pass instead of rescanning the complete list
  # for every test. Preserve shell glob order, including in a tree with no rows.
  other_tests=$(
    for f in scripts/test-* factory/test-*; do
      if [ -f "$f" ]; then printf '%s\n' "$f"; fi
    done | awk 'FILENAME == ARGV[1] { runnable[$0] = 1; next } !($0 in runnable)' \
      <(printf '%s\n' "$candidates") -
  ) || return 2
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
    named=$(wa_fast_path_mentions tests "$path" $candidates 2>/dev/null || true)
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
    elif case "$path" in scripts/test-*|factory/test-*) true ;; *) false ;; esac; then
      # A TEST FILE THIS RUNNER DOES NOT RUN AS A LUA ROW: a changed .mjs or .sh row, or a .lua row in
      # scripts/fast-path.exclude. The whole suite would not run it either - a .sh row wired as a check in
      # scripts/fast.sh already runs here (every check that has no rule yet runs on every narrowed run, and a
      # ruled one is decided by wa_fast_check_map), and the nightly gate runs the rest - so naming the whole
      # suite would cost the run and still leave the change unexercised.
      printf 'skip\t%s\ta test file this fast path does not run as a Lua row (the full gate runs it)\n' "$path"
    elif named=$(wa_fast_path_mentions tests "$path" $other_tests 2>/dev/null || true) && [ -n "$named" ]; then
      # NOTHING THIS RUN CAN EXECUTE NAMES THE PATH, BUT A TEST THAT NAMES IT EXISTS. Two facts, both by name:
      # a test the runner runs as a CHECK is never dropped by narrowing, so the change is exercised here; a test
      # only the full gate runs means the change is exercised there and never here - stated, not assumed.
      for one in $named; do
        if wa_fast_runs_as_check "$one"; then
          printf 'none\t%s\t%s names it and this run executes that file as a check unless a rule narrows it away\n' "$path" "$one"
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
    elif { [ -n "$check_facts" ] || check_facts=$(wa_fast_check_snapshot); } &&
         reached_checks=$(wa_fast_check_reached_by "$path" "$check_facts") && [ -n "${reached_checks:-}" ]; then
      # A PATH A CHECK OF THIS RUN JUDGES (mission contract-checks-are-rows, 02/12): the checks are rows with a path
      # rule now, so a change to the queue's own modules, to a check's own script, or to scripts/mission.sh IS
      # exercised by a check this narrowed run executes - that is what wa_fast_check_map says, and it is the same
      # table the ship's selector asks next and scripts/fast.sh enforces. Before the checks were rows this shape had
      # one answer, the whole suite, because nothing in it was reached by path.
      printf 'none	%s	the check(s) this narrowed run executes judge it: %s (scripts/lib/fast-rows.sh, wa_fast_check_map)
' \
        "$path" "$(printf '%s' "$reached_checks" | tr '
' ' ')"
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
  local root="$1" out="$2" why="$3" engine="${WA_FAST_ENGINE_SELECTS:-${WA_ENGINE_SELECTS:-}}"
  # Ship pins the base for both this recheck and wa_fast_changed_paths below.
  # Keep it in this shell, not the environment of checks with their own git repos.
  unset WA_FAST_ENGINE_SELECTS WA_ENGINE_SELECTS
  export -n WA_FAST_BASE
  if [ "${WA_FAST_ALONE:-0}" = 1 ]; then : > "$out"; : > "$why"; return 0; fi
  WA_ENGINE_SELECTS="$engine" WA_FAST_BASE="${WA_FAST_BASE:-}" bash "$root/scripts/required-rows.sh" > "$out" 2> "$why"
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
      full|\*) printf 'fast_narrow:whole_suite: %s (%s)\n' "$one" "$why" >&2; full=1 ;;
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
    # required-rows.sh prints plain names (including checks under the engine);
    # wa_fast_required_rows returns TSV. Both can add Lua rows, never checks here.
    case "${kind:-}" in
      row) ;;
      scripts/test-*.lua) one="$kind"; why='required-rows.sh' ;;
      *) continue ;;
    esac
    case "$seen" in *" $one "*) continue ;; esac
    seen="$seen$one "; printf '%s\n' "$one"; printf 'added\t%s\t%s\n' "$one" "$why" >&2
  done < "$report"
  return 0
}

# [<base>] -> the paths this round changed, one per line, cwd = the tree root: the diff against <base> with the
# untracked files included (a worker narrows a run before its last commit as often as after it, and a new file is
# untracked until it is added - a path the diff does not show is a requirement nothing checked). <base> empty is
# resolved here, in the order a worktree has them: WA_FAST_BASE, the merge base with main, then with origin/main.
#
# THE ONE READER OF THE DIFF: scripts/required-rows.sh asks it which ROWS a change requires and scripts/fast.sh
# asks it which CHECKS the change reaches, so the two can never disagree about what changed. On success the
# resolved base is its first line, `# base <sha>` (a comment, so a caller that wants only paths greps it out, and a
# caller that wants the sha reads it) - a function has no way to leave a variable behind for a caller that reads
# its stdout through $(...) or a pipe.
# EXIT 0 with the header and the paths (possibly none), 4 when the base cannot be resolved - with the words
# scripts/required-rows.sh has always used (no_base, unknown_base), because a caller that narrowed on an
# unreadable diff would narrow to nothing.
wa_fast_changed_paths() {
  local base="${1:-}"
  if [ -z "$base" ]; then
    base="${WA_FAST_BASE:-}"
    if [ -z "$base" ]; then
      if git rev-parse --verify -q main >/dev/null 2>&1; then
        base=$(git merge-base HEAD main 2>/dev/null) || base=""
      elif git rev-parse --verify -q origin/main >/dev/null 2>&1; then
        base=$(git merge-base HEAD origin/main 2>/dev/null) || base=""
      fi
    fi
  fi
  if [ -z "$base" ]; then
    printf 'required-rows:no_base: no main and no origin/main in %s, so the branch\047s changed paths cannot be read (WA_FAST_BASE names a base)\n' "$(pwd)" >&2
    return 4
  fi
  if ! git rev-parse --verify -q "$base^{commit}" >/dev/null 2>&1; then
    printf 'required-rows:unknown_base: %s is not a commit in %s\n' "$base" "$(pwd)" >&2
    return 4
  fi
  printf '# base %s
' "$base"
  { git diff --name-only "$base" 2>/dev/null; git ls-files --others --exclude-standard 2>/dev/null; } | sort -u
  return 0
}
