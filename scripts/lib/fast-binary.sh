#!/usr/bin/env bash
# Which `wa` the fast path runs, and how it knows (11/11).
#
# The measured failure this replaces: on a lane worktree, `scripts/fast.sh` looked for a binary in this
# order - `command -v wa`, `$HOME/.local/bin/wa`, `$ROOT/rust/target/release/wa` - and on this node
# `~/.local/bin/wa` is a symlink into the CANONICAL checkout's target dir. Three sessions lost work to
# it (whatsapp.log, cli.log, codemode.log): the rows ran another commit's node, one of them green,
# against a tree whose edits were never loaded. Nothing said which binary ran.
#
# The rule now: the tree's own binary, or a named refusal.
#   * The first line of every fast run names the binary, its build commit, this tree's commit, and the
#     verdict - `fresh`, `stale`, or `unknown` - so a skew can never be silent again.
#   * `$ROOT/rust/target/release/wa` wins over anything on PATH. When it is missing or stale it is
#     BUILT (stamped with the tree's commit, with the prepared code-mode assets when they exist), so
#     the rows test this tree; when it cannot be built the run fails fast by name instead of grading
#     another commit.
#   * An explicit `WA_BIN` is still authoritative - a caller who names a binary has chosen it - and the
#     banner says so.
#   * Rows that need more than a working node (the code-mode ones need the embedded QuickJS assets) are
#     named when the chosen binary does not have them.
#
# `fast.sh --binary` prints the resolution and exits; it is what `scripts/test-fast-binary.mjs` drives.

# A probe that answers with the binary's own identity. `host.runtime_info()` is already a JSON object
# (rust/wa-capabilities/src/host.rs) and `host.quickjs` is present only when the code-mode assets were
# embedded, so this needs no module beyond the binary itself.
fast_binary_probe_script() {
  cat <<'LUA'
print(host.runtime_info())
print('quickjs=' .. (host.quickjs and '1' or '0'))
LUA
}

# fast_binary_probe <path> -> sets FAST_BIN_COMMIT FAST_BIN_TREE FAST_BIN_SHA FAST_BIN_PATH
#                             FAST_BIN_CODEMODE; returns 1 when the binary cannot answer.
fast_binary_probe() {
  local bin=$1 dir out
  FAST_BIN_COMMIT=''; FAST_BIN_TREE=''; FAST_BIN_SHA=''; FAST_BIN_PATH=''; FAST_BIN_CODEMODE='unknown'
  [ -n "$bin" ] && [ -x "$bin" ] || return 1
  dir=$(mktemp -d "${TMPDIR:-/tmp}/wa-binprobe-XXXXXX" 2>/dev/null) || return 1
  fast_binary_probe_script > "$dir/identity.lua"
  # `timeout` is coreutils: present on Linux and in MSYS, absent on a bare busybox. A probe that hangs
  # would hang the fast path, so run it unbounded only where the guard does not exist.
  local guard=''
  command -v timeout >/dev/null 2>&1 && guard=timeout
  out=$(env -u WASM_AGENT_LUA_ROOT -u WASM_AGENT_VAULT_URL -u WASM_AGENT_VAULT_DIR \
      -u WASM_AGENT_VAULT_KEYSTORE -u WASM_AGENT_VAULT_PASSPHRASE \
      WASM_AGENT_HOME="$dir/home" WASM_AGENT_DB="$dir/probe.db" \
      WA_SCRIPT="$dir/identity.lua" WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= WASM_AGENT_MANAGED=0 \
      ${guard:+"$guard" 60} "$bin" --db "$dir/probe.db" 2>/dev/null)
  local status=$?
  rm -rf "$dir"
  [ "$status" = 0 ] || return 1
  FAST_BIN_COMMIT=$(printf '%s' "$out" | sed -n 's/.*"build_source_commit":"\([^"]*\)".*/\1/p' | head -1)
  FAST_BIN_TREE=$(printf '%s' "$out" | sed -n 's/.*"build_source_tree":"\([^"]*\)".*/\1/p' | head -1)
  FAST_BIN_SHA=$(printf '%s' "$out" | sed -n 's/.*"binary_sha256":"\([^"]*\)".*/\1/p' | head -1)
  FAST_BIN_PATH=$(printf '%s' "$out" | sed -n 's/.*"binary_path":"\([^"]*\)".*/\1/p' | head -1)
  case "$(printf '%s' "$out" | sed -n 's/^quickjs=\(.*\)$/\1/p' | head -1)" in
    1) FAST_BIN_CODEMODE=yes ;;
    0) FAST_BIN_CODEMODE=no ;;
    *) FAST_BIN_CODEMODE=unknown ;;
  esac
  [ -n "$FAST_BIN_PATH" ] || FAST_BIN_PATH=$bin
  return 0
}

