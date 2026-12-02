#!/usr/bin/env bash
# THE PARTS OF ONE COMMIT, AS INSTALLED (mission an-install-is-one-commit, Fable 02/12).
#
# WHY. Two installers put a node on a machine - scripts/deploy.sh (from a checkout) and scripts/upgrade.sh (from a
# candidate binary, and the path `wa update` runs) - and until today they shipped DIFFERENT parts of the same
# commit: deploy.sh shipped scripts/, jobs, components and the sentinel, and upgrade.sh shipped the binary, the UI,
# the skills and itself, and no script at all. installed.txt then named the new commit while half the install was
# still the old one. Measured on avell 02/12: the install held `scripts/deploy.sh` blob 990b7749 from the 29/11
# deploy, installed.txt named 81611d2a (blob 6d4c8a1d), and the only thing that could see it was verify-install,
# which compared against a WORKTREE and so could only say "differs from the tree".
#
# WHAT THIS OWNS. One file per install, `<install>/shipped.txt`, in the shape <install>/lua-core/manifest.txt
# already uses (`commit <sha>` then one digest line per file), listing every part the install holds and the digest
# of the bytes that were READ BACK from the install. It is written only after every part is in place, so a part
# that could not be shipped is a refusal and never a manifest that says it arrived.
#
#   commit <40-hex>                  the commit installed.txt names, i.e. what every part below is from
#   parts_from <dir|kept:commit>     where the part files were taken from (a tree, a release dir, or the install
#                                    itself when an install kept the parts it had - and then `kept:` names them)
#   <sha256> install <rel>           a file under the install directory
#   <sha256> config <rel>            a file under the config directory (the skills the node reads)
#   absent install <rel>             a part this install does not hold, named so no reader can mistake it for green
#
# verify-install reads this and never a worktree: a node with no checkout can still say whether its install is one
# commit. "Behind main" is a SEPARATE question and is a note there, not a failure here.
#
# Sourced by scripts/deploy.sh, scripts/upgrade.sh and scripts/verify-install.sh; it ships beside deploy.sh like
# every other lib (scripts/deploy-shipped.json names scripts/lib/* as shipped).

# The parts that live in the config directory (the runtime home), not under the install.
WA_SHIPPED_CONFIG_PREFIXES="skills/"
# Every program an install runs. `wa` runs the other three from beside itself, so an install holding one of them
# is an install that answers some calls and refuses others (the 27/11 supervisor and 29/11 wa-term failures).
WA_SHIPPED_PROGRAMS="wa wa-sentinel wa-term wa-operations-supervisor"

wa_shipped_manifest_path() { printf '%s/shipped.txt' "${1:?install}"; }

# <install> -> the commit the manifest names, or nothing.
wa_shipped_commit() {
  sed -n 's/^commit //p' "$(wa_shipped_manifest_path "${1:?install}")" 2>/dev/null | head -1 | tr -d '[:space:]'
}

# <install> -> how the parts got there: a directory, `kept:<commit>`, or nothing when there is no manifest.
wa_shipped_parts_from() {
  sed -n 's/^parts_from //p' "$(wa_shipped_manifest_path "${1:?install}")" 2>/dev/null | head -1
}

# <install> <scope> <rel> -> 0 when the manifest lists this part with a digest, 1 when it names it absent, 2 when
# it does not name it at all.
wa_shipped_part_state() {
  local install="${1:?install}" scope="${2:?scope}" rel="${3:?rel}" manifest hit
  manifest="$(wa_shipped_manifest_path "$install")"
  [ -f "$manifest" ] || return 2
  hit="$(grep -F " $scope $rel" "$manifest" 2>/dev/null | head -1)"
  [ -n "$hit" ] || return 2
  case "$hit" in absent*) return 1 ;; *) return 0 ;; esac
}

# <dir> <prefix> -> every regular file under dir, as <prefix>-relative paths, sorted. The one walker the parts and
# the manifest share: a part list written by hand is how a shipped script arrived without the module it imports.
wa_shipped_walk() { # <dir> <prefix-to-strip>
  local dir="${1:?dir}" strip="${2:-}"
  [ -d "$dir" ] || return 0
  ( cd "$dir" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort ) | while IFS= read -r rel; do
    printf '%s%s\n' "$strip" "$rel"
  done
}

# <parts-tree> <node-bin> -> the declared part files, `<rel>\t<scope>` per line. The declaration is
# scripts/deploy-shipped.json (scripts/lib/shipped-set.mjs expands it), so this list and the predicate the
# subagent-return hook reads cannot disagree. A parts tree without the declaration answers nothing and is refused
# by the callers that need one: that is what "a release directory, not a tree" looks like.
wa_shipped_declared() { # <parts-tree> <node-bin>
  local parts="${1:?parts tree}" nodebin="${2:-node}"
  [ -f "$parts/scripts/deploy-shipped.json" ] || return 3
  "$nodebin" "$(dirname "${BASH_SOURCE[0]}")/shipped-set.mjs" --parts "$parts"
}

