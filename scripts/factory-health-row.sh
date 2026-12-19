#!/usr/bin/env bash
# IS THIS HEALTH ROW GREEN AT THIS COMMIT? The queue's re-judge of a health revert at its turn (Fable 01/12):
#   bash scripts/factory-health-row.sh --repo <checkout> <section> <row> <commit>    -> exit 0 green, 1 red, 2 unjudged
# Same runner as health's confirm and bisect (scripts/lib/health-row.sh), in health's own stable tree. It runs while
# the health run that queued the revert waits in the queue, so the tree is not in use by anyone else.
set -uo pipefail
repo=${WA_HEALTH_REPO:-$HOME/wasm-agent/checkout}
[ "${1:-}" = --repo ] && { repo=$2; shift 2; }
[ $# = 3 ] || { echo "factory-health-row: usage: --repo <checkout> <section> <row> <commit>" >&2; exit 2; }
here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$here/scripts/lib/health-row.sh"
items="$(cd "$repo" && git rev-parse --path-format=absolute --git-common-dir)/wa-factory" || exit 2
work=$(mktemp -d "${TMPDIR:-/tmp}/factory-health-row-XXXXXX"); trap 'rm -rf "$work"' EXIT
health_row_at "$repo" "$items/health-tree" "$work" "$items/health.log" "$3" "$1" "$2"; rc=$?
# the queue's re-judge reads only green / red / unjudged: absent (3) and "fast itself FAILED" (5) are unjudged
case "$rc" in 3|5) rc=2 ;; esac
printf '%s factory-health: re-judge %s at %s: %s\n' "$(date -u +%FT%TZ)" "$2" "${3:0:12}" "$(case $rc in 0) echo green;; 1) echo red;; *) echo unjudged;; esac)" >> "$items/health.log"
exit $rc
