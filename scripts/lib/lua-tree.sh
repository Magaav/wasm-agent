#!/usr/bin/env bash
# The Lua tree a node LOADS: which files it is, and the digest that names that exact set.
#
# WHY THIS IS A LIB AND NOT A LINE IN deploy.sh. `scripts/deploy.sh` stages `lua-core/` from a list it
# used to spell inline (`find lua/core lua/vendor -type f \( -name '*.lua' -o -name '*.sql' \)` plus the
# two embedded AGENTS documents), and the release record a Lua-only round publishes has to describe the
# SAME set - a record over a slightly different list would certify a tree the node does not run, which
# is worse than no record. One definition, two callers (scripts/deploy.sh, scripts/publish-lua-tree.sh),
# and `scripts/test-land-signing.sh` refuses a deploy.sh that no longer uses it.
#
# The digest is over paths and content, schema-tagged like `wa_compiled_inputs_digest` and for the same
# reason: reclassifying the set must invalidate old records instead of silently re-matching.
#
# Sourced by scripts/deploy.sh and scripts/publish-lua-tree.sh after scripts/lib/node-binaries.sh (it
# uses that file's `wa_node_sha256`, the one sha256-tool detection in this tree). Sourcing it twice is
# harmless, so the guard is "is the function already here", not a variable a caller must remember to set.
if ! command -v wa_node_sha256 >/dev/null 2>&1; then
  . "$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/node-binaries.sh"
fi

WA_LUA_TREE_SCHEMA='wasm-agent-lua-tree/1'
WA_LUA_TREE_DOCS=(AGENTS.orchestrator.md AGENTS.subagents.md AGENTS.omarchy.md AGENTS.sandbox.md)

# <repo> -> the shipped tree's paths, one per line, LC_ALL=C sorted. A path that does not exist is
# printed anyway (the caller's copy/sha step then fails by name) - this function answers "which paths",
# never "are they all here".
wa_lua_tree_files() {
  local root="${1:-}"
  ( cd "$root" 2>/dev/null || exit 1
    { find lua/core lua/vendor -type f \( -name '*.lua' -o -name '*.sql' \) 2>/dev/null
      printf '%s\n' "${WA_LUA_TREE_DOCS[@]}"
    } | LC_ALL=C sort )
}

