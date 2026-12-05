#!/usr/bin/env bash
# DEPLOY DEPLOYS A PROVEN ARTIFACT (Fable 30/11, the deploy lane's first rule): a commit is deployable when it is on
# origin/main and a release that installs it BY DOWNLOAD exists. Two places can say so:
#   * the factory's own record, <git common dir>/wa-factory/artifacts.tsv: a built|covered row for that sha whose
#     verdict reads "installable by download: yes" (the release lane wrote it until 04/12; a cut does not write it yet, so a new release is found by the network check);
#   * the network, for a node with no factory: scripts/check-release-complete.sh <sha>, exit 0 = every asset answers.
# WA_DEPLOY_PROVEN_CHECK names another command for the second (a test's stub); it gets <repo> <sha> and answers by
# exit status. Unknown is never proven.

# <repo> -> the artifacts record path (it may not exist)
wa_deploy_artifacts_tsv() {
  local common
  common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  printf '%s/wa-factory/artifacts.tsv' "$common"
}
# <repo> <full sha> -> 0 proven, 1 not
wa_deploy_proven() {
  local repo="$1" sha="$2" tsv
  tsv=$(wa_deploy_artifacts_tsv "$repo") || tsv=''
  if [ -n "$tsv" ] && [ -f "$tsv" ] \
    && awk -F'\t' -v s="$sha" '($2=="built"||$2=="covered") && $3==s && index($4,"installable by download: yes") {f=1} END {exit !f}' "$tsv"; then
    return 0
  fi
  if [ -n "${WA_DEPLOY_PROVEN_CHECK:-}" ]; then $WA_DEPLOY_PROVEN_CHECK "$repo" "$sha" >/dev/null 2>&1; return; fi
  [ -f "$repo/scripts/check-release-complete.sh" ] || return 1
  bash "$repo/scripts/check-release-complete.sh" --repo "$repo" "$sha" >/dev/null 2>&1
}
# <repo> -> prints the newest proven commit on origin/main, or returns 1. The factory's record first (newest row that
# is on main); without one, origin/main's newest WA_DEPLOY_PROVEN_SCAN (20) first-parent commits are asked in order.
wa_deploy_newest_proven() {
  local repo="$1" tsv sha
  tsv=$(wa_deploy_artifacts_tsv "$repo") || tsv=''
  if [ -n "$tsv" ] && [ -f "$tsv" ]; then
    while IFS= read -r sha; do
      [ -n "$sha" ] || continue
      git -C "$repo" merge-base --is-ancestor "$sha" origin/main 2>/dev/null && { printf '%s' "$sha"; return 0; }
    done < <(awk -F'\t' '($2=="built"||$2=="covered") && index($4,"installable by download: yes") {print $3}' "$tsv" | tac)
  fi
  while IFS= read -r sha; do
    wa_deploy_proven "$repo" "$sha" && { printf '%s' "$sha"; return 0; }
  done < <(git -C "$repo" rev-list --first-parent -n "${WA_DEPLOY_PROVEN_SCAN:-20}" origin/main 2>/dev/null)
  return 1
}