# <build commit> <head> -> 0 when a binary built at the first has this tree's COMPILED AND EMBEDDED inputs,
# 1 otherwise or when either cannot be hashed (fail closed: a binary nobody can place is not this tree's).
#
# This is the same digest a deploy and a release compare (scripts/lib/node-binaries.sh,
# wa_compiled_inputs_digest), asked from the fast path's end - one definition, so a row, a prove and a
# publish cannot disagree about whether two commits need the same bytes.
fast_binary_inputs_match() {
  local build="$1" head="$2" digest_build digest_head
  [ -n "$build" ] && [ -n "$head" ] || return 1
  git -C "$ROOT" cat-file -e "$build^{commit}" 2>/dev/null || return 1
  . "$ROOT/scripts/lib/node-binaries.sh" 2>/dev/null || return 1
  # THE SAME KEY A RELEASE AND A DEPLOY COMPARE: compiled inputs AND the files the binary embeds
  # (scripts/lib/node-binaries.sh, wa_binary_inputs_digest). wa_compiled_inputs_digest alone is the
  # narrower "does this change need a build?" and would call a Lua-only commit the same binary.
  command -v wa_binary_inputs_digest >/dev/null 2>&1 || return 1
  digest_build="$(wa_binary_inputs_digest "$ROOT" "$build" 2>/dev/null)" || return 1
  digest_head="$(wa_binary_inputs_digest "$ROOT" "$head" 2>/dev/null)" || return 1
  [ -n "$digest_build" ] && [ "$digest_build" = "$digest_head" ]
}

# Is the tree dirty where the binary is built from? A binary stamped with HEAD is this tree's build only
# while the tree IS HEAD: an uncommitted edit under `lua/` or `rust/` is a change to the very bytes the
# binary embeds, and a gate that grades a commit while running a binary from other bytes is the one
# failure the stamp exists to prevent.
#
# MEASURED 13/11 on `wa-desktop`: HEAD was 3f538a90 and three files were edited but not committed; the
# banner said `fresh: built from this tree` and the binary was the one built BEFORE those edits. The run
# was green against code the branch did not contain, and it took a rebuild by hand to see it. A dirty
# tree therefore cannot be `fresh`: the plan rebuilds (cargo is incremental in this tree's own build
# directory, seconds) and the binary it builds is the tree, edits included.
# <build commit> <head> -> 0 when no input the binary CONSUMES differs between the two: the compiled ones
# (scripts/lib/node-binaries.sh, wa_compiled_input - the classification the releases and deploys already trust)
# and the ones it EMBEDS (wa_embedded_input, over roots derived from rust/wa-host/build.rs). Only then is the
# binary built from the first also the second's binary. Sets FAST_BIN_SAME_COUNT to the paths that changed and
# are neither, and FAST_BIN_DIFF_FIRST to the input that decided a refusal.
#
# 2026-12-03: this used to accept a Lua-only difference, on the argument that rows set WASM_AGENT_LUA_ROOT and
# read the tree's Lua rather than the binary's copy. That is true of a row and false of an artifact - a node
# with no lua-core runs the embedded copy - and main judged the first row that reads it with the previous
# commit's binary. The rebuild this avoids was measured at 3 s (warm target, Lua content changed in place).
fast_binary_same_compiled() {
  git -C "$ROOT" cat-file -e "$1^{commit}" 2>/dev/null || return 1
  . "$ROOT/scripts/lib/node-binaries.sh" 2>/dev/null || return 1
  command -v wa_compiled_input >/dev/null 2>&1 || return 1
  command -v wa_embedded_roots_load >/dev/null 2>&1 || return 1
  # THE EMBEDDED INPUTS ARE INPUTS (2026-12-03). The roots come from the build script at the commit being
  # graded ($2), and an unreadable walk leaves WA_EMBEDDED_ROOTS_KNOWN=0, which makes wa_embedded_input
  # answer yes for EVERY path - the fail-closed direction: a needless incremental build costs seconds, a
  # reuse of a binary that embeds another commit's Lua costs a measurement of the wrong code. Measured on
  # main bffc94ff: this branch called the b99133fb binary fresh for a landing that changed lua/core only,
  # and every row that reads the embedded copy graded the previous commit.
  wa_embedded_roots_load "$ROOT" "$2" || true
  local changed path
  changed=$(git -C "$ROOT" diff --name-only "$1" "$2" 2>/dev/null) || return 1
  FAST_BIN_SAME_COUNT=0
  FAST_BIN_DIFF_FIRST=''
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if wa_compiled_input "$path"; then
      FAST_BIN_DIFF_FIRST="$path (compiled)"
      return 1
    fi
    if wa_embedded_input "$path"; then
      # THE BINARY EMBEDS THIS PATH, so it is not "a path the binary does not read" - it is a different
      # binary. Naming it here is what lets the banner say WHICH input decided the verdict instead of only
      # "not this tree" (measured on main bffc94ff: the answer a reader needs is "lua/core/spend.lua").
      FAST_BIN_DIFF_FIRST="$path (embedded in the binary)"
      return 1
    fi
    FAST_BIN_SAME_COUNT=$((FAST_BIN_SAME_COUNT + 1))
  done <<< "$changed"
  return 0
}

