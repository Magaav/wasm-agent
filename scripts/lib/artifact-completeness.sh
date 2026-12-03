#!/usr/bin/env bash
# IS THIS COMMIT'S ARTIFACT INSTALLABLE BY DOWNLOAD? One question, one owner (mission embedded-key-is-one-set,
# 2026-12-03).
#
# scripts/factory-artifact.sh used to read that fact out of the PUBLISHER'S LOG text, so the artifacts row and
# scripts/check-release-complete.sh could disagree about the same commit - measured: artifacts.tsv said
# "installable by download: yes" for node-7507789279a6 while the check said "NOT installable by download:
# node-7507789279a6.manifest missing". The CHECK answers; the log is evidence of what the publisher CLAIMED.
#
# A library, so a row can drive it as a process with a stubbed check and no release lane
# (scripts/test-artifact-row-truth.sh). WA_ARTIFACT_COMPLETENESS names the check itself.
completeness_of() { # <tree> <commit> -> "yes" | "no (<the check's own why>)"
  local tree="${1:-}" commit="${2:-}" repo="${3:-}" script out rc why
  script="${WA_ARTIFACT_COMPLETENESS:-$tree/scripts/check-release-complete.sh}"
  # THE BUILT TREE FIRST, THEN THE SCRIPT'S OWN REPOSITORY (2026-12-03): the tree this runs against is a
  # worktree the lane made, and a row's stub lives in the repository the lane runs from. A check in
  # neither place is still a NAMED no - never a guess from the log.
  if [ ! -f "$script" ]; then
    script="${repo:+$repo/scripts/check-release-complete.sh}"
    [ -n "$script" ] || script="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd)/scripts/check-release-complete.sh"
  fi
  if [ ! -f "$script" ]; then printf 'no (no completeness check in %s)' "$tree"; return 0; fi
  out="$(bash "$script" "$commit" 2>&1)"; rc=$?
  if [ "$rc" = 0 ]; then printf 'yes'; return 0; fi
  why="$(printf '%s\n' "$out" | grep 'NOT installable' | tail -1)"
  [ -n "$why" ] || why="$(printf '%s\n' "$out" | tail -1)"
  printf 'no (%s)' "${why##*by download: }"
}

# The ROW's detail, from the same answer - so the tsv cannot say something the check did not.
installable_text() { # <tree> <commit> [repo]
  local c
  c="$(completeness_of "${1:-}" "${2:-}" "${3:-}")"
  case "$c" in yes) printf 'installable by download: yes' ;; *) printf 'installable by download: %s' "$c" ;; esac
}
