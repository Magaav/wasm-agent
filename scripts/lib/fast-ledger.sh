#!/usr/bin/env bash
# THE LEDGER'S SEAM IN THE FAST PATH (06/12): a row that passed is not run again while its inputs are unchanged.
#
# WHY. Victor 06/12: "if one thing should not run twice while one time is enough, cut that out". A proof, the
# health run beside the landing and the release gate each ran the same row on the same inputs. With WA_LEDGER=1
# the runner asks scripts/ledger's `wa-ledger check` before a row and, when the row ran and passed, records what
# it really read with `wa-ledger store`. One store for every worktree (<home>/.wasm-agent/ledger), so a verdict
# made in a proof is a HIT on main.
#
# IT IS THE DEFAULT (06/12, after the deliberate-break test: 11 rows broke, all 11 had RUN, 0 verdicts came
# from the store). WA_LEDGER=0 is the way out, and it is exactly the runner as it was.
#
# WHAT IS NEVER TAKEN FROM THE LEDGER: a row that failed, a row that printed SKIP, a row that measures the machine
# rather than the tree (check_alone), and every row when the recorder cannot be built here.
#
# Sourced by scripts/fast.sh. Needs: ROOT, and - before wa_ledger_prepare - the binary the rows run and the run's
# scratch directory.

# ON unless WA_LEDGER=0 says otherwise: a stored verdict is a pass already measured on exactly these inputs.
wa_ledger_on() { [ "${WA_LEDGER:-1}" = 1 ] && [ -n "${WA_LEDGER_TOOL:-}" ]; }

# THE ROWS THE RUN'S OWN CORRECTNESS RESTS ON ALWAYS RUN. The environment probe is read back by a check
# (`fast-row-environment`: "the probe row passed without confirming the table it was given"), and a ledger line in
# its place is exactly the silent pass that check exists to refuse - it went red on the first measured run.
wa_ledger_never_lua() { # <script> -> 0 when this Lua row is never taken from the ledger
  case "$(basename "$1")" in test-fast-row-environment.lua) return 0 ;; esac
  return 1
}