# THE THIRD ANSWER TO "DOES A LUA-ONLY CHANGE NEED A BUILD" (07/12), and why it is not either of the first two.
#   30/11: lua/ was left out of the key, so a binary was reused across Lua changes - and on 03/12 a row that reads
#          the Lua INSIDE the binary graded the previous commit (main bffc94ff).
#   03/12: the embedded tree became an input, on a measured rebuild of 3 s. That number is a warm target dir. A
#          new branch has a new target dir: measured 07/12 on avell, 144 s per proof on five proofs in a row, and
#          211 s on a sixth that compiled cranelift and wasmtime again for a two-file script change.
#   now:   the binary is kept ONLY when no COMPILED input differs, and the Lua it would embed is not trusted from
#          inside it: this tree's Lua is STAGED beside it (scripts/lib/lua-tree.sh, wa_lua_tree_stage - the same
#          call a deploy's Lua fast path makes) and the binary verifies every file's hash before any row runs. A
#          binary with a verified tree reads that tree, never its compiled-in copy (rust/wa-host/src/main.rs,
#          core_source), so the row of 03/12 reads this commit.
# FAIL CLOSED, each by name: an embedded path the staged tree does not carry (a file lua-core does not ship, or a
# module the diff DELETED - the binary would still find its compiled-in copy), unknown embedded roots, a tree that
# cannot be listed. Any of them answers 1 and the plan builds, as before.
# <build commit> <head> -> 0 when the only inputs that differ are files the staged tree carries. Sets
# FAST_BIN_LUA_COUNT to how many.
fast_binary_only_staged_lua_differs() {
  FAST_BIN_LUA_COUNT=0
  git -C "$ROOT" cat-file -e "$1^{commit}" 2>/dev/null || return 1
  . "$ROOT/scripts/lib/node-binaries.sh" 2>/dev/null || return 1
  . "$ROOT/scripts/lib/lua-tree.sh" 2>/dev/null || return 1
  command -v wa_compiled_input >/dev/null 2>&1 || return 1
  command -v wa_embedded_roots_load >/dev/null 2>&1 || return 1
  command -v wa_lua_tree_files >/dev/null 2>&1 || return 1
  command -v wa_lua_tree_stage >/dev/null 2>&1 || return 1
  wa_embedded_roots_load "$ROOT" "$2" || true
  [ "${WA_EMBEDDED_ROOTS_KNOWN:-0}" = 1 ] || return 1
  local changed carried path
  changed=$(git -C "$ROOT" diff --name-only "$1" "$2" 2>/dev/null) || return 1
  carried=$(wa_lua_tree_files "$ROOT" 2>/dev/null) || return 1
  [ -n "$carried" ] || return 1
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if wa_compiled_input "$path"; then return 1; fi
    if wa_embedded_input "$path"; then
      [ -f "$ROOT/$path" ] || return 1
      grep -qxF -- "$path" <<< "$carried" || return 1
      FAST_BIN_LUA_COUNT=$((FAST_BIN_LUA_COUNT + 1))
    fi
  done <<< "$changed"
  [ "$FAST_BIN_LUA_COUNT" -gt 0 ]
}

# <binary> <head> -> 0 when WA_LUA_TREE names a staged tree that THIS binary verifies as <head>'s. The binary is
# asked (--lua-tree), not the manifest read: a tree whose hashes no longer match answers "compiled-in", not a commit.
fast_binary_staged_tree_is() {
  local bin=$1 head=$2 short check
  [ -n "${WA_LUA_TREE:-}" ] && [ -f "$WA_LUA_TREE/manifest.txt" ] || return 1
  short=$(git -C "$ROOT" rev-parse --short "$head" 2>/dev/null) || return 1
  check=$("$bin" --lua-tree 2>&1 | head -1)
  case "$check" in "installed lua tree: commit $short"*) return 0 ;; esac
  return 1
}

# Stage this tree's Lua beside $FAST_BIN and have the binary verify it. 0 with WA_LUA_TREE exported for every row
# of the run; 1 with FAST_BIN_STAGE_WHY, and then nothing is exported and nothing is left on disk.
# The capability digest written into the manifest is the binary's own: equal compiled inputs are what make that
# true of the tree too, and it is the plan above that established them.
fast_binary_stage_lua() {
  local commit caps check dir started
  FAST_BIN_STAGE_WHY=''; FAST_LUA_TREE=''; FAST_LUA_TREE_DIR=''
  { . "$ROOT/scripts/lib/node-binaries.sh" && . "$ROOT/scripts/lib/lua-tree.sh"; } 2>/dev/null \
    || { FAST_BIN_STAGE_WHY='scripts/lib/lua-tree.sh cannot be loaded'; return 1; }
  command -v wa_lua_tree_stage >/dev/null 2>&1 || { FAST_BIN_STAGE_WHY='scripts/lib/lua-tree.sh has no wa_lua_tree_stage'; return 1; }
  commit=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) || { FAST_BIN_STAGE_WHY='the tree cannot name its commit'; return 1; }
  caps=$("$FAST_BIN" --capability-digest 2>/dev/null | tr -d '[:space:]')
  case "$caps" in ''|*[!0-9a-f]*) FAST_BIN_STAGE_WHY='the binary cannot state its capability digest'; return 1 ;; esac
  dir=$(mktemp -d "${TMPDIR:-/tmp}/wa-fast-lua-XXXXXX" 2>/dev/null) || { FAST_BIN_STAGE_WHY='no scratch directory for the staged tree'; return 1; }
  started=$(date +%s)
  if ! wa_lua_tree_stage "$ROOT" "$dir/lua-core" "$commit" "$caps"; then
    rm -rf "$dir"; FAST_BIN_STAGE_WHY='the tree could not be staged (a shipped path is missing, or no digest)'; return 1
  fi
  check=$(WA_LUA_TREE="$dir/lua-core" "$FAST_BIN" --lua-tree 2>&1 | head -1)
  case "$check" in
    "installed lua tree: commit $commit"*) ;;
    *) rm -rf "$dir"; FAST_BIN_STAGE_WHY="the binary does not accept the staged tree: $(printf '%s' "$check" | cut -c1-200)"; return 1 ;;
  esac
  FAST_LUA_TREE_DIR=$dir; FAST_LUA_TREE="$dir/lua-core"; FAST_LUA_TREE_CHECK=$check
  FAST_LUA_TREE_FILES=$(grep -cE '^[0-9a-f]{64}  ' "$FAST_LUA_TREE/manifest.txt" 2>/dev/null || echo 0)
  FAST_LUA_TREE_SECONDS=$(( $(date +%s) - started ))
  # READ-ONLY FOR THE RUN: the binary verified these bytes once, and a tree that stops verifying is not an error
  # to it - it reads its compiled-in copy instead and says so on stderr (measured 07/12: one appended byte ->
  # "compiled-in lua core (hash mismatch lua/core/init.lua)"). No row may be able to cause that after the check.
  chmod -R a-w "$FAST_LUA_TREE" 2>/dev/null || true
  export WA_LUA_TREE="$FAST_LUA_TREE"
  return 0
}

