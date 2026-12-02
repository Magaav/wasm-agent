#!/usr/bin/env bash
# EVERY ROW EXECUTES A PINNED COPY OF WHAT THIS RUN BUILT (mission three-flakies-at-the-source, second commit).
#
# MEASURED, and the reason this file is not "find who deleted release/". At 15:00:41Z the mcp suite lost its own
# fresh binary mid-run: 76 Lua rows answered
#   env: '/home/victor/.wasm-agent/build/target/wt-c1e72e1baa35/release/wa': No such file or directory
# (exit 127), while the run was executing exactly that path. A row execs a PATH, and a path is something any
# other process can take away: a cargo relink replaces the file (measured: `cargo build --release` after a source
# change leaves the same directory inode and a NEW file inode; `cargo test --no-run --release` alone leaves both
# untouched), the onebuild cap evicts whole build roots and protects only the target of the run doing the
# evicting (its own logs on this node: `onebuild: over the 27.9G build cap: deleted wt-9f58a53da99a`,
# `deleted wt-af7a6a92565b`, ...), and the build root is per WORKTREE, not per run, so another run in the same
# worktree builds into the very directory this suite is executing from.
#
# So the run pins what it built, once, right after the build: a copy inside the run's own scratch
# ($FAST_WORK/bin), with the artefacts a row actually executes or loads, and every row's path pointing there.
# Nothing outside the run can then take a binary from it, and the copy goes with the run.
#
# WHAT IS COPIED, and how each one is used (scripts/fast.sh hands the first to every row, and the node looks for
# the others BESIDE its own executable):
#   wa                        every Lua row, every check, every pty row: WA_BIN, $FAST_WORK/row-bin/wa on PATH, FAST_BIN
#   wa-sentinel               the deploy/sentinel rows (scripts/lib/node-binaries.sh's bundle members)
#   wa-operations-supervisor  started beside the node for a supervised operation
#   wa-term                   every `wa chat` row attaches to it (fast.sh builds it beside the binary)
#   <name>.wasm + .json       the components the node loads (WA_COMPONENTS_DIR is per row, FAST_COMPONENT_SOURCE
#                             is where each row copies them from)
# The list is not "the binaries I remember": those five are the names the tree's own code resolves from a build
# root (scripts/lib/fast-binary.sh, scripts/lib/node-binaries.sh's WA_BUNDLE_MEMBERS, fast.sh's wa-term build and
# its component set), and records/rows.tsv names the rows that reach them (wa-sentinel, wa-term and the
# supervisor each appear in it).
WA_FAST_PIN_BINS="wa wa-sentinel wa-operations-supervisor wa-term"

# A COPY, not a link: a hardlink or a symlink would follow whatever the build root does next (that is the
# failure), and a reflink is a copy with distinct inodes and shared extents - free on this node's btrfs, and a
# real copy elsewhere. Returns 1 when the copy cannot be made.
wa_fast_pin_copy() { # <src> <dst>
  local src=${1-} dst=${2-}
  [ -n "$src" ] && [ -f "$src" ] || return 1
  cp -f --reflink=auto "$src" "$dst" 2>/dev/null || cp -f "$src" "$dst" 2>/dev/null || return 1
  chmod +x "$dst" 2>/dev/null || true
  return 0
}

# wa_fast_pin_run <work dir> <the binary this run resolved> <the release directory it came from>
#   -> sets WA_FAST_PINNED (the pinned binary), WA_FAST_PINNED_FILES, WA_FAST_PINNED_BYTES and prints NOTHING
#   -> returns 1 (and says why on stderr) when even `wa` cannot be copied: a run that cannot pin what it built
#      does not go on to execute an unpinned path, because that is exactly the state this file exists to end.
#   IT SETS VARIABLES, SO CALL IT WITHOUT $( ): a command substitution is a subshell, and the caller would get an
#   empty path back - the shape that made `WA_FAST_PINNED_FILES: unbound variable` the first time this ran.
wa_fast_pin_run() { # <work> <binary> <release dir>
  local work=${1-} bin=${2-} src=${3-} pin name copied=0 bytes=0 size
  WA_FAST_PINNED=''; WA_FAST_PINNED_FILES=0; WA_FAST_PINNED_BYTES=0
  [ -n "$work" ] && [ -n "$bin" ] || { printf 'fast: refused(pin_no_input): a pinned copy needs the run work dir and the binary it resolved\n' >&2; return 1; }
  pin="$work/bin"
  mkdir -p "$pin" 2>/dev/null || { printf 'fast: refused(pin_no_dir): cannot make %s\n' "$pin" >&2; return 1; }
  # THE COMPANIONS FIRST, from the directory the binary came from: the node finds them beside its own executable.
  for name in $WA_FAST_PIN_BINS; do
    [ "$name" = wa ] && continue
    [ -f "$src/$name" ] || continue
    wa_fast_pin_copy "$src/$name" "$pin/$name" || continue
    copied=$((copied + 1))
    size=$(wc -c <"$pin/$name" 2>/dev/null || echo 0); bytes=$((bytes + size))
  done
  # AND THE BINARY ITSELF, from wherever it really is: WA_BIN may name an installed build, and a run of it is a
  # copy nothing else can replace.
  wa_fast_pin_copy "$bin" "$pin/wa" || { printf 'fast: refused(pin_failed): cannot copy %s to %s, so no row may execute it\n' "$bin" "$pin/wa" >&2; return 1; }
  if ! cmp -s "$bin" "$pin/wa" 2>/dev/null; then
    printf 'fast: refused(pin_mismatch): %s was copied to %s and the two are not the same bytes\n' "$bin" "$pin/wa" >&2
    return 1
  fi
  [ -x "$pin/wa" ] || { printf 'fast: refused(pin_not_executable): %s\n' "$pin/wa" >&2; return 1; }
  copied=$((copied + 1)); size=$(wc -c <"$pin/wa" 2>/dev/null || echo 0); bytes=$((bytes + size))
  WA_FAST_PINNED="$pin/wa"; WA_FAST_PINNED_FILES=$copied; WA_FAST_PINNED_BYTES=$bytes
  return 0
}

# wa_fast_pin_components <source set dir> <work dir> -> prints the pinned component directory, or the source
#   when there is nothing to copy. Same reason as the binaries: a component a row loads must be the one this run
#   built, not whatever the shared set holds after the next rebuild.
wa_fast_pin_components() { # <source> <work>
  local src=${1-} work=${2-} pin files
  [ -n "$src" ] && [ -d "$src" ] && [ -n "$work" ] || return 0
  pin="$work/bin/components"
  mkdir -p "$pin" 2>/dev/null || { printf '%s\n' "$src"; return 0; }
  chmod +x "$pin" 2>/dev/null || true
  files=$(ls -1 "$src"/*.wasm 2>/dev/null | wc -l)
  [ "$files" -gt 0 ] || { printf '%s\n' "$src"; return 0; }
  cp -f --reflink=auto "$src"/*.wasm "$pin/" 2>/dev/null || cp -f "$src"/*.wasm "$pin/" 2>/dev/null || { printf '%s\n' "$src"; return 0; }
  for name in "$src"/*.wasm.sha256 "$src"/*.json; do
    [ -f "$name" ] && cp -f "$name" "$pin/" 2>/dev/null
  done
  [ "$(ls -1 "$pin"/*.wasm 2>/dev/null | wc -l)" -ge "$files" ] || { printf '%s\n' "$src"; return 0; }
  printf '%s\n' "$pin"
}
