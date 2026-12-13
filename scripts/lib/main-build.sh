# shellcheck shell=bash
# ONE BUILD PER MAIN COMMIT (golden path, 12/12). Measured 11-12/12 on a 4-core box: a fresh worktree paid 200-545 s
# to compile wa-engine before a proof could even pick its rows, and 219 s to rebuild wa for a branch that changed
# only Lua; six workers proving at once queued every one of those builds behind the node's build lock (3614 s for
# six patches). Main's health run already builds both binaries for every main commit, in one fixed warm tree. This
# file KEEPS them, by commit, so a branch whose compiled inputs are main's reuses them and never runs cargo:
#
#   ~/.wasm-agent/main-kept/<commit>/wa          the release node binary health measured
#   ~/.wasm-agent/main-kept/<commit>/wa-engine   the planner that reads the module map
#   ~/.wasm-agent/main-kept/<commit>/wa-term, wa-operations-supervisor   the companions the node finds beside it
#   ~/.wasm-agent/main-kept/<commit>/stamp       commit, when, from which tree
#
# BESIDE THE BUILD ROOT, NOT IN IT: the build root's sweep deletes every child it does not know, and a tree from before
# this file runs the old sweep - measured 12/12, one older worktree's build deleted the whole store.
#
# wa_main_build_keep <tree> <commit> [wa binary]   health calls it after its run; copies atomically, keeps the newest
#                                                  WA_MAIN_KEPT_MAX (default 5)
# wa_main_build_dir_for <tree> [want]              prints the kept dir of the newest kept commit that is an ancestor
#                                                  of the tree's HEAD (want: wa | wa-engine), or fails
# WA_MAIN_BUILD_REUSE=0 turns every reader off; the kept files are then simply not consulted.

wa_main_build_root() {
  local base=${WASM_AGENT_HOME:-$HOME}
  printf '%s' "$(printf '%s' "$base/.wasm-agent/main-kept" | sed 's|//*|/|g')"
}

# Only <40 hex> directories are kept builds; anything else in the store (a stray cargo target) is neither read nor pruned.
wa_main_build_is_commit_dir() { case "$(basename "${1%/}")" in *[!0-9a-f]*) return 1 ;; ????????????????????????????????????????) return 0 ;; *) return 1 ;; esac; }

