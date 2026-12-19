#!/bin/bash
# MAY THE MACHINE UNDO ITS OWN RED? (factory step 4a, 11/12)
#
# The health loop grades main's tip beside the train. Until now a red that reproduced alone ended in
# `_orch/REVERT-PROPOSAL-<sha>.txt`: a proposal a person reads, attributes and reverts an hour later, while every
# landed change behind it waits. A landing that makes main red is the one case where waiting is pure loss, so the
# loop may now undo it - under three conditions, and only under them:
#
#   1. the row is still red ALONE (the loop already reruns every failed row by itself; a flaky row is not a red);
#   2. EXACTLY ONE landing stands between the last green tip and this one. Two candidates is not a harder
#      question, it is a different one: attribution there is a judgement (`docs/FACTORY.md`, the reserved
#      merger), and reverting the wrong landing costs more than a red that waits;
#   3. `WA_HEALTH_REVERT=land` says so. The default is `propose`, so landing this file changes nothing on the
#      node until the swap turns it on, and an unknown word never arms a revert.
#
# What it does when armed: commits the revert of the one culprit on a branch `factory/revert-<sha12>` and asks the
# landing queue for it (`--class revert`). The queue accepts that branch from the machine's health identity
# (scripts/landing-queue.mjs, allowHealth) and re-runs the culprit's own row on the tip the revert would land on
# (`--rejudge`, `--rejudge-row`): green there and the revert withdraws itself, because the fix already landed.
# The proposal file is still written, because it is the record a reader looks for.
#
# Sourced by factory/health-loop.sh and by factory/test-health-loop.sh. Nothing here prints a verdict; it decides
# one question and says why.

wa_health_revert_mode() { # -> land | propose
  case "${WA_HEALTH_REVERT:-propose}" in
    land) printf 'land\n' ;;
    propose) printf 'propose\n' ;;
    # AN UNKNOWN WORD IS NOT AN ARGUMENT FOR LANDING: a typo must never arm a revert.
    *) printf 'propose\n' ;;
  esac
}

wa_health_revert_candidates() { # <repo> <green> <red> -> one `<sha> <subject>` per landing, newest last
  local repo=${1:-} green=${2:-} red=${3:-}
  [ -n "$repo" ] && [ -n "$green" ] && [ -n "$red" ] || return 2
  git -C "$repo" merge-base --is-ancestor "$green" "$red" 2>/dev/null || return 3
  git -C "$repo" log --first-parent --no-merges --format='%H %s' "$green..$red" 2>/dev/null
}

# THE CANDIDATE, OR NOTHING AND A REASON. 0 + the sha when exactly one landing stands between the two tips; 1 and a
# line on stderr otherwise, so the loop's HANDOVER can say which of the three answers it got.
wa_health_revert_candidate() { # <repo> <green> <red>
  local repo=${1:-} green=${2:-} red=${3:-} list count
  if ! list=$(wa_health_revert_candidates "$repo" "$green" "$red"); then
    case $? in
      2) printf 'unknown: no last-green tip or no red tip to compare\n' >&2 ;;
      *) printf 'unknown: %s is not an ancestor of %s in %s\n' "${green:-?}" "${red:-?}" "$repo" >&2 ;;
    esac
    return 2
  fi
  count=$(printf '%s\n' "$list" | grep -c .)
  case "$count" in
    0) printf 'none: no landing between %s and %s\n' "$green" "$red" >&2; return 1 ;;
    1) printf '%s\n' "$list" | cut -d' ' -f1 ;;
    *) printf 'many: %s landings between %s and %s, and attributing one is a judgement\n' "$count" "$green" "$red" >&2; return 1 ;;
  esac
}

# LAND THE REVERT OF ONE CULPRIT. Prints the queue's own answer, so the HANDOVER line quotes the queue rather than
# this script's hope. Returns the queue's exit status: 0 means it was accepted (a proof still has to pass) and a
# named refusal otherwise.
#
# The revert is committed in a throwaway worktree detached at the culprit's parent, so the branch carries the
# revert ALONE and not whatever the canonical tree holds. WA_NODE is a seam for the row that judges this: it names
# the node binary the queue is asked with, and a stub there records the exact command.
# THE BRANCH IS THE RED TIP PLUS THE REVERT, never the culprit's parent: a revert of a landing that ADDED files is
# a no-op on its parent ("nothing to commit", measured on the row's own fixture), and what the queue merges must be
# the change minus the culprit. <base> is the tip the loop graded (its red tip); it defaults to the culprit itself.
wa_health_revert_land() { # <repo> <culprit sha> <row> [rejudge command] [base tip]
  local repo=${1:-} sha=${2:-} row=${3:-} rejudge=${4:-} base=${5:-}
  local short name wt head out rc
  [ -n "$repo" ] && [ -n "$sha" ] && [ -n "$row" ] || { printf 'refused: repo, culprit and row are all required\n'; return 2; }
  [ -n "$base" ] || base=$sha
  short=$(printf '%s' "$sha" | cut -c1-12)
  name="factory/revert-$short"
  [ -n "$rejudge" ] || rejudge="bash $repo/factory/lib/rejudge-row.sh $row"
  wt=$(mktemp -d "${TMPDIR:-/tmp}/wa-health-revert-XXXXXX") || { printf 'refused: no scratch directory\n'; return 2; }
  if ! git -C "$repo" worktree add --quiet --detach "$wt" "$base" >/dev/null 2>&1; then
    rm -rf "$wt"; printf 'refused: %s is not a commit in %s\n' "$base" "$repo"; return 3
  fi
  if ! git -C "$wt" -c user.name='health loop' -c user.email='health@wasm-agent.invalid' revert --no-edit "$sha" >/dev/null 2>&1; then
    git -C "$repo" worktree remove --force "$wt" >/dev/null 2>&1
    printf 'refused: %s does not revert cleanly onto its parent (a conflict is a judgement)\n' "$short"; return 4
  fi
  head=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
  git -C "$repo" worktree remove --force "$wt" >/dev/null 2>&1
  [ -n "$head" ] || { printf 'refused: the revert commit has no sha\n'; return 5; }
  git -C "$repo" branch -f "$name" "$head" >/dev/null 2>&1 || { printf 'refused: cannot write branch %s\n' "$name"; return 5; }
  out=$("${WA_NODE:-node}" "$repo/scripts/landing-queue.mjs" land --branch "$name" --class revert \
        --rejudge "$rejudge" --rejudge-row "$row" 2>&1); rc=$?
  printf '%s\n' "$out"
  return "$rc"
}
