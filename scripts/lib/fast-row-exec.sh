#!/usr/bin/env bash
# The ONE way a Lua row is executed: the watchdog owns the process group, `env` builds the row's
# environment, and the binary is the last command in the chain.
#
# MEASURED 19/11 on avell (fast.sh:472-478 before this file): the chain ended in
# `env ... wa_fast_watchdog ...`, and `env` execs a PROGRAM, never a shell function - exit 127,
# `env: 'wa_fast_watchdog': No such file or directory`, on EVERY Lua row. A runner that reports 127
# for the whole suite reads like a broken tree and is a broken call: no row ever reached the node.
# The watchdog has to be the OUTERMOST command (`wa_fast_watchdog N LABEL -- env ... BIN --db ...`),
# or a row that hangs leaves its children behind - the leak this watchdog exists to close.
#
# The second half of the same call: `env "${cleared_flags[@]:-}" ...` with an EMPTY array expands the
# `:-` default to one empty word, so env is asked to run the empty string as a program - exit 127
# again, on any machine whose process has no WASM_AGENT_*/WA_MESH* variable to clear (a fresh CI shell).
# The array is therefore expanded as '${arr[@]+"${arr[@]}"}', which is empty when the array is empty
# and identical to the plain expansion when it is not (bash 3.2 through 5.x).
#
#   . scripts/lib/fast-watchdog.sh
#   . scripts/lib/fast-row-exec.sh
#   wa_fast_row_exec 120 "test-x.lua" /path/wa /path/t.db -- WASM_AGENT_HOME=/h WA_SCRIPT=/s
#   -> the row's own exit (124 when it hung and its group was killed)

# fast.sh defines this; a caller that sources this file alone (a test) still gets a path.
command -v native >/dev/null 2>&1 || native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf %s "$1"; fi; }

# THE BUDGET TRACKS THE MACHINE, because the work does (measured 27/11: the two land rows take 22-46 s
# at load 3-6 and were killed at the 120 s wall on a node at load 34-37 - `watchdog: ... produced no
# verdict within 120s`). A wall-clock budget is a load-dependent verdict; a bigger constant only moves the
# cliff, so the budget scales with the load the node reports at start and is clamped: 1x on an idle box,
# 8x at worst. `WA_FAST_ROW_SECONDS` still sets the base, `WA_FAST_ROW_LOAD` overrides the reading.
wa_fast_row_seconds() { # -> the seconds one row may take on THIS machine
  local base=${WA_FAST_ROW_SECONDS:-120} load=${WA_FAST_ROW_LOAD:-} factor
  case "$base" in ''|*[!0-9]*) base=120 ;; esac
  if [ -z "$load" ]; then load=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || printf 1); fi
  case "$load" in ''|*[!0-9.]*) load=1 ;; esac
  # ceil(load / 4) in whole numbers, without bc: the load is truncated to its integer part first.
  factor=$(( ( ${load%%.*} + 3 ) / 4 ))
  [ "$factor" -lt 1 ] && factor=1
  [ "$factor" -gt 8 ] && factor=8
  printf %s $(( base * factor ))
}

wa_fast_row_exec() { # <seconds> <label> <binary> <db> [-- <env-argument>...]
  local seconds=${1-} label=${2-} bin=${3-} db=${4-}
  shift 4 2>/dev/null || true
  [ "${1-}" = "--" ] && shift
  if [ -z "$bin" ] || [ -z "$db" ]; then
    printf 'watchdog: refused(watchdog_command_missing): no binary/db for %s\n' "${label:-a row}" >&2
    return 2
  fi
  # The watchdog first, env second, the binary last: env cannot exec a function, and a function cannot
  # own a process group it was not started in.
  wa_fast_watchdog "$seconds" "$label" -- env "$@" "$bin" --db "$db"
}

