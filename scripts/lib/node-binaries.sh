#!/usr/bin/env bash
# Prebuilt node binaries: built once on the machine that has the toolchain, installed everywhere
# (docs/COMPONENTS.md, "The node binary itself").
#
# WHY. A node deploy ends in a `cargo build` of `wa` and `wa-sentinel`. That is fine on a machine with
# 16 threads and a warm cargo cache and it is not fine on openclaw (Ubuntu arm64, 2 cores, disk 99%
# full): the wasmtime 50 upgrade it needs is a full rebuild of ~600 crates, which that box can neither
# fit nor afford. The components already solved this problem for wasm (one portable artifact, pinned in
# `components.lock`, fetched from a release by the node that needs it); a binary is not portable, so the
# pin has to be per target triple, and that is the only difference:
#
#   release tag     node-<first 12 hex of the source commit>
#   pins            node-<sha12>.manifest - one row per target triple, the release's own identity, plus
#                   `compiled_inputs=<sha256>`: the digest of the paths a binary is compiled from
#   payload         wa-<triple>-<sha12>, wa-sentinel-<triple>-<sha12>
#
# A node asks first for the release its own commit names (never "the latest": a deploy installs the commit
# it holds, and a binary from another commit is not that commit's build), verifies the manifest's
# source_commit against its own 40-hex HEAD, then verifies sha256 AND size of both binaries against the
# manifest before anything is cached or staged. A refusal is never a fallback - `node_hash_mismatch`
# means the bytes that claim to be this commit's are not - and only "nothing is published for this
# commit and target" (node_release_unavailable) lets a deploy build the tree instead.
#
# THE ONE EXCEPTION, and it is not "the latest": a commit that changes no compiled input does not need a
# binary of its own, so when no release names this commit the node looks for the NEWEST published release
# whose `compiled_inputs=` digest equals the digest of its own commit (wa_compiled_inputs_digest /
# wa_node_release_digest_search). A docs-only or Lua-only commit is then installed from an older commit's
# verified bytes instead of being compiled - the case this exists for is a node that cannot compile at all
# (openclaw). The digest is the same classification `deploy.sh`'s Lua fast path already uses (see
# wa_compiled_input for the one definition), and the bytes are still verified against the manifest they
# came with, so a mismatched release refuses exactly as before.
#
# What this lib deliberately does NOT do: decide whether building is affordable (that is deploy.sh, with
# scripts/check-disk-floor.sh, because only the deploy knows the tree and the install), and publish
# (scripts/publish-node-binaries.sh prints the `gh` command for a human; nothing here ever runs gh).
#
# Sourced by scripts/deploy.sh and by scripts/publish-node-binaries.sh; exercised by
# scripts/test-node-binaries.sh (the publish half) and scripts/test-deploy-node-binaries.sh (this half).

# The signature gate lives in its own file because three other scripts need it too (scripts/linux/
# bootstrap.sh, scripts/upgrade.sh, and each publisher); sourcing it here means a caller of this lib has
# the gate without a second step, and there is one implementation of "is this release signed".
# (Best effort here, refusal below: a caller that lost the lib must not silently accept a release.)
if ! command -v wa_release_verify_sums >/dev/null 2>&1; then
  _wa_release_signing_lib="$(dirname "${BASH_SOURCE[0]}")/release-signing.sh"
  if [ -f "$_wa_release_signing_lib" ]; then . "$_wa_release_signing_lib"; fi
  unset _wa_release_signing_lib
fi
# THE DOWNLOAD ITSELF lives in its own file (scripts/lib/download-asset.sh): no total-time cap, a stall
# window instead, resume on a partial file, a refusal that names the HTTP status / byte count / curl exit,
# and progress into the phase file a follower reads. Sourced here - and by scripts/lib/deploy-components.sh -
# so every release asset of this channel goes through ONE implementation (24/11).
if ! command -v wa_download_asset >/dev/null 2>&1; then
  _wa_download_lib="$(dirname "${BASH_SOURCE[0]}")/download-asset.sh"
  if [ -f "$_wa_download_lib" ]; then . "$_wa_download_lib"; fi
  unset _wa_download_lib
fi

# <file> -> sha256 on stdout; 7 when no sha tool exists. Same expression as the component lib, on
# purpose: a deploy that can verify one pin can verify the other.
wa_node_sha256() {
  wa_node_sha256_stdin < "$1"
}

# stdin -> sha256 of those bytes on stdout; 7 when no sha tool exists. The compiled-inputs digest is a
# hash of a *stream* (a sorted list, not a file on disk), and it must be the same hash on every host.
wa_node_sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    return 7
  fi
}

# Keep zig cc for cross-compiling the C dependencies, but use Rust's self-contained
# musl for the final link. Zig 0.17's libc uses SmpAllocator: short-lived threads
# strand freed buffers on other CPUs' free lists. cargo-zigbuild sets its own
# linker unless the target-specific environment variable is already set. This
# covers both workspaces and both targets in a single multi-target invocation.
wa_musl_linkers() {
  export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld
  export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld
}

# ---- compiled inputs: which paths a binary is built from (job relmatch) ---------------------------
#
# WHY THIS IS ONE FUNCTION. `deploy.sh`'s Lua fast path already answers "does this change need a new
# binary?" by classifying every changed path, and a published release now answers the same question from
# the other end: the manifest carries a digest of the COMPILED INPUTS of the commit it was built from, and
# a deploy accepts that release for any commit whose compiled inputs hash to the same digest. Two
# spellings of "compiled input" would let the fast path and the digest disagree about the same file, and
# the disagreement would be invisible until a node installed a binary that is not its commit's build. So
# the classification lives here, and both halves call it.
#
# <path> -> 0 when a change to this path changes the BYTES OF THE BINARY (rust/, wit/, Cargo files,
# code-mode build inputs, config, the lock files ...), 1 when it does not (docs, tests, UI, modules,
# skills, jobs, reviews, fixtures, the vault, and every script except the ones that build the binary). A
# top-level `<name>.md` is documentation; any other top-level file (Cargo.lock, components.lock,
# .gitignore) is an input.
#
# THE EMBEDDED TREE IS AN INPUT TOO, AND IT IS NOT LISTED HERE (2026-12-03, main bffc94ff). `lua/**` was
# classified "not compiled" on 30/11, because the rows set WASM_AGENT_LUA_ROOT and read the tree's Lua
# rather than the copy the binary carries - true of the rows, FALSE of the artifact. The binary embeds
# `lua/core`, `lua/vendor` and the four `AGENTS.*.md` notes (rust/wa-host/build.rs, `generate_embedded`),
# so a Lua-only commit is a different binary, and every reuse key that ignored it measured or shipped the
# previous commit's embedded Lua under the new commit's name. MEASURED on main bffc94ff: health reused the
# b99133fb binary for a landing that changed lua/core only, and the first row that reads the embedded copy
# (scripts/test-binary-data-files.sh) went red twice against a binary that predates the code under test.
#
# So the list is DERIVED FROM THE BUILD, not written here: `wa_embedded_roots` reads the roots out of
# `rust/wa-host/build.rs` at the commit being judged, and `wa_embedded_input` classifies a path against
# them. A build script that cannot be read or understood is NOT "no roots" - the classification then fails
# closed (every path is an input), because a rebuild costs an incremental link and a wrong reuse costs a
# measurement of the wrong commit.
#
# THE RULES ARE DATA, AND THIS STRING IS THEIR ONE OWNER (law 17). The queue's classifier
# (scripts/lib/landing-queue.mjs, compiledInput) does not restate them: it reads this very string out of
# this file, so the deploy and the queue cannot disagree. Until 14/12 the queue carried a hand copy
# "pinned by a parity test", and the rust/wa-engine/ change landed in this copy only: the deploy gate
# refused the branch with "queue-only rust/wa-engine/..." (16 paths). One rule per line, read top to
# bottom; the FIRST glob that matches the path decides: "+" is a compiled input, "-" is not. A glob is a
# bash pattern in which only "*" is special (it matches "/" too, as in a case arm); the queue refuses any
# other metacharacter rather than guess how bash would read it.
#
# Why each "-" is here:
#   * lua/ docs/ tests/ ui/ modules/ skills/ jobs/ benchmarks/ review*/ fixtures/ vault/ scripts/ are not
#     built into the binary - except the scripts that ARE build inputs (the "+ scripts/..." lines): the
#     code-mode bundle and its provisioning decide what a release binary embeds (publish-node-binaries.sh
#     sets WA_CODEMODE_BUILD_ASSETS).
#   * releases/ is the release lane's own publication index (releases/index-linux.json, written by every
#     compiled cut's linux step straight onto main): nothing builds it. As a compiled input it moved
#     compiled_inputs= on every cut's own commit, so the commit after a release was never Lua-only and its
#     deploy rebuilt the binary (measured 08/12).
#   * factory/, measure/ and records/ are the factory's own data (the module map, the engine switch,
#     measurements, row records): no build script and no include_str! reads them (rust/wa-engine reads the
#     module map at run time). As compiled inputs they made 30 of the last 300 main commits rebuild the
#     host for a data edit, and a proof on 10/12 rebuilt for factory/engine-selects alone (measured 10/12).
#   * rust/wa-engine/ is the proof engine: its own binary, released by scripts/engine-release.sh under its
#     own key, and no crate of the node names it (scripts/test-deploy-node-binaries.sh fails the day one
#     does). As a node input it made every engine edit rebuild wa (golden-path handover 12/12: 226 + 426 s
#     for a one-line engine change); the kept engine is judged by its own inputs (scripts/required-rows.sh,
#     engine_inputs). rust/Cargo.lock stays a compiled input, so an engine dependency move still rebuilds.
#   * i and w are the two root installer scripts. Other unknown root files still require a build.
WA_COMPILED_INPUT_RULES='
+ scripts/codemode*
+ scripts/build-*
+ scripts/provision-codemode*
- lua/*
- docs/*
- tests/*
- ui/*
- modules/*
- skills/*
- jobs/*
- benchmarks/*
- review/*
- reviews/*
- review-evidence/*
- fixtures/*
- vault/*
- scripts/*
- releases/*
- factory/*
- measure/*
- records/*
- rust/wa-engine/*
+ */*
- *.md
- i
- w
+ *
'
# Parsed once, at source time, into two arrays (sign, glob); the classifier below is a loop of builtins,
# because the digest calls it once per path of the tree (a fork per line measured 24 s).
_WA_CI_SIGNS=()
_WA_CI_GLOBS=()
while IFS= read -r _wa_ci_line; do
  case "$_wa_ci_line" in
    '+ '*|'- '*) _WA_CI_SIGNS+=("${_wa_ci_line%% *}"); _WA_CI_GLOBS+=("${_wa_ci_line#? }") ;;
  esac
done <<EOF_WA_CI
$WA_COMPILED_INPUT_RULES
EOF_WA_CI
unset _wa_ci_line

wa_compiled_input() {
  local path="${1:-}" i
  [ -n "$path" ] || return 1
  for i in "${!_WA_CI_GLOBS[@]}"; do
    # shellcheck disable=SC2053 # the right side is a pattern on purpose
    if [[ $path == ${_WA_CI_GLOBS[$i]} ]]; then
      [ "${_WA_CI_SIGNS[$i]}" = + ]
      return
    fi
  done
  return 1
}

# The digest's own identity, hashed as the first line: a future change to wa_compiled_input (a path
# reclassified) MUST invalidate every old manifest's digest rather than silently re-match, and bumping this
# string is how it does that.
# /2 (08/12): releases/ is no longer a compiled input.
# /3 (10/12): factory/, measure/ and records/ are no longer compiled inputs.
# /4 (14/12): rust/wa-engine/ is not a node input (the engine has its own release key).
# /5: the root installer bridges i and w are not node inputs.
WA_COMPILED_INPUTS_SCHEMA='wasm-agent-compiled-inputs/5'

# THE INPUTS THE BINARY EMBEDS, READ OUT OF THE BUILD THAT EMBEDS THEM.
#
# `rust/wa-host/build.rs` (`generate_embedded`) is the one walk that decides which files end up inside the
# binary: it collects a set of directories and a set of single files, and `include_str!`s what it found.
# This reads THAT function out of the build script at the commit being judged (git show, never the working
# tree, so the answer is about the commit and not about whoever is standing in the checkout) and prints the
# roots it names. A path in the list is kept only when the commit actually carries it, which is what drops
# the build's own bookkeeping paths (`../..`, `embedded.rs` in OUT_DIR) without a second rule.
#
# Exit 2 when the commit has no build script; exit 3 when the walk cannot be understood (no root names
# found). Both are "unknown", and the caller MUST treat unknown as "everything is an input": a guess that
# reuses the wrong binary is the failure this file exists to prevent.
WA_EMBEDDED_ROOTS_SCHEMA='wasm-agent-embedded-roots/1'
wa_embedded_roots() { # <repo> [commit] -> one root per line, sorted
  local repo="${1:-}" commit="${2:-HEAD}" text candidate
  [ -n "$repo" ] || return 2
  text="$(git -C "$repo" show "${commit}:rust/wa-host/build.rs" 2>/dev/null)" || return 2
  [ -n "$text" ] || return 2
  printf '%s\n' "$text" \
    | sed -n '/fn generate_embedded/,/^}/p' \
    | sed -n 's/.*\.join("\([^"]\{1,\}\)").*/\1/p' \
    | sed 's:^\./::; s:/\+$::' \
    | LC_ALL=C sort -u \
    | while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        case "$candidate" in ../*|*/../*|*/..) continue ;; esac
        git -C "$repo" cat-file -e "${commit}:${candidate}" 2>/dev/null || continue
        printf '%s\n' "$candidate"
      done
}

# <repo> [commit] -> 0 and the roots in WA_EMBEDDED_ROOTS; 1 when the walk is unknown (fail closed).
wa_embedded_roots_load() {
  local repo="${1:-}" commit="${2:-HEAD}" roots
  WA_EMBEDDED_ROOTS=''; WA_EMBEDDED_ROOTS_KNOWN=0
  [ -n "$repo" ] || return 1
  roots="$(wa_embedded_roots "$repo" "$commit" 2>/dev/null)" || return 1
  [ -n "$roots" ] || return 1
  WA_EMBEDDED_ROOTS="$(printf '%s\n' "$roots" | tr '\n' ' ')"
  WA_EMBEDDED_ROOTS_KNOWN=1
  return 0
}