# Build the two instruments once per version of their sources, outside every tree, and export what the rows need.
wa_ledger_prepare() { # <binary the rows run> <run scratch> [more ignored prefixes...]
  [ "${WA_LEDGER:-1}" = 1 ] || return 0
  # A RUN INSIDE A ROW IS NOT A SECOND LEDGER (measured 06/12: prove-environment starts a fast path of its own, and
  # its rows were recorded against the outer run's scratch). The outer row is the unit; what it starts just runs.
  if [ -n "${WA_LEDGER_TOOL:-}" ] || [ -n "${WA_TRACE_FILE:-}" ]; then WA_LEDGER=0; export WA_LEDGER; return 0; fi
  local bin=$1 src="$ROOT/scripts/ledger" key dir; shift
  export WA_LEDGER_STORE="${WA_LEDGER_STORE:-${WASM_AGENT_HOME:-$HOME}/.wasm-agent/ledger}"
  if [ ! -f "$src/src/main.rs" ] || [ ! -f "$src/trace/watrace.c" ]; then
    echo "fast: ledger OFF: scripts/ledger is not in this tree"; WA_LEDGER=0; return 0
  fi
  key=$(cat "$src/src/main.rs" "$src/trace/watrace.c" | sha256sum | cut -c1-16)
  dir="$WA_LEDGER_STORE/bin/$key"
  if [ ! -x "$dir/wa-ledger" ] || [ ! -f "$dir/watrace.so" ]; then
    mkdir -p "$dir" 2>/dev/null
    if ! { gcc -O2 -fPIC -shared -o "$dir/watrace.so.$$" "$src/trace/watrace.c" -ldl 2>"$dir/build.log" \
           && rustc -O --edition 2021 -o "$dir/wa-ledger.$$" "$src/src/main.rs" 2>>"$dir/build.log" \
           && mv "$dir/watrace.so.$$" "$dir/watrace.so" && mv "$dir/wa-ledger.$$" "$dir/wa-ledger"; }; then
      echo "fast: ledger OFF: its instruments do not build here ($dir/build.log); every row runs"
      rm -f "$dir/watrace.so.$$" "$dir/wa-ledger.$$"; WA_LEDGER=0; return 0
    fi
  fi
  export WA_LEDGER WA_LEDGER_TOOL="$dir/wa-ledger" WA_LEDGER_TRACER="$dir/watrace.so" WA_LEDGER_TREE="$ROOT"
  # The journal is append-only and shared; the run's own slice starts at this line.
  if [ -f "$WA_LEDGER_STORE/journal.tsv" ]; then wc -l < "$WA_LEDGER_STORE/journal.tsv" > "${FAST_WORK:-/dev/null}/ledger.start" 2>/dev/null || true; else printf 0 > "${FAST_WORK:-/dev/null}/ledger.start" 2>/dev/null || true; fi
  # What no path can say. The runner decides how a row is started, so a change to the runner is a change to
  # every row. The binary runs from a scratch path, so it is named by what it was BUILT FROM - and in two parts,
  # because it embeds the Lua tree and so every Lua edit is a new binary (measured 06/12: one module changed and
  # 366 rows ran again on "bin changed"):
  #   bin      = the compiled inputs and the embedded files that are not Lua (scripts/lib/node-binaries.sh, the
  #              classification releases and deploys already trust). Every row.
  #   embedded = the binary's own bytes. Only a row in which a `wa` process ran WITHOUT opening the tree's Lua,
  #              that is, on the copy inside the binary (wa-ledger decides it from the trace).
  # A tree with uncommitted changes has no commit to digest, so there the bytes are the key for every row.
  WA_LEDGER_EMBEDDED_SHA=$(sha256sum "$bin" 2>/dev/null | cut -d' ' -f1)
  WA_LEDGER_BIN_SHA=$WA_LEDGER_EMBEDDED_SHA
  if [ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no 2>/dev/null | head -1)" ] \
     && . "$ROOT/scripts/lib/node-binaries.sh" 2>/dev/null && command -v wa_compiled_inputs_digest >/dev/null 2>&1; then
    local compiled notes roots
    compiled=$(wa_compiled_inputs_digest "$ROOT" HEAD 2>/dev/null) || compiled=''
    roots=$(wa_embedded_roots "$ROOT" HEAD 2>/dev/null | grep -v '^lua/' | tr '\n' ' ') || roots=''
    # shellcheck disable=SC2086
    notes=$(git -C "$ROOT" ls-tree -r HEAD -- $roots 2>/dev/null | sha256sum | cut -d' ' -f1)
    if [ -n "$compiled" ] && [ -n "$roots" ]; then
      WA_LEDGER_BIN_SHA=$(printf 'compiled=%s\nnotes=%s\n' "$compiled" "$notes" | sha256sum | cut -d' ' -f1)
    fi
  fi
  export WA_LEDGER_EMBEDDED_SHA
  WA_LEDGER_RUNNER_SHA=$(cat "$ROOT/scripts/fast.sh" "$ROOT"/scripts/lib/fast-*.sh 2>/dev/null | sha256sum | cut -d' ' -f1)
  export WA_LEDGER_BIN_SHA WA_LEDGER_RUNNER_SHA
  WA_LEDGER_IGNORES=''
  local prefix; for prefix in "$@" "${CARGO_TARGET_DIR:-}" "${WASM_AGENT_HOME:-$HOME}/.wasm-agent/build"; do [ -n "$prefix" ] && WA_LEDGER_IGNORES="$WA_LEDGER_IGNORES$prefix"$'\n'; done
  export WA_LEDGER_IGNORES
  mkdir -p "$1/ledger-trace" 2>/dev/null; export WA_LEDGER_TRACES="$1/ledger-trace"
  echo "fast: ledger ON: store $WA_LEDGER_STORE, instruments $key"
}

# Exit 0 and one line on stdout when the row need not run.
wa_ledger_check() { # <row name>
  "$WA_LEDGER_TOOL" check --tree "$WA_LEDGER_TREE" --name "$1" \
    --input "bin=$WA_LEDGER_BIN_SHA" --input "runner=$WA_LEDGER_RUNNER_SHA" \
    --embedded "embedded=$WA_LEDGER_EMBEDDED_SHA" 2>/dev/null
}

# The file the recorder writes for this row; empty when the ledger is off.
wa_ledger_trace_file() { # <row name>
  wa_ledger_on || return 0
  local file="$WA_LEDGER_TRACES/$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_').$$.$RANDOM"
  rm -f "$file" 2>/dev/null; printf '%s' "$file"
}

wa_ledger_store() { # <row name> <trace file> <milliseconds>
  [ -n "${2:-}" ] || return 0
  local -a ignore=(); local prefix
  while IFS= read -r prefix; do [ -n "$prefix" ] && ignore+=(--ignore "$prefix"); done <<< "${WA_LEDGER_IGNORES:-}"
  "$WA_LEDGER_TOOL" store --tree "$WA_LEDGER_TREE" --name "$1" \
    --input "bin=$WA_LEDGER_BIN_SHA" --input "runner=$WA_LEDGER_RUNNER_SHA" \
    --embedded "embedded=$WA_LEDGER_EMBEDDED_SHA" "${ignore[@]}" \
    --trace "$2" --seconds "$(awk -v ms="${3:-0}" 'BEGIN { printf "%.3f", ms / 1000 }')" >/dev/null 2>&1
  rm -f "$2" 2>/dev/null
  return 0
}