# WHAT A ROW MUST NOT INHERIT: ONE LIST, FOR EVERY KIND OF ROW (mission prove-environment-sees-what-health-sees,
# 02/12). This is the allow-list the Lua rows have had since the node-ops round, moved out of lua_run so the
# contract-check rows can have the same one - they had nothing, and inherited the CALLER's session whole.
#
# MEASURED on 73f94e74 (the release-cuts prove, .git/wa-landing-queue/prove-...-9d7227a8ad9a.log against
# ~/.wasm-agent/main-health/fast-73f94e74ea7d.log): a prove is run by scripts/landing-queue.mjs from an
# orchestrator turn, so its process carries WASM_AGENT_IN_TURN=1, WASM_AGENT_PROVENANCE=orchestrator, the TURN's
# WASM_AGENT_DB and WA_MESH=1; main-health is run by factory/health-loop.sh from a supervisor and carries none of
# them. Fourteen rows were red in the prove and green in health on the same commit for that reason alone
# (measured again by hand: the same four rows, same tree, same binary, only the environment changed -
# mission-verb and wct-query flipped; see scripts/test-prove-environment.sh).
#
# A row that tests one of these variables sets it itself, which is the whole point of an allow-list: the runner
# hands over what the runner owns (its Lua root, its home, its scratch roots) and nothing else.
wa_row_unset_flags() { # -> "-u NAME" per line: every WASM_AGENT_*/WA_MESH* this process carries, except the runner's
  # A deploy caller may target the live install. Rows must resolve their own scratch install.
  if [ "${WA_INSTALL_DIR+x}" = x ]; then printf "%s\n" WA_INSTALL_DIR; fi
  env | sed -n 's/^\(WASM_AGENT_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(WA_MESH[A-Za-z0-9_]*\)=.*/\1/p' |
    grep -vx -e WASM_AGENT_LUA_ROOT -e WASM_AGENT_HOME -e WASM_AGENT_RENDEZVOUS -e WASM_AGENT_RELAY -e WASM_AGENT_MANAGED
}