wa_main_build_keep() { # <tree> <commit> [wa binary]
  local tree=$1 sha=$2 wa_bin=${3:-} store dest tmp engine target n d
  if ! command -v wa_build_target >/dev/null 2>&1; then
    # shellcheck source=build-target.sh
    . "$(dirname -- "${BASH_SOURCE[0]}")/build-target.sh" || return 1
  fi
  [ -n "$tree" ] && [ -n "$sha" ] || return 1
  store=$(wa_main_build_root); dest=$store/$sha
  mkdir -p "$store" || return 1
  tmp=$(mktemp -d "$store/.keep-XXXXXX") || return 1
  if [ -z "$wa_bin" ]; then
    target=$(wa_build_target "$tree" 2>/dev/null) || target=''
    [ -n "$target" ] && wa_bin=$target/release/wa
  fi
  if [ -n "$wa_bin" ] && [ -x "$wa_bin" ]; then cp -p "$wa_bin" "$tmp/wa" || { rm -rf "$tmp"; return 1; }; fi
  target=$(wa_build_target "$tree" 2>/dev/null) || target=''
  engine=${target:+$target/release/wa-engine}
  # The engine is built where the health tree's own build put wa (shared work: same target, same lock). A tree whose
  # build cannot give one keeps wa alone, and a branch then builds its engine as before.
  if [ "${WA_MAIN_BUILD_ENGINE:-1}" = 1 ] && [ -n "$target" ] && [ -f "$tree/rust/Cargo.toml" ] && command -v cargo >/dev/null 2>&1; then
    ( cd "$tree" && wa_build_run "$tree" cargo build --quiet --release --offline --manifest-path rust/Cargo.toml -p wa-engine ) >&2 || true
  fi
  if [ -n "$engine" ] && [ -x "$engine" ]; then cp -p "$engine" "$tmp/wa-engine" || true; fi
  # THE PAIR AN INSTALL SHIPS: every `wa chat` attaches to wa-term beside the binary. A kept wa without it made the
  # fast path build wa-term into <store>/release (measured 12/12: the console and keybinding rows read nil, red only on
  # the branch). The program health's run built beside its binary is kept with it; otherwise it is built here.
  if [ -e "$tmp/wa" ]; then
    if [ -x "$(dirname "$wa_bin")/wa-term" ]; then cp -p "$(dirname "$wa_bin")/wa-term" "$tmp/wa-term" || true
    elif [ -n "$target" ] && [ -f "$tree/rust/Cargo.toml" ] && command -v cargo >/dev/null 2>&1; then
      ( cd "$tree" && WA_CODEMODE_ALLOW_EMPTY=1 wa_build_run "$tree" cargo build --quiet --release --offline --manifest-path rust/Cargo.toml -p wa-term --bin wa-term ) >&2 || true
      [ -x "$target/release/wa-term" ] && cp -p "$target/release/wa-term" "$tmp/wa-term"
    fi
    # AND THE SUPERVISOR (13/12): every host.exec - a mission's `git worktree add`, any supervised operation - is run
    # by wa-operations-supervisor, found beside the binary or on PATH. A kept wa without it answered
    # operations_supervisor_missing at the land door, under a prove's PATH (/usr/local/bin:/usr/bin): mission-verb red
    # four times on a branch that changed only scripts, green on the base tree that built its own.
    if [ -x "$(dirname "$wa_bin")/wa-operations-supervisor" ]; then
      cp -p "$(dirname "$wa_bin")/wa-operations-supervisor" "$tmp/wa-operations-supervisor" || true
    elif [ -n "$target" ] && [ -f "$tree/rust/Cargo.toml" ] && command -v cargo >/dev/null 2>&1; then
      [ -x "$target/release/wa-operations-supervisor" ] \
        || ( cd "$tree" && wa_build_run "$tree" cargo build --quiet --release --offline --manifest-path rust/Cargo.toml -p wa-operations-supervisor ) >&2 || true
      [ -x "$target/release/wa-operations-supervisor" ] && cp -p "$target/release/wa-operations-supervisor" "$tmp/wa-operations-supervisor"
    fi
  fi
  if [ ! -e "$tmp/wa" ] && [ ! -e "$tmp/wa-engine" ]; then rm -rf "$tmp"; return 1; fi
  printf 'commit=%s\nat=%s\ntree=%s\n' "$sha" "$(date -u +%FT%TZ)" "$tree" > "$tmp/stamp"
  rm -rf "$dest.old"; [ -e "$dest" ] && mv "$dest" "$dest.old"
  mv "$tmp" "$dest" || { rm -rf "$tmp"; return 1; }
  rm -rf "$dest.old"
  # Newest first by the stamp's mtime; the rest go.
  n=0
  for d in $(ls -1dt "$store"/*/ 2>/dev/null); do
    wa_main_build_is_commit_dir "$d" || continue
    n=$((n + 1))
    [ "$n" -gt "${WA_MAIN_KEPT_MAX:-5}" ] && rm -rf "${d%/}"
  done
  printf '%s\n' "$dest"
}

wa_main_build_dir_for() { # <tree> [wa|wa-engine]
  local tree=$1 want=${2:-wa} store d sha
  [ "${WA_MAIN_BUILD_REUSE:-1}" = 1 ] || return 1
  store=$(wa_main_build_root)
  [ -d "$store" ] || return 1
  for d in $(ls -1dt "$store"/*/ 2>/dev/null); do
    d=${d%/}; sha=$(basename "$d")
    wa_main_build_is_commit_dir "$d" || continue
    [ -x "$d/$want" ] || continue
    # A kept wa is used only with its terminal program beside it: the rows draw through the pair.
    [ "$want" != wa ] || [ -x "$d/wa-term" ] || continue
    # ...and with its operations supervisor: without it every host.exec of the node answers
    # operations_supervisor_missing wherever PATH holds no installed copy (a prove's PATH holds none).
    [ "$want" != wa ] || [ -x "$d/wa-operations-supervisor" ] || continue
    git -C "$tree" cat-file -e "$sha^{commit}" 2>/dev/null || continue
    git -C "$tree" merge-base --is-ancestor "$sha" HEAD 2>/dev/null || continue
    printf '%s\n' "$d"; return 0
  done
  return 1
}
