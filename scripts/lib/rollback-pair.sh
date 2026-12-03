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

# THE PAIR IS REPLACED ONLY BY A DIFFERENT, VERIFIED, PREVIOUS INSTALL (Fable 03/12, R7 ruling 2).
#
# MEASURED in the avell update rehearsal 3 (run C1): an install of 4ae76504 kept the v0.1.3 pair correctly; an unasked
# redeploy of the SAME commit then ran the keeper again, which "kept the pair this install replaces" - the install
# itself - over the v0.1.3 pair. `wa update --rollback` then put 4ae76504 back over 4ae76504, and v0.1.3 was kept
# nowhere in the install. Whatever asks for a redeploy (a requeue, an operator, a landing), the kept pair is the one
# fact a rollback has, so the keeper itself refuses to replace it with:
#   * the commit being installed (rc 6): a redeploy of the running commit replaces no previous install;
#   * an install it cannot verify (rc 7): installed.txt names no commit, or names a sha256 that is not the bytes of wa.
# Either way the kept pair is left exactly as it is, and WA_ROLLBACK_PAIR_WHY says why, for the caller to print.
WA_ROLLBACK_PAIR_WHY=""
WA_ROLLBACK_PAIR_UNVERIFIED=""
_wa_rollback_same_commit() { # <a> <b> -> 0 when both are hex commits of 7+ and one is a prefix of the other
  local a="${1:-}" b="${2:-}"
  case "$a" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
  case "$b" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
  [ ${#a} -ge 7 ] && [ ${#b} -ge 7 ] || return 1
  case "$a" in "$b"*) return 0 ;; esac
  case "$b" in "$a"*) return 0 ;; esac
  return 1
}
# AN UNVERIFIED INSTALL NEVER LEAVES A NODE WITH NO PAIR (Fable 03/12, review of R7 ruling 2). rc 7 means "an EXISTING
# pair was protected from an install the keeper cannot verify". When rollback/ holds no pair at all (a node's first
# update), refusing would leave nothing to roll back to, so the install is kept anyway and the record says so:
# WA_ROLLBACK_PAIR_UNVERIFIED carries the reason into kept.txt (unverified=<why>), and scripts/rollback-node.sh says
# what it is returning to before it does.
_wa_rollback_unverified() { # <install> <why> -> 7 an existing pair is protected; 0 no pair yet: keep, marked unverified
  if [ -f "$1/rollback/wa" ]; then
    WA_ROLLBACK_PAIR_WHY="the install being replaced is not verified: $2, so the kept pair is left as it is"
    return 7
  fi
  WA_ROLLBACK_PAIR_UNVERIFIED="$2"
  WA_ROLLBACK_PAIR_WHY="the install being replaced is not verified ($2), and no pair is kept yet: it is kept anyway, marked unverified in rollback/kept.txt"
  return 0
}
wa_rollback_pair_replaceable() { # <install dir> <commit being installed> -> 0 replaceable; 6 same commit; 7 not verified
  local install="${1:?install}" commit="${2:-}" have have_sha got_sha
  WA_ROLLBACK_PAIR_WHY=""; WA_ROLLBACK_PAIR_UNVERIFIED=""
  have="$(sed -n 's/^commit=//p' "$install/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  case "$have" in
    ''|unknown|*[!0-9a-fA-F]*)
      _wa_rollback_unverified "$install" "$install/installed.txt names no commit (${have:-no record})"; return $? ;;
  esac
  if [ ${#have} -lt 7 ]; then
    _wa_rollback_unverified "$install" "installed.txt names '$have', not a commit"; return $?
  fi
  have_sha="$(sed -n 's/^sha256=//p' "$install/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  if [ -n "$have_sha" ]; then
    got_sha="$(sha256sum < "$install/wa" 2>/dev/null | awk '{print $1}')"
    if [ "$got_sha" != "$have_sha" ]; then
      _wa_rollback_unverified "$install" "installed.txt names wa sha256 ${have_sha:0:12} but $install/wa is ${got_sha:0:12}"; return $?
    fi
  fi
  if _wa_rollback_same_commit "$have" "$commit"; then
    WA_ROLLBACK_PAIR_WHY="the install in place is already ${have:0:12}, the commit being installed: a redeploy of the running commit replaces no previous install, so the kept pair ($(sed -n 's/^commit=//p' "$install/rollback/installed.txt" 2>/dev/null | head -1 | cut -c1-12 | sed 's/^$/none/')) is left as it is"
    return 6
  fi
  return 0
}

wa_rollback_pair_keep() { # <install dir> <commit being installed> [<tree being replaced>] -> 0 kept; 2 no dir; 3 nothing to keep; 4/5 could not; 6 same commit; 7 not verified
  local install="${1:-}" commit="${2:-}" tree="${3:-}" dir keep lib_dir inputs="" replaceable
  [ -n "$install" ] || return 2
  [ -d "$install" ] || return 2
  # A first install has nothing to keep, and that is not an error.
  [ -f "$install/wa" ] || return 3
  wa_rollback_pair_replaceable "$install" "$commit"; replaceable=$?
  [ "$replaceable" = 0 ] || return "$replaceable"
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
  # THE KEPT TREE TRAVELS WITH THE PAIR (R7, run C1). The tree being replaced lives in lua-core.prev, and the next
  # deploy removes lua-core.prev before it swaps (scripts/deploy.sh) - so a pair whose tree is only "the one in
  # lua-core.prev" loses it to the very next install, kept or not. A copy beside the binaries (rollback/lua-core,
  # the first place scripts/rollback-node.sh looks) makes the pair whole on its own. Copied only when it differs.
  if [ -n "$inputs" ] && [ "$tree" != "$dir/lua-core" ]; then
    if [ "$( { command -v wa_lua_tree_digest_from_manifest >/dev/null 2>&1 || . "$lib_dir/lua-tree.sh"; } >/dev/null 2>&1 \
           && wa_lua_tree_digest_from_manifest "$dir/lua-core/manifest.txt" 2>/dev/null)" != "$inputs" ]; then
      rm -rf "$dir/.lua-core.keep.$$" 2>/dev/null
      cp -a "$tree" "$dir/.lua-core.keep.$$" 2>/dev/null \
        && rm -rf "$dir/lua-core" && mv "$dir/.lua-core.keep.$$" "$dir/lua-core" \
        || { rm -rf "$dir/.lua-core.keep.$$"; return 5; }
    fi
  fi
  # THE PARTS RECORD OF THE SAME INSTALL (Fable 03/12, R8). verify-install judges an install against
  # <install>/shipped.txt - every part's digest under the commit installed.txt names - so a rollback that puts the
  # programs and the tree back but leaves the NEWER install's shipped.txt fails it on every rollback (avell rehearsal 3,
  # run C2: "the install is one commit - changed: install wa ...; the parts 4ae76504, installed.txt 81611d2a"). The
  # pair therefore carries the record of the install it was taken from, and the bytes of every part that record
  # lists, so scripts/rollback-node.sh can put back everything verify-install judges:
  #   * the install has a shipped.txt that names its own commit and whose listed parts are on disk as listed: it is
  #     kept as it is, with a copy of each listed part (rollback/parts/install/<rel>, rollback/parts/config/<rel> when
  #     the caller names the config directory in WA_ROLLBACK_CONFIG_DIR; the programs and lua-core are kept above);
  #   * otherwise (an install from before shipped.txt existed - avell's v0.1.3 - or one whose record no longer
  #     matches it), a record is WRITTEN from what is kept: the programs' and the kept tree manifest's digests under
  #     the commit installed.txt names, parts_from kept:<commit>. It claims only bytes the pair holds.
  rm -rf "$dir/parts" "$dir/shipped.txt" 2>/dev/null || return 5
  local have_commit shipped_commit sha scope rel extra part_ok=1 config="${WA_ROLLBACK_CONFIG_DIR:-}"
  have_commit="$(sed -n 's/^commit=//p' "$install/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  shipped_commit="$(sed -n 's/^commit //p' "$install/shipped.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  if [ -f "$install/shipped.txt" ] && _wa_rollback_same_commit "$shipped_commit" "$have_commit"; then
    while read -r sha scope rel extra; do
      case "$sha" in commit|programs_commit|parts_from|note|absent|other|'') continue ;; esac
      [ -n "$rel" ] || continue
      case "$scope" in
        install)
          case " $WA_SHIPPED_PROGRAMS " in *" $rel "*) continue ;; esac
          case "$rel" in lua-core/*) continue ;; esac
          [ "$(sha256sum < "$install/$rel" 2>/dev/null | awk '{print $1}')" = "$sha" ] || { part_ok=0; break; }
          mkdir -p "$dir/parts/install/$(dirname "$rel")" && cp -p "$install/$rel" "$dir/parts/install/$rel" || return 5 ;;
        config)
          [ -n "$config" ] || continue
          [ "$(sha256sum < "$config/$rel" 2>/dev/null | awk '{print $1}')" = "$sha" ] || { part_ok=0; break; }
          mkdir -p "$dir/parts/config/$(dirname "$rel")" && cp -p "$config/$rel" "$dir/parts/config/$rel" || return 5 ;;
      esac
    done < "$install/shipped.txt"
  else
    part_ok=0
  fi
  if [ "$part_ok" = 1 ]; then
    if [ -n "$config" ]; then
      cp -p "$install/shipped.txt" "$dir/shipped.txt" || return 5
    else
      # No config directory named: the config parts were not kept, so the kept record does not claim them.
      awk '$2 != "config"' "$install/shipped.txt" > "$dir/shipped.txt" 2>/dev/null || return 5
    fi
  else
    rm -rf "$dir/parts" 2>/dev/null
    {
      printf 'commit %s\n' "${have_commit:-unknown}"
      printf 'parts_from kept:%s\n' "${have_commit:-unknown}"
      printf 'note the install this pair was kept from had no parts record of its own commit; this one lists only what the pair holds\n'
      for keep in $WA_SHIPPED_PROGRAMS; do
        [ -f "$dir/$keep" ] && printf '%s install %s\n' "$(sha256sum < "$dir/$keep" | awk '{print $1}')" "$keep"
      done
      [ -z "$inputs" ] || [ ! -f "$dir/lua-core/manifest.txt" ] \
        || printf '%s install lua-core/manifest.txt\n' "$(sha256sum < "$dir/lua-core/manifest.txt" | awk '{print $1}')"
    } > "$dir/shipped.txt" 2>/dev/null || return 5
  fi
  {
    wa_rollback_kept_lines "$commit"
    printf 'programs=%s\n' "$(for keep in $WA_SHIPPED_PROGRAMS; do [ -f "$dir/$keep" ] && printf '%s ' "$keep"; done | sed 's/ $//')"
    [ -z "$inputs" ] || printf 'lua_tree=%s\nlua_inputs=%s\n' "$(basename "$tree")" "$inputs"
    [ -z "${WA_ROLLBACK_PAIR_UNVERIFIED:-}" ] || printf 'unverified=%s\n' "$(printf '%s' "$WA_ROLLBACK_PAIR_UNVERIFIED" | tr '\n' ' ')"
  } > "$dir/kept.txt" 2>/dev/null || return 5  # a pair with no record of what it is was not kept (Fable 20:10Z)
  return 0
}