# <path> -> 0 when this path is one the binary embeds, 1 when it is not - and 0 (fail closed) when the walk
# is unknown, so an unreadable build script widens the key instead of narrowing it.
wa_embedded_input() {
  # IFS IS THE CALLER'S, AND THE CALLER MAY BE A `while IFS=$'\t' read` LOOP (wa_compiled_inputs_digest is
  # one): with a tab IFS the unquoted expansion below is ONE word, no root matches, and every embedded path
  # silently falls out of the digest - measured here, the lua/ lines vanished from it while the roots line
  # named them. IFS is a local, so the caller's is untouched on return.
  local IFS=$' \t\n'
  local path="${1:-}" root
  [ -n "$path" ] || return 1
  [ "${WA_EMBEDDED_ROOTS_KNOWN:-0}" = 1 ] || return 0
  for root in $WA_EMBEDDED_ROOTS; do
    case "$path" in
      "$root"|"$root"/*) return 0 ;;
    esac
  done
  return 1
}

# <repo> <commit> -> sha256 over the sorted `<path> <blob sha>` lines of every compiled-input path in that
# commit's tree, on stdout. 2 when the commit is not in this tree, 7 when no sha tool exists.
#
# Sorted and path-first on purpose: two commits with the same compiled inputs produce the same bytes here
# whatever order git lists them in, and the digest covers a tree (not a diff), so it does not matter which
# commit a deploy starts from.
wa_compiled_inputs_digest() {
  local repo="$1" commit="${2:-}" meta path sha
  git -C "$repo" rev-parse --verify -q "$commit^{commit}" >/dev/null 2>&1 || {
    printf 'compiled_inputs_commit_unknown: %s is not a commit in %s\n' "${commit:-?}" "$repo" >&2
    return 2
  }
  {
    printf '%s\n' "$WA_COMPILED_INPUTS_SCHEMA"
    # IFS is set ONCE for the loop, not per iteration: `while IFS=$(printf '\t') read` forks a command
    # substitution on every line, which over this tree's ~2,500 paths took 24s here and hung outright under
    # fork pressure (measured on wasm_the_first, 06/11). Everything in the loop body is a builtin.
    git -C "$repo" ls-tree -r --full-tree "$commit" 2>/dev/null \
      | { IFS=$'\t'; while read -r meta path; do
            [ -n "$path" ] || continue
            wa_compiled_input "$path" || continue
            sha="${meta##* }"
            printf '%s %s\n' "$path" "$sha"
          done; } \
      | LC_ALL=C sort
  } | wa_node_sha256_stdin
}

# <repo> <commit> -> sha256 over the files the BINARY EMBEDS at that commit, or nothing when the build's walk
# cannot be read (which the caller must treat as "unknown": see wa_binary_inputs_digest).
#
# The list is the build's own (rust/wa-host/build.rs, via wa_embedded_roots); the digest is over
# `<path> <blob sha>` lines, sorted, with the roots line first, so two commits that embed the same Lua answer
# the same bytes here whatever order git lists them in. Files ADDED under a root are inside the walk, so a new
# module cannot slip past it.
WA_EMBEDDED_INPUTS_SCHEMA='wasm-agent-embedded-inputs/1'
wa_embedded_inputs_digest() { # <repo> <commit>
  local repo="${1:-}" commit="${2:-HEAD}" meta path
  [ -n "$repo" ] || return 2
  git -C "$repo" rev-parse --verify -q "$commit^{commit}" >/dev/null 2>&1 || return 2
  wa_embedded_roots_load "$repo" "$commit" || return 2
  {
    printf '%s\n' "$WA_EMBEDDED_INPUTS_SCHEMA"
    printf 'roots %s\n' "$WA_EMBEDDED_ROOTS"
    git -C "$repo" ls-tree -r --full-tree "$commit" 2>/dev/null \
      | { IFS=$'\t'; while read -r meta path; do
            [ -n "$path" ] || continue
            wa_embedded_input "$path" || continue
            printf '%s %s\n' "$path" "${meta##* }"
          done; } \
      | LC_ALL=C sort
  } | wa_node_sha256_stdin
}

# <repo> <commit> -> THE KEY THAT SAYS "THIS IS THE SAME BINARY": compiled inputs AND embedded inputs, in one
# digest. This is the one a deploy, a release and the fast path compare; wa_compiled_inputs_digest alone
# answers the narrower "does this change need a build?" and is kept for that, because a node WITH a tree
# stages its own lua-core and does not read the embedded copy (scripts/test-cover-lua.sh part 1 holds that
# split).
#
# WHY THE TWO ARE NOT ONE FUNCTION (2026-12-03): folding the Lua into wa_compiled_inputs_digest would move a
# number that rows and every release manifest already read, and would answer two questions with one value.
# The reuse question is the one that was wrong: MEASURED on main bffc94ff, health reused the b99133fb binary
# for a Lua-only landing, and the first row that reads the embedded copy graded the previous commit.
#
# Nothing when either half cannot be hashed: a binary nobody can place must never be called this tree's.
WA_BINARY_INPUTS_SCHEMA='wasm-agent-binary-inputs/1'
wa_binary_inputs_digest() { # <repo> <commit>
  local repo="${1:-}" commit="${2:-HEAD}" compiled embedded
  compiled="$(wa_compiled_inputs_digest "$repo" "$commit" 2>/dev/null)" || return 2
  embedded="$(wa_embedded_inputs_digest "$repo" "$commit" 2>/dev/null)" || return 2
  [ -n "$compiled" ] && [ -n "$embedded" ] || return 2
  printf '%s\ncompiled=%s\nembedded=%s\n' "$WA_BINARY_INPUTS_SCHEMA" "$compiled" "$embedded" | wa_node_sha256_stdin
}

# <install> -> the digest of the compiled inputs the INSTALLED binary was built from, or nothing.
#
# `installed.txt` records it as `binary_inputs=` (record_installed in scripts/deploy.sh), and an install
# from before that line answers nothing - which is a named gap, not a guess: the caller falls back to the
# path diff, and a record without the digest is never read as "the same build".
wa_node_installed_inputs() {
  local install="${1:-}" digest
  [ -n "$install" ] || return 1
  digest="$(sed -n 's/^binary_inputs=//p' "$install/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  case "$digest" in
    "") return 1 ;;
    *[!0-9a-f]*) return 1 ;;
  esac
  [ "${#digest}" = 64 ] || return 1
  printf '%s\n' "$digest"
}

# <repo> <commit> <install> -> 0 when the installed binary IS this commit's build (reuse it), 1 when a
# binary is needed. Prints one reason line either way, so a deploy log and a test read the same sentence.
#
# WHY THIS IS A FUNCTION AND NOT A BLOCK IN deploy.sh. The deploy's Lua fast path ("this change compiled
# nothing, keep the installed binary") and the release's digest fallback ("this release IS this commit's
# binary" - wa_node_release_digest_search) are the same question asked from two ends, and they must not
# answer it differently about the same file. Both now read the SAME digest, from the same definition
# (wa_compiled_input), and this is the one place that compares them.
#
# Rule 1, content-addressed and preferred: the record names the digest the installed binary was built
# from; if this commit's compiled inputs hash to that digest, nothing compiled changed, and the binary is
# the right one regardless of WHICH commits stand between them, of git ancestry, or of how many paths a
# diff would list. This is what makes a Lua-only release skip the binary instead of fetching a build of it.
# Rule 2, the fallback for an install that records no digest: classify every path changed since the
# installed commit (needs that commit as an ancestor of this tree, which is why it is asked first).
# MAY THIS INSTALL KEEP ITS BINARY FOR THIS COMMIT? One function, one owner (2026-12-03).
#
# TWO NODE KINDS, and they consume different bytes:
#   (i)  a TREE node: <install>/lua-core exists, and the host loads it as the EMBEDDED tree
#        (rust/wa-host/src/main.rs, installed_tree()/load_lua_tree: the verified tree REPLACES the
#        compiled-in copy, so every embedded file - lua/core, lua/vendor AND the four AGENTS notes, which
#        scripts/lib/lua-tree.sh:29-30 stages alongside them - is read from disk). For it, a Lua-only or
#        notes-only commit is NOT a different program: the compiled inputs are the whole question, and
#        rebuilt-swapped-restarted for every Lua-only landing is pure cost.
#   (ii) a TREE-LESS node (download-installed, no lua-core): EMBEDDED is the compiled-in copy, so the full
#        binary key is the question - lua/ and the notes included.
# The release COVER stays on the full key: it decides what is PUBLISHED, and an artifact must be right for
# both kinds.
# MAY THIS INSTALL KEEP ITS BINARY FOR THIS COMMIT? One function, one owner (2026-12-03).
#
# TWO NODE KINDS, and they consume different bytes:
#   (i)  a TREE node: <install>/lua-core exists, and the host loads it as the EMBEDDED tree
#        (rust/wa-host/src/main.rs, installed_tree/load_lua_tree: the verified tree REPLACES the compiled-in
#        copy, so every embedded file - lua/core, lua/vendor AND the four AGENTS notes, which
#        scripts/lib/lua-tree.sh:29-30 stages beside them - is read from disk). For it a Lua-only or
#        notes-only commit is NOT a different program, and the row to compare is compiled_inputs=.
#   (ii) a TREE-LESS node (download-installed, no lua-core): EMBEDDED is the compiled-in copy, so the row
#        to compare is binary_inputs= - the full key, lua/ and the notes included.
#
# IT PRINTS THE DIGEST AND THE NAME OF THE ROW IT BELONGS TO, because the two rows mean two things and a
# caller that compares one against the other is comparing a compiled digest with a full one: they never
# match, and every Lua-only update would answer "needed" (the slowdown of 2026-12-03 11:30Z, which came back
# in through the record). A record written by a deploy older than this carries the COMPILED digest under
# binary_inputs=; on a staged node that row is not read any more, so an old record is simply "no row for this
# kind" and the caller falls to rule 2 - never a false "unchanged".
# <install> -> "staged-tree" or "embedded": WHERE THIS NODE'S LUA AND NOTES COME FROM, the one answer both the keep
# rule below and the release cover (wa_node_cover_key) read, so "which row matters for this node" cannot be decided
# twice. A node with <install>/lua-core/lua/core loads that staged tree in place of the compiled-in copy; any other
# node (download-installed, tree-less, or none named) runs what the binary embeds.
wa_node_kind() { # <install>
  if [ -n "${1:-}" ] && [ -d "$1/lua-core/lua/core" ]; then printf 'staged-tree\n'; else printf 'embedded\n'; fi
}

wa_binary_keep_digest() { # <repo> <commit> <install> -> 0 + "<digest> <row> <kind>"
  local repo="${1:-}" commit="${2:-}" install="${3:-}" digest
  [ -n "$repo" ] && [ -n "$commit" ] && [ -n "$install" ] || return 1
  if [ "$(wa_node_kind "$install")" = staged-tree ]; then
    digest="$(wa_compiled_inputs_digest "$repo" "$commit" 2>/dev/null)" || return 1
    printf '%s %s %s\n' "$digest" compiled_inputs staged-tree
  else
    digest="$(wa_binary_inputs_digest "$repo" "$commit" 2>/dev/null)" || return 1
    printf '%s %s %s\n' "$digest" binary_inputs embedded
  fi
  return 0
}

# <install> <row> -> the digest recorded under that row, or nothing. One reader, so a caller cannot pick the
# wrong row by accident (they have different meanings: compiled_inputs= is the build question,
# binary_inputs= is the whole-binary question).
wa_node_installed_row() {
  local install="${1:-}" row="${2:-}" digest
  [ -n "$install" ] && [ -n "$row" ] || return 1
  digest="$(sed -n "s/^$row=//p" "$install/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  [ -n "$digest" ] || return 1
  printf '%s\n' "$digest"
}

wa_node_binary_reuse() {
  local repo="${1:-}" commit="${2:-}" install="${3:-}" installed_commit installed_inputs digest changed compiled path
  [ -n "$repo" ] && [ -n "$commit" ] && [ -n "$install" ] || {
    printf 'binary: needed (no tree, commit or install named)\n'
    return 1
  }
  installed_commit="$(sed -n 's/^commit=//p' "$install/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  # Rule 1. THE KIND DECIDES THE ROW (2026-12-03): wa_binary_keep_digest says which digest answers for this
  # install and which row of the record names it - compiled_inputs= for a staged (tree) node, binary_inputs=
  # for a tree-less one. Comparing one row against the other never matches, which is how a Lua-only update on
  # a staged node started answering "needed" the moment the record and the rule used different keys.
  if keep="$(wa_binary_keep_digest "$repo" "$commit" "$install")"; then
    digest="${keep%% *}"; rest="${keep#* }"; row="${rest%% *}"; kind="${rest#* }"
    case "$digest" in
      *[!0-9a-f]*|"") printf 'binary: needed (this commit cannot be digested for a %s node, so it is not read as unchanged)\n' "$kind"; return 1 ;;
    esac
    if installed_inputs="$(wa_node_installed_row "$install" "$row")"; then
      if [ "$digest" = "$installed_inputs" ]; then
        printf 'binary: unchanged (%s=%s, %s)\n' "$row" "$digest" "$kind"
        return 0
      fi
      printf 'binary: needed (%s=%s, %s; the installed binary was built from %s)\n' "$row" "$digest" "$kind" "$installed_inputs"
      return 1
    fi
    # NO ROW FOR THIS KIND: an install recorded by an older deploy (which wrote the compiled digest under
    # binary_inputs=) cannot answer a staged node's question, and a missing row is never read as unchanged.
    printf 'binary: needed (%s is not recorded for this %s node)\n' "$row" "$kind"
    return 1
  fi
  # Rule 2.
  if [ -z "$installed_commit" ]; then
    printf 'binary: needed (the install records no commit and no compiled-inputs digest, so nothing says what its binary is)\n'
    return 1
  fi
  git -C "$repo" merge-base --is-ancestor "$installed_commit" "$commit" 2>/dev/null || {
    printf 'binary: needed (installed commit %s is not an ancestor of %s, so no change can be called non-compiled)\n' "${installed_commit:0:12}" "${commit:0:12}"
    return 1
  }
  changed="$(git -C "$repo" diff --name-only "$installed_commit" "$commit" 2>/dev/null)"
  if [ -z "$(printf '%s' "$changed" | tr -d '[:space:]')" ]; then
    printf 'binary: unchanged (no path differs from the installed commit %s)\n' "${installed_commit:0:12}"
    return 0
  fi
  compiled="" count=0
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    wa_compiled_input "$path" && { compiled="$compiled$path
"; count=$((count + 1)); }
  done <<CHANGED
$changed
CHANGED
  if [ "$count" -gt 0 ]; then
    printf 'binary: needed (%s compiled input(s) changed since the installed commit %s)\n' "$count" "${installed_commit:0:12}"
    return 1
  fi
  printf 'binary: unchanged (no compiled input changed since the installed commit %s; the record carried no digest, so paths were classified)\n' "${installed_commit:0:12}"
  return 0
}

# [uname -s] [uname -m] -> the target triple a release publishes for this machine, or non-zero when this
# machine is not one of the published targets (Windows: the deploy builds, exactly as before).
# WA_NODE_TARGET overrides the detection (a cross-built node, or a test naming a triple); WA_NODE_UNAME_S /
# WA_NODE_UNAME_M stand in for the two probes, the way WA_BOOTSTRAP_LIBC does in scripts/linux/bootstrap.sh,
# so a test can ask "what would a Windows node do" without a Windows node.
wa_node_target_triple() {
  local sys="${1:-${WA_NODE_UNAME_S:-$(uname -s 2>/dev/null)}}" mach="${2:-${WA_NODE_UNAME_M:-$(uname -m 2>/dev/null)}}" arch libc
  if [ -n "${WA_NODE_TARGET:-}" ]; then
    printf '%s\n' "$WA_NODE_TARGET"
    return 0
  fi
  case "$sys" in
    Linux) ;;
    *) return 1 ;;
  esac
  case "$mach" in
    aarch64|arm64) arch=aarch64 ;;
    x86_64|amd64) arch=x86_64 ;;
    *) return 1 ;;
  esac
  # ONE ROW PER ARCHITECTURE (04/12): releases ship static musl binaries, which run on glibc and musl hosts
  # alike, so the host's C library no longer picks a row (scripts/publish-node-binaries.sh DEFAULT_RELEASE_TARGETS).
  libc=musl
  printf '%s-unknown-linux-%s\n' "$arch" "$libc"
}

# <host triple> <published triple>... -> the row of a release this host installs, on stdout.
#
# A -gnu HOST IS SERVED BY ITS ARCH'S STATIC -musl ROW (13/12). Measured on nextcloud (aarch64, glibc 2.31): an
# installer whose detection still read the C library asked for aarch64-unknown-linux-gnu, every release since the
# switch to one static musl build per architecture (aa4c7c2a5, 04/12) publishes only -musl, and the install refused
# node_target_unpublished for a binary this host runs perfectly well - a static musl binary needs no libc of the
# host's. So: the host's own row when it is published; else the same architecture's -musl row; else 3 with the
# refusal on stderr naming the architecture and what the release does publish. Another ARCHITECTURE is never a
# substitute (an x86_64 host is not served by an aarch64 row), and nothing is guessed when the list is empty.
wa_node_triple_for_release() {
  local host="${1:-}" arch rest musl one published=""
  shift 2>/dev/null || true
  for one in "$@"; do published="$published${published:+ }$one"; done
  [ -n "$host" ] || { printf 'node_target_unknown: no target triple for this host\n' >&2; return 3; }
  for one in "$@"; do [ "$one" = "$host" ] && { printf '%s\n' "$host"; return 0; }; done
  arch="${host%%-*}"
  rest="${host#*-}"
  case "$rest" in
    unknown-linux-gnu*)
      musl="$arch-unknown-linux-musl"
      for one in "$@"; do
        if [ "$one" = "$musl" ]; then
          printf 'node_target_musl_instead: %s is not published; installing %s (static musl, runs on any Linux libc)\n' "$host" "$musl" >&2
          printf '%s\n' "$musl"
          return 0
        fi
      done ;;
  esac
  printf 'node_arch_unpublished: this host is %s (%s) and the release publishes no row for that architecture (it publishes: %s)\n' \
    "$arch" "$host" "${published:-nothing}" >&2
  return 3
}

# <manifest> -> the target triples a node manifest pins, space-separated (the rows, not the key=value lines).
wa_node_manifest_triples() {
  awk '!/=/ && NF >= 5 && $1 !~ /^#/ {printf "%s%s", (n++ ? " " : ""), $1} END {if (n) printf "\n"}' "$1" 2>/dev/null
}

# A separate signed asset keeps the shell-only bootstrap kit readable by older nodes.
wa_node_parts_unpack() { # archive commit fresh-private-directory
  local archive="$1" commit="$2" dest="$3" listing
  listing="$(LC_ALL=C tar -tvf "$archive")" || return 2
  printf '%s\n' "$listing" | awk '
    !/^-/ || NF != 6 || $6 !~ /^[a-zA-Z0-9_][a-zA-Z0-9_.\/-]*$/ ||
    $6 ~ /\/(\.|\.\.|\.git)?(\/|$)/ || seen[$6]++ {exit 1}
  ' || { echo 'release_parts_unsafe: unexpected archive member' >&2; return 2; }
  tar --no-same-owner --no-same-permissions -xf "$archive" -C "$dest" || return 2
  printf '%s\n' "$commit" | cmp -s - "$dest/parts-commit.txt" || { echo 'release_parts_stamp_mismatch' >&2; return 2; }
  [ -f "$dest/scripts/deploy-shipped.json" ] && [ -f "$dest/scripts/upgrade.sh" ] &&
    [ -f "$dest/scripts/lib/shipped-set.mjs" ] &&
    "${NODE_BIN:-node}" "${4:-$dest/scripts/lib/shipped-set.mjs}" --check "$dest"
}

# upgrade.sh adds literal UI lists (pre-view releases have only two). Read them
# as data from the target revision; never source target shell on the signer.
wa_node_parts_ui() {
  LC_ALL=C awk -F '"' '
    /^UI_(FONT_|VIEW_)?FILES=/ {
      if (NF != 3 || $3 != "" || ++seen[$1] != 1 || !$2) exit 1
      n = split($2, names, " ")
      for (i = 1; i <= n; i++) {
        if (names[i] !~ /^[a-zA-Z0-9_][a-zA-Z0-9_.-]*(\/[a-zA-Z0-9_][a-zA-Z0-9_.-]*)*$/) exit 1
        print "ui/" names[i] "\tinstall"
      }
    }
    END { if (!seen["UI_FILES="] || !seen["UI_FONT_FILES="]) exit 1 }
  ' "$1/scripts/upgrade.sh" || { echo 'release_parts_ui_invalid: expected literal upgrade UI lists' >&2; return 2; }
}

# Expand against the commit, not the publisher checkout. Compare expansions after
# unpacking too: an omitted skill or glob member can shrink the set silently.
wa_node_parts_pack() ( # repo commit output
  set -o pipefail
  local root="$1" commit="$2" out="$3" work tree reader ui scope rel staged dst
  work="$(mktemp -d "${TMPDIR:-/tmp}/wa-parts.XXXXXXXX")" || return 2
  trap 'rm -rf "$work"' EXIT
  # Do not run code from a --commit tree on the signing host.
  tree="$work/tree"; reader="$(dirname "${BASH_SOURCE[0]}")/shipped-set.mjs"
  mkdir "$tree" "$work/check" || return 2
  git -C "$root" archive --format=tar "$commit" | tar -xf - -C "$tree" || return 2
  # Only ordinary files are eligible. Never follow a target link on the signer.
  find "$tree" -type l -delete || return 2
  node "$reader" --check "$tree" || return 2
  node "$reader" --parts "$tree" > "$work/list" || return 2
  wa_node_parts_ui "$tree" > "$work/ui" || return 2
  cat "$work/list" "$work/ui" > "$work/expected" || return 2
  awk -F '\t' 'NF != 2 || $1 !~ /^[a-zA-Z0-9_][a-zA-Z0-9_.\/-]*$/ || $1 ~ /\/(\.|\.\.|\.git)?(\/|$)/ {exit 1}
    !seen[$1]++ {print $1}' "$work/expected" > "$work/files" || return 2
  printf '%s\n' "$commit" > "$tree/parts-commit.txt" || return 2
  tar --format=ustar --mtime=@0 --owner=0 --group=0 --numeric-owner --mode='u+rwX,go+rX,go-w' \
    --no-recursion -cf "$out" -C "$tree" parts-commit.txt --verbatim-files-from -T "$work/files" || return 2
  wa_node_parts_unpack "$out" "$commit" "$work/check" "$reader" || return 2
  node "$reader" --parts "$work/check" | cmp - "$work/list" || return 2
  # Exercise upgrade's actual staging on fresh destinations, using only trusted
  # publisher helpers. Compare rows too: a failed producer in process substitution
  # can otherwise leave stage_parts successful with a partial declaration.
  . "$(dirname "$reader")/shipped-manifest.sh" || return 2
  ui="$(cut -f1 "$work/ui")" || return 2
  wa_shipped_stage_parts "$work/check" "$work/install" "$work/config" node "$ui" "$work/stage" >/dev/null || return 2
  awk -F '\t' '{print $2 "\t" $1}' "$work/stage" | cmp - "$work/expected" || return 2
  while IFS=$'\t' read -r scope rel staged dst; do
    cmp "$tree/$rel" "$staged" || return 2
  done < "$work/stage"
)

# ---- THE INSTALLER BELONGS TO THE RELEASE (13/12) -------------------------------------------------------------
# A release-installed node used to run whatever scripts/release-install.sh (and the lib beside it) its LAST install
# left - so a fix to installer logic could never reach a node whose old installer blocked the very update that would
# deliver it (nextcloud, measured 13/12: an installer from 21/11 asked for a -gnu row no release publishes any more).
# Every node release now carries its own installer kit, release-installer-<sha12>.tar, listed in the release's
# SIGNED SHA256SUMS. scripts/release-install.sh fetches it before anything that depends on its own logic (the row it
# would pick, the files it would stage), verifies it against those signed sums, and hands the install to it.
# The kit is the commit's own files, never this host's working copy, packed so the same commit is the same bytes
# (a re-run of the publisher must not invalidate a signature over the sums).
WA_NODE_INSTALLER_FILES="scripts/release-install.sh scripts/lib/node-binaries.sh scripts/lib/release-signing.sh scripts/lib/download-asset.sh scripts/lib/lua-tree.sh scripts/lib/service-target.sh"

# <sha12 | 40-hex> -> the kit's asset name.
wa_node_installer_asset() {
  local short
  short="$(wa_node_short_sha "${1:-}")" || return 2
  printf 'release-installer-%s.tar\n' "$short"
}

# <source root> <out file> -> a reproducible tar of WA_NODE_INSTALLER_FILES under <source root>: fixed order, epoch
# mtime, root owner, normalised modes. 2 when a file is missing (a kit without its lib is not an installer).
wa_node_installer_pack() {
  local src="$1" out="$2" f
  for f in $WA_NODE_INSTALLER_FILES; do
    [ -f "$src/$f" ] || { printf 'installer_file_missing: %s\n' "$src/$f" >&2; return 2; }
  done
  # shellcheck disable=SC2086
  tar --format=ustar --mtime=@0 --owner=0 --group=0 --numeric-owner --mode='a+rX,u+w,go-w' \
    -cf "$out" -C "$src" $WA_NODE_INSTALLER_FILES
}

# <tar> -> 0 when every member is one of WA_NODE_INSTALLER_FILES (no absolute path, no .., nothing else).
wa_node_installer_members_ok() {
  local entry list
  list="$(tar -tf "$1" 2>/dev/null)" || return 1
  [ -n "$list" ] || return 1
  while IFS= read -r entry; do
    case " $WA_NODE_INSTALLER_FILES " in *" $entry "*) ;; *) printf 'installer_member_unexpected: %s\n' "$entry" >&2; return 1 ;; esac
  done <<< "$list"
  return 0
}

# <40-hex commit> -> `node-<first 12>`; 2 when it is not a full commit id. The full id is what the
# manifest is checked against, so a tag that collides on 12 hex cannot install another commit's bytes.
wa_node_release_tag() {
  case "${1:-}" in
    *[!0-9a-f]*) return 2 ;;
    ????????????????????????????????????????) printf 'node-%s\n' "${1:0:12}" ;;
    *) return 2 ;;
  esac
}

# <40-hex commit | 12-hex short> -> the short sha the asset names carry. Both spellings are accepted
# because a tag (`node-<sha12>`) and a commit are the same identity seen from two callers.
wa_node_short_sha() {
  local value="${1:-}"
  case "$value" in *[!0-9a-f]*) return 2 ;; esac
  case "${#value}" in
    12) printf '%s\n' "$value" ;;
    40) printf '%s\n' "${value:0:12}" ;;
    *) return 2 ;;
  esac
}

# <repo> -> owner/repo the node-binary release lives in. WA_NODE_RELEASE_REPO wins (fork, mirror), else
# origin's own GitHub slug, else the source of truth every tree in this fleet is a worktree of. A node's
# origin is often a local path, and it is exactly those nodes that need the release.
wa_node_release_repo() {
  local repo="$1" url
  if [ -n "${WA_NODE_RELEASE_REPO:-}" ]; then
    printf '%s\n' "$WA_NODE_RELEASE_REPO"
    return 0
  fi
  url="$(git -C "$repo" config --get remote.origin.url 2>/dev/null)"
  case "$url" in
    *github.com[:/]*)
      url="${url##*github.com[:/]}"
      url="${url%.git}"
      case "$url" in
        */*) printf '%s\n' "$url"; return 0 ;;
      esac ;;
  esac
  printf '%s\n' "Magaav/wasm-agent"
}