# <parts-tree> <node-bin> -> the declared paths that tree does not carry, one per line; exit 2 when any. The
# PREFLIGHT: called before an installer touches anything, so "a part that could not be shipped" is a refusal with
# the old install still whole.
wa_shipped_missing_parts() { # <parts-tree> <node-bin>
  local parts="${1:?parts tree}" nodebin="${2:-node}"
  [ -f "$parts/scripts/deploy-shipped.json" ] || { printf 'scripts/deploy-shipped.json\n'; return 2; }
  "$nodebin" "$(dirname "${BASH_SOURCE[0]}")/shipped-set.mjs" --missing "$parts"
}

# <parts-tree> <node-bin> -> the declared parts this tree cannot supply (missing or unreadable), one per line.
# The PREFLIGHT an installer runs before it touches anything, so "a part that could not be shipped" refuses the
# whole install while the old one is still whole - rather than shipping the half it could read.
wa_shipped_unusable_parts() { # <parts tree> <node bin>
  local parts="${1:?parts tree}" nodebin="${2:-node}" rel scope
  wa_shipped_missing_parts "$parts" "$nodebin" 2>&1 | sed 's/^/missing: /'
  wa_shipped_declared "$parts" "$nodebin" 2>/dev/null | while IFS=$'\t' read -r rel scope; do
    [ -n "$rel" ] || continue
    [ -r "$parts/$rel" ] || printf 'unreadable: %s\n' "$rel"
  done
  return 0
}

# <parts-tree> <install> <config> <node-bin> <ui-files> -> ships every declared part and every named UI file into
# the install, each staged beside its destination and renamed (the rule ship_file uses in deploy.sh: a file this
# shell may be reading - scripts/upgrade.sh - is never rewritten in place). Exit 1 with the first part that could
# not be shipped, on stderr; the caller refuses there and says so.
wa_shipped_ship_parts() { # <parts tree> <install> <config> <node bin> <ui files>
  local parts="${1:?parts tree}" install="${2:?install}" config="${3:?config}" nodebin="${4:-node}"
  local ui_files="${5:-}" rel scope src dst staged shipped=0
  while IFS=$'\t' read -r rel scope; do
    [ -n "$rel" ] || continue
    if [ "$scope" = config ]; then dst="$config/$rel"; else dst="$install/$rel"; fi
    src="$parts/$rel"
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then shipped=$((shipped + 1)); continue; fi
    mkdir -p "$(dirname "$dst")" || { printf 'cannot create %s\n' "$(dirname "$dst")" >&2; return 1; }
    staged="$dst.ship.$$"
    cp -f "$src" "$staged" 2>/dev/null || { rm -f "$staged"; printf 'cannot stage %s\n' "$rel" >&2; return 1; }
    mv -f "$staged" "$dst" && cmp -s "$src" "$dst" || { rm -f "$staged"; printf 'cannot ship %s\n' "$rel" >&2; return 1; }
    shipped=$((shipped + 1))
  done < <(wa_shipped_declared "$parts" "$nodebin")
  for rel in $ui_files; do
    src="$parts/${rel#ui/}"; dst="$install/$rel"
    [ -f "$src" ] || { printf 'cannot ship %s (not in %s)\n' "$rel" "$parts" >&2; return 1; }
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then shipped=$((shipped + 1)); continue; fi
    mkdir -p "$(dirname "$dst")" || return 1
    staged="$dst.ship.$$"
    cp -f "$src" "$staged" 2>/dev/null || { rm -f "$staged"; printf 'cannot stage %s\n' "$rel" >&2; return 1; }
    mv -f "$staged" "$dst" && cmp -s "$src" "$dst" || { rm -f "$staged"; printf 'cannot ship %s\n' "$rel" >&2; return 1; }
    shipped=$((shipped + 1))
  done
  printf '%s\n' "$shipped"
  return 0
}

