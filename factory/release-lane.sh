#!/usr/bin/env bash
# THE RELEASE LANE'S SERVICE BODY (Fable 30/11: "do not leave the artifact build to a human"). Run by orch-release
# (factory/units.sh, shape=path): activated when health appends a request row to <canonical .git>/wa-factory/
# artifacts.tsv, and by a 10-min timer as a safety net. It builds, signs and publishes the newest health-green
# commit with scripts/factory-artifact.sh build - in the background lane, under the stall watchdog, newest request
# wins, one build at a time.
#
# THE LANE NEVER RUNS UNPROVEN CODE WITH THE SIGNING ENVIRONMENT (Fable 30/11). main's tip may hold a commit that
# landed minutes ago on reached rows only; health has not judged it. So this lane does not run the clone's tip: the
# unit runs THIS file from <git dir>/wa-factory/release-tree, a worktree pinned at the newest health-green sha (the
# newest "requested" row of artifacts.tsv - health requests only what it measured green). Each run moves that tree to
# the newest green sha and re-execs ITS copy of this file, which execs ITS scripts/factory-artifact.sh. No green sha
# recorded -> refused by name. The first pin is "release-lane.sh --pin" (no environment needed, nothing built).
#
# Its environment is ONE file, ~/.wasm-agent/lane/release.env (0600, written by factory/release-env.sh), read by the
# unit's EnvironmentFile and by nothing else (scripts/live-home-guard.sh fails a suite row that opens anything under
# ~/.wasm-agent/lane/). This script never prints its values.
set -uo pipefail
repo=${WA_RELEASE_REPO:-$HOME/wasm-agent/checkout}
mode=${1:-run}
case "$mode" in run|--pin) ;; *) echo "usage: release-lane.sh [--pin]" >&2; exit 2 ;; esac
if [ "$mode" = run ]; then
  if [ -z "${WA_VAULT_ADMIN_URL:-}" ] || { [ -z "${WA_VAULT_ADMIN_TOKEN_FILE:-}" ] && [ -z "${WA_VAULT_ADMIN_TOKEN:-}" ]; }; then
    echo "release lane: refused(no_release_env): WA_VAULT_ADMIN_URL and a token source are not in this environment; the unit reads them from ~/.wasm-agent/lane/release.env (factory/release-env.sh --apply)" >&2
    exit 2
  fi
fi
common=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
  || { echo "release lane: refused(no_repo): $repo" >&2; exit 2; }
items="$common/wa-factory"; tree="$items/release-tree"
green=$(awk -F'\t' '$2 == "requested" { s = $3 } END { print s }' "$items/artifacts.tsv" 2>/dev/null)
[ -n "$green" ] || { echo "release lane: refused(no_green_sha): no health-green sha is recorded in $items/artifacts.tsv; nothing runs with the signing environment until health proves one" >&2; exit 2; }
# One run moves the tree at a time (the build itself has its own lock in factory-artifact.sh).
if [ -z "${WA_RELEASE_PINNED:-}" ]; then
  mkdir -p "$items"; exec 8>"$items/release-lane.lock"
  flock -n 8 || { echo "release lane: another run holds $items/release-lane.lock; it takes the newest request"; exit 0; }
fi
pin() {
  if git -C "$tree" rev-parse --git-dir >/dev/null 2>&1; then
    git -C "$tree" checkout -q --detach --force "$green" && git -C "$tree" clean -qfdx
  else
    rm -rf "$tree"; git -C "$repo" worktree prune 2>/dev/null
    git -C "$repo" worktree add -q --detach "$tree" "$green"
  fi || { echo "release lane: refused(cannot_pin): $tree at ${green:0:12}" >&2; exit 1; }
}
at=$(git -C "$tree" rev-parse HEAD 2>/dev/null || true)
[ "$at" = "$green" ] || pin
if [ "$mode" = --pin ]; then echo "release lane: $tree pinned at health-green ${green:0:12}"; exit 0; fi
here=$(cd "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
if [ "$here" != "$(cd "$tree" && pwd -P)" ] || [ "$at" != "$green" ]; then
  # This copy is not the green one (or the tree just moved): hand over to the green copy, once.
  [ "${WA_RELEASE_PINNED:-}" != "$green" ] || { echo "release lane: refused(pin_loop): the green copy did not take over" >&2; exit 1; }
  WA_RELEASE_PINNED=$green exec bash "$tree/factory/release-lane.sh"
fi
echo "release lane: running the health-green code ${green:0:12} from $tree"
exec bash "$tree/scripts/factory-artifact.sh" --repo "$repo" build