# ---- the ancestry window a release binary carries ------------------------------------------------
#
# WHY. A node's install guard asks the CANDIDATE binary "do you contain what is running?"
# (wa --contains, rust/wa-host/src/build_info.rs). The binary answers from the ancestor list build.rs
# embedded, which is 'git rev-list HEAD' AT BUILD TIME - so a build from a shallow clone carries a
# window that stops at the cut. MEASURED 21/11: the release of bfad4f8f was asked about 7ddbfa98, a
# commit 42 back and inside its window, and refused the install. Two things were wrong, and this lib
# answers the second: the consumer (contains) must search the list it has, and the PRODUCER must build
# from a checkout whose window reaches at least the previous release - otherwise every node updating
# from N-1 to N asks about a commit below the cut and gets 'unknown' forever.
#
# The floor is a fact git can answer: the newest 'node-*' release tag that is an ancestor of the
# commit being built. When the history to answer it is not in this clone (a shallow one cannot see
# below the cut, and rev-list --max-parents=0 would return the CUT and call it the root), that is
# unknown - never "the root commit" - and the caller deepens the clone and asks again.

# <repo> <commit> -> the commit the ancestry window must contain (the previous release's commit, or the
# root commit of a full history when no release tag is reachable). 2 = this clone cannot say, with the
# reason on stderr; the caller must deepen and ask again.
wa_ancestry_window_floor() {
  local repo="${1:-}" commit="${2:-}" shallow tag
  [ -n "$repo" ] && [ -n "$commit" ] || { printf 'ancestry_floor_args\n' >&2; return 2; }
  git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || { printf 'not_a_checkout\n' >&2; return 2; }
  git -C "$repo" rev-parse --verify -q "${commit}^{commit}" >/dev/null 2>&1 \
    || { printf 'commit_not_in_clone\n' >&2; return 2; }
  shallow="$(git -C "$repo" rev-parse --is-shallow-repository 2>/dev/null)"
  if [ "$shallow" = true ]; then
    # A shallow clone's 'no tag below here' and its 'root commit' are both the CUT wearing a disguise.
    printf 'shallow_window_unknown\n' >&2
    return 2
  fi
  tag="$(git -C "$repo" describe --tags --abbrev=0 --match 'node-*' "$commit" 2>/dev/null)"
  if [ -n "$tag" ]; then
    git -C "$repo" rev-parse --verify -q "${tag}^{commit}" 2>/dev/null && return 0
    printf 'release_tag_unreadable\n' >&2
    return 2
  fi
  # No release has been published from this history: the whole history is the window.
  git -C "$repo" rev-list --max-parents=0 "$commit" 2>/dev/null | head -1 | grep -q . || {
    printf 'root_commit_unavailable\n' >&2; return 2; }
  git -C "$repo" rev-list --max-parents=0 "$commit" 2>/dev/null | head -1
}

