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
# Costs two file copies per install and one `cmp` when the copy is already there. A first install keeps
# nothing, because there is nothing to keep, and says so with its own return code (3) instead of failing.

# THE RECORD BESIDE A KEPT PAIR (C3, Fable 03/12): kept.txt names WHEN the pair was kept and WHICH install replaced it,
# so a reader proves the pair belongs to THIS install (replaced_by == installed.txt's commit) before it says "from".
# One writer for both shapes: <install>/rollback/ (this file's keeper) and <prefix>/.prev/ (scripts/linux/bootstrap.sh,
# a release install), so both kinds read the same file.
wa_rollback_kept_record() { # <kept dir> <commit being installed>
  [ -d "${1:-}" ] || return 2
  printf 'kept_utc=%s\nreplaced_by=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${2:-unknown}" > "$1/kept.txt" 2>/dev/null
}

wa_rollback_pair_keep() { # <install dir> <commit being installed> -> 0 kept; 2 no dir; 3 nothing to keep; 4/5 could not
  local install="${1:-}" commit="${2:-}" dir keep
  [ -n "$install" ] || return 2
  [ -d "$install" ] || return 2
  # A first install has nothing to keep, and that is not an error.
  [ -f "$install/wa" ] || return 3
  dir="$install/rollback"
  mkdir -p "$dir" 2>/dev/null || return 4
  for keep in wa wa-sentinel; do
    [ -f "$install/$keep" ] || continue
    cmp -s "$install/$keep" "$dir/$keep" || cp -p "$install/$keep" "$dir/$keep" || return 5
  done
  [ ! -f "$install/installed.txt" ] || cp -p "$install/installed.txt" "$dir/installed.txt" 2>/dev/null || true
  wa_rollback_kept_record "$dir" "$commit" || true
  return 0
}
