#!/usr/bin/env bash
# THE PARTS OF ONE COMMIT, AS INSTALLED (mission an-install-is-one-commit, Fable 02/12; five amends 15:38Z).
#
# WHY. Two installers put a node on a machine - scripts/deploy.sh (from a checkout) and scripts/upgrade.sh (from a
# candidate binary, and the path `wa update` runs) - and they shipped DIFFERENT parts of the same commit:
# deploy.sh shipped scripts/, jobs, components and the sentinel, and upgrade.sh shipped the binary, the UI, the
# skills and itself, and no script at all. installed.txt then named the new commit while half the install was
# still the old one. Measured on avell 02/12: the install held `scripts/deploy.sh` blob 990b7749 from the 29/11
# deploy, installed.txt named 81611d2a (blob 6d4c8a1d), and only verify-install could see it - against a worktree,
# which is the wrong question and unanswerable on a node with no checkout.
#
# WHAT THIS OWNS. One file per install, `<install>/shipped.txt`, in the shape <install>/lua-core/manifest.txt
# already uses (`commit <sha>` then one digest line per file), listing every part the install holds and the digest
# of the bytes READ BACK from the install.
#
#   commit <40-hex>              the commit installed.txt names, i.e. what every part below is from
#   parts_from <dir|kept:commit> where the part files were taken from
#   <sha256> install <rel>       a file under the install directory, and the digest it was shipped with
#   <sha256> config <rel>        a file under the config directory (the skills the node reads)
#   absent install <rel>         a part the commit declares that this install does not hold
#   other install <rel> <sha>    the bytes in the install are ANOTHER commit's (a rename failed after the swap)
#
# THE ONE RULE THE AMENDS ADD (item 1). "One commit" is ASSERTED by the installers and was never CHECKED: the
# manifest's commit came from the binary and the parts from whichever tree held deploy-shipped.json, so a checkout
# at another commit - or with a dirty declared part - shipped another commit's scripts under this commit's name.
# `wa_shipped_parts_commit` / `wa_shipped_parts_dirty` answer that before anything is touched, and upgrade.sh
# refuses `parts_other_commit` when they disagree.
#
# NO TREE, NO GIT AT VERIFY TIME. `wa_shipped_manifest_verify` reads the manifest and the install only, so a node
# with no checkout answers the same question. "Behind main" is a SEPARATE row in verify-install, and a note.
#
# Sourced by scripts/deploy.sh, scripts/upgrade.sh and scripts/verify-install.sh; it ships beside them as a declared
# part (scripts/deploy-shipped.json files[] - the scripts/lib/* glob alone is the predicate's, and installs nothing).

# The parts that live in the config directory (the runtime home), not under the install. NEVER removed by a
# removal pass: a home is the operator's, and a skill is not a file this deploy may delete (amend 3).
WA_SHIPPED_CONFIG_PREFIXES="skills/"
# Every program an install runs. `wa` runs the other three from beside itself, so an install holding one of them
# is an install that answers some calls and refuses others (the 27/11 supervisor and 29/11 wa-term failures).
WA_SHIPPED_PROGRAMS="wa wa-sentinel wa-term wa-operations-supervisor"
# The stamp a release bundle carries instead of a .git: `<parts>/parts-commit.txt`. It is the bundle's root of
# trust, and it must be the commit its bytes were built from (scripts/publish-* writes it; a bundle without one
# cannot say which commit it is and is refused).
WA_SHIPPED_STAMP="parts-commit.txt"

wa_shipped_manifest_path() { printf '%s/shipped.txt' "${1:?install}"; }

# <install> -> the commit the manifest names, or nothing.
wa_shipped_commit() {
  sed -n 's/^commit //p' "$(wa_shipped_manifest_path "${1:?install}")" 2>/dev/null | head -1 | tr -d '[:space:]'
}

# <install> -> the commit the PROGRAMS were built from, when it is not the commit of the parts, or nothing (GATE 1,
# Fable 03/12). A staged-tree node can take a release binary built from an earlier commit with the same compiled
# inputs (scripts/lib/node-binaries.sh wa_node_cover_key) while its scripts and Lua are this tree's: the manifest then
# tells both truths, the way `wa --version` does ("node-896df3244557 · tree e449e58a") - `commit` is the parts', and
# `programs_commit` is the programs'. Absent when the two are one commit.
wa_shipped_programs_commit() {
  sed -n 's/^programs_commit //p' "$(wa_shipped_manifest_path "${1:?install}")" 2>/dev/null | head -1 | tr -d '[:space:]'
}