# <repo> -> 0 when the clone now carries its full history, 2 when it still does not (reason on stderr).
# ONE bounded fetch, then the question is asked again by the caller: a deepen that reports success and
# leaves a shallow repository would be the same lie as a shallow build claiming a complete window.
wa_ancestry_deepen() {
  local repo="${1:-}" out
  [ -n "$repo" ] || { printf 'ancestry_deepen_args\n' >&2; return 2; }
  git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || { printf 'not_a_checkout\n' >&2; return 2; }
  [ "$(git -C "$repo" rev-parse --is-shallow-repository 2>/dev/null)" = true ] || return 0
  if out="$(git -C "$repo" fetch --unshallow --tags origin 2>&1)"; then :; else
    printf 'deepen_failed: %s\n' "${out##*$'\n'}" >&2
    return 2
  fi
  [ "$(git -C "$repo" rev-parse --is-shallow-repository 2>/dev/null)" = true ] && {
    printf 'deepen_left_shallow\n' >&2; return 2; }
  return 0
}


# <manifest> <key> -> the value of a KEY=VALUE line (empty when absent). The header is KEY=VALUE; the
# target rows are not, which is how the two are told apart without a second file.
wa_node_manifest_value() {
  [ -f "$1" ] || return 2
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1
}

# <manifest> <triple> -> "<sha256> <bytes> <sentinel sha256> <sentinel bytes>"; 2 no manifest, 3 unpinned.
# A row is a line whose first field is not KEY=VALUE and which has the five fields a pin needs.
wa_node_manifest_pin() {
  local manifest="$1" triple="$2" line
  [ -f "$manifest" ] || return 2
  line="$(awk -v want="$triple" '
    /^[[:space:]]*(#|$)/ {next}
    index($1, "=") {next}
    $1 == want && $2 ~ /^[0-9a-f]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9a-f]+$/ && $5 ~ /^[0-9]+$/ {print $2, $3, $4, $5; found = 1; exit}
    END {exit !found}
  ' "$manifest")" || return 3
  [ -n "$line" ] || return 3
  printf '%s\n' "$line"
}

# <file> -> "elf:<hex machine>" / "pe" / "unknown". Two bytes of header are enough to refuse a binary the
# node cannot execute (an x86_64 `wa` installed on arm64 fails at exec time, after the swap).
# <stage dir> -> 0 when the staged set carries the program that draws the terminal, 1 when it does not.
# ONE DEFINITION, because two callers must agree about it: the deploy (which refuses to INSTALL a set
# without the program) and the covering-release fallback (which must still UPDATE a node whose newest
# release predates the program - it builds the tree instead of refusing the update).
wa_node_set_has_program() {
  local stage="$1"
  [ -f "$stage/wa-term" ] || [ -f "$stage/wa-term.exe" ]
}

# <manifest> <triple> -> "<wa-term sha256> <bytes>" for the row that names the program; 2 no manifest,
# 3 a row that does not pin it (an older release). The pair's reader above is unchanged on purpose: every
# caller of it takes exactly <sha> <bytes> <sentinel sha> <sentinel bytes>.
wa_node_manifest_program() {
  local manifest="$1" triple="$2" line
  [ -f "$manifest" ] || return 2
  line="$(awk -v want="$triple" '
    /^[[:space:]]*(#|$)/ {next}
    index($1, "=") {next}
    $1 == want && $6 ~ /^[0-9a-f]+$/ && $7 ~ /^[0-9]+$/ {print $6, $7; found = 1; exit}
    END {exit !found}
  ' "$manifest")" || return 3
  [ -n "$line" ] || return 3
  printf '%s\n' "$line"
}

wa_node_binary_shape() {
  local file="$1" magic machine
  [ -f "$file" ] || { printf 'missing\n'; return 2; }
  magic="$(od -An -tx1 -N4 "$file" 2>/dev/null | tr -d ' \n')"
  case "$magic" in
    7f454c46) machine="$(od -An -tx1 -j18 -N1 "$file" 2>/dev/null | tr -d ' \n')"; printf 'elf:%s\n' "${machine:-??}" ;;
    4d5a*) printf 'pe\n' ;;
    *) printf 'unknown\n' ;;
  esac
}

# <triple> -> the ELF machine byte a binary of that triple must carry (EM_AARCH64 b7, EM_X86_64 3e),
# empty for a triple this lib does not check. The publish script and the deploy both read it from here,
# so the check cannot drift between the two halves.
wa_node_triple_machine() {
  case "${1:-}" in
    aarch64-unknown-linux-*) printf 'b7\n' ;;
    x86_64-unknown-linux-*) printf '3e\n' ;;
    *) printf '' ;;
  esac
}

# <tag> -> the base wa_node_fetch_asset should read that tag's assets from. The ordinary channel builds the
# tag into its own URL (`https://github.com/<repo>/releases/download/<tag>/<asset>`, or `gh release
# download <tag>`), so the base is passed through untouched. A local stub directory - what the tests and a
# hand-copied release use - may hold ONE SUBDIRECTORY PER TAG (`<dir>/node-<sha12>/`), which is how several
# releases are stood up without a network; when that subdirectory exists it is the base for that tag.
wa_node_tag_base() {
  local tag="$1" base="${WA_NODE_BINARIES_URL:-}"
  case "$base" in file://*) base="${base#file://}" ;; esac
  if [ -n "$base" ] && [ -d "$base/$tag" ]; then printf '%s\n' "$base/$tag"; return 0; fi
  printf '%s\n' "${WA_NODE_BINARIES_URL:-}"
}

# <repo> <limit> -> the newest `node-<sha12>` release tags, one per line, newest first, at most <limit>.
#
# THE LIST IS PAGED (24/11). A release list is read for one question - "is any published release built
# from these compiled inputs" - and the answer for a release older than the first page is still "yes".
# Measured 24/11: the digest search looked at the newest 14 releases and gave up on a commit whose
# compiled inputs a release further down would have matched, so every install of that commit built
# (207.8-369.0 s here, 361.4 s to failure on work). The pages are 100 tags, the walk stops at <limit>,
# at the end of the pages, or at WA_NODE_RELEASE_LIST_SECONDS (default 25) - a bound that is named in
# the refusal, because a search that stopped early must not read as "nothing is published".
#
# WHERE THE LIST COMES FROM, in this order, so a test never touches the network and a node with no token
# still gets an answer:
#   1. WA_NODE_BINARIES_URL=<dir> with a `releases.txt` in it (one tag per line, newest first) - the stub a
#      test uses to stand up several releases without GitHub;
#   2. WA_NODE_BINARIES_URL=<dir> holding `node-<sha12>` subdirectories - newest by modification time;
#   3. `gh api` on the repository's releases (what the coordinator's gh token can see);
#   4. the public API, `https://api.github.com/repos/<repo>/releases` - anonymous, rate-limited, enough
#      for the handful of releases a digest search looks at.
# Anything that is not `node-<twelve hex>` is not this channel's release and is dropped here, once.
# THE ONE LIST OF WHAT A BUNDLE CARRIES, full names, no prefix arithmetic anywhere else.
WA_BUNDLE_MEMBERS="wa-sentinel wa-term wa-operations-supervisor"

wa_node_release_list() {
  # A STUB CHANNEL IS A CHANNEL (25/11): when WA_NODE_BINARIES_URL names a local directory or a file:// URL, the
  # tags are that directory's releases.txt, one tag per line. Without this the covering-release search could only be
  # exercised against the real release list (gh, a token, the network), so no row could prove the covering install.
  case "${WA_NODE_BINARIES_URL:-}" in
    file://*|/*)
      local _stub_base="${WA_NODE_BINARIES_URL#file://}"
      _stub_base="${_stub_base%/}"
      if [ -r "$_stub_base/releases.txt" ]; then
        sed -n 's/[[:space:]]*$//;/^$/d;p' "$_stub_base/releases.txt" | head -n "${2:-200}"
        return 0
      fi
      ;;
  esac
  local repo="$1" limit="${2:-20}" base="${WA_NODE_BINARIES_URL:-}" dir tags
  local budget="${WA_NODE_RELEASE_LIST_SECONDS:-25}" started page=1 batch seen=0
  [ -d "$repo" ] && repo="$(wa_node_release_repo "$repo")"
  case "$base" in file://*) base="${base#file://}" ;; esac
  if [ -n "$base" ] && [ -d "$base" ]; then
    if [ -f "$base/releases.txt" ]; then
      sed -n 's/^[[:space:]]*//;s/[[:space:]]*$//p' "$base/releases.txt" \
        | grep -E '^node-[0-9a-f]{12}$' | head -n "$limit"
      return 0
    fi
    for dir in $(ls -1dt "$base"/node-* 2>/dev/null); do
      printf '%s\n' "${dir##*/}"
    done | grep -E '^node-[0-9a-f]{12}$' | head -n "$limit"
    return 0
  fi
  if command -v gh >/dev/null 2>&1; then
    # THE LIMIT IS THE CALLER'S, NOT THE PAGE'S (24/11, Fable's review). A page carries 100 tags and
    # this loop kept whole pages, so `wa_node_release_list <repo> 20` answered with up to 100 - a bound
    # that lied about itself. The walk is collected and cut to <limit> before it is printed.
    tags="$(
      started=$SECONDS; page=1; seen=0
      while [ "$seen" -lt "$limit" ] && [ $((SECONDS - started)) -lt "$budget" ] && [ "$page" -le 50 ]; do
        batch="$(timeout "$budget" gh api "repos/$repo/releases?per_page=100&page=$page" --jq '.[].tag_name' 2>/dev/null \
          | grep -E '^node-[0-9a-f]{12}$' || true)"
        [ -n "$batch" ] || break
        printf '%s\n' "$batch"
        seen=$((seen + $(printf '%s\n' "$batch" | grep -c .)))
        page=$((page + 1))
      done
    )"
    if [ -n "$tags" ]; then printf '%s\n' "$tags" | head -n "$limit"; return 0; fi
  fi
  command -v curl >/dev/null 2>&1 || return 0
  curl -fsSL -m 60 "https://api.github.com/repos/$repo/releases?per_page=$limit" 2>/dev/null \
    | tr ',' '\n' | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\(node-[0-9a-f]\{12\}\)".*/\1/p' \
    | head -n "$limit"
  return 0
}

# <repo> <commit> <triple> -> the four asset names of one target's row, on stdout, one per line.
# The manifest is the release's identity, so it is fetched first and the binaries are named from it.
# <dir> <triple> <short> -> the member files a release pins, one per line.
# THE SUPERVISOR IS OPT-IN BY MANIFEST (decision 27/11): a release published before the two trailing columns existed
# carries no supervisor asset, and the fetch loops treat a missing asset as terminal - so an unconditional member
# would make every older release uninstallable. Nine fields in the row means the sibling is fetched, verified and
# made executable; seven means the release predates it and installs exactly as it always did.
wa_node_bundle_members() { # <dir> <triple> <short>
  local dir="$1" triple="$2" short="$3" fields
  printf 'wa-%s-%s\nwa-sentinel-%s-%s\n' "$triple" "$short" "$triple" "$short"
  [ -f "$dir/node-$short.manifest" ] || return 0
  fields="$(awk -v t="$triple" '$1==t{print NF; exit}' "$dir/node-$short.manifest" 2>/dev/null)"
  # wa-term IS A MEMBER TOO, and by the same rule: the manifest names its columns (wa-term_sha256/wa-term_bytes)
  # from the release that carries it, so SEVEN fields means the program travels with the node and FIVE means the
  # release predates it. Without this line the fetch loop never asked for the program, and the staging then
  # refused the set it had just downloaded: node_binary_missing: <cache>/<short>/<triple>/wa-term (measured).
  [ "${fields:-0}" -ge 7 ] 2>/dev/null && printf 'wa-term-%s-%s\n' "$triple" "$short"
  [ "${fields:-0}" -ge 9 ] 2>/dev/null && printf 'wa-operations-supervisor-%s-%s\n' "$triple" "$short"
  return 0
}

wa_node_asset_names() {
  local commit="$1" triple="$2" short
  short="$(wa_node_short_sha "$commit")" || return 2
  # ONE MEMBER LIST (law 17): every asset the bundle carries comes from here, so adding the supervisor did not
  # add a fourth hand-written pair to each loop.
  # THE BUNDLE'S MEMBERS, IN ONE PLACE (law 17). Every loop that names an asset - the publish list, the download
  # list, the staging copy - reads WA_BUNDLE_MEMBERS, so a member cannot be spelled one way here and another way
  # there. (A first attempt put bare suffixes in the list and prefixed them again in the loop, which produced
  # `wa-wa-sentinel-...` - every publish would have shipped wrong names.)
  local member names=""
  for member in $WA_BUNDLE_MEMBERS; do names="$names $member-$triple-$short"; done
  printf 'node-%s.manifest%s\n' "$short" "$names"
}

