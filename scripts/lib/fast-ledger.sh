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
  # Even disabled/nested runners must not consume the parent proof's diagnostics.
  unset WA_LEDGER_SHADOW_DIR WA_LEDGER_SHADOW_KEY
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
  # THE TRACER MUST NOT BREAK THE BINARY IT WATCHES (golden path 12/12). Measured on Ubuntu 24.04 (glibc 2.39): every
  # wa run under LD_PRELOAD=watrace.so died with SIGSEGV, so 518 of 525 rows read red in 59 s - each one the
  # instrument's, none the branch's. One probe of this run's binary under the tracer; a crash turns the ledger off
  # for the run, by name, and every row runs exactly as it would without it.
  local probe_trace probe_rc=0
  probe_trace=$(mktemp "${TMPDIR:-/tmp}/wa-ledger-probe.XXXXXX" 2>/dev/null) || probe_trace=/dev/null
  WA_TRACE_FILE="$probe_trace" LD_PRELOAD="$dir/watrace.so" "$bin" --version >/dev/null 2>&1 || probe_rc=$?
  [ "$probe_trace" = /dev/null ] || rm -f "$probe_trace"
  if [ "$probe_rc" -ge 128 ]; then
    echo "fast: ledger OFF: the binary dies under its tracer here (exit $probe_rc for '$bin --version' with $dir/watrace.so); every row runs"
    WA_LEDGER=0; return 0
  fi
  export WA_LEDGER WA_LEDGER_TOOL="$dir/wa-ledger" WA_LEDGER_TRACER="$dir/watrace.so" WA_LEDGER_TREE="$ROOT"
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
  # Keep the full bin key. Also name its parts so a miss identifies the source
  # of the invalidation, including transitions to or from the byte fallback.
  WA_LEDGER_BIN_MODE=bytes WA_LEDGER_COMPILED=none WA_LEDGER_NOTES=none
  if [ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no 2>/dev/null | head -1)" ] \
     && . "$ROOT/scripts/lib/node-binaries.sh" 2>/dev/null && command -v wa_compiled_inputs_digest >/dev/null 2>&1; then
    local compiled notes roots
    compiled=$(wa_compiled_inputs_digest "$ROOT" HEAD 2>/dev/null) || compiled=''
    roots=$(wa_embedded_roots "$ROOT" HEAD 2>/dev/null | grep -v '^lua/' | tr '\n' ' ') || roots=''
    # shellcheck disable=SC2086
    notes=$(git -C "$ROOT" ls-tree -r HEAD -- $roots 2>/dev/null | sha256sum | cut -d' ' -f1)
    if [ -n "$compiled" ] && [ -n "$roots" ]; then
      WA_LEDGER_BIN_MODE=tree WA_LEDGER_COMPILED=$compiled WA_LEDGER_NOTES=$notes
      WA_LEDGER_BIN_SHA=$(printf 'compiled=%s\nnotes=%s\n' "$compiled" "$notes" | sha256sum | cut -d' ' -f1)
    fi
  fi
  export WA_LEDGER_EMBEDDED_SHA WA_LEDGER_BIN_MODE WA_LEDGER_COMPILED WA_LEDGER_NOTES
  # THE RUNNER IS ITS CODE, NOT ITS PROSE OR ITS ROW LIST (11/12). Keyed on the whole text of fast.sh and
  # fast-*.sh, every comment and every added check reset the store for every row: all 200 main commits that
  # touched those files Nov 11 to Dec 11 did, and a reset costs about 4 min a run (measured 11/12: 10 rows from
  # the store vs 481). Comments, blank lines and `check <name> ...` lines are left out of the runner key; each
  # check is keyed on its own line(s) instead (wa_ledger_row_key), so editing one check reruns that check only.
  # Measured on the same 200 commits: 133 still change the key. Any other line of code still resets every row.
  WA_LEDGER_RUNNER_SHA=$(for f in "$ROOT/scripts/fast.sh" "$ROOT"/scripts/lib/fast-*.sh; do wa_ledger_runner_code "$f"; done 2>/dev/null | sha256sum | cut -d' ' -f1)
  WA_LEDGER_ROW_KEYS="$1/ledger-row-keys.tsv"
  wa_ledger_row_keys "$ROOT/scripts/fast.sh" > "$WA_LEDGER_ROW_KEYS" 2>/dev/null || : > "$WA_LEDGER_ROW_KEYS"
  export WA_LEDGER_BIN_SHA WA_LEDGER_RUNNER_SHA WA_LEDGER_ROW_KEYS
  WA_LEDGER_IGNORES=''
  local prefix; for prefix in "$@" "${CARGO_TARGET_DIR:-}" "${WASM_AGENT_HOME:-$HOME}/.wasm-agent/build"; do [ -n "$prefix" ] && WA_LEDGER_IGNORES="$WA_LEDGER_IGNORES$prefix"$'\n'; done
  # The staged Lua copy (fast_binary_stage_lua, which runs before this) is recorded as the tree's own files; the
  # directory it sits in says nothing about the tree.
  WA_LEDGER_LUA_COPY=''
  if [ -n "${FAST_LUA_TREE:-}" ] && [ -d "$FAST_LUA_TREE" ]; then
    WA_LEDGER_LUA_COPY=$FAST_LUA_TREE
    [ -n "${FAST_LUA_TREE_DIR:-}" ] && WA_LEDGER_IGNORES="$WA_LEDGER_IGNORES$FAST_LUA_TREE_DIR"$'\n'
  fi
  export WA_LEDGER_IGNORES WA_LEDGER_LUA_COPY
  mkdir -p "$1/ledger-trace" 2>/dev/null; export WA_LEDGER_TRACES="$1/ledger-trace"
  wa_ledger_shadow_prepare "$src" "$1"
  echo "fast: ledger ON: store $WA_LEDGER_STORE, instruments $key"
}

