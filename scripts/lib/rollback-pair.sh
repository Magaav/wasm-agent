#!/usr/bin/env bash
# KEEPING THE PAIR AN INSTALL REPLACES: ONE WRITER FOR BOTH INSTALLERS (03/12).
#
# `<install>/rollback/` holds the binary pair (and the record that names it) that the last install replaced,
# so `wa update --rollback` / scripts/rollback-node.sh can put it back when the install it made is the
# problem. It has to be a fact ON DISK, not a release feed to be re-read: the node it is about may be the
# reason it is needed, and a node that cannot answer cannot download anything.
#
# MEASURED 03/12 (avell update rehearsal, _queue/rehearsal-7507789.md): `~/.local/bin/rollback/` still held
# the pair from 01/12 (5d7a2ec19) although 81611d2a had been installed since, because scripts/upgrade.sh -
# the path `wa update` runs - never refreshed it. A rollback then had to be given the checkout's copy, and a
# `wa update --rollback` honestly taken would have restored a pair TWO installs old while calling it "the
# pair the last install replaced". scripts/deploy.sh kept it inline and the other installer did not; now one
# function keeps it, and ONE CALLER per path calls it immediately before the swap (C1 read fix 2): scripts/upgrade.sh
# on every path that swaps through it, and scripts/deploy.sh only on the version-folder path, whose swap is a
# pointer move upgrade.sh does not make. Pinned by scripts/test-rollback-pair-kept.sh.
#
# Costs one file copy per program (WA_SHIPPED_PROGRAMS) per install, one `cmp` when the copy is already there,
# and one read of the replaced tree's manifest. A first install keeps
# nothing, because there is nothing to keep, and says so with its own return code (3) instead of failing.

# THE RECORD BESIDE A KEPT PAIR (C3, Fable 03/12): kept.txt names WHEN the pair was kept and WHICH install replaced it,
# so a reader proves the pair belongs to THIS install (replaced_by == installed.txt's commit) before it says "from".
# One spelling of those two rows (wa_rollback_kept_lines) for both shapes: <install>/rollback/ (this file's keeper,
# which adds its programs= and lua_inputs= rows) and <prefix>/.prev/ (scripts/linux/bootstrap.sh, a release install,
# through wa_rollback_kept_record), so both kinds read the same file.
wa_rollback_kept_lines() { # <commit being installed> -> the kept_utc= and replaced_by= rows
  printf 'kept_utc=%s\nreplaced_by=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${1:-unknown}"
}
wa_rollback_kept_record() { # <kept dir> <commit being installed>
  [ -d "${1:-}" ] || return 2
  wa_rollback_kept_lines "${2:-}" > "$1/kept.txt" 2>/dev/null
}

# The directory this lib was sourced from, taken at source time: its siblings (shipped-manifest.sh, lua-tree.sh) are
# what the keeper reads, and a function's own BASH_SOURCE is not this file once a caller re-wraps it.
WA_ROLLBACK_PAIR_LIB_DIR="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

wa_rollback_pair_keep() { # <install dir> <commit being installed> [<tree being replaced>] -> 0 kept; 2 no dir; 3 nothing to keep; 4/5 could not
  local install="${1:-}" commit="${2:-}" tree="${3:-}" dir keep lib_dir inputs=""
  [ -n "$install" ] || return 2
  [ -d "$install" ] || return 2
  # A first install has nothing to keep, and that is not an error.
  [ -f "$install/wa" ] || return 3
  dir="$install/rollback"
  # THE BINARIES OF AN INSTALL ARE ONE LIST (03/12, rollback reaches v0.1.3 gap iii): WA_SHIPPED_PROGRAMS, owned by
  # scripts/lib/shipped-manifest.sh. MEASURED in the avell rehearsal: the pair held wa and wa-sentinel only, so a
  # rollback left the NEWER wa-term and wa-operations-supervisor beside the restored wa - a mixed install. No list
  # here: without the owner's, nothing is kept and the caller says rc 4.
  lib_dir="${WA_ROLLBACK_PAIR_LIB_DIR:-.}"
  [ -n "${WA_SHIPPED_PROGRAMS:-}" ] || { [ -f "$lib_dir/shipped-manifest.sh" ] && . "$lib_dir/shipped-manifest.sh"; }
  [ -n "${WA_SHIPPED_PROGRAMS:-}" ] || return 4
  mkdir -p "$dir" 2>/dev/null || return 4
  # A STALE PAIR IS REPLACED, MEMBER BY MEMBER, BY WHAT IS INSTALLED NOW (gap ii): cmp, then copy - and a member the
  # install no longer holds is removed from the pair, so the pair is exactly the install it was taken from.
  for keep in $WA_SHIPPED_PROGRAMS; do
    if [ -f "$install/$keep" ]; then
      cmp -s "$install/$keep" "$dir/$keep" || cp -p "$install/$keep" "$dir/$keep" || return 5
    else
      rm -f "$dir/$keep" || return 5
    fi
  done
  if [ -f "$install/installed.txt" ]; then
    cmp -s "$install/installed.txt" "$dir/installed.txt" || cp -p "$install/installed.txt" "$dir/installed.txt" || return 5
  else
    rm -f "$dir/installed.txt" || return 5
  fi
  # THE TREE OF THE SAME INSTALL, STAMPED BY THE KEEPER (gap i). The caller names the tree being replaced (a deploy has
  # already moved it to lua-core.prev when upgrade.sh keeps); by default it is the tree beside the binary. Its
  # digest is computed from ITS OWN manifest's hash rows (wa_lua_tree_digest_from_manifest), so a tree staged before
  # the source_commit=/lua_inputs= rows existed - every node's first update - is still named, and the rollback
  # proves the tree it puts back against this stamp instead of answering rollback_lua_unverified.
  [ -n "$tree" ] || tree="$install/lua-core"
  if [ "$tree" != none ] && [ -f "$tree/manifest.txt" ]; then
    # In a subshell: lua-tree.sh brings node-binaries.sh and its libs, and none of that may land in the caller
    # (upgrade.sh) just to read one digest. The one owner of the digest is lua-tree.sh; nothing is re-spelled here.
    inputs="$( { command -v wa_lua_tree_digest_from_manifest >/dev/null 2>&1 || . "$lib_dir/lua-tree.sh"; } >/dev/null 2>&1 \
      && wa_lua_tree_digest_from_manifest "$tree/manifest.txt" 2>/dev/null)" || inputs=""
    case "$inputs" in *[!0-9a-f]*) inputs="" ;; esac
    [ ${#inputs} -eq 64 ] || inputs=""
  fi
  {
    wa_rollback_kept_lines "$commit"
    printf 'programs=%s\n' "$(for keep in $WA_SHIPPED_PROGRAMS; do [ -f "$dir/$keep" ] && printf '%s ' "$keep"; done | sed 's/ $//')"
    [ -z "$inputs" ] || printf 'lua_tree=%s\nlua_inputs=%s\n' "$(basename "$tree")" "$inputs"
  } > "$dir/kept.txt" 2>/dev/null || return 5  # a pair with no record of what it is was not kept (Fable 20:10Z)
  return 0
}