# <repo> <tag> <asset> <dest> [base]
#
# Fetch one release asset into <dest>. Returns 0, or 8 with the reason printed; 8 is the only code a
# caller may answer by building instead.
#   WA_NODE_BINARIES_URL=<dir>|file://<dir>  read those assets instead of the network (the stub the tests
#                                            use, and the way a hand-copied release is tried)
#   WA_NODE_BINARIES_URL=https://...         the base URL of the assets
#   unset                                    `gh release download`, then the public release URL
#
# THE REFUSAL SAYS WHY (24/11): an HTTP status, bytes received of bytes expected, seconds and attempts, and
# curl's exit code in words - never "unreachable" alone, and never the URL (it can carry a token or a
# signed query, and a refusal is logged). scripts/lib/download-asset.sh is where that is implemented for
# every asset of the release: manifest, SHA256SUMS, .sig, TRUSTED-KEYS, both binaries.
wa_node_fetch_asset() {
  local repo="$1" tag="$2" asset="$3" dest="$4" base="${5:-}" local_base url_base out rc
  [ -d "$repo" ] && repo="$(wa_node_release_repo "$repo")"
  mkdir -p "$dest" || { printf 'node_cache_unwritable: %s
' "$dest"; return 8; }
  local_base=""
  url_base=""
  case "$base" in
    file://*) local_base="${base#file://}" ;;
    http://*|https://*) url_base="$base" ;;
    ?*)
      if [ -d "$base" ]; then local_base="$base"
      else
        printf 'node_release_url_unusable: WA_NODE_BINARIES_URL=%s is neither an existing directory nor an http(s) URL
' "$base"
        return 8
      fi ;;
    '') ;;
  esac
  if [ -n "$local_base" ]; then
    [ -f "$local_base/$asset" ] || { printf 'node_release_incomplete: %s
' "$local_base/$asset"; return 8; }
    cp -f "$local_base/$asset" "$dest/$asset" || { printf 'node_cache_unwritable: %s
' "$dest/$asset"; return 8; }
    return 0
  fi
  if [ -n "$url_base" ]; then
    command -v wa_download_asset >/dev/null 2>&1 || {
      printf 'node_download_lib_missing: scripts/lib/download-asset.sh is not beside this tree, so %s cannot be fetched\n' "$asset"
      return 8
    }
    # NO TOTAL-TIME CAP, STALL DETECTION, RESUME, AND A REFUSAL THAT SAYS WHY (scripts/lib/download-asset.sh).
    # Measured 24/11: `-m 120` on this line refused a 55.3 MB asset on `work`, and the same asset arrived from
    # the same host in 13.6 s twenty-five minutes later; `2>/dev/null` had thrown away the one fact that would
    # have said which of slow, 404 or dropped it was.
    out="$(wa_download_asset "$url_base/$asset" "$dest/$asset" "$(wa_download_label "$asset")")"; rc=$?
    [ -z "$out" ] || printf '%s\n' "$out"
    [ "$rc" -eq 0 ] && return 0
    rm -f "$dest/$asset" "$dest/$asset.part" "$dest/$asset.part.hdr" "$dest/$asset.part.code" "$dest/$asset.part.err"
    return 8
  fi
  command -v wa_release_fetch >/dev/null 2>&1 || {
    printf 'node_download_lib_missing: scripts/lib/download-asset.sh is not beside this tree, so %s cannot be fetched\n' "$asset"
    return 8
  }
  # ONE OWNER (scripts/lib/download-asset.sh wa_release_fetch): gh only with a token, else the public URL first.
  out="$(wa_release_fetch "$repo" "$tag" "$asset" "$dest" "$(wa_download_label "$asset")")"; rc=$?
  [ -z "$out" ] || printf '%s\n' "$out"
  [ "$rc" -eq 0 ] && return 0
  rm -f "$dest/$asset" "$dest/$asset.part" "$dest/$asset.part.hdr" "$dest/$asset.part.code" "$dest/$asset.part.err"
  return 8
}

# <repo> <tag> <dir> -> 0 when this release's `SHA256SUMS` is signed by a key this node trusts.
#
# THE ONE GATE every release asset passes before it is cached or installed. It runs BEFORE the payloads are
# fetched, so a hostile or broken release is refused before its bytes are on this machine at all.
#
# Why a signature and not only the manifest: the manifest, the sums and the binaries all ship in the same
# release, so a checksum from that release proves only that the release agrees with itself - whoever can
# publish can swap both halves. The signature is made by a key that is NOT in the release (wa-vault's
# `release-signing`), and verified against the list this node already carries.
#
# Prints the refusal on stdout (the caller prints it) and answers with the verifier's code: 2 unsigned or
# incomplete, 3 the signature is about other bytes, 4 an untrusted key, 5 an unvouched rotation.
wa_node_verify_signature() {
  local repo="$1" tag="$2" dir="$3" base out asset
  # Fail CLOSED. A tree that lost the verifier cannot check a release, so it installs none of it.
  if ! command -v wa_release_verify_sums >/dev/null 2>&1; then
    printf 'release_unverified: scripts/lib/release-signing.sh is missing from this tree, so %s cannot be verified and is not installed\n' "$tag"
    return 7
  fi
  base="$(wa_node_tag_base "$tag")"
  if ! out="$(wa_node_fetch_asset "$repo" "$tag" SHA256SUMS "$dir" "$base" 2>&1)"; then
    printf 'node_release_incomplete: %s carries no SHA256SUMS (%s)\n' "$tag" "${out:-unreachable}"
    return 2
  fi
  [ -z "$out" ] || printf '%s\n' "$out"
  if ! wa_node_fetch_asset "$repo" "$tag" SHA256SUMS.sig "$dir" "$base" >/dev/null 2>&1; then
    printf 'release_unsigned: %s publishes no SHA256SUMS.sig - this node installs no asset of a release that is not signed (%s/SHA256SUMS)\n' \
      "$tag" "$dir"
    return 2
  fi
  # A rotation announcement is optional: it ships only in the release that announces a new key. Missing is
  # "no rotation here", not an error; a broken one is refused by the verifier (code 5).
  for asset in TRUSTED-KEYS TRUSTED-KEYS.sig; do
    wa_node_fetch_asset "$repo" "$tag" "$asset" "$dir" "$base" >/dev/null 2>&1 || true
  done
  wa_release_verify_sums "$dir"
}

# <dir> <commit> <triple>
#
# Verify a directory that claims to hold this commit's build for this triple: the manifest names this
# exact 40-hex commit and carries a row for the triple, then both binaries match the row's sha256 AND
# size. Prints nothing on 0; the refusal (5 hash, 6 size, 2 not-this-commit/not-pinned, 7 no sha tool) on
# stderr, so a caller can print it and stop.
wa_node_verify_dir() {
  local dir="$1" commit="$2" triple="$3" manifest pin got size
  local short
  short="$(wa_node_release_tag "$commit")" || { printf 'node_commit_invalid: %s is not a 40-hex commit id\n' "$commit" >&2; return 2; }
  short="${short#node-}"
  manifest="$dir/node-$short.manifest"
  [ -f "$manifest" ] || { printf 'node_manifest_missing: %s\n' "$manifest" >&2; return 2; }
  if [ "$(wa_node_manifest_value "$manifest" source_commit)" != "$commit" ]; then
    printf 'node_manifest_commit_mismatch: %s names source_commit=%s, this tree is %s\n' \
      "$manifest" "$(wa_node_manifest_value "$manifest" source_commit)" "$commit" >&2
    return 2
  fi
  # A cross-built binary that could not embed the code-mode assets starts every run with
  # `codemode_not_ready` (rust/wa-host/build.rs refuses to produce that silently for a host release, and a
  # cross build is exempt there because it is not the BUILD host's artifact - it is the node's). Installing
  # one would replace a working node with a silent one, so the manifest's own codemode= row is the gate.
  if [ "$(wa_node_manifest_value "$manifest" codemode)" = empty ] && [ "${WA_DEPLOY_ALLOW_EMPTY_CODEMODE:-0}" != 1 ]; then
    printf 'node_codemode_empty: %s records codemode=empty - a binary built this way starts every run with codemode_not_ready (WA_DEPLOY_ALLOW_EMPTY_CODEMODE=1 installs it anyway)\n' "$manifest" >&2
    return 2
  fi
  if ! pin="$(wa_node_manifest_pin "$manifest" "$triple")"; then
    printf 'node_target_unpublished: %s is not pinned in %s (published: %s)\n' \
      "$triple" "$manifest" "$(awk '!/=/ && NF >= 5 && $1 !~ /^#/ {printf "%s ", $1}' "$manifest")" >&2
    return 2
  fi
  # The same member order drives both transfer and verification, including
  # optional terminal and supervisor pins on newer releases.
  local -a fields
  local file sha bytes column=1
  read -r -a fields <<< "$(awk -v t="$triple" '$1==t {print;exit}' "$manifest")"
  for file in $(wa_node_bundle_members "$dir" "$triple" "$short"); do
    sha="${fields[column]}"
    bytes="${fields[column+1]}"
    column=$((column+2))
    [ -f "$dir/$file" ] || { printf 'node_binary_missing: %s\n' "$dir/$file" >&2; return 2; }
    got="$(wa_node_sha256 "$dir/$file")" || { printf 'node_sha256_unavailable: no sha256sum or shasum\n' >&2; return 7; }
    if [ "$got" != "$sha" ]; then
      printf 'node_hash_mismatch: %s is %s, the manifest pins %s\n' "$file" "$got" "$sha" >&2
      return 5
    fi
    size="$(wc -c < "$dir/$file" | tr -d '[:space:]')"
    if [ "$size" != "$bytes" ]; then
      printf 'node_size_mismatch: %s is %s bytes, the manifest pins %s\n' "$file" "$size" "$bytes" >&2
      return 6
    fi
    local machine want_machine
    machine="$(wa_node_binary_shape "$dir/$file")"
    want_machine="$(wa_node_triple_machine "$triple")"
    if [ -n "$want_machine" ] && [ "$machine" != "elf:$want_machine" ]; then
      printf 'node_machine_mismatch: %s is %s, %s needs elf:%s\n' "$file" "$machine" "$triple" "$want_machine" >&2
      return 5
    fi
  done
  return 0
}

# <install> -> where fetched binaries are cached. Under the install directory on purpose: it is the one
# directory a deploy owns and a node's user can clean, and a cache is install state.
wa_node_cache_root() {
  if [ -n "${WA_NODE_BINARIES_CACHE:-}" ]; then
    printf '%s\n' "$WA_NODE_BINARIES_CACHE"
  else
    printf '%s\n' "${1:-.}/node-binaries"
  fi
}

# <cache_root> <commit> <triple> -> the directory a verified download of this commit/triple lives in.
wa_node_cache_entry() {
  local short
  short="$(wa_node_release_tag "$2")" || return 2
  printf '%s/%s/%s\n' "$1" "${short#node-}" "$3"
}

# Only after signature verification. Reuse individual same-target files by
# signed digest, then verify the complete staged set before activation.
wa_node_reuse_member() {
  local cache="$1" triple="$2" dir="$3" file="$4" want prev old src
  want="$(awk -v f="$file" '$2==f {print $1; exit}' "$dir/SHA256SUMS" 2>/dev/null)" || return 1
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || return 1
  for prev in "$cache"/*/"$triple"; do
    [ -f "$prev/.complete" ] || continue
    old="${prev%/*}"; old="${old##*/}"
    [[ "$old" =~ ^[0-9a-f]{12}$ ]] || continue
    src="$prev/${file%-*}-$old"
    [ -f "$src" ] && [ ! -L "$src" ] || continue
    awk -v f="${src##*/}" -v h="$want" '$2==f && $1==h {found=1} END{exit !found}' "$prev/SHA256SUMS" 2>/dev/null || continue
    [ "$(wa_node_sha256 "$src" 2>/dev/null)" = "$want" ] || continue
    cp "$src" "$dir/$file" || return 1
    printf 'node: reused %s from %s (signed sha256 match)\n' "$file" "$old" >&2
    return 0
  done
  return 1
}

# <repo> <commit> <triple> <cache_root> -> the cached directory (0) after fetching and verifying it.
# 8 when nothing is reachable; 2/5/6/7 are refusals and a caller must stop. The `.complete` marker is
# written last, so a fetch interrupted anywhere above leaves no directory a later deploy reads as a hit.
wa_node_binary_download() {
  local repo="$1" commit="$2" triple="$3" cache_root="$4" tag entry tmp short rc stale out published file
  tag="$(wa_node_release_tag "$commit")" || { printf 'node_commit_invalid: %s\n' "$commit" >&2; return 2; }
  short="${tag#node-}"
  entry="$(wa_node_cache_entry "$cache_root" "$commit" "$triple")"
  # A COMPLETE ENTRY IS NOT FETCHED AGAIN (21/11, hand fix 3). The caller that made this matter is
  # scripts/release-install.sh: a node with no tree re-runs it for the same commit (an interrupted
  # install, a retry, a rollback then forward), and every run re-fetched the manifest, the signature and
  # both binaries into the same cache directory it already had. The entry is trusted only when the
  # .complete marker's own sha256 still matches the bytes and the manifest still names this commit and
  # this triple - the same facts the fetch would prove, proved again from disk, so a cache edited by
  # hand is not an install. A missing +x is repaired here too: entries written before this fix are
  # complete and unpinned, and upgrade.sh refuses a candidate without the bit.
  if [ -f "$entry/.complete" ] && [ -f "$entry/wa-$triple-$short" ] \
    && [ -f "$entry/node-$short.manifest" ] \
    && [ "$(wa_node_manifest_value "$entry/node-$short.manifest" source_commit)" = "$commit" ]; then
    local cached_sha cached_want
    cached_sha="$(wa_node_sha256 "$entry/wa-$triple-$short" 2>/dev/null)"
    cached_want="$(awk '{print $3}' "$entry/.complete" 2>/dev/null)"
    if [ -n "$cached_sha" ] && [ "$cached_sha" = "$cached_want" ] && wa_node_verify_dir "$entry" "$commit" "$triple" >/dev/null 2>&1; then
      for file in $(wa_node_bundle_members "$entry" "$triple" "$short"); do
        [ -f "$entry/$file" ] || continue
        [ -x "$entry/$file" ] || chmod +x "$entry/$file" 2>/dev/null || true
      done
      printf '%s\n' "$entry"
      return 0
    fi
  fi
  tmp="$cache_root/.incoming.$$.$triple"
  for stale in "$cache_root"/.incoming.*; do
    [ -d "$stale" ] || continue
    [ "$stale" = "$tmp" ] && continue
    [ -n "$(find "$stale" -maxdepth 0 -mmin +${WA_NODE_INCOMING_AGE:-1440} 2>/dev/null)" ] && rm -rf "$stale"
  done
  rm -rf "$tmp"
  mkdir -p "$tmp" || { printf 'node_cache_unwritable: %s\n' "$cache_root" >&2; return 8; }
  # The manifest comes first, and it is fetched without the payload: it is the release's identity. A
  # manifest that names this commit but has no row for this triple is NOT a refusal - it says "this
  # release does not publish aarch64", which is exactly the case where building here is the answer. A row
  # that exists and a binary that is not there is a malformed release, and that refuses.
  if ! out="$(wa_node_fetch_asset "$repo" "$tag" "node-$short.manifest" "$tmp" "${WA_NODE_BINARIES_URL:-}" 2>&1)"; then
    rm -rf "$tmp"
    printf 'node_release_unavailable: no prebuilt for %s at %s (%s)\n' "$triple" "$tag" "${out:-WA_NODE_BINARIES_URL=${WA_NODE_BINARIES_URL:-unset}}" >&2
    return 8
  fi
  [ -z "$out" ] || printf '%s\n' "$out" >&2
  if ! wa_node_manifest_pin "$tmp/node-$short.manifest" "$triple" >/dev/null; then
    published="$(awk '!/=/ && NF >= 5 && $1 !~ /^#/ {printf "%s ", $1}' "$tmp/node-$short.manifest")"
    rm -rf "$tmp"
    printf 'node_target_unpublished: %s is not in %s (it publishes: %s)\n' "$triple" "$tag" "${published:-nothing}" >&2
    return 8
  fi
  # SIGNED FIRST. The manifest and the sums are claims by whoever could upload them; the signature is the
  # one fact that comes from the key that never leaves the vault. Before a byte of payload is fetched.
  out="$(wa_node_verify_signature "$repo" "$tag" "$tmp" 2>&1)"; rc=$?
  if [ "$rc" != 0 ]; then
    rm -rf "$tmp"
    printf '%s\n' "$out" >&2
    return "$rc"
  fi
  [ -z "$out" ] || printf '%s\n' "$out" >&2
  for file in $(wa_node_bundle_members "$tmp" "$triple" "$short"); do
    wa_node_reuse_member "$cache_root" "$triple" "$tmp" "$file" && continue
    if ! out="$(wa_node_fetch_asset "$repo" "$tag" "$file" "$tmp" "${WA_NODE_BINARIES_URL:-}" 2>&1)"; then
      rm -rf "$tmp"
      printf 'node_binary_missing: %s pins %s but the release does not carry it (%s)\n' "$tag" "$file" "$out" >&2
      return 2
    fi
    [ -z "$out" ] || printf '%s\n' "$out" >&2
  done
  # The status has to be read from the command, not from the `if !` in front of it: `rc=$?` after a
  # negated test is the test's status, and it read 0 for every refusal - the bug this line was.
  out="$(wa_node_verify_dir "$tmp" "$commit" "$triple" 2>&1)"; rc=$?
  if [ "$rc" != 0 ]; then
    rm -rf "$tmp"
    printf '%s\n' "$out" >&2
    return "$rc"
  fi
  # VERIFY FIRST, THEN +x (21/11, hand fix 3 of the node-7ddbfa98036a rollout). A release asset arrives
  # with whatever mode the upload carried - 100644 for these two - and scripts/upgrade.sh refuses a
  # candidate that is not executable, so release-install.sh on a tree-less node could never install
  # what it had just verified: the one path that exists for a node with no toolchain never worked end
  # to end. The chmod comes AFTER the signature and every pin, so nothing is made executable that this
  # node has not already accepted, and a chmod that fails is a named refusal now rather than a
  # misleading message from upgrade.sh later.
  for file in $(wa_node_bundle_members "$tmp" "$triple" "$short"); do
    [ -f "$tmp/$file" ] || continue
    chmod +x "$tmp/$file" 2>/dev/null \
      || { rm -rf "$tmp"; printf 'node_not_executable: %s could not be made executable\n' "$file" >&2; return 8; }
  done
  rm -rf "$entry"
  mkdir -p "$(dirname "$entry")" 2>/dev/null
  mv "$tmp" "$entry" || { rm -rf "$tmp"; printf 'node_cache_unwritable: %s\n' "$entry" >&2; return 8; }
  printf '%s %s %s\n' "$short" "$triple" "$(wa_node_sha256 "$entry/wa-$triple-$short")" > "$entry/.complete" \
    || { printf 'node_cache_unwritable: %s\n' "$entry" >&2; return 8; }
  printf '%s\n' "$entry"
  return 0
}