# One definition of "run this test hermetically", used by the parallel batch AND by the serial retry,
# so the retry measures exactly what the first attempt measured. WA_COMPONENTS_DIR is inside the row's own
# home (see "the components the Lua rows need" above): a component the test installs lands there, and a
# test that never installs one sees an empty directory rather than an unset variable.
lua_run() { # <script> <home>
  local home_native components name upper base env_file
  home_native=$( (command -v cygpath >/dev/null && cygpath -w "$2") || echo "$2")
  components=$( (command -v cygpath >/dev/null && cygpath -w "$2/.wasm-agent/components") || echo "$2/.wasm-agent/components")
  mkdir -p "$2/.wasm-agent/components" 2>/dev/null || true
  # The component this row's own text names, if the runner built it: installed (pinned, with its manifest)
  # into the row's own directory AND handed to the host through the development override the suites read.
  # Both halves are needed and neither is a guess - `WA_<NAME>_COMPONENT_WASM` is the variable the suite's
  # skip message used to print, so the file says which one it needs.
  local -a overrides=()
  if [ -n "${FAST_COMPONENT_SOURCE:-}" ]; then
    for name in $FAST_COMPONENT_NAMES; do
      [ -f "$FAST_COMPONENT_SOURCE/$name.wasm" ] || continue
      upper=$(printf '%s' "$name" | tr '[:lower:]-' '[:upper:]_')
      # Two ways a row names one: the development override its skip message prints, or a declaration line
      # `-- fast-components: outbox whatsapp-index` (# for a shell row) for a row that reaches the
      # component through a capability and has no override of its own to name (28/11 everything-is-a-
      # component moved the outbox, the whatsapp index and the email contracts out of the binary; the rows
      # that send or search kept passing only while the in-process copy existed).
      grep -q "WA_${upper}_COMPONENT_WASM" "$1" 2>/dev/null \
        || grep -Eq "^(--|#) fast-components:(.* )?${name}( |$)" "$1" 2>/dev/null || continue
      cp "$FAST_COMPONENT_SOURCE/$name.json" "$FAST_COMPONENT_SOURCE/$name.wasm" \
         "$FAST_COMPONENT_SOURCE/$name.wasm.sha256" "$2/.wasm-agent/components/" 2>/dev/null || continue
      overrides+=("WA_${upper}_COMPONENT_WASM=$( (command -v cygpath >/dev/null && cygpath -w "$2/.wasm-agent/components/$name.wasm") || echo "$2/.wasm-agent/components/$name.wasm")")
      overrides+=("WA_${upper}_COMPONENT=1")
    done
  fi
  # Every variable this row is given, on ONE line each, for the probe row that checks they arrived
  # (`scripts/test-fast-row-environment.lua`): a variable the runner sets and the row never sees is the
  # failure this table exists to catch, and it is caught from inside the row, not from here.
  # A row is hermetic, and that has to be enforced here rather than trusted in each test: this node's
  # ambient environment exports the operator's real vault (`WASM_AGENT_VAULT_URL=http://192.168.1.27:8765`,
  # `WASM_AGENT_VAULT_DIR=...`), and a row that merely *pins the provider* reaches it. The chain was
  # measured 11/12 on this machine with host.http wrapped: `agent.lua` -> `provider.pin`
  # (`lua/core/provider.lua`) -> `vault.base` -> `vault.status` (`lua/core/vault.lua`, a GET
  # `<url>/status`) - a real HTTP request inside a row whose own header promises "no node, no network".
  # Three rows failed because of it and went green with these variables removed and nothing else
  # changed: test-vault-routing (1 of 6), test-context-usage (line 23: "no actual summary, and no
  # attempted request, at threshold equality") and test-done-gate (20 of 58). A row that needs a vault
  # sets its own (`scripts/test-vault-routing.lua` points WASM_AGENT_VAULT_URL at a stub it starts).
  # The whole credential lane goes, not just the URL: the per-route override and the local store are two
  # more ways for a test to read the machine it happens to run on.
  # And the node's own identity and mode (17/11 on avell: a run started THROUGH a node inherits that node's
  # WASM_AGENT_DB - its real ledger -, WASM_AGENT_IN_TURN, WASM_AGENT_RAW_CODE and WA_MESH; eight rows failed
  # there and passed everywhere else). A row that tests one of these sets it itself.
  # AN ALLOW-LIST, NOT A BLOCK-LIST (item 4 of the node-ops round, #45). The list that used to be here
  # was four variables long and grew one measurement at a time; every name NOT on it reached the row.
  # What a row inherits is therefore computed: EVERY WASM_AGENT_* and WA_MESH* variable in this process
  # goes, except the five the runner itself sets for the row - a short list a reader can check against
  # what the row needs, instead of a list of the leaks somebody happened to notice.
  cleared_flags=()
  while IFS= read -r entry; do [ -n "$entry" ] && cleared_flags+=(-u "$entry"); done < <(wa_row_unset_flags)
  # The names removed travel to the row as WA_FAST_CLEARED, so the contract is checked from inside the
  # node (scripts/test-fast-row-environment.lua) rather than trusted here.
  # An EMPTY array is empty, never one empty word: '${arr[@]:-}' expands its default when the array is
  # empty, so env was asked to run the empty string - exit 127 on any process with no WASM_AGENT_* to
  # clear. The '+${arr[@]}' form below is empty when the array is, and the plain words when it is not.
  # WA_FAST_CLEARED IS FAST.SH'S, NOT OURS (review r3 MUST 1 of the hygiene split, and B's allow-list
  # needs both facts at once). Two rows disagree on the surface and agree underneath:
  #   * scripts/lib/fast-row-exec.sh must CLEAR by what this process actually carries - an allow-list,
  #     because a block-list grows one measurement at a time and lets the next leak through (B,
  #     test-build-status.lua asserts the scan and the grep -vx that make it an allow-list);
  #   * WA_FAST_CLEARED, the TABLE the row reads, is fast.sh's own list and must be passed through
  #     UNCHANGED - recomputing it here made it empty on a clean process and named only the one ambient
  #     variable otherwise, so the probe row either errored or passed without checking a vault variable
  #     (test-fast-row-cleared.sh asserts the pass-through).
  # So: the flags below are computed, the exported table is not.

  # THE TABLE IS WRITTEN AFTER THE CLEARED LIST, NOT BEFORE (measured 19/11 on this branch: the table was
  # built above this point, so it recorded the PREVIOUS row's WA_FAST_CLEARED and the probe row read an
  # empty list for the very variables it exists to report). Every value in the table must be final at the
  # moment it is written; the order is the guarantee.
  base=$(basename "$1")
  # A ROW'S SCRATCH ROOT IS ITS OWN (measured 02/12, mission three-flakies-at-the-source). WA_TEST_ROOT was ONE
  # directory for every row of the run, and a row that treats the root it was handed as its own scratch deletes
  # the scratch of every row running beside it. The victims of that never fail on their own line: nodes-probe-real
  # answered "lua/core/memory.lua:440: disk I/O error" from a ledger whose directory was gone,
  # nodes-probe-not-attached lost its stub between cp and node, mission-amend answered ENOENT from mkdtemp on the
  # root itself. Created here, under the run's root, so no row can reach another's however it cleans up.
  local row_root='' root_why=''
  # NEVER A STALE ONE: run_lua reads ROW_SCRATCH_ROOT on a failed row, so the fail-closed return below must not leave
  # the PREVIOUS row's root there to be named as this row's evidence.
  ROW_SCRATCH_ROOT=''
  mkdir -p "$FAST_WORK/rows" 2>/dev/null || root_why="cannot make the run's rows directory"
  if [ -z "$root_why" ]; then
    row_root=$(mktemp -d "$FAST_WORK/rows/$base.XXXXXX" 2>/dev/null) || { row_root=''; root_why='mktemp answered nothing'; }
  fi
  # IT FAILS CLOSED (planner amendment 2026-12-02T14:55:12Z): there is NO fallback to the shared root. Handing a row
  # the root the whole run shares is the defect this runner owns - the eight rows that deleted a sibling's scratch
  # were given exactly that - so a row whose own directory cannot be made is NOT RUN. It says so in the machine's
  # own words: `mkdir -p ... -> nil` is wa_environment_reason's signature (scripts/lib/fast-environment.sh), so the
  # row is recorded as the machine, retried once serially, and never as a verdict about the code.
  if [ -n "$root_why" ]; then
    printf 'the row was not run: mkdir -p %s -> nil (%s), and a row is never given the root the whole run shares\n' \
      "$FAST_WORK/rows/$base.XXXXXX" "$root_why"
    return 1
  fi
  # The caller (run_lua) reads this to keep a FAILED row's root as evidence; a passing row's root is removed below.
  ROW_SCRATCH_ROOT=$row_root
  env_file=$(native "$FAST_WORK/env/$base.env")
  mkdir -p "$FAST_WORK/env" 2>/dev/null || true
  {
    printf 'WASM_AGENT_LUA_ROOT=%s\n' "$FAST_ROOT"
    printf 'WASM_AGENT_HOME=%s\n' "$home_native"
    printf 'WA_COMPONENTS_DIR=%s\n' "$components"
    printf 'WA_FAST_COMPONENT_SOURCE=%s\n' "${FAST_COMPONENT_SOURCE:-}"
    printf 'WASM_AGENT_RENDEZVOUS=\n'
    printf 'WASM_AGENT_RELAY=\n'
    printf 'WASM_AGENT_MANAGED=0\n'
    printf 'WA_SCRIPT=%s\n' "$1"
    for name in "${overrides[@]}"; do printf '%s\n' "$name"; done
    printf 'WA_FAST_CLEARED=%s\n' "$WA_FAST_CLEARED"
    printf 'WA_FAST_ROW_ENV=%s\n' "$env_file"
    # The binary this run is about, for a row that has to run it as a program of its own rather than as the
    # node it is already inside (`scripts/test-release-sign.lua` asks it to verify the same six releases the
    # shell verifier is judged by). Native path, like every other path handed to a row.
    printf 'WA_FAST_BIN=%s\n' "$FAST_BIN"
    printf 'WA_TEST_ROOT=%s\n' "$row_root"
  } > "$env_file" 2>/dev/null || true
  # The row: the watchdog outermost (it owns the process group), env second (it builds the row's
  # environment), the binary last. MEASURED 19/11: this ended in 'env ... wa_fast_watchdog ...', and env
  # execs a PROGRAM, never a shell function - exit 127, no row reached the node. The order, and why, is
  # in scripts/lib/fast-row-exec.sh; scripts/test-fast-watchdog.sh runs a row through it.
  wa_fast_row_exec "$(wa_fast_row_seconds)" "$base" "$FAST_BIN" "$2/t.db" -- \
    ${cleared_flags[@]+"${cleared_flags[@]}"} \
    ${overrides[@]+"${overrides[@]}"} \
    WASM_AGENT_LUA_ROOT="$FAST_ROOT" WASM_AGENT_HOME="$home_native" \
    WA_COMPONENTS_DIR="$components" WA_FAST_COMPONENT_SOURCE="$FAST_COMPONENT_SOURCE" \
    WA_FAST_ROW_ENV="$env_file" WA_FAST_CLEARED="$WA_FAST_CLEARED" WA_FAST_BIN="$FAST_BIN" \
    WA_TEST_ROOT="$row_root" \
    WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= WASM_AGENT_MANAGED=0 WA_SCRIPT="$1"
  local rc=$?
  # THE ROW'S OWN ROOT IS REMOVED WHEN THE ROW ENDS (planner amendment 2026-12-02T14:55:12Z), pass or fail: it is
  # this row's alone, nobody else reads it, and 465 of them per run have no reason to wait for the run's cleanup. A
  # FAILED row's root is kept as EVIDENCE and only as evidence - run_lua names it in the row's log and the keeper
  # (wa_fast_keep_failed_logs, scripts/fast.sh) copies it out exactly as it copies any directory a row keeps for
  # diagnosis, before the run's work dir goes.
  if [ "$rc" = 0 ]; then
    rm -rf "$row_root" 2>/dev/null || true
    ROW_SCRATCH_ROOT=''
  fi
  return "$rc"
}