# One recursive Git walk, never a walk of a different checkout. Git emits
# leaves in bytewise path order (a directory sorts as its name plus '/').
# Use NUL records on input: quoted names and spaces are not separators.
# Output is path<TAB>blob, for both the legacy key and the release writer.
wa_lua_tree_blobs() (
  set -o pipefail
  local root=$1 commit=$2 entry meta path oid
  commit=$(git -C "$root" rev-parse --verify -q --end-of-options "${commit}^{commit}") || return 2
  git -C "$root" ls-tree -rz --full-tree "$commit" -- lua/core lua/vendor "${WA_LUA_TREE_DOCS[@]}" |
    while :; do
      IFS= read -r -d '' entry || { [ -z "$entry" ] && break; return 2; }
      [[ $entry == *$'\t'* ]] || return 2
      meta=${entry%%$'\t'*}; path=${entry#*$'\t'}
      case "$path" in
        lua/core/*|lua/vendor/*) case "$path" in *.lua|*.sql) ;; *) continue ;; esac ;;
        */*) return 2 ;;
      esac
      # A non-regular object or a separator the manifest cannot represent
      # must not become an omitted or misidentified shipped file.
      [[ $meta =~ ^100(644|755)' blob '([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 2
      oid=${BASH_REMATCH[2]}
      [[ $path != *[$'\t\r\n']* ]] || return 2
      printf '%s\t%s\n' "$path" "$oid" || return 2
    done
)

# The schema-1 release key uses Git blob IDs; installed trees use content SHA-256.
wa_lua_tree_blob_digest() (
  set -o pipefail
  { printf '%s\n' "$WA_LUA_TREE_SCHEMA"; tr '\t' ' '; } | wa_node_sha256_stdin
)

wa_lua_tree_digest() {
  local root="${1:-}" commit="${2:-}" path blobs
  [ -n "$root" ] || return 2
  if [ -n "$commit" ]; then
    blobs=$(wa_lua_tree_blobs "$root" "$commit") || return 2
    printf '%s' "${blobs:+$blobs$'\n'}" | wa_lua_tree_blob_digest
    return
  fi
  {
    printf '%s\n' "$WA_LUA_TREE_SCHEMA"
    wa_lua_tree_files "$root" | while IFS= read -r path; do
      [ -n "$path" ] || continue
      [ -f "$root/$path" ] || continue
      printf '%s %s\n' "$path" "$(wa_node_sha256 "$root/$path")"
    done
  } | wa_node_sha256_stdin
}

# <manifest> -> the `lua_inputs=` row of a Lua-tree release record, or nothing. A record written before
# the row existed answers nothing, which the caller reads as "cannot be verified", never as "unchanged".
wa_lua_tree_manifest_value() { # <manifest> <field>
  [ -f "${1:-}" ] || return 1
  sed -n "s/^${2}=//p" "$1" 2>/dev/null | head -1 | tr -d '[:space:]'
}

# ---- THE MANIFEST A NODE LOADS FROM: ONE OWNER OF ITS FORMAT (03/12) --------------------------------
#
# `<install>/lua-core/manifest.txt` is read by THREE callers, and each one used to believe its own
# spelling:
#   * the binary (`wa --lua-tree`, rust/wa-host/src/main.rs `load_lua_tree`) reads the two header lines
#     `capabilities <digest>` and `commit <sha>`, then one `<sha256>  <path>` line per file;
#   * `scripts/rollback-node.sh` proves the tree it restored by `source_commit=` and `lua_inputs=`;
#   * scripts/deploy.sh writes it and scripts/lib/lua-tree.sh names the same set.
#
# MEASURED 03/12 (the avell update rehearsal, _queue/rehearsal-7507789.md RED 2): deploy.sh wrote only the
# first pair and the rollback read only the second, so EVERY tree rollback ended `rollback_lua_unverified`
# (exit 5) although the tree had been restored correctly. The writer and the reader below are this file's,
# so the two spellings cannot drift again: one function writes them, one reads them.
#
# THE ROWS ARE APPENDED, AND OLDER READERS SKIP THEM (C1 read fix 1, 03/12). A staged node keeps its binary across
# Lua-only updates, so the next manifest is read by an OLDER binary and older installed scripts. Every reader
# (named with file:line in scripts/test-lua-manifest-old-binary.sh) keys on `capabilities `, `commit ` or a
# two-space `<sha256>  <path>` row and skips anything else; `source_commit=`/`lua_inputs=` contain no two spaces.
# That row runs the PREVIOUS release's own wa (node-ae0cd0bcf51e) and its lua-part.sh against this manifest.

# <commit> <capability digest> -> the two header lines the BINARY parses. Prints nothing when the digest is
# not a sha256: a tree without one is refused by the binary, so a writer must not invent it.
wa_lua_tree_manifest_header() { # <commit> <capabilities>
  local commit="${1:-}" capabilities="${2:-}"
  case "$capabilities" in ''|*[!0-9a-f]*) return 2 ;; esac
  [ ${#capabilities} -eq 64 ] || return 2
  printf 'capabilities %s
commit %s
' "$capabilities" "${commit:-unknown}"
}

# <manifest> -> the lua_inputs digest of the tree it describes, from the `<sha256>  <path>` rows already in
# it. The SAME pipeline as wa_lua_tree_digest (same schema tag, same hasher, paths and content), so the two
# answers are one fact: a deploy that staged the tree and a record over the tree agree, and no second pass
# over 234 files is paid (measured 1.2 s; this is the answer from bytes already in hand).
wa_lua_tree_digest_from_manifest() { # <manifest>
  local manifest="${1:-}"
  [ -f "$manifest" ] || return 2
  {
    printf '%s
' "$WA_LUA_TREE_SCHEMA"
    awk '$1 ~ /^[0-9a-f]+$/ && length($1) == 64 && NF >= 2 { path = $0; sub(/^[0-9a-f]+[ \t]+/, "", path); print path " " $1 }' "$manifest"
  } | wa_node_sha256_stdin
}

# <manifest> <commit> <lua_inputs> -> append the identity rows the ROLLBACK reads. Kept beside the header,
# in the same file, written by the same call that staged the tree; an empty digest is refused rather than
# written (a rollback that cannot prove which tree it put back must refuse, and it can only refuse if the
# file says nothing instead of saying something false).
wa_lua_tree_manifest_identity() { # <manifest> <commit> <lua_inputs>
  local manifest="${1:-}" commit="${2:-}" inputs="${3:-}"
  [ -f "$manifest" ] || return 2
  case "$inputs" in ''|*[!0-9a-f]*) return 2 ;; esac
  [ ${#inputs} -eq 64 ] || return 2
  printf 'source_commit=%s
lua_inputs=%s
' "${commit:-unknown}" "$inputs" >> "$manifest"
}

# <tree dir> -> the identity a deploy writes into it, 'source_commit|lua_inputs', or nothing when the tree
# carries no manifest (or a manifest older than the rows). The ONE reader: scripts/rollback-node.sh asks
# this, and so does any row that wants to know which tree a directory holds.
wa_lua_tree_identity() { # <tree dir> (a directory that holds manifest.txt)
  local manifest="${1%/}/manifest.txt"
  [ -f "$manifest" ] || return 0
  local commit inputs
  commit="$(wa_lua_tree_manifest_value "$manifest" source_commit)"
  inputs="$(wa_lua_tree_manifest_value "$manifest" lua_inputs)"
  printf '%s|%s' "$commit" "$inputs"
}

# <repo> <dir> <commit> <capability digest> -> the tree a binary runs instead of its compiled-in copy, written
# into <dir> (replaced): every shipped path, the manifest the BINARY verifies (header + one `<sha256>  <path>`
# row per file) and the identity rows the ROLLBACK reads. 0 when it is complete; 3 when the tree cannot say what
# it is (no lua_inputs digest); 1 for anything else, a missing shipped path included.
# THE ONE STAGER (07/12): scripts/deploy.sh's Lua fast path and a proof that keeps a binary across a Lua-only
# change (scripts/lib/fast-binary.sh) both call this. It reads the files on disk, so the caller answers for the
# tree holding still (a deploy stages from its pin and compares HEAD before and after; a proof refuses a dirty tree).
wa_lua_tree_stage() { # <repo> <dir> <commit> <capabilities>
  local root="${1:-}" dir="${2:-}" commit="${3:-}" capabilities="${4:-}" f lua_inputs=""
  [ -n "$root" ] && [ -n "$dir" ] || return 1
  rm -rf "$dir" && mkdir -p "$dir" || return 1
  {
    wa_lua_tree_manifest_header "$commit" "$capabilities" || return 1
    wa_lua_tree_files "$root" | while read -r f; do
      mkdir -p "$dir/$(dirname "$f")" && cp "$root/$f" "$dir/$f" || exit 1
      printf '%s  %s\n' "$(sha256sum < "$root/$f" | awk '{print $1}')" "$f"
    done
  } > "$dir/manifest.txt" || return 1
  lua_inputs="$(wa_lua_tree_digest_from_manifest "$dir/manifest.txt" 2>/dev/null)" || lua_inputs=""
  [ -n "$lua_inputs" ] || return 3
  wa_lua_tree_manifest_identity "$dir/manifest.txt" "$commit" "$lua_inputs" || return 1
}