# <repo> <commit> <triple> <cache_root>
#
# The digest fallback (job relmatch). A commit that changes no compiled input does not need a new binary,
# so a deploy of a docs-only descendant of a published commit must not fall back to compiling (openclaw
# cannot). This searches the newest `node-<sha12>` releases for the first manifest that COVERS <commit>
# (wa_node_release_cover_find: its binary_inputs= and lua_inputs= rows are <commit>'s) and returns that
# release's verified directory, cached under the RELEASE's source commit - the bytes' own identity, not this tree's.
#
# On 0, stdout is three lines: the directory, then `release_tag=` and `release_commit=` - the two facts a
# deploy must record (`installed.txt`'s binary_release=/binary_source_commit=) and cannot derive from the
# tree it holds. On 8 nothing published matches (the same answer as "nothing is published for this
# commit", so the caller's build-or-refuse rule is unchanged); 2/5/6/7 is a refusal about a release whose
# manifest MATCHED the digest - a broken release - and the caller must stop rather than shop around.
#
# A candidate is skipped, not refused, when it has no manifest, no binary_inputs/lua_inputs row (an artifact
# from a publisher older than the key), different inputs, or no row for this triple: none of those is a
# statement about this commit. Once the digest matches, everything the manifest says is a statement about
# the bytes this deploy would install.
# ---- THE ONE OWNER OF "IS THIS TIP COVERED BY THAT RELEASE" (03/12) -------------------------------------
#
# A release covers a commit when the inputs the release RECORDS are the commit's: `binary_inputs=` (compiled AND
# embedded inputs, wa_binary_inputs_digest) and `lua_inputs=` (the Lua tree the binary embeds, wa_lua_tree_digest).
# A docs-only tip changes neither, so the newest release of the same inputs covers it; a Lua-only or a rust tip
# changes one of them, so it does not. A manifest without either row (a publisher older than the rule) covers
# nothing - fail closed, skipped, never guessed at.
#
# Every place that asks the question calls these and nothing else:
#   * the deploy lookup: scripts/deploy.sh -> wa_node_binaries_prepare -> wa_node_binary_source_resolve ->
#     wa_node_release_digest_search -> wa_node_release_cover_find / wa_node_cached_digest_entries;
#   * scripts/publish-node-binaries.sh --ensure: the same wa_node_release_digest_search;
#   * scripts/check-release-complete.sh (scripts/lib/release-completeness.sh): wa_node_release_cover_find, manifest
#     only, when the commit has no release of its own.
# Before this the rows were compared in two branches of the search, the offline cache compared compiled_inputs= with
# the binary_inputs key (never equal), and check-release-complete never asked at all (a covered commit read "NOT
# installable: node-<its sha12>.manifest missing").

# <repo> <commit> [kind] -> the key a release must record to cover <commit> FOR THAT NODE KIND, on stdout:
#   embedded (the default: tree-less nodes, release-install, publish --ensure, check-release-complete)
#                -> "embedded <binary_inputs> <lua_inputs>": the binary IS the program, Lua included;
#   staged-tree  -> "staged-tree <compiled_inputs>": the node reads its Lua and notes from the tree it stages, so any
#                   release of the same compiled inputs IS its binary (the keep rule's answer, wa_binary_keep_digest).
# 8 with the named reason on stdout when the key cannot be computed (unknown is never "covered"), 2 when lua-tree.sh
# itself is missing.
#
# WHY THE KIND (Fable 03/12 22:08Z). With the full key alone a staged node is covered only in the short windows
# when the release lane has caught up with main: main lands Lua-only commits every ~20 min, the lane runs ~35 min
# behind, and outside the window `wa update` fell to rc 8 - a source build for a binary it already had.
wa_node_cover_key() {
  local repo="${1:-}" commit="${2:-}" kind="${3:-embedded}" binary lua compiled
  if [ "$kind" = staged-tree ]; then
    compiled="$(wa_compiled_inputs_digest "$repo" "$commit" 2>/dev/null)" || {
      printf 'node_compiled_inputs_unavailable: %s has no readable compiled-inputs digest, so no published release can be matched to it\n' "${commit:-?}"
      return 8
    }
    [ -n "$compiled" ] || { printf 'node_compiled_inputs_unavailable: no sha256 tool for the compiled-inputs digest\n'; return 8; }
    printf 'staged-tree %s\n' "$compiled"
    return 0
  fi
  binary="$(wa_binary_inputs_digest "$repo" "$commit" 2>/dev/null)" || {
    printf 'node_binary_inputs_unavailable: %s has no readable binary-inputs digest, so no published release can be matched to it\n' "${commit:-?}"
    return 8
  }
  [ -n "$binary" ] || { printf 'node_binary_inputs_unavailable: no sha256 tool for the binary-inputs digest\n'; return 8; }
  # THE KEY'S LUA HALF LIVES IN lua-tree.sh, SO THE KEY LOADS IT (03/12). scripts/deploy.sh sources lua-tree.sh only
  # at its Lua staging step, long after the release lookup, so every deploy of a covered tip read "no Lua digest"
  # as "nothing is published" and built (the avell case; change/deploy-loads-lua-tree fixes the same load at the
  # bottom of this file - with both, this line finds the function already there and does nothing).
  if ! command -v wa_lua_tree_digest >/dev/null 2>&1 && [ -f "$(dirname -- "${BASH_SOURCE[0]}")/lua-tree.sh" ]; then
    . "$(dirname -- "${BASH_SOURCE[0]}")/lua-tree.sh"
  fi
  # THE LIB MISSING IS A REFUSAL, NOT "NOTHING IS PUBLISHED" (Fable 03/12, change/deploy-loads-lua-tree). rc 8 is the
  # one answer a deploy builds after, so an absent lua-tree.sh is rc 2 by name: deploy.sh refuses
  # (prebuilt_binary_refused) and publish --ensure refuses (ensure_refused) - no build, no cargo.
  if ! command -v wa_lua_tree_digest >/dev/null 2>&1; then
    printf 'node_lua_tree_lib_missing: lua-tree.sh is not beside node-binaries.sh, so a release cannot be matched (%s has no wa_lua_tree_digest to show which Lua a release embeds); put scripts/lib/lua-tree.sh back beside it\n' \
      "$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/node-binaries.sh"
    return 2
  fi
  lua="$(wa_lua_tree_digest "$repo" "$commit" 2>/dev/null)" || {
    printf 'node_lua_inputs_unavailable: %s has no readable Lua-tree digest, so no published release can be shown to embed its Lua\n' "${commit:-?}"
    return 8
  }
  [ -n "$lua" ] || { printf 'node_lua_inputs_unavailable: no sha256 tool for the Lua-tree digest\n'; return 8; }
  printf 'embedded %s %s\n' "$binary" "$lua"
}

# <manifest> <key> -> 0 when that release's recorded rows ARE the key: compiled_inputs= for a staged-tree key,
# binary_inputs= AND lua_inputs= for an embedded one. A row the manifest does not carry never matches.
wa_node_manifest_covers() {
  local manifest="${1:-}" key="${2:-}" kind a b
  [ -f "$manifest" ] || return 1
  read -r kind a b <<<"$key"
  [ -n "$a" ] || return 1
  case "$kind" in
    staged-tree) [ "$(wa_node_manifest_value "$manifest" compiled_inputs)" = "$a" ] ;;
    embedded)
      [ -n "$b" ] || return 1
      [ "$(wa_node_manifest_value "$manifest" binary_inputs)" = "$a" ] || return 1
      [ "$(wa_node_manifest_value "$manifest" lua_inputs)" = "$b" ] ;;
    *) return 1 ;;
  esac
}

# <key> -> the rows it is, as a refusal names them ("compiled_inputs=<d>" or "binary_inputs=<d>, lua_inputs=<d>").
wa_node_cover_key_rows() {
  local kind a b
  read -r kind a b <<<"${1:-}"
  case "$kind" in
    staged-tree) printf 'compiled_inputs=%s, a staged-tree node' "$a" ;;
    *) printf 'binary_inputs=%s, lua_inputs=%s' "$a" "$b" ;;
  esac
}

# <repo> <commit> <workdir> [<cache_root> <triple>] [<key>]
#   -> 0 and one line "<tag> <source_commit or -> <manifest path>": the NEWEST listed release that covers <commit>.
#      With a cache root and a triple, a release this node already cached is read from its entry (no network) when
#      that entry covers and pins the triple; otherwise its manifest is fetched into <workdir>, which is emptied
#      first and holds that one manifest on return.
#   -> 8 and one reason line on stdout when nothing listed covers it, or the key cannot be computed.
# A candidate that cannot be fetched, has no manifest, or records other inputs is skipped, not refused: none of
# those is a statement about this commit.
wa_node_release_cover_find() {
  local repo="${1:-}" commit="${2:-}" work="${3:-}" cache_root="${4:-}" triple="${5:-}" key="${6:-}"
  local started=$SECONDS stopped="" seen=0 tag short entry manifest source rc
  [ -n "$work" ] || { printf 'node_cover_workdir_missing: no directory to read candidate manifests into\n'; return 8; }
  if [ -z "$key" ]; then
    key="$(wa_node_cover_key "$repo" "$commit")" || { rc=$?; printf '%s\n' "$key"; return "$rc"; }
  fi
  for tag in $(wa_node_release_list "$repo" "${WA_NODE_RELEASE_SEARCH:-200}"); do
    # THE SCAN IS BOUNDED IN SECONDS, not only in tags (24/11). Reading one manifest costs one network
    # round trip (measured: 96 releases in 112.2 s, about 1.1 s each), so an unbounded walk of every
    # release would put two minutes in front of a deploy's build decision. The default is 20 s, and a
    # walk that stops at the bound SAYS SO - a search that stopped early must never read as "nothing is
    # published". The cheap fix for the long tail is one cumulative digest index published with each
    # release, so the whole answer is one fetch (named in the report, not done here).
    if [ $((SECONDS - started)) -ge "${WA_NODE_RELEASE_DIGEST_SECONDS:-20}" ]; then
      stopped="stopped at the ${WA_NODE_RELEASE_DIGEST_SECONDS:-20}s bound"
      break
    fi
    seen=$((seen + 1))
    short="${tag#node-}"
    # A previous deploy of this release cached its bytes: the manifest inside the entry is that release's
    # identity, so it answers "does this match" without touching the network, and the entry is re-verified
    # (the cache is a directory on disk like any other, not a promise).
    if [ -n "$cache_root" ] && [ -n "$triple" ]; then
      entry="$cache_root/$short/$triple"
      manifest="$entry/node-$short.manifest"
      if [ -f "$entry/.complete" ] && wa_node_manifest_covers "$manifest" "$key" \
         && wa_node_manifest_pin "$manifest" "$triple" >/dev/null 2>&1; then
        source="$(wa_node_manifest_value "$manifest" source_commit)"
        printf '%s %s %s\n' "$tag" "${source:--}" "$manifest"
        return 0
      fi
    fi
    rm -rf "$work"
    mkdir -p "$work" || { printf 'node_cache_unwritable: %s\n' "$work"; return 8; }
    wa_node_fetch_asset "$repo" "$tag" "node-$short.manifest" "$work" "$(wa_node_tag_base "$tag")" >/dev/null 2>&1 || continue
    manifest="$work/node-$short.manifest"
    wa_node_manifest_covers "$manifest" "$key" || continue
    source="$(wa_node_manifest_value "$manifest" source_commit)"
    printf '%s %s %s\n' "$tag" "${source:--}" "$manifest"
    return 0
  done
  rm -rf "$work"
  printf 'node_release_unavailable: none of the newest %s published releases scanned was built from the binary inputs of %s (%s)%s (paged list, %s; WA_NODE_RELEASE_SEARCH=%s, WA_NODE_RELEASE_DIGEST_SECONDS=%s)\n' \
    "$seen" "${commit:0:12}" "$(wa_node_cover_key_rows "$key")" "${triple:+ for $triple}" "${stopped:-the whole list}" "${WA_NODE_RELEASE_SEARCH:-200}" "${WA_NODE_RELEASE_DIGEST_SECONDS:-20}"
  return 8
}