# <install> -> how the parts got there: a directory, `kept:<commit>`, or nothing when there is no manifest.
wa_shipped_parts_from() {
  sed -n 's/^parts_from //p' "$(wa_shipped_manifest_path "${1:?install}")" 2>/dev/null | head -1
}

# <install> [scope] -> the part rel paths the manifest lists (default: install scope only, which is what a removal
# pass may touch; `config` lists the home's parts).
wa_shipped_manifest_rels() {
  local install="${1:?install}" scope="${2:-install}" manifest
  manifest="$(wa_shipped_manifest_path "$install")"
  [ -f "$manifest" ] || return 0
  awk -v want="$scope" '$2 == want { print $3 }' "$manifest" 2>/dev/null
}

# <install> <scope> <rel> -> 0 when the manifest lists this part with a digest, 1 when it names it absent or
# another commit's, 2 when it does not name it at all. The grep is ANCHORED to the end of the line: `-F " $scope
# $rel"` also matched `scripts/lib/x.bak` for `scripts/lib/x` (amend 5).
wa_shipped_part_state() {
  local install="${1:?install}" scope="${2:?scope}" rel="${3:?rel}" manifest line
  manifest="$(wa_shipped_manifest_path "$install")"
  [ -f "$manifest" ] || return 2
  line="$(grep -E "^[0-9a-f]{64} $scope $(printf '%s' "$rel" | sed 's/[.[\*^$\\]/\\&/g')$" "$manifest" 2>/dev/null | head -1)"
  if [ -n "$line" ]; then printf '%s\n' "$line"; return 0; fi
  grep -E "^(absent|other) $scope $(printf '%s' "$rel" | sed 's/[.[\*^$\\]/\\&/g')$" "$manifest" 2>/dev/null | head -1 >/dev/null && return 1
  return 2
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

# <parts-tree> <node-bin> -> the declared part files, `<rel>\t<scope>` per line, from scripts/deploy-shipped.json
# (scripts/lib/shipped-set.mjs expands it), so this list and the deploy verdict's predicate (lua/core/deploy_verdict.lua) cannot
# disagree. Exit 3 when the tree carries no declaration: that is what a release directory without parts looks like.
wa_shipped_declared() { # <parts-tree> <node-bin>
  local parts="${1:?parts tree}" nodebin="${2:-node}"
  [ -f "$parts/scripts/deploy-shipped.json" ] || return 3
  "$nodebin" "$(dirname "${BASH_SOURCE[0]}")/shipped-set.mjs" --parts "$parts"
}

# <parts-tree> <dest> <node-bin> -> the declared parts under scripts/ copied into <dest>/scripts: a version folder's
# scripts member. The SAME list upgrade.sh installs and a release bundle carries, never the whole scripts/ tree - that
# held every test and bench, so a version folder was not what an install is and scripts/check-deploy-shipped.mjs
# could not be green while deploy.sh copied it (`cp -a "$ROOT/scripts/."`, 25/11 to 03/12). Used by deploy.sh and
# scripts/version-sequence.sh, so the two spellings of the sequence cannot copy two different sets.
wa_shipped_copy_scripts() { # <parts-tree> <dest> <node-bin>
  local parts="${1:?parts tree}" dest="${2:?destination}" nodebin="${3:-node}" list rel scope copied=0
  list="$(wa_shipped_declared "$parts" "$nodebin")" \
    || { printf 'the declared parts of %s could not be listed (scripts/deploy-shipped.json)\n' "$parts" >&2; return 1; }
  while IFS=$'\t' read -r rel scope; do
    case "$rel" in scripts/*) ;; *) continue ;; esac
    mkdir -p "$dest/$(dirname "$rel")" && cp -a "$parts/$rel" "$dest/$rel" \
      || { printf 'cannot copy %s into %s\n' "$rel" "$dest" >&2; return 1; }
    copied=$((copied + 1))
  done <<<"$list"
  [ "$copied" -gt 0 ] || { printf '%s declares no scripts\n' "$parts" >&2; return 1; }
}

# <parts-tree> <node-bin> -> the declared paths that tree does not carry, one per line; exit 2 when any.
wa_shipped_missing_parts() { # <parts-tree> <node-bin>
  local parts="${1:?parts tree}" nodebin="${2:-node}"
  [ -f "$parts/scripts/deploy-shipped.json" ] || { printf 'scripts/deploy-shipped.json\n'; return 2; }
  "$nodebin" "$(dirname "${BASH_SOURCE[0]}")/shipped-set.mjs" --missing "$parts"
}

# <parts-tree> <node-bin> -> the declared parts this tree cannot supply (missing or unreadable), one per line.
# The PREFLIGHT an installer runs before it touches anything, so "a part that could not be shipped" refuses the
# whole install while the old one is still whole.
wa_shipped_unusable_parts() { # <parts tree> <node bin>
  local parts="${1:?parts tree}" nodebin="${2:-node}" rel scope
  wa_shipped_missing_parts "$parts" "$nodebin" 2>&1 | sed 's/^/missing: /'
  wa_shipped_declared "$parts" "$nodebin" 2>/dev/null | while IFS=$'\t' read -r rel scope; do
    [ -n "$rel" ] || continue
    [ -r "$parts/$rel" ] || printf 'unreadable: %s\n' "$rel"
  done
  return 0
}

# <parts-tree> -> the commit the parts tree IS (amend 1): the stamp a release bundle carries, or a checkout's HEAD.
# Exit 1 when it can say neither: a directory of files that cannot name its commit cannot be shipping that commit.
wa_shipped_parts_commit() {
  local parts="${1:?parts tree}" stamp git_head
  # IN A GIT WORK TREE, GIT ANSWERS (amend SMALL, 15:46Z): a stale parts-commit.txt beside a checkout used to win and
  # thereby skip the dirty check too. A stamp that disagrees with HEAD is refused, not believed.
  if git -C "$parts" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git_head="$(git -C "$parts" rev-parse HEAD 2>/dev/null)"
    [ -n "$git_head" ] || return 1
    if [ -f "$parts/$WA_SHIPPED_STAMP" ]; then
      stamp="$(head -1 "$parts/$WA_SHIPPED_STAMP" 2>/dev/null | tr -d '[:space:]')"
      if [ -n "$stamp" ] && [ "$stamp" != "$git_head" ]; then
        printf '%s\n%s\n' "$git_head" "$stamp"
        return 2
      fi
    fi
    printf '%s\n' "$git_head"
    return 0
  fi
  if [ -f "$parts/$WA_SHIPPED_STAMP" ]; then
    stamp="$(head -1 "$parts/$WA_SHIPPED_STAMP" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$stamp" ] && { printf '%s\n' "$stamp"; return 0; }
  fi
  return 1
}

# <parts-tree> <node-bin> -> the DECLARED parts that are modified in this checkout, one per line. A release bundle
# carries no .git and cannot be dirty: its stamp plus the verified download are its root of trust, so it answers
# nothing here (and wa_shipped_walk of a bundle's own digests is what verify-install does later).
wa_shipped_parts_dirty() {
  local parts="${1:?parts tree}" nodebin="${2:-node}" rel scope path
  # WHICH SOURCE OF TRUTH: git when the parts are a checkout (a stamp cannot see an edit); the stamp only for a
  # bundle, which carries no .git and was verified on download.
  git -C "$parts" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  wa_shipped_declared "$parts" "$nodebin" 2>/dev/null | while IFS=$'\t' read -r rel scope; do
    [ -n "$rel" ] || continue
    case "$scope" in config) path="$rel" ;; *) path="$rel" ;; esac
    [ -z "$(git -C "$parts" status --porcelain -- "$path" 2>/dev/null)" ] || printf '%s\n' "$rel"
  done
}

# <parts-tree> <install> <config> <node-bin> <ui-files> <stage-file>
# STAGES every part beside its destination BEFORE the swap (amend 2): copy to `<dst>.ship.<pid>`, compare with the
# source, and refuse here if any cannot be staged. Writes one line per part to <stage-file>:
#   <scope>\t<rel>\t<staged path>\t<destination>
# so the post-swap step is RENAMES ONLY.
wa_shipped_stage_parts() { # <parts tree> <install> <config> <node bin> <ui files> <stage file>
  local parts="${1:?parts tree}" install="${2:?install}" config="${3:?config}" nodebin="${4:-node}"
  local ui_files="${5:-}" stage_file="${6:?stage file}" rel scope src dst staged staged_count=0
  : > "$stage_file" || { printf 'cannot write the stage list %s\n' "$stage_file" >&2; return 1; }
  while IFS=$'\t' read -r rel scope; do
    [ -n "$rel" ] || continue
    if [ "$scope" = config ]; then dst="$config/$rel"; else dst="$install/$rel"; fi
    src="$parts/$rel"
    mkdir -p "$(dirname "$dst")" || { printf 'cannot create %s\n' "$(dirname "$dst")" >&2; return 1; }
    staged="$dst.ship.$$"
    # A CONFIG-SCOPE FILE THE OPERATOR CHANGED IS KEPT BESIDE ITSELF (amend 4) and said, BEFORE it is overwritten:
    # the decision has to be here, because the copy is what destroys the evidence. "Not what we shipped" is the
    # previous manifest's digest for this part; with no previous entry the file was not this install's at all.
    if [ "$scope" = config ] && [ -f "$dst" ]; then
      _was="$(wa_shipped_part_state "$install" config "$rel" 2>/dev/null | awk '{print $1}')"
      _now="$(sha256sum < "$dst" 2>/dev/null | awk '{print $1}')"
      _src="$(_wa_shipped_digest "$src")"
      # IDENTICAL TO THE ONE BEING SHIPPED is neither kept nor staged (amend B, 15:46Z): on a FIRST upgrade there is
      # no previous manifest, and keeping every skill file in the home would litter it with copies of bytes that are
      # already right. Nothing to do, nothing to say.
      if [ -n "$_src" ] && [ "$_now" = "$_src" ]; then
        continue
      fi
      if [ -z "$_was" ] || [ "$_was" != "$_now" ]; then
        # THE OPERATOR'S COPY GOES OUTSIDE skills/ (amend B): a skill is a directory with a SKILL.md
        # (lua/core/skills.lua:8,132), and a `*.kept-*` file left inside one is copied forward by every later
        # `cp -R` of that skill and shipped by anything that packages the directory.
        _kept="$config/kept/$(date -u +%Y%m%dT%H%M%SZ)/$rel"
        mkdir -p "$(dirname "$_kept")" || { rm -f "$staged"; printf 'cannot keep the operator copy of %s\n' "$rel" >&2; return 1; }
        cp -p "$dst" "$_kept" 2>/dev/null || { rm -f "$staged"; printf 'cannot keep the operator copy of %s\n' "$rel" >&2; return 1; }
        printf 'kept the file this install found at %s (its bytes were not the ones the last install shipped): %s\n' "$rel" "$_kept" >&2
      fi
    fi
    cp -f "$src" "$staged" 2>/dev/null || { rm -f "$staged"; printf 'cannot stage %s\n' "$rel" >&2; return 1; }
    cmp -s "$src" "$staged" || { rm -f "$staged"; printf 'staged %s does not equal its source\n' "$rel" >&2; return 1; }
    printf '%s\t%s\t%s\t%s\n' "$scope" "$rel" "$staged" "$dst" >> "$stage_file"
    staged_count=$((staged_count + 1))
  done < <(wa_shipped_declared "$parts" "$nodebin")
  for rel in $ui_files; do
    src="$parts/$rel"; dst="$install/$rel"
    [ -f "$src" ] || { printf 'cannot ship %s (not in %s)\n' "$rel" "$parts" >&2; return 1; }
    mkdir -p "$(dirname "$dst")" || return 1
    staged="$dst.ship.$$"
    cp -f "$src" "$staged" 2>/dev/null || { rm -f "$staged"; printf 'cannot stage %s\n' "$rel" >&2; return 1; }
    cmp -s "$src" "$staged" || { rm -f "$staged"; printf 'staged %s does not equal its source\n' "$rel" >&2; return 1; }
    printf 'install\t%s\t%s\t%s\n' "$rel" "$staged" "$dst" >> "$stage_file"
    staged_count=$((staged_count + 1))
  done
  printf '%s\n' "$staged_count"
  return 0
}

# <install> <config> <stage-file> -> RENAMES the staged parts into place (amend 2: after the swap, only renames).
# A config-scope file whose bytes are not the ones the PREVIOUS manifest recorded was the operator's: it is kept
# beside itself as `<name>.kept-<utc>` and the replacement is SAID (amend 4). Exit 1 with the first failure: the
# caller then writes the manifest with the truth instead of pretending.
wa_shipped_promote_parts() { # <install> <config> <stage file>
  local install="${1:?install}" config="${2:?config}" stage_file="${3:?stage file}"
  local scope rel staged dst
  [ -f "$stage_file" ] || return 0
  while IFS=$'\t' read -r scope rel staged dst; do
    [ -n "$dst" ] || continue
    mv -f "$staged" "$dst" 2>/dev/null || { rm -f "$staged"; printf 'cannot rename %s into place\n' "$rel" >&2; return 1; }
  done < "$stage_file"
  rm -f "$stage_file"
  return 0
}

# <install> <parts-tree> <node-bin> -> REMOVALS (amend 3): a part the previous manifest lists (install scope only)
# and this commit no longer declares is removed, and said. Never a config-scope path: a home is the operator's.
wa_shipped_retire_parts() { # <install> <previous-rels-file>
  # A REMOVAL IS (what the previous install held) MINUS (what THIS commit's install holds), by construction.
  # The keep set is the NEW MANIFEST - the one owner of "what this commit's install contains" - and never the
  # declared list alone: a program, a UI file and lua-core/manifest.txt are parts of the install that the
  # declaration does not name, so a keep-list built from it deleted wa, wa-sentinel, wa-term, the supervisor, the
  # UI and the Lua tree on the SECOND upgrade of any install (found by Fable reading this function, 15:46Z; the
  # row now upgrades twice in a row and checks every one of them).
  local install="${1:?install}" prev="${2:?previous rels file}" rel keep=0 path
  local -a keep_rels=()
  while IFS= read -r rel; do [ -n "$rel" ] && keep_rels+=("$rel"); done     < <(wa_shipped_manifest_rels "$install" install)
  [ -f "$prev" ] || return 0
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    keep=0
    for path in "${keep_rels[@]+${keep_rels[@]}}"; do [ "$path" = "$rel" ] && { keep=1; break; }; done
    [ "$keep" = 1 ] && continue
    [ -f "$install/$rel" ] || continue
    rm -f "$install/$rel" && printf 'removed %s (this commit no longer ships it)\n' "$rel" >&2
  done < "$prev"
  return 0
}

# <parts-tree> <install> <config> <commit> <node-bin> [ui-files] [<parts_from override>] [<programs commit>]
# <commit> is the commit OF THE PARTS (what installed.txt commit= names); <programs commit>, when given and different,
# is written as `programs_commit` - the second truth of a staged-tree node running a release binary.
# Writes <install>/shipped.txt from what the INSTALL holds now. Digests are read back from the install, never from
# the source: a manifest recording the source's bytes would certify the drift it exists to catch. A declared part
# that is not there refuses (rc 1) UNLESS WA_SHIPPED_TRUTH=1, when it is recorded as `other` with the digest that
# is actually installed - the truth after a rename failed (amend 2), which verify-install then names.
wa_shipped_manifest_write() {
  local parts="${1:?parts tree}" install="${2:?install}" config="${3:?config}" commit="${4:?commit}"
  local nodebin="${5:-node}" ui_files="${6:-}" from="${7:-$parts}" programs="${8:-}"
  local tmp manifest rel scope sha missing=0 ui truth="${WA_SHIPPED_TRUTH:-0}"
  manifest="$(wa_shipped_manifest_path "$install")"
  tmp="$manifest.new.$$"
  {
    printf 'commit %s\n' "$commit"
    [ -n "$programs" ] && [ "$programs" != "$commit" ] && printf 'programs_commit %s\n' "$programs"
    printf 'parts_from %s\n' "$from"
    while IFS=$'\t' read -r rel scope; do
      [ -n "$rel" ] || continue
      case "$scope" in config) sha="$(_wa_shipped_digest "$config/$rel")" ;; *) sha="$(_wa_shipped_digest "$install/$rel")" ;; esac
      if [ -n "$sha" ]; then printf '%s %s %s\n' "$sha" "$scope" "$rel"; else printf 'absent %s %s\n' "$scope" "$rel"; missing=$((missing + 1)); fi
    done < <(wa_shipped_declared "$parts" "$nodebin")
    for ui in $ui_files; do
      sha="$(_wa_shipped_digest "$install/$ui")"
      if [ -n "$sha" ]; then printf '%s install %s\n' "$sha" "$ui"; else printf 'absent install %s\n' "$ui"; missing=$((missing + 1)); fi
    done
    # WA_SHIPPED_PROGRAMS lets a FIXTURE install that holds two of the four say so, instead of writing a manifest
    # that claims parts it never had. A real installer leaves it alone and gets all four, which is what `wa` runs.
    for rel in ${WA_SHIPPED_PROGRAMS}; do
      for exe in "" .exe; do
        sha="$(_wa_shipped_digest "$install/$rel$exe")"
        if [ -n "$sha" ]; then printf '%s install %s\n' "$sha" "$rel$exe"; break; fi
      done
    done
    # WA_SHIPPED_LUA=0 is for a FIXTURE install that holds no Lua tree; a real installer leaves it unset.
    case "${WA_SHIPPED_LUA:-1}" in
      0) ;;
      *) sha="$(_wa_shipped_digest "$install/lua-core/manifest.txt")"
         if [ -n "$sha" ]; then printf '%s install lua-core/manifest.txt\n' "$sha"; else printf 'absent install lua-core/manifest.txt\n'; missing=$((missing + 1)); fi ;;
    esac
    # (the skills are DECLARED parts now - scripts/lib/shipped-set.mjs walks skills/ - so they arrive through the
    # declared loop above, config scope, and there is one spelling of them and not two.)
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  if [ "$truth" != "1" ] && grep -q '^absent ' "$tmp"; then
    grep '^absent ' "$tmp" | sed 's/^absent /not shipped: /' >&2
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$manifest" || { rm -f "$tmp"; return 1; }
  return 0
}

# <install> <config> -> the entries whose bytes are not what the manifest recorded; exit 1 when there are any.
# Reads NO tree and no git: this is what a node without a checkout answers.
wa_shipped_manifest_verify() { # <install> <config>
  local install="${1:?install}" config="${2:?config}" manifest sha scope rel extra got bad=0
  manifest="$(wa_shipped_manifest_path "$install")"
  if [ ! -f "$manifest" ]; then
    printf 'no manifest: %s names no parts, so whether this install is one commit cannot be told\n' "$manifest"
    return 1
  fi
  while read -r sha scope rel extra; do
    case "$sha" in commit|programs_commit|parts_from|note|'') continue ;; esac
    case "$scope" in install|config) ;; *) continue ;; esac
    [ -n "$rel" ] || continue
    case "$sha" in
      absent)
        printf 'not shipped: %s %s\n' "$scope" "$rel"
        bad=$((bad + 1))
        continue ;;
      other)
        printf "another commit's: %s %s (%s)\n" "$scope" "$rel" "${extra:0:12}"
        bad=$((bad + 1))
        continue ;;
    esac
    case "$scope" in
      config) got="$(_wa_shipped_digest "$config/$rel")" ;;
      *) got="$(_wa_shipped_digest "$install/$rel")" ;;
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
  printf 'ok %s\n' "$(grep -cE '^([0-9a-f]{64}|absent|other) ' "$manifest")"
  return 0
}

# <install> <config> <scope> <rel> -> THE ONE PART AN INSTALLER JUST REPLACED, re-read into the manifest (GATE 1, 03/12).
# scripts/deploy.sh installs the supervisor (wa-sentinel) AFTER upgrade.sh wrote this manifest - on purpose: a sentinel
# rebuilt ahead of a node that rolled back would supervise the wrong node - so the manifest named the PREVIOUS
# sentinel's digest and verify-install read the new bytes as "changed" (avell rehearsal 2, run C). The installer that
# placed the bytes says so here, through the same reader the writer uses: the line for <scope> <rel> is replaced by the
# digest of what the install holds now (appended when the manifest did not list it - a first sentinel). Exit 1 when
# there is no manifest or the part is not on disk; nothing else in the manifest is touched.
wa_shipped_part_reread() { # <install> <config> <scope> <rel>
  local install="${1:?install}" config="${2:?config}" scope="${3:?scope}" rel="${4:?rel}" manifest sha tmp
  manifest="$(wa_shipped_manifest_path "$install")"
  [ -f "$manifest" ] || return 1
  case "$scope" in config) sha="$(_wa_shipped_digest "$config/$rel")" ;; *) sha="$(_wa_shipped_digest "$install/$rel")" ;; esac
  [ -n "$sha" ] || return 1
  tmp="$manifest.reread.$$"
  { awk -v s="$scope" -v r="$rel" '!(NF >= 3 && $2 == s && $3 == r && ((length($1) == 64 && $1 !~ /[^0-9a-f]/) || $1 == "absent" || $1 == "other"))' "$manifest" \
      && printf '%s %s %s\n' "$sha" "$scope" "$rel"; } > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$manifest" || { rm -f "$tmp"; return 1; }
}

_wa_shipped_digest() { [ -f "${1:-}" ] && sha256sum < "$1" 2>/dev/null | awk '{print $1}' || true; }