# <parts-tree> <install> <config> <commit> <node-bin> [ui-files] [<parts_from override>]
# Writes <install>/shipped.txt from what the INSTALL holds now, and refuses (rc 1, the part on stderr) when a part
# the commit declares is not there. Digests are read back from the install, never from the source: a manifest that
# records the source's bytes would certify the drift it exists to catch.
wa_shipped_manifest_write() {
  local parts="${1:?parts tree}" install="${2:?install}" config="${3:?config}" commit="${4:?commit}"
  local nodebin="${5:-node}" ui_files="${6:-}" from="${7:-$parts}"
  local tmp manifest rel scope sha missing=0 ui
  manifest="$(wa_shipped_manifest_path "$install")"
  tmp="$manifest.new.$$"
  {
    printf 'commit %s\n' "$commit"
    printf 'parts_from %s\n' "$from"
    # THE DECLARED SET, attributed to the directory it lands in.
    while IFS=$'\t' read -r rel scope; do
      [ -n "$rel" ] || continue
      case "$scope" in config) sha="$(_wa_shipped_digest "$config/$rel")" ;; *) sha="$(_wa_shipped_digest "$install/$rel")" ;; esac
      if [ -n "$sha" ]; then printf '%s %s %s\n' "$sha" "$scope" "$rel"; else printf 'absent %s %s\n' "$scope" "$rel"; missing=$((missing + 1)); fi
    done < <(wa_shipped_declared "$parts" "$nodebin")
    # THE UI the installer declares (upgrade.sh's UI_FILES + UI_FONT_FILES, passed by the caller so there is one
    # spelling of it). Missing here is the 21/11 font failure, said out loud instead of served as a 404.
    for ui in $ui_files; do
      sha="$(_wa_shipped_digest "$install/$ui")"
      if [ -n "$sha" ]; then printf '%s install %s\n' "$sha" "$ui"; else printf 'absent install %s\n' "$ui"; missing=$((missing + 1)); fi
    done
    # THE PROGRAMS. A deploy builds them beside `wa`, and `wa` runs them from beside itself.
    # WA_SHIPPED_PROGRAMS lets a FIXTURE install that holds two of the four say so, instead of writing a manifest
    # that claims parts it never had. A real installer leaves it alone and gets all four, which is what `wa` runs.
    for rel in ${WA_SHIPPED_PROGRAMS}; do
      for exe in "" .exe; do
        sha="$(_wa_shipped_digest "$install/$rel$exe")"
        if [ -n "$sha" ]; then printf '%s install %s\n' "$sha" "$rel$exe"; break; fi
      done
    done
    # THE LUA TREE names its own commit and its own files; its manifest is the part, and the installed-tree check
    # (wa --lua-tree) is what proves the tree against the binary. Recording the file is what makes an install
    # without one visible here.
    # WA_SHIPPED_LUA=0 is for a FIXTURE install that holds no Lua tree (the verifier fixture); a real
    # installer leaves it unset and a manifest-less install is a part it did not ship.
    case "${WA_SHIPPED_LUA:-1}" in
      0) ;;
      *)
    sha="$(_wa_shipped_digest "$install/lua-core/manifest.txt")"
        if [ -n "$sha" ]; then printf '%s install lua-core/manifest.txt\n' "$sha"; else printf 'absent install lua-core/manifest.txt\n'; missing=$((missing + 1)); fi
         ;;
    esac
    # THE SKILLS the node reads, as the tree declares them.
    wa_shipped_walk "$parts/skills" 'skills/' | while IFS= read -r rel; do
      [ -f "$config/$rel" ] || { printf 'absent config %s\n' "$rel"; continue; }
      printf '%s config %s\n' "$(_wa_shipped_digest "$config/$rel")" "$rel"
    done
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  if grep -q '^absent ' "$tmp"; then
    grep '^absent ' "$tmp" | sed 's/^absent /not shipped: /' >&2
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$manifest" || { rm -f "$tmp"; return 1; }
  return 0
}

# <install> <config> -> the entries whose bytes are not what the manifest recorded, `<state> <scope> <rel>: <why>`
# per line; exit 1 when there are any. Reads NO tree and no git: this is what a node without a checkout answers,
# and it is a check of the INSTALL against the commit the install names.
wa_shipped_manifest_verify() { # <install> <config>
  local install="${1:?install}" config="${2:?config}" manifest sha scope rel got bad=0
  manifest="$(wa_shipped_manifest_path "$install")"
  if [ ! -f "$manifest" ]; then
    printf 'no manifest: %s names no parts, so whether this install is one commit cannot be told\n' "$manifest"
    return 1
  fi
  while read -r sha scope rel; do
    case "$sha" in commit|parts_from|note|'') continue ;; esac
    if [ "$sha" = absent ]; then
      printf 'not shipped: %s %s\n' "$scope" "$rel"
      bad=$((bad + 1))
      continue
    fi
    case "$scope" in
      config) got="$(_wa_shipped_digest "$config/$rel")" ;;
      *|install) got="$(_wa_shipped_digest "$install/$rel")" ;;
    esac
    if [ -z "$got" ]; then
      printf 'missing: %s %s\n' "$scope" "$rel"
      bad=$((bad + 1))
    elif [ "$got" != "$sha" ]; then
      printf 'changed: %s %s (%s is not %s)\n' "$scope" "$rel" "${got:0:12}" "${sha:0:12}"
      bad=$((bad + 1))
    fi
  done < "$manifest"
  [ "$bad" -eq 0 ] || return 1
  printf 'ok %s\n' "$(grep -cE '^[0-9a-f]{64} |^absent ' "$manifest")"
  return 0
}

_wa_shipped_digest() { [ -f "${1:-}" ] && sha256sum < "$1" 2>/dev/null | awk '{print $1}' || true; }