# <cache_root> <triple> <key> -> the cached entries whose manifest COVERS that key (wa_node_manifest_covers)
# and which pin that triple, newest first (by the entry's own mtime). This is what lets a repeated deploy of
# the same docs-only commit answer from the cache even when the release it came from is gone (an offline
# node, a deleted release): the entry's manifest is that release's identity, and it is re-verified before it
# is used. A directory without `.complete` is an interrupted fetch and is not an entry.
wa_node_cached_digest_entries() {
  local cache_root="$1" triple="$2" want="$3" dir manifest
  for dir in $(ls -1dt "$cache_root"/*/"$triple" 2>/dev/null); do
    [ -f "$dir/.complete" ] || continue
    manifest="$(ls -1 "$dir"/node-*.manifest 2>/dev/null | head -1)"
    [ -n "$manifest" ] || continue
    # THE OWNER DECIDES HERE TOO (03/12). This line compared compiled_inputs= with the search's key, which is the
    # binary_inputs digest since 131951fb9: two different numbers that never match, so a cached cover was dead.
    wa_node_manifest_covers "$manifest" "$want" || continue
    wa_node_manifest_pin "$manifest" "$triple" >/dev/null 2>&1 || continue
    printf '%s\n' "$dir"
  done
}

wa_node_release_digest_search() { # <repo> <commit> <triple> <cache_root> [install]
  local repo="$1" commit="$2" triple="$3" cache_root="$4" install="${5:-}" kind
  local key found reason tag short tmp entry manifest source pin out rc file published
  # THE ONE KEY (2026-12-03). "Covered" by the compiled inputs alone is how node-ae0cd0bcf51e was
  # declared to cover 7507789279a6, a commit that changes four EMBEDDED lua files: the release would
  # have shipped the older program under the newer name. Compiled AND embedded, one digest.
  # ...AND THE LUA ITSELF (2026-12-03). "Covered" used to mean "the compiled inputs are equal", and a
  # Lua-only commit has the same compiled inputs as its parent - so --ensure could declare it covered by the
  # parent's binary, which EMBEDS THE PARENT'S LUA. On a node with no lua-core stage that is a node running
  # another commit's code under this commit's name (the same failure the tree-less door refuses, and the one
  # scripts/test-cover-lua.sh part 3 measures there). The release already records the fact (`lua_inputs=`,
  # written by scripts/publish-node-binaries.sh:482 and checked by `--from` at :549), so the cover reads it
  # instead of inventing a second one; a manifest without the row cannot serve a cover (fail closed).
  # BOTH ARE ONE KEY NOW, AND ONE OWNER COMPARES IT (03/12): wa_node_cover_key / wa_node_manifest_covers above.
  # THE NODE KIND DECIDES WHICH ROWS COVER (03/12, Fable 22:08Z): a deploy names its install, and wa_node_kind is the
  # same answer the keep rule reads. No install (publish --ensure) is the full key: what is PUBLISHED must be right
  # for every node kind.
  kind="$(wa_node_kind "$install")"
  key="$(wa_node_cover_key "$repo" "$commit" "$kind")" || { rc=$?; printf '%s\n' "$key" >&2; return "$rc"; }
  tmp="$cache_root/.candidate.$$.$triple"
  if found="$(wa_node_release_cover_find "$repo" "$commit" "$tmp" "$cache_root" "$triple" "$key")"; then
    read -r tag source manifest <<<"$found"
    [ "$source" = - ] && source=""
    short="${tag#node-}"
    entry="$cache_root/$short/$triple"
    if [ "$manifest" = "$entry/node-$short.manifest" ]; then
      # this node's own cache entry covers: re-verified, never trusted as it lies on disk
      out="$(wa_node_verify_dir "$entry" "$source" "$triple" 2>&1)"; rc=$?
      if [ "$rc" != 0 ]; then printf '%s\n' "$out" >&2; return "$rc"; fi
      printf '%s\nrelease_tag=%s\nrelease_commit=%s\ncover_kind=%s\n' "$entry" "$tag" "$source" "$kind"
      return 0
    fi
    # The digest matches: from here on the manifest's claims are about the bytes this deploy would install.
    case "$source" in
      ''|*[!0-9a-f]*) source="" ;; esac
    if [ "${#source}" != 40 ]; then
      rm -rf "$tmp"
      printf 'node_manifest_commit_mismatch: %s names source_commit=%s, which is not a 40-hex commit id\n' \
        "$tag" "$(wa_node_manifest_value "$tmp/node-$short.manifest" source_commit)" >&2
      return 2
    fi
    if [ "${source:0:12}" != "$short" ]; then
      rm -rf "$tmp"
      printf 'node_manifest_commit_mismatch: %s names source_commit=%s, whose sha12 is not the tag\n' "$tag" "$source" >&2
      return 2
    fi
    if ! pin="$(wa_node_manifest_pin "$tmp/node-$short.manifest" "$triple")"; then
      published="$(awk '!/=/ && NF >= 5 && $1 !~ /^#/ {printf "%s ", $1}' "$tmp/node-$short.manifest")"
      rm -rf "$tmp"
      printf 'node_target_unpublished: %s is not in %s (it publishes: %s)\n' "$triple" "$tag" "${published:-nothing}" >&2
      return 8
    fi
    # The signature gate, as in wa_node_binary_download: a release whose sums are not signed by a trusted
    # key never reaches the payload, however well its manifest matches this tree's compiled inputs.
    out="$(wa_node_verify_signature "$repo" "$tag" "$tmp" 2>&1)"; rc=$?
    if [ "$rc" != 0 ]; then rm -rf "$tmp"; printf '%s\n' "$out" >&2; return "$rc"; fi
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    # THE DIRECTORY JUST FETCHED, NOT THE CACHE ENTRY (measured): $entry does not exist yet here, so its manifest
    # cannot be read and the member list collapses to wa + wa-sentinel - the program the manifest pins is never
    # fetched, and the staging refuses the set one line later (node_binary_missing .../wa-term).
    for file in $(wa_node_bundle_members "$tmp" "$triple" "$short"); do
      wa_node_reuse_member "$cache_root" "$triple" "$tmp" "$file" && continue
      if ! out="$(wa_node_fetch_asset "$repo" "$tag" "$file" "$tmp" "$(wa_node_tag_base "$tag")" 2>&1)"; then
        rm -rf "$tmp"
        printf 'node_binary_missing: %s pins %s but the release does not carry it (%s)\n' "$tag" "$file" "$out" >&2
        return 2
      fi
    done
    out="$(wa_node_verify_dir "$tmp" "$source" "$triple" 2>&1)"; rc=$?
    if [ "$rc" != 0 ]; then rm -rf "$tmp"; printf '%s\n' "$out" >&2; return "$rc"; fi
    rm -rf "$entry"
    mkdir -p "$(dirname "$entry")" 2>/dev/null
    mv "$tmp" "$entry" || { rm -rf "$tmp"; printf 'node_cache_unwritable: %s\n' "$entry" >&2; return 8; }
    # VERIFY FIRST, THEN +x (21/11, hand fix 3 of the node-7ddbfa98036a rollout). A release asset arrives
    # with whatever mode the upload carried - 100644 for these two - and scripts/upgrade.sh refuses a
    # candidate that is not executable, so release-install.sh on a tree-less node could never install
    # what it had just verified: the one path that exists for a node with no toolchain never worked end
    # to end. The chmod comes AFTER the signature and every pin, so nothing is made executable that this
    # node has not already accepted, and a chmod that fails is a named refusal now rather than a
    # misleading message from upgrade.sh later.
    for file in $(wa_node_bundle_members "$entry" "$triple" "$short"); do
      [ -f "$entry/$file" ] || continue
      chmod +x "$entry/$file" 2>/dev/null \
        || { rm -rf "$entry"; printf 'node_not_executable: %s could not be made executable\n' "$file" >&2; return 8; }
    done
    printf '%s %s %s\n' "$short" "$triple" "$(wa_node_sha256 "$entry/wa-$triple-$short")" > "$entry/.complete" \
      || { printf 'node_cache_unwritable: %s\n' "$entry" >&2; return 8; }
    printf '%s\nrelease_tag=%s\nrelease_commit=%s\ncover_kind=%s\n' "$entry" "$tag" "$source" "$kind"
    return 0
  fi
  reason="$found"
  # Nothing listed matched - but an earlier deploy of this same commit may already have cached the answer,
  # and a node that cannot reach the release (or a release that was deleted) must still be able to use it.
  for entry in $(wa_node_cached_digest_entries "$cache_root" "$triple" "$key"); do
    short="$(basename "$(dirname "$entry")")"
    source="$(wa_node_manifest_value "$entry/node-$short.manifest" source_commit)"
    out="$(wa_node_verify_dir "$entry" "$source" "$triple" 2>&1)"; rc=$?
    if [ "$rc" != 0 ]; then printf '%s\n' "$out" >&2; return "$rc"; fi
    printf '%s\nrelease_tag=%s\nrelease_commit=%s\ncover_kind=%s\n' "$entry" "node-$short" "$source" "$kind"
    return 0
  done
  printf '%s\n' "$reason" >&2
  return 8
}

# <root> -> 0 when this machine can pay for a build, 1 (with the floor's own numbers on stdout) when it
# cannot. The fallback question is not "is there a prebuilt" but "is there a prebuilt OR a disk": a node
# below the floor that also has no prebuilt must refuse by name instead of dying in a compiler.
wa_node_disk_floor_ok() {
  local root="$1" floor="$1/scripts/check-disk-floor.sh" out rc
  if [ ! -f "$floor" ]; then
    printf 'node_disk_floor_missing: no %s, so a build after a missing prebuilt cannot be costed\n' "$floor"
    return 1
  fi
  if [ -n "${WA_NODE_DISK_FLOOR_BYTES:-}" ]; then
    out="$(bash "$floor" --path "$root" --floor-bytes "$WA_NODE_DISK_FLOOR_BYTES" 2>&1)"; rc=$?
  else
    out="$(bash "$floor" --path "$root" 2>&1)"; rc=$?
  fi
  [ "$rc" = 0 ] && return 0
  printf '%s\n' "$out" | tail -3
  return 1
}

# Resolve committed release bookkeeping only; neither coverage digest is normalized.
wa_node_index_source() {
  local repo="$1" tip="$2" source path=lua/core/build_identity.lua index=releases/index-linux.json
  source=$(git -C "$repo" show "$tip:$index" 2>/dev/null | python3 -c '
import json, re, sys
try:
    doc = json.load(sys.stdin)
    source = doc["releases"][0]["commit"]
    if (doc["schema"] != "wasm-agent-linux-release-index" or doc["schema_version"] != 1
        or not re.fullmatch("[0-9a-f]{40}", source)):
        sys.exit(1)
    print(source)
except (ValueError, KeyError, IndexError, TypeError):
    sys.exit(1)
' 2>/dev/null) || return 1
  [ "$source" != "$tip" ] && git -C "$repo" merge-base --is-ancestor "$source" "$tip" || return 1
  git -C "$repo" diff --quiet --no-ext-diff --no-renames --ignore-submodules=none \
    "$source" "$tip" -- ':(top)' ":(top,exclude)$index" ":(top,exclude)$path" || return 1
  python3 - "$repo" "$source" "$tip" "$path" <<'PYTHON' || return 1
import re, subprocess, sys
repo, source, tip, path = sys.argv[1:]
def git(*args):
    return subprocess.check_output(["git", "-C", repo, *args], stderr=subprocess.DEVNULL)
def identity(commit):
    mode, kind, *_ = git("ls-tree", "--full-tree", commit, "--", path).split()
    if kind != b"blob" or mode not in (b"100644", b"100755"):
        raise ValueError()
    raw = git("show", commit + ":" + path)
    normalized, count = re.subn(rb'^M\.PRODUCT_VERSION = "[0-9]+\.[0-9]+\.[0-9]+"$',
                               b'M.PRODUCT_VERSION = "<version>"', raw, flags=re.M)
    if count != 1:
        raise ValueError()
    return mode, normalized
try:
    sys.exit(identity(source) != identity(tip))
except (ValueError, subprocess.CalledProcessError):
    sys.exit(1)
PYTHON
  printf '%s\n' "$source"
}

# <repo> <commit> <triple> <install> -> the directory holding this commit's verified binaries.
#   1. WA_DEPLOY_BINARY_SOURCE=<dir>, when set: what an operator or another machine put there by hand;
#      verified against node-<sha12>.manifest when that file is present (its absence is recorded, not
#      trusted - the deploy's own digest and prove gate still run);
#   2. this node's cache entry for the commit and triple (a previous deploy's download);
#   3. the release (gh, else curl), cached - the EXACT commit's release first, always;
#   4. the indexed source's exact release, only for a verified release-bookkeeping tip;
#   5. when exact lookups answer "nothing usable is published for this commit and this target", the newest release
#      whose `compiled_inputs=` digest matches this commit's (wa_node_release_digest_search): a docs-only
#      or Lua-only descendant of a published commit needs no binary of its own.
# Prints the directory on 0, and - only when the bytes are an older release's build - the two extra lines
# `release_tag=` and `release_commit=`; on 8 prints the reason and the caller may build this tree instead;
# a refusal (2/5/6/7) is printed too and must stop the deploy.
wa_node_binary_source_resolve() {
  local repo="$1" commit="$2" triple="$3" install="${4:-}" dir cache_root short out rc
  short="$(wa_node_release_tag "$commit")" || { printf 'node_commit_invalid: %s is not a 40-hex commit id\n' "$commit"; return 2; }
  short="${short#node-}"
  if [ -n "${WA_DEPLOY_BINARY_SOURCE:-}" ]; then
    dir="$WA_DEPLOY_BINARY_SOURCE"
    case "$dir" in
      /*) ;;
      [A-Za-z]:[\\/]*) ;;
      *) dir="$(cd "$repo" 2>/dev/null && cd "$dir" 2>/dev/null && pwd || printf '%s' "$dir")" ;;
    esac
    if [ ! -f "$dir/wa-$triple-$short" ] && [ ! -f "$dir/wa" ]; then
      printf 'node_binary_missing: %s holds neither wa-%s-%s nor wa\n' "$dir" "$triple" "$short"
      return 2
    fi
    printf '%s\n' "$dir"
    return 0
  fi
  cache_root="$(wa_node_cache_root "$install")"
  dir="$(wa_node_cache_entry "$cache_root" "$commit" "$triple")"
  if [ -f "$dir/.complete" ] && [ -f "$dir/wa-$triple-$short" ]; then
    local got
    got="$(wa_node_sha256 "$dir/wa-$triple-$short" 2>/dev/null)"
    if [ -n "$got" ] && [ "$got" = "$(awk '{print $3}' "$dir/.complete" 2>/dev/null)" ]; then
      printf '%s\n' "$dir"
      return 0
    fi
  fi
  rc=0
  wa_node_binary_download "$repo" "$commit" "$triple" "$cache_root" || rc=$?
  [ "$rc" = 8 ] || return "$rc"
  local indexed
  if indexed="$(wa_node_index_source "$repo" "$commit")"; then
    if out="$(wa_node_binary_download "$repo" "$indexed" "$triple" "$cache_root")"; then
      printf '%s\nrelease_tag=%s\nrelease_commit=%s\n' "$out" "$(wa_node_release_tag "$indexed")" "$indexed"
      return 0
    else
      rc=$?
      if [ "$rc" != 8 ]; then printf '%s\n' "$out"; return "$rc"; fi
    fi
  fi
  # rc 8 is the one answer a caller may build after - "nothing usable is published for this commit and
  # this target" - and it is exactly where the digest fallback belongs: before the deploy pays for a
  # compiler it must ask whether the commit needs one at all.
  out="$(wa_node_release_digest_search "$repo" "$commit" "$triple" "$cache_root" "$install" 2>&1)"; rc=$?
  printf '%s\n' "$out"
  return "$rc"
}

# <repo> <commit> <triple> <install>
#
# The dry run: say where the binary WOULD come from without fetching, caching or staging anything. This
# is what a test and an operator read to see the decision before a deploy pays for it.
wa_node_binary_plan() {
  local repo="$1" commit="$2" triple="$3" install="${4:-}" short dir
  short="$(wa_node_release_tag "$commit")" || { printf 'node_commit_invalid: %s\n' "$commit"; return 2; }
  if [ -n "${WA_DEPLOY_BINARY_SOURCE:-}" ]; then
    printf 'binary_source: override %s (WA_DEPLOY_BINARY_SOURCE)\n' "$WA_DEPLOY_BINARY_SOURCE"
    return 0
  fi
  dir="$(wa_node_cache_entry "$(wa_node_cache_root "$install")" "$commit" "$triple")"
  if [ -f "$dir/.complete" ]; then
    printf 'binary_source: cache %s\n' "$dir"
    return 0
  fi
  printf 'binary_source: release %s (%s, %s); would cache in %s and fall back to a build of this tree only if nothing is published\n' \
    "$short" "$triple" "$(wa_node_release_repo "$repo")" "$dir"
  printf 'binary_fallback: the newest published release whose compiled_inputs digest matches this commit, before any build\n'
}

# <dir> <commit> <triple> -> the SENTINEL file a verified directory holds, on stdout:
# `wa-sentinel-<triple>-<sha12>` when the release named it the way the manifest does, else a plain
# `wa-sentinel` (the second shape is what WA_DEPLOY_BINARY_SOURCE allows). 2 when neither is there.
#
# The deploy's install step takes the supervisor from here and not from the staging directory, because a
# prebuilt deploy deletes its staging directory as soon as the node's bytes have been copied to their
# hash-named candidate - and a step that reads a path the same run has removed refuses an install that
# is otherwise complete (openclaw, 06/11: the node went in, then `could not install wa-sentinel`).
wa_node_sentinel_file() {
  local dir="$1" commit="$2" triple="$3" short named
  short="$(wa_node_release_tag "$commit")" || { printf 'node_commit_invalid: %s is not a 40-hex commit id\n' "${commit:-}" >&2; return 2; }
  short="${short#node-}"
  named="$dir/wa-sentinel-$triple-$short"
  if [ -f "$named" ]; then printf '%s\n' "$named"; return 0; fi
  if [ -f "$dir/wa-sentinel" ]; then printf '%s\n' "$dir/wa-sentinel"; return 0; fi
  printf 'node_binary_missing: %s holds neither wa-sentinel-%s-%s nor wa-sentinel\n' "$dir" "$triple" "$short" >&2
  return 2
}

# <dir> <commit> <triple> -> the sha256 the directory's manifest pins for that triple's sentinel, on
# stdout. 3 when there is no manifest or no row for the triple: an operator's directory, or a hand-copied
# one, is *unpinned*, and that is a fact the caller has to say out loud rather than read as a pass. 2 when
# the commit is not a 40-hex id.
wa_node_sentinel_pin() {
  local dir="$1" commit="$2" triple="$3" pin short
  short="$(wa_node_short_sha "$commit")" \
    || { printf 'node_commit_invalid: %s is not a 40-hex (or 12-hex) commit id\n' "${commit:-}" >&2; return 2; }
  pin="$(wa_node_manifest_pin "$dir/node-$short.manifest" "$triple")" || return 3
  printf '%s\n' "$pin" | awk '{print $3}'
}

# <stage> <source dir> <commit> <triple>
#
# Copy the verified binaries into <stage> under the names the deploy installs (`wa`, `wa-sentinel`) and
# keep the manifest beside them, so the install record can name what was installed and from where.
wa_node_binary_stage() {
  local stage="$1" dir="$2" commit="$3" triple="$4" short file src
  short="$(wa_node_release_tag "$commit")" || return 2
  short="${short#node-}"
  mkdir -p "$stage" || { printf 'node_stage_unwritable: %s\n' "$stage" >&2; return 8; }
  # THE PROGRAM IS PART OF THE SET (wa-term-own-program): `wa` opens its terminal by running `wa-term`
  # from beside itself, so a release that carries one binary and not the other installs a node that
  # cannot open a terminal at all (the reason the first landing was reverted). Both, or the staging fails.
  for file in wa wa-sentinel wa-term wa-operations-supervisor; do
    src="$dir/$file-$triple-$short"
    [ -f "$src" ] || src="$dir/$file"          # a source directory may name the plain `wa`/`wa-sentinel`/`wa-term`
    [ -f "$src" ] || { printf 'node_binary_missing: %s\n' "$src" >&2; return 2; }
    cp -f "$src" "$stage/$file" || { printf 'node_stage_unwritable: %s\n' "$stage/$file" >&2; return 8; }
    chmod +x "$stage/$file" 2>/dev/null || true
  done
  if [ -f "$dir/node-$short.manifest" ]; then
    cp -f "$dir/node-$short.manifest" "$stage/node-binaries.manifest" || return 8
  fi
  return 0
}

# <repo> <commit> <stage> <install>   -- the deploy's one call.
#
# Resolve (fetch + verify), then stage `wa` and `wa-sentinel` into <stage>. On 0, two lines on stdout: the
# machine-readable `binary_verified: <triple> <dir> <sha12>` (so the deploy can name the verified directory
# to its sentinel step without parsing prose) and the `binary_source:` line for the operator's log - plus,
# when the bytes are an older release's build of the same compiled inputs, `binary_release: <tag> <40-hex
# source commit>` so the deploy can record both facts. On 8, the same source line naming the reason
# (nothing published for this commit/triple, or this host has no published target at all - a Windows
# deploy builds, as it always did); on 2/5/6/7 the refusal itself.
wa_node_binaries_prepare() {
  local repo="$1" commit="$2" stage="$3" install="${4:-}" triple out rc dir line release_tag release_commit stage_commit cover_kind
  triple="$(wa_node_target_triple)"; rc=$?
  if [ "$rc" != 0 ] || [ -z "$triple" ]; then
    printf 'binary_source: this tree (no prebuilt target for %s/%s; the published targets are Linux aarch64 and x86_64)\n' \
      "$(uname -s 2>/dev/null)" "$(uname -m 2>/dev/null)"
    return 8
  fi
  # Stdout ONLY: the resolver's stdout is its answer (the directory, then the release's identity), while
  # its reasons go to stderr and belong in this deploy's log - not in a value this function parses. Merging
  # the two here made the first refusal line of the exact-commit attempt look like the directory.
  out="$(wa_node_binary_source_resolve "$repo" "$commit" "$triple" "$install")"; rc=$?
  if [ "$rc" != 0 ]; then
    printf '%s\n' "$out"
    return "$rc"
  fi
  # The resolver prints the directory first, then - only for a digest match - the release's identity. Read
  # line by line rather than by field, because the directory is prose-free but may contain spaces.
  dir=""; release_tag=""; release_commit=""; cover_kind=""
  while IFS= read -r line; do
    case "$line" in
      release_tag=*) release_tag="${line#release_tag=}" ;;
      cover_kind=*) cover_kind="${line#cover_kind=}" ;;
      release_commit=*) release_commit="${line#release_commit=}" ;;
      *) if [ -z "$dir" ]; then dir="$line"; fi ;;
    esac
  done <<RESOLVED
$out
RESOLVED
  # The release's own names are what the release carries, so staging is told the commit the bytes belong to.
  stage_commit="${release_commit:-$commit}"
  out="$(wa_node_binary_stage "$stage" "$dir" "$stage_commit" "$triple" 2>&1)"; rc=$?
  if [ "$rc" != 0 ]; then
    printf '%s\n' "$out"
    return "$rc"
  fi
  [ -z "$out" ] || printf '%s\n' "$out" >&2
  # The machine-readable half of the same answer: the triple, the verified directory and its sha12. The
  # deploy needs the directory itself for the sentinel install step, and reading it out of the prose line
  # below would break on a directory with a space in it - so it is said as its own line, on purpose.
  printf 'binary_verified: %s %s %s\n' "$triple" "$dir" "$(wa_node_short_sha "$stage_commit")"
  if [ -n "${WA_DEPLOY_BINARY_SOURCE:-}" ]; then
    printf 'binary_source: %s %s (WA_DEPLOY_BINARY_SOURCE)\n' "$triple" "$dir"
  elif [ -n "$release_tag" ]; then
    # A docs-only (or Lua-only) descendant: this release is the newest published build of the same
    # compiled inputs, and its source commit is what the record has to name beside the release tag.
    printf 'binary_release: %s %s\n' "$release_tag" "$release_commit"
    # A STAGED-TREE NODE TAKES THE BINARY BY ITS COMPILED INPUTS ALONE (03/12): it says so in one line, because its
    # Lua and notes are this tree's, not the release's (the record keeps both: commit=/lua_tree= are this tree,
    # binary_release=/binary_commit= the release - scripts/deploy.sh record_installed).
    [ "$cover_kind" = staged-tree ] && \
      printf 'binary_source: binary from %s (same compiled inputs); Lua and notes from this tree at %s\n' "$release_tag" "${commit:0:12}"
    printf 'binary_source: %s %s (verified against %s, the build of %s; this commit changes no compiled input)\n' \
      "$triple" "$dir" "$release_tag" "${release_commit:0:12}"
  else
    printf 'binary_source: %s %s (verified against %s)\n' "$triple" "$dir" "$(wa_node_release_tag "$commit")"
  fi
  return 0
}

# THE SHELF NOTE (Victor on work, 27/11): "no published binary for this commit" is true and useless alone - it does not
# say whether the shelf holds anything, or how stale it is. Given a published tag (node-<sha12>) and the tree's HEAD,
# this answers one of three sentences, and NEVER invents a distance: when the tagged commit is not in this tree (a cloned
# node that never fetched it) it says so instead of guessing a number nobody can check.
wa_node_shelf_note() { # <tag-or-empty> <head-sha>
  local tag="${1:-}" head="${2:-}" sha
  if [ -z "$tag" ]; then
    printf 'no published build could be listed here: the release list is empty or unreadable'
    return 0
  fi
  sha="$(printf '%s' "$tag" | sed -n 's/^node-\([0-9a-f]\{12\}\)$/\1/p')"
  if [ -z "$sha" ]; then
    printf 'the newest published build is %s' "$tag"
    return 0
  fi
  if [ -n "$head" ] && git cat-file -e "$sha^{commit}" 2>/dev/null; then
    local behind
    behind="$(git rev-list --count "$sha..$head" 2>/dev/null || true)"
    if [ -n "$behind" ]; then
      printf 'the newest published build is %s, %s commit(s) behind this tree' "$tag" "$behind"
      return 0
    fi
  fi
  printf 'the newest published build is %s (its commit is not in this tree, so how far behind it is cannot be measured here)' "$tag"
}

# WHAT A LOCAL BINARY SOURCE IS CALLED IN THE RECORD (item 6, Fable 03/12 12:32Z).
#
# MEASURED in the avell update rehearsal: after an install from WA_DEPLOY_BINARY_SOURCE=<dir>, `wa --version`
# and /health printed the DIRECTORY as the release - "wasm-agent v0.1.4 . v/var/tmp/node-7507789-rehearsed" -
# because deploy.sh wrote binary_release=<the path>. A label is read by a person; a path is an address, and
# one that stops existing as soon as the scratch directory is cleaned.
#
# The bytes' OWN build commit is the honest label, spelled the way every release tag is spelled
# (`node-<sha12>`), so a local build and a published one read the same way and `display_label`
# (rust/wa-host/src/build_info.rs) prints both as they are. The directory is not dropped: deploy.sh records
# it as `binary_source_dir=`, which is the fact it actually is.
wa_binary_release_label() { # <the staged binary's own build commit> -> a label, never a path
  local commit="${1:-}"
  case "$commit" in ''|unknown|*[!0-9a-f]*) printf 'unknown'; return 0 ;; esac
  [ ${#commit} -ge 7 ] || { printf 'unknown'; return 0; }
  printf 'node-%s' "${commit:0:12}"
}

# THE LUA-TREE DIGEST IS THIS FILE'S DEPENDENCY, SO THIS FILE LOADS IT (03/12). wa_node_release_digest_search asks
# wa_lua_tree_digest (scripts/lib/lua-tree.sh) whether a covering release embeds this commit's Lua (868e698f5).
# Leaving that load to each caller is how it broke: scripts/deploy.sh sourced lua-tree.sh only at its Lua staging
# step, ~1700 lines AFTER the release lookup, so every deploy read node_lua_inputs_unavailable as "nothing is
# published" and built from source - measured in the avell rehearsal, where a node with no cargo then refused
# cargo_unavailable (scripts/test-deploy-finds-release-without-cargo.sh). lua-tree.sh guards the other direction
# (it sources this file when wa_node_sha256 is missing); when THAT is how this file is being loaded, lua-tree.sh is
# already on the source stack and defines its own functions next, so it is not loaded twice.
#
# LOADING THIS FILE MUST STILL SUCCEED WITHOUT lua-tree.sh BESIDE IT (03/12, prove of 6503f36c). Callers test the
# source itself - `. node-binaries.sh || return 1` (scripts/lib/fast-binary.sh:80, :95, :126), `|| fail
# node_binaries_lib_unloadable` (scripts/release-linux.sh:57) - and a plain `. missing/lua-tree.sh` as this file's
# LAST command made the whole load return 1: scripts/test-fast-binary.mjs's fixture carries node-binaries.sh alone,
# so fast_binary_inputs_match answered "not this tree" for a build of the same inputs. A missing lua-tree.sh is
# not a reason to refuse every other function here; the one caller that needs the digest fails closed by name
# (node_lua_inputs_unavailable, wa_node_release_digest_search). So: load it when it is there, and end on 0.
if ! command -v wa_lua_tree_digest >/dev/null 2>&1; then
  case " ${BASH_SOURCE[*]} " in
    *"/lua-tree.sh "*) ;;
    *)
      wa_node_lua_tree_lib="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lua-tree.sh"
      if [ -f "$wa_node_lua_tree_lib" ]; then . "$wa_node_lua_tree_lib"; fi
      unset wa_node_lua_tree_lib
      ;;
  esac
fi
true