# One projection for the proof. No graph, dirty tree, missing tools or unknown
# environment means no prediction, never a weaker check. No shared journal.
wa_ledger_shadow_prepare() {
  unset WA_LEDGER_SHADOW_KEY WA_LEDGER_SHADOW_DIR
  [ "${WA_LEDGER_SHADOW:-1}" = 1 ] && [ "$WA_LEDGER_BIN_MODE" = tree ] || return 0
  local stamp
  if stamp=$(cd "$ROOT" && timeout 8 python3 -IB "$1/shadow.py" "$2/env.tsv" 2>/dev/null) &&
      [[ $stamp =~ ^[0-9a-f]{64}:[0-9a-f]{64}$ ]] && mkdir -p "$2/ledger-shadow"; then
    export WA_LEDGER_SHADOW_KEY=$stamp WA_LEDGER_SHADOW_DIR="$2/ledger-shadow"
  else
    echo 'fast: ledger shadow unavailable; no predictions' >&2
  fi
  return 0
}

# The runner's code: a script with its full-line comments, blank lines and check lines left out. A heredoc's
# body is code whatever it looks like, so it is kept whole.
wa_ledger_runner_code() { # <script>
  awk '
    BEGIN { tag = ""; cont = 0 }
    tag != "" { print; if ($0 == tag) tag = ""; next }
    cont { cont = ($0 ~ /\\$/); next }
    /^[ \t]*#/ || /^[ \t]*$/ { next }
    /^[ \t]*([A-Za-z_][A-Za-z0-9_]*=[^ \t]*[ \t]+)*check(_alone)?[ \t]/ { cont = ($0 ~ /\\$/); next }
    { print
      if (match($0, /<<-?[ \t]*[\047"]?[A-Za-z_][A-Za-z0-9_]*[\047"]?/) && $0 !~ /<<</) {
        t = substr($0, RSTART, RLENGTH); sub(/^<<-?[ \t]*/, "", t); gsub(/[\047"]/, "", t); tag = t } }
  ' "$1"
}

# One line per check name: `<name>\t<sha256 of every line that starts it>`. The line carries the command and the
# variables set for it, so a change to either reruns that check and no other.
wa_ledger_row_keys() { # <script>
  awk '
    cont { text[name] = text[name] $0 "\n"; cont = ($0 ~ /\\$/); next }
    /^[ \t]*([A-Za-z_][A-Za-z0-9_]*=[^ \t]*[ \t]+)*check(_alone)?[ \t]/ {
      line = $0; sub(/^[ \t]*([A-Za-z_][A-Za-z0-9_]*=[^ \t]*[ \t]+)*check(_alone)?[ \t]+/, "", line)
      split(line, w, /[ \t]+/); name = w[1]
      if (!(name in text)) order[++n] = name
      text[name] = text[name] $0 "\n"; cont = ($0 ~ /\\$/) }
    END { for (i = 1; i <= n; i++) printf "%s\t%s", order[i], text[order[i]] "\001" }
  ' "$1" | while IFS= read -r -d $'\001' entry; do
    printf '%s\t%s\n' "${entry%%$'\t'*}" "$(printf '%s' "${entry#*$'\t'}" | sha256sum | cut -d' ' -f1)"
  done
}

# The row's own key: a check's line, looked up by name. A check no line names (started from a variable, say) is
# keyed on the whole of fast.sh, which is what every row was keyed on before.
wa_ledger_row_key() { # <row name>
  case "$1" in
    check:*) local k; k=$(awk -F'\t' -v n="${1#check:}" '$1 == n { print $2; exit }' "${WA_LEDGER_ROW_KEYS:-/dev/null}" 2>/dev/null)
             [ -n "$k" ] || k=$(sha256sum "$WA_LEDGER_TREE/scripts/fast.sh" 2>/dev/null | cut -d' ' -f1)
             printf '%s' "$k" ;;
    *) printf 'none' ;;
  esac
}

# A failed attempt may have an older green in the shared ledger. Keep negative
# evidence per worktree. These tickets can force work, never grant a pass.
wa_retry_prepare() { # <worktree git dir> <run dir> <selected Lua rows>
  local file row key
  export WA_REDS="$1/wa-fast-reds" WA_RETRY="$2/retry"
  mkdir -p "$WA_REDS" "$WA_RETRY" || return 1
  : > "$2/priority" || return 1
  for file in "$WA_REDS"/red-??????????; do
    [ -f "$file" ] || continue
    IFS= read -r row < "$file" || continue
    case "$row" in
      lua:scripts/*) printf '%s\n' "${row#lua:}" >> "$2/priority" || return 1 ;;
      check:*) ;;
      *) continue ;;
    esac
    key=${row//\//%}
    printf '%s\n' "${file##*/}" >> "$WA_RETRY/$key" || return 1
  done
  # Stable partition of the existing plan. A stale ticket cannot add or drop a row.
  if [ -s "$2/priority" ]; then
    awk 'NR==FNR {red[$0]=1; next}
      $0=="scripts/test-fast-row-environment.lua" {print; next}
      $0 in red {first[++n]=$0; next} {rest[++m]=$0}
      END {for(i=1;i<=n;i++) print first[i]; for(i=1;i<=m;i++) print rest[i]}' \
      "$2/priority" "$3" > "$2/reordered" && mv "$2/reordered" "$3" || return 1
  fi
}

wa_retry_red() {
  local ticket
  ticket=$(mktemp "$WA_REDS/.new-XXXXXXXXXX") || return 1
  printf '%s\n' "$1" > "$ticket" && mv "$ticket" "$WA_REDS/red-${ticket##*new-}" || return 1
  wa_retry_clear "$1"
}

wa_retry_clear() {
  local ticket list="${WA_RETRY:-}/${1//\//%}"
  [ -n "${WA_RETRY:-}" ] && [ -f "$list" ] || return 0
  # A concurrent run's newer failure is absent from our snapshot.
  while IFS= read -r ticket; do
    [[ $ticket =~ ^red-[a-zA-Z0-9]{10}$ ]] && rm -f -- "$WA_REDS/$ticket"
  done < "$list"
}

# Exit 0 and one line on stdout when the row need not run.
# Only coordinate cold rows. The file is a rendezvous, NEVER evidence: even
# the first lock holder rechecks its own tree (a peer may just have finished).
# On timeout, no flock, or a forced retry, execute normally. The caller owns
# flight_fd in its shell, not in the ledger lookup's command substitution.
wa_ledger_flight() {
  local key file
  [ -n "${WA_LEDGER_STORE:-}" ] && command -v flock >/dev/null || return 1
  if [ -n "${WA_RETRY:-}" ] && [ -f "$WA_RETRY/${1//\//%}" ]; then return 1; fi
  key=$(printf '%s\0' "$1" "$WA_LEDGER_RUNNER_SHA" "$WA_LEDGER_BIN_SHA" "$WA_LEDGER_EMBEDDED_SHA" | sha256sum) || return 1
  file="$WA_LEDGER_STORE/flight/${key%% *}"
  mkdir -p "$WA_LEDGER_STORE/flight" 2>/dev/null || return 1
  { exec {flight_fd}>>"$file"; } 2>/dev/null || return 1
  if ! flock -w 15 "$flight_fd" 2>/dev/null; then
    exec {flight_fd}>&-
    flight_fd=''
    return 1
  fi
  # A recheck supersedes the first lookup, even on an unreadable second result.
  if [ -n "${ledger_attempt:-}" ]; then ledger_attempt=$BASHPID.$RANDOM$RANDOM; fi
  if ledger_line=$(wa_ledger_check "$1"); then
    wa_ledger_release
    return 0
  fi
  return 1
}

wa_ledger_release() {
  [ -n "${flight_fd:-}" ] || return 0
  # Unlock explicitly: a row may have spawned a longer lived child.
  flock -u "$flight_fd" 2>/dev/null || :
  exec {flight_fd}>&-
  flight_fd=''
}

wa_ledger_check() { # <row name>
  if [ -n "${WA_RETRY:-}" ] && [ -f "$WA_RETRY/${1//\//%}" ]; then
    echo "ledger: MISS $1 - failed in a previous attempt"
    return 1
  fi
  WA_LEDGER_LOOKUP="${ledger_attempt:-}" "$WA_LEDGER_TOOL" check --tree "$WA_LEDGER_TREE" --name "$1" \
    --input "artifact-mode=${WA_LEDGER_BIN_MODE:-unknown}" --input "artifact-sources=${WA_LEDGER_COMPILED:-unknown}" \
    --input "artifact-non-lua-embeds=${WA_LEDGER_NOTES:-unknown}" \
    --input "bin=$WA_LEDGER_BIN_SHA" --input "runner=$WA_LEDGER_RUNNER_SHA" --input "row=$(wa_ledger_row_key "$1")" \
    --embedded "embedded=$WA_LEDGER_EMBEDDED_SHA" 2>/dev/null
}

# The file the recorder writes for this row; empty when the ledger is off.
wa_ledger_trace_file() { # <row name>
  wa_ledger_on || return 0
  local file="$WA_LEDGER_TRACES/$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_').${ledger_attempt:-$$.$RANDOM}"
  # Both ordinary lookup and single-flight recheck have already missed here.
  # stdout of this function is the recorder path, NEVER a shadow verdict.
  if [ -n "${WA_LEDGER_SHADOW_DIR:-}" ] && [[ $1 =~ ^lua:scripts/test-[a-zA-Z0-9_.-]{1,140}\.lua$ ]] &&
      [ -n "${WA_RETRY:-}" ] && [ ! -f "$WA_RETRY/${1//\//%}" ]; then
    # Bind the final verdict to this attempt, not just the row name. A
    # crashed, timed-out or retried worker cannot leave a partial prediction.
    local target="$WA_LEDGER_SHADOW_DIR/${file##*/}"
    timeout 2 "$WA_LEDGER_TOOL" shadow --tree "$WA_LEDGER_TREE" --name "$1" \
      2>/dev/null > "$target.tmp" && mv "$target.tmp" "$target" || :
  fi
  rm -f "$file" 2>/dev/null; printf '%s' "$file"
}

wa_ledger_store() { # <row name> <trace file> <milliseconds>
  [ -n "${2:-}" ] || return 0
  local -a ignore=(); local prefix
  while IFS= read -r prefix; do [ -n "$prefix" ] && ignore+=(--ignore "$prefix"); done <<< "${WA_LEDGER_IGNORES:-}"
  # The staged Lua (fast-binary.sh) is read as the tracked files it was copied from: see --alias in the ledger.
  [ -n "${WA_LEDGER_LUA_COPY:-}" ] && ignore+=(--alias "$WA_LEDGER_LUA_COPY=$WA_LEDGER_TREE")
  "$WA_LEDGER_TOOL" store --tree "$WA_LEDGER_TREE" --name "$1" \
    --input "artifact-mode=${WA_LEDGER_BIN_MODE:-unknown}" --input "artifact-sources=${WA_LEDGER_COMPILED:-unknown}" \
    --input "artifact-non-lua-embeds=${WA_LEDGER_NOTES:-unknown}" \
    --input "bin=$WA_LEDGER_BIN_SHA" --input "runner=$WA_LEDGER_RUNNER_SHA" --input "row=$(wa_ledger_row_key "$1")" \
    --embedded "embedded=$WA_LEDGER_EMBEDDED_SHA" "${ignore[@]}" \
    --trace "$2" --seconds "$(awk -v ms="${3:-0}" 'BEGIN { printf "%.3f", ms / 1000 }')" >/dev/null 2>&1 &&
    wa_retry_clear "$1"
  rm -f "$2" 2>/dev/null
  return 0
}