fast_binary_tree_dirty() {
  local changed
  # Sources only: a build directory is untracked here by definition (the one build root lives under
  # `build/target`, and a tree built before it may still carry `rust/target`), and counting the binary
  # this check is about as "an uncommitted change" made every tree dirty - measured on the fixture
  # below: `?? rust/target/release/wa`.
  changed="$(git -C "$ROOT" status --porcelain --untracked-files=all -- lua rust \
    ':(exclude)rust/target' ':(exclude)build' ':(exclude)*/target' 2>/dev/null)" || return 1
  changed="$(printf '%s\n' "$changed" | sed '/^$/d')"
  [ -n "$changed" ] || return 1
  FAST_BIN_DIRTY_COUNT="$(printf '%s\n' "$changed" | wc -l | tr -d '[:space:]')"
  FAST_BIN_DIRTY_FIRST="$(printf '%s\n' "$changed" | head -1 | cut -c1-80)"
  return 0
}

# The prepared code-mode assets, if this checkout has them: the shipping build embeds them, so a build
# this script makes must too, or the node it installs cannot run code mode at all.
fast_binary_assets() {
  local common
  if [ -n "${WA_CODEMODE_BUILD_ASSETS:-}" ] && [ -d "$WA_CODEMODE_BUILD_ASSETS" ]; then
    FAST_CODEMODE_ASSETS=$WA_CODEMODE_BUILD_ASSETS
  else
    # MEASURED 13/11 in a worktree: `$ROOT/.git` is a FILE there (`gitdir: ...`), so the assets the
    # canonical checkout prepared were never found, the build failed with `code-mode assets required` and
    # the run stopped as `stale_binary` - 193 rows unrun, and the reason three layers from the cause. The
    # assets belong to the CLONE, so the common git directory is where to look; they are addressed by
    # content (sha256 verified on use), so every worktree of this repo builds with the same prepared bytes.
    common="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
    case "$common" in
      '') common="$ROOT/.git" ;;
      /*) ;;
      *) common="$ROOT/$common" ;;
    esac
    if [ -d "$common/codemode-assets" ]; then
      FAST_CODEMODE_ASSETS=$(find "$common/codemode-assets" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -1)
    else
      FAST_CODEMODE_ASSETS=''
    fi
  fi
  FAST_CODEMODE_ASSETS=${FAST_CODEMODE_ASSETS:-}
}

# Where this tree's build actually lands. The node's one root owns all build output
# (`docs/ONEROOT.md`), under ONE build root with ONE CHILD PER TREE. A single flat `CARGO_TARGET_DIR`
# shared by every tree was reproduced here on 13/11 and is not merely slower, it is wrong: two checkouts
# of one workspace give a member the same metadata hash, so the second tree's library overwrote the
# first's and tree A's binary printed tree B's value (scripts/test-onebuild.mjs keeps that check).
#
# The island name is `basename(realpath) + '-' + first 12 hex of sha256(realpath)`, under the node's
# ONE build root: `<root>/build/target/<name>-<hash>` (scripts/lib/build-target.sh, the single place
# the rule is written down). `rust/wa-capabilities/src/disk.rs::build_island_in` computes the same
# name with `ring`, and `scripts/test-onebuild.mjs` checks that the implementations agree - so the
# binary this script builds is the one the node's own builds use, and the node keeps at most one
# island per LIVE tree: an island whose tree is gone or has landed is swept before the next build.
# A caller that names CARGO_TARGET_DIR keeps it, and the rule this file exists for is unchanged: the
# tree's OWN binary wins, identified by the commit it was stamped with, not by the directory.
fast_binary_target_dir() {
  local dir=${CARGO_TARGET_DIR:-}
  if [ -n "$dir" ]; then
    # Cargo resolves a relative CARGO_TARGET_DIR against the directory it runs in, which is $ROOT here.
    case "$dir" in
      /*|[A-Za-z]:[\\/]*) printf '%s' "$dir" ;;
      *) printf '%s/%s' "$ROOT" "$dir" ;;
    esac
    return
  fi
  if [ "${WASM_AGENT_SHARED_BUILD_DIR:-1}" = 0 ]; then printf '%s' "$ROOT/rust/target"; return; fi
  # shellcheck source=build-target.sh
  . "$ROOT/scripts/lib/build-target.sh" 2>/dev/null || { printf '%s' "$ROOT/rust/target"; return; }
  local target
  target=$(wa_build_target "$ROOT" 2>/dev/null) || target=''
  [ -n "$target" ] || target="$ROOT/rust/target"
  printf '%s' "$target"
}

# fast_binary_plan -> decides, and sets:
#   FAST_BIN            the binary to use (may be the one about to be built)
#   FAST_BIN_SOURCE     explicit | tree | installed | none
#   FAST_BIN_VERDICT    fresh | stale | unknown | missing
#   FAST_BIN_ACTION     use | build | refuse | docker
#   FAST_BIN_WHY        one clause for the banner
fast_binary_plan() {
  fast_binary_plan_core
  # MAIN'S KEPT BUILD BEFORE CARGO (golden path 12/12, scripts/lib/main-build.sh). A tree with no binary of its own
  # (a fresh worktree) or a stale one used to build: 219 s for a branch that changed only Lua, every proof queued
  # behind the node's build lock. Health keeps the binary it measured for each main commit; when that binary has this
  # tree's compiled inputs it is judged here by the SAME verdicts as any other (fresh, or staged: Lua beside it,
  # verified by the binary), and the run uses it with no cargo. Anything else falls back to the plan above, unchanged.
  # Never for an explicit WA_BIN: a named binary is the caller's choice.
  # A build, no binary at all, or a refusal only because building is forbidden (WA_FAST_SKIP_BUILD=1): never a
  # refusal of a binary somebody named.
  case "${FAST_BIN_ACTION:-}" in build|docker) ;; refuse) [ "${FAST_BIN_SOURCE:-}" != explicit ] || return 0 ;; *) return 0 ;; esac
  [ -z "${WA_BIN:-}" ] || return 0
  [ "${WA_MAIN_BUILD_REUSE:-1}" = 1 ] || return 0
  [ -f "$ROOT/scripts/lib/main-build.sh" ] || return 0
  local kept_dir saved
  kept_dir=$( . "$ROOT/scripts/lib/main-build.sh" && wa_main_build_dir_for "$ROOT" wa ) || return 0
  saved=$(declare -p FAST_BIN FAST_BIN_SOURCE FAST_BIN_VERDICT FAST_BIN_ACTION FAST_BIN_WHY FAST_BIN_COMMIT FAST_BIN_TREE FAST_BIN_SHA FAST_BIN_PATH FAST_BIN_CODEMODE 2>/dev/null)
  fast_binary_plan_core "$kept_dir/wa" main-kept
  case "${FAST_BIN_ACTION:-}" in
    use|stage) FAST_BIN_WHY="main's kept build ($(basename "$kept_dir" | cut -c1-12)): $FAST_BIN_WHY" ;;
    *) eval "$saved" ;;
  esac
}

# fast_binary_plan_core [candidate source] -> the plan for one candidate: the resolution order below, or the
# candidate named (source main-kept), judged by the same verdicts.
fast_binary_plan_core() {
  local head tree_commit installed candidate source dirty
  fast_binary_assets
  head=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo '')
  FAST_HEAD=${head:0:12}
  FAST_BIN=${WA_BIN:-}
  FAST_BIN_SOURCE='none'; FAST_BIN_VERDICT='missing'; FAST_BIN_ACTION='refuse'; FAST_BIN_WHY=''
  FAST_BIN_COMMIT=''; FAST_BIN_TREE=''; FAST_BIN_SHA=''; FAST_BIN_PATH=''; FAST_BIN_CODEMODE='unknown'

  if [ -n "${1:-}" ]; then
    candidate=$1; source=${2:-main-kept}; FAST_BIN=$candidate
  elif [ -n "${WA_BIN:-}" ]; then
    candidate=$WA_BIN; source=explicit
  elif [ -x "$(fast_binary_target_dir)/release/wa" ]; then
    candidate=$(fast_binary_target_dir)/release/wa; source=tree
  elif [ -x "$(fast_binary_target_dir)/release/wa.exe" ]; then
    candidate=$(fast_binary_target_dir)/release/wa.exe; source=tree
  elif [ -x "$ROOT/rust/target/release/wa" ]; then
    # A tree built before the node's one root owned build output (or with
    # WASM_AGENT_SHARED_BUILD_DIR=0). It is still judged by its stamp, never by its path.
    candidate=$ROOT/rust/target/release/wa; source=tree
  elif [ -x "$ROOT/rust/target/release/wa.exe" ]; then
    candidate=$ROOT/rust/target/release/wa.exe; source=tree
  else
    candidate=''; source=installed
    installed=$(command -v wa 2>/dev/null || true)
    [ -n "$installed" ] || installed="$HOME/.local/bin/wa"
    [ -x "$installed" ] && candidate=$installed
  fi

  if [ -z "$candidate" ]; then
    FAST_BIN_ACTION='docker'; FAST_BIN_VERDICT='missing'
    FAST_BIN_WHY="no wa binary in this tree, on PATH or in ~/.local/bin"
    return 0
  fi
  FAST_BIN=$candidate; FAST_BIN_SOURCE=$source

  if fast_binary_probe "$candidate"; then
    case "$source" in
      explicit)
                # A CHOSEN BINARY IS AUTHORITATIVE ONLY WHEN IT IS THIS TREE'S (2026-12-03). WA_BIN used to
                # short-circuit every verdict ("a caller who names a binary has chosen it"), which is how a
                # binary built from another commit could be measured by a run that believed it was grading
                # this tree. Now the name is honoured only when the binary's compiled AND embedded inputs are
                # this tree's; otherwise the run stops by name (binary_not_this_tree) with the way out.
                if fast_binary_inputs_match "$FAST_BIN_COMMIT" "$head"; then
                  FAST_BIN_VERDICT='explicit'
                  FAST_BIN_WHY="named by WA_BIN (build ${FAST_BIN_COMMIT:0:12}), and its compiled and embedded inputs are this tree's"
                elif fast_binary_tree_dirty; [ $? = 1 ] && fast_binary_only_staged_lua_differs "$FAST_BIN_COMMIT" "$head" && fast_binary_staged_tree_is "$candidate" "$head"; then
                  # A RUN THAT STAGED HANDS ITS ROWS THE BINARY BY NAME AND THE TREE BY WA_LUA_TREE (07/12): a row that
                  # resolves again (fast.sh --binary, a prove-shaped run inside a run) must reach the same answer the
                  # run did, from the same two facts - never from the name alone, and never from a tree it did not
                  # ask the binary about.
                  FAST_BIN_VERDICT='explicit'
                  FAST_BIN_WHY="named by WA_BIN (build ${FAST_BIN_COMMIT:0:12}): its compiled inputs are this tree's, and this tree's Lua (${FAST_BIN_LUA_COUNT} file(s) changed since) is staged at ${WA_LUA_TREE} and verified by the binary"
                else
                  FAST_BIN_VERDICT='not_this_tree'
                  if [ -n "$FAST_BIN_COMMIT" ] && git -C "$ROOT" cat-file -e "$FAST_BIN_COMMIT^{commit}" 2>/dev/null; then
                    FAST_BIN_WHY="the binary named by WA_BIN was built from ${FAST_BIN_COMMIT:0:12}, whose compiled or embedded inputs are not this tree's (${FAST_HEAD:-unknown}) - it would measure another commit"
                  else
                    FAST_BIN_WHY="the binary named by WA_BIN reports build ${FAST_BIN_COMMIT:0:12}, which this repository cannot place, so it cannot be shown to be this tree's (${FAST_HEAD:-unknown})"
                  fi
                fi ;;
      *) fast_binary_tree_dirty; dirty=$?
         if [ -n "$FAST_BIN_COMMIT" ] && [ -n "$head" ] && [ "$FAST_BIN_COMMIT" = "$head" ] && [ "$dirty" = 1 ]; then
           FAST_BIN_VERDICT='fresh'
           FAST_BIN_WHY="built from this tree"
         elif [ -n "$FAST_BIN_COMMIT" ] && [ -n "$head" ] && [ "$FAST_BIN_COMMIT" = "$head" ]; then
           # The stamp matches, the bytes are not shown to: uncommitted work under lua/ or rust/.
           FAST_BIN_VERDICT='stale'
           FAST_BIN_WHY="build ${FAST_BIN_COMMIT:0:12} is this commit, but the tree has ${FAST_BIN_DIRTY_COUNT:-some} uncommitted change(s) under lua/ or rust/ (${FAST_BIN_DIRTY_FIRST:-?}) and the binary does not carry them"
         elif [ -n "$FAST_BIN_COMMIT" ] && [ -n "$head" ] && [ "$dirty" = 1 ] && fast_binary_same_compiled "$FAST_BIN_COMMIT" "$head"; then
           FAST_BIN_VERDICT='fresh'
           FAST_BIN_WHY="build ${FAST_BIN_COMMIT:0:12} has this tree's COMPILED AND EMBEDDED inputs: only ${FAST_BIN_SAME_COUNT} path(s) that the binary neither compiles nor embeds changed since (docs/, scripts/, ui/, skills/ ...), so its bytes are this tree's binary"
         elif [ -n "$FAST_BIN_COMMIT" ] && [ -n "$head" ] && [ "$dirty" = 1 ] && fast_binary_only_staged_lua_differs "$FAST_BIN_COMMIT" "$head"; then
           FAST_BIN_VERDICT='staged'
           FAST_BIN_WHY="build ${FAST_BIN_COMMIT:0:12} has this tree's COMPILED inputs; the ${FAST_BIN_LUA_COUNT} Lua file(s) that changed since are staged beside it and verified by the binary, not compiled in"
         else
           # AN UNSTAMPED BINARY IS NEVER FRESH (factory-boring item 12, 13-14/12). It used to be when its mtime was
           # newer than every source - and fast.sh's own cargo test rows relinked release/wa unstamped after the
           # run's stamped build, so the next run (--again) graded a binary nobody could place (not_this_tree).
           # A binary that names no commit is rebuilt, stamped, by fast_binary_build.
           FAST_BIN_VERDICT='stale'
           if [ -n "$FAST_BIN_COMMIT" ] && [ -n "${FAST_BIN_DIFF_FIRST:-}" ]; then
             FAST_BIN_WHY="build ${FAST_BIN_COMMIT:0:12} is not this tree (${FAST_HEAD:-unknown}): ${FAST_BIN_DIFF_FIRST} changed since, and the binary carries that input inside it"
           elif [ -n "$FAST_BIN_COMMIT" ]; then
             FAST_BIN_WHY="build ${FAST_BIN_COMMIT:0:12} is not this tree (${FAST_HEAD:-unknown})"
           else
             FAST_BIN_WHY="unstamped build: it names no commit, so it is never this tree's (fast.sh rebuilds it stamped)"
           fi
         fi ;;
    esac
  else
    FAST_BIN_VERDICT='unknown'
    FAST_BIN_WHY="the binary cannot report its identity (probe failed)"
  fi

  if [ "$source" = explicit ] && [ "$FAST_BIN_VERDICT" = not_this_tree ]; then
    if [ "${WA_FAST_ALLOW_STALE_BINARY:-}" = 1 ]; then
      FAST_BIN_ACTION='use'
      FAST_BIN_WHY="$FAST_BIN_WHY; used anyway because WA_FAST_ALLOW_STALE_BINARY=1 (said out loud, every row)"
      return 0
    fi
    FAST_BIN_ACTION='refuse'
    return 0
  fi
  if [ "$source" = explicit ]; then FAST_BIN_ACTION='use'; return 0; fi
  if [ "$FAST_BIN_VERDICT" = fresh ]; then FAST_BIN_ACTION='use'; return 0; fi
  if [ "$FAST_BIN_VERDICT" = staged ]; then FAST_BIN_ACTION='stage'; return 0; fi
  if [ "${WA_FAST_ALLOW_STALE_BINARY:-}" = 1 ]; then
    # The documented way out for a machine that cannot build: chosen by a human, printed as stale.
    FAST_BIN_ACTION='use'; FAST_BIN_WHY="$FAST_BIN_WHY; used anyway because WA_FAST_ALLOW_STALE_BINARY=1"
    return 0
  fi
  if [ "${WA_FAST_SKIP_BUILD:-}" = 1 ]; then
    FAST_BIN_ACTION='refuse'
    FAST_BIN_WHY="$FAST_BIN_WHY; WA_FAST_SKIP_BUILD=1 forbids building one"
    return 0
  fi
  FAST_BIN_ACTION='build'
}

# The first line of the run. `<binary> <verdict> <why>` in one line, because that line has to be
# readable on its own in a log that starts with it.
fast_binary_banner() {
  local bin=${FAST_BIN:-none} build tree extra=''
  build=${FAST_BIN_COMMIT:-none}; build=${build:0:12}
  tree=${FAST_HEAD:-unknown}; tree=${tree:0:12}
  [ -n "${FAST_BIN_SHA:-}" ] && extra=" sha256=${FAST_BIN_SHA:0:12}"
  [ "${FAST_BIN_CODEMODE:-unknown}" = no ] && extra="$extra code-mode=absent"
  printf 'fast: binary %s (build %s, tree %s, %s: %s)%s\n' \
    "$bin" "$build" "$tree" "${FAST_BIN_VERDICT}" "${FAST_BIN_WHY}" "$extra"
}

# Build the tree's own binary, stamped so the next run can prove freshness by commit instead of by a
# timestamp. The assets half matters: a build without them replaces a code-mode-capable node with an
# empty one (72 598 376 B vs 73 904 880 B, measured) and the code-mode rows then fail for a reason that
# has nothing to do with the branch.
fast_binary_build() {
  local assets=${FAST_CODEMODE_ASSETS:-} log target
  command -v cargo >/dev/null 2>&1 || { FAST_BIN_WHY="$FAST_BIN_WHY; cargo is not on PATH"; return 1; }
  # Through the node's ONE BUILD RESOLVER (`scripts/lib/build-target.sh`): it names this tree's directory
  # under `<root>/build/target`, sweeps what older layouts left behind and prints the reclaim, holds the
  # build lock and prints the wait, enforces the build cap, and writes the `tree` marker `wa clean` judges
  # a build dir by - so this build is retired with the tree it belongs to. It is sourced here rather than
  # assumed: this function runs before `scripts/fast.sh` sets the run's build root up, and a missing
  # `wa_build_run` used to end the run as "cargo build failed".
  #
  # The directory is named by the resolver, never by cargo's default: measured 13/11 in a worktree, an
  # earlier shape built into `rust/target` while this function read the node's build dir, so a build that
  # SUCCEEDED was reported as "the binary it just built cannot report its identity" and every row went
  # unrun. One expression decides it, and the banner below says which.
  . "$ROOT/scripts/lib/build-target.sh" || { FAST_BIN_WHY="$FAST_BIN_WHY; the node's build resolver (scripts/lib/build-target.sh) cannot be loaded"; return 1; }
  log=$(mktemp "${TMPDIR:-/tmp}/wa-fast-build-XXXXXX" 2>/dev/null) || log=/dev/null
  echo "fast: building this tree's binary (cargo build --release --offline, target $(fast_binary_target_dir))${assets:+ with code-mode assets}"
  # IS THIS COMMIT ON A BRANCH ANYBODY ELSE CAN SEE? Asked of the remote (scripts/lib/shared-commit.sh), not of
  # this clone's remote-tracking refs, and RECORDED IN THE BUILD rather than refused: this is the day-to-day
  # developer build, and this repository lands a change AFTER building it, so refusing here would refuse every
  # unlanded branch - including the one being landed. What must not happen is that the fact disappears: the
  # binary carries source_shared=yes|no|unknown (rust/wa-host/build.rs), and the paths that PUBLISH or INSTALL
  # refuse an artifact that says no (scripts/publish-node-binaries.sh refuses to publish one at all).
  local fast_shared_branches='' fast_shared_rc=0
  FAST_BIN_SHARED=unknown
  if [ -f "$ROOT/scripts/lib/shared-commit.sh" ]; then
    . "$ROOT/scripts/lib/shared-commit.sh"
    fast_shared_branches="$(wa_commit_shared "$ROOT" "$(git rev-parse HEAD)" origin)" || fast_shared_rc=$?
    case "$fast_shared_rc" in
      0) FAST_BIN_SHARED=yes
         echo "fast: $(git rev-parse --short=12 HEAD) is on a pushed branch: $(printf '%s' "$fast_shared_branches" | head -1)" ;;
      1) FAST_BIN_SHARED=no
         echo "fast: $(git rev-parse --short=12 HEAD) is on NO branch the remote has: this binary records source_shared=no and cannot be published (scripts/publish-node-binaries.sh refuses it)" ;;
      *) echo "fast: could not ask the remote whether $(git rev-parse --short=12 HEAD) is on a branch it has; the binary records source_shared=unknown" ;;
    esac
  fi
  if [ -n "$assets" ]; then
    fast_binary_stamped wa_build_run "$ROOT" env WA_CODEMODE_BUILD_ASSETS="$assets" \
      cargo build --release --offline --manifest-path rust/Cargo.toml > "$log" 2>&1
  else
    fast_binary_stamped wa_build_run "$ROOT" env WA_CODEMODE_ALLOW_EMPTY=1 \
      cargo build --release --offline --manifest-path rust/Cargo.toml > "$log" 2>&1
  fi
  local status=$?
  if [ "$status" != 0 ]; then
    # Cargo ends offline cache misses with generic help. Keep the cause and recovery
    # together on the refusal line the factory reports. Never fetch during a proof.
    local detail
    detail=$(awk '
      { sub(/\r$/, "") }
      /^error: (no matching package named .* found|failed to download )/ { cause = $0 }
      cause && /^required by package / { requester = $4; gsub(/`/, "", requester) }
      END {
        if (cause) printf "%s%s", substr(cause, 1, 160), requester ? " required by " requester : ""
      }
    ' "$log")
    if [ -n "$detail" ]; then
      detail="$detail (offline). On the build host run cargo fetch --locked --manifest-path rust/Cargo.toml then retry"
    else
      detail=$(tail -1 "$log" 2>/dev/null | cut -c1-160)
    fi
    FAST_BIN_WHY="$FAST_BIN_WHY; cargo build failed: $detail"
    [ "$log" != /dev/null ] && echo "fast: build log $log"
    return 1
  fi
  [ "$log" != /dev/null ] && rm -f "$log"
  target=$(fast_binary_target_dir)
  FAST_BIN="$target/release/wa"; FAST_BIN_SOURCE='tree'
  if ! fast_binary_probe "$FAST_BIN"; then
    FAST_BIN_VERDICT='unknown'
    FAST_BIN_WHY="the binary it just built cannot report its identity"
    return 1
  fi
  if [ -n "$FAST_BIN_COMMIT" ] && [ "$FAST_BIN_COMMIT" = "$(git -C "$ROOT" rev-parse HEAD 2>/dev/null)" ]; then
    FAST_BIN_VERDICT='fresh'; FAST_BIN_WHY="built from this tree"
  else
    # A build that does not carry this commit is not this tree's binary, whatever the path says.
    FAST_BIN_VERDICT='stale'
    FAST_BIN_WHY="the freshly built binary reports build ${FAST_BIN_COMMIT:0:12}, not this tree (${FAST_HEAD:-unknown})"
    return 1
  fi
  return 0
}

# fast_binary_stamped <command...> -> runs the command with THIS TREE'S BUILD STAMP in its environment
# (WA_BUILD_SOURCE_COMMIT/TREE/SHARED, read by rust/wa-host/build.rs). THE ONE OWNER of the stamp (law 17): the
# run's own build above and every cargo invocation of fast.sh's rust rows go through it. Those rows share the
# run's target dir, build.rs reruns on any change of these variables, and an unstamped `cargo test` relinked
# release/wa without a commit - measured 13-14/12: --again then graded a binary from no tree (not_this_tree).
# Prefix assignments, not export: they reach a shell function's children (wa_build_host_lock) and end with it.
fast_binary_stamped() {
  local commit tree
  commit=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null) || return 1
  tree=$(git -C "$ROOT" rev-parse 'HEAD^{tree}' 2>/dev/null) || return 1
  WA_BUILD_SOURCE_COMMIT="$commit" WA_BUILD_SOURCE_TREE="$tree" WA_BUILD_SOURCE_SHARED="${FAST_BIN_SHARED:-unknown}" "$@"
}

# The rows that need more than a working node: the code-mode ones read `host.quickjs` (or pin the mode),
# so a binary built without the embedded assets fails them for a reason the banner has to name.
fast_binary_rows_needing_assets() {
  local row
  for row in "$ROOT"/scripts/test-*.lua; do
    [ -f "$row" ] || continue
    if grep -qE "host\.quickjs|WASM_AGENT_CODEMODE['\"]?\)?[^=]*native" "$row" 2>/dev/null; then
      printf '%s ' "${row#$ROOT/}"
    fi
  done
}

# The refusal. A named error, with the two ways out, because the alternative is what this replaces.
fast_binary_refuse() {
  local name=stale_binary
  [ "${FAST_BIN_VERDICT:-}" = not_this_tree ] && name=binary_not_this_tree
  printf 'fast: %s: %s\n' "$name" "$FAST_BIN_WHY" >&2
  printf 'fast: the rows must run THIS tree, so the run stops here instead of grading another commit.\n' >&2
  printf 'fast: build it with: WA_BUILD_SOURCE_COMMIT=$(git -C %s rev-parse HEAD) WA_CODEMODE_BUILD_ASSETS=<prepared assets> cargo build --release --offline --manifest-path rust/Cargo.toml\n' "$ROOT" >&2
  printf 'fast: or name a binary you mean with WA_BIN=<path>, or run WA_FAST_ALLOW_STALE_BINARY=1 to use the stale one (said out loud, every row).\n' >&2
  # EXIT, do not return. Both call sites in `scripts/fast.sh` are `if ...; then fast_binary_refuse; fi`,
  # so a return let the run continue with no binary at all and grade every row as `exit 127: No such file
  # or directory` - a hole in the runner reported as hundreds of failures of the tree (measured 13/11:
  # 196 lua rows, 196 such failures). 2 is the code this refusal has always had and the contract in
  # `scripts/test-fast-binary.mjs` asserts ("a tree verdict, not the machine"); exit 3 is the
  # fork-exhaustion case, where the machine could not run the rows at all.
  exit 2
}
