#!/usr/bin/env bash
# THE COMMITS A RELEASE MAY BE CUT FROM (04/12, one release path): factory health records each tip it judged green
# as a `requested` row in <git dir>/wa-factory/artifacts.tsv.
#
#   bash scripts/factory-artifact.sh [--repo <checkout>] request <sha>   health records a tip it measured green
#
# NOTHING HERE BUILDS OR PUBLISHES. Until 04/12 a second release path lived in this file: `build`, run by the
# orch-release unit (factory/release-lane.sh: a .path on the rows file plus a 10-minute timer), built, signed and
# published the node binaries of the newest green commit by itself - while `wa factory release` cut releases of the same
# commits. The two competed (measured 04/12: this one failed every 10 minutes on 15bb4b160acc, aarch64 gnu, while the
# cut shipped v0.1.4 from the same commit). Victor's ruling: ONE path, on command. A release is cut by its one entry,
#
#   wa factory release --commit <sha health judged green>
#
# and `build` refuses by name. scripts/test-one-release-path.sh fails if a second path appears.
#
# Rows: <epoch> requested <sha> <detail>. The built|covered rows the old path left are still read by
# scripts/lib/deploy-target.sh and the sentinel, and a commit that has one is not requested again.
set -uo pipefail
repo=${WA_ARTIFACT_REPO:-$HOME/wasm-agent/checkout}
[ "${1:-}" = --repo ] && { repo=$2; shift 2; }
verb=${1:-}
items="$(cd "$repo" 2>/dev/null && git rev-parse --path-format=absolute --git-common-dir)/wa-factory" \
  || { echo "factory-artifact: refused(no_repo): $repo" >&2; exit 2; }
mkdir -p "$items"; rows="$items/artifacts.tsv"; touch "$rows"
row() { printf '%s\t%s\t%s\t%s\n' "$(date -u +%s)" "$1" "$2" "${3:-}" >> "$rows"; }
# Done means INSTALLABLE BY DOWNLOAD (Fable 30/11): only a built/covered row whose detail says so counts.
done_for() { awk -F'\t' -v s="$1" '$3 == s && ($2 == "built" || $2 == "covered") && index($4, "installable by download: yes") { f = 1 } END { exit !f }' "$rows"; }

case "$verb" in
  request)
    sha=$(git -C "$repo" rev-parse --verify -q "${2:-}^{commit}") || { echo "factory-artifact: refused(unknown_commit): ${2:-}" >&2; exit 2; }
    done_for "$sha" && { echo "factory-artifact: ${sha:0:12} already has its artifact"; exit 0; }
    row requested "$sha" "health green"; echo "factory-artifact: requested ${sha:0:12}"; exit 0 ;;
  build)
    echo "factory-artifact: refused(one_release_path): nothing here builds or publishes - a release is cut on command, by its one entry: wa factory release --commit <sha health judged green> (factory/MAP.md, One release path)" >&2
    exit 2 ;;
  *) echo "usage: factory-artifact.sh [--repo <checkout>] request <sha>" >&2; exit 2 ;;
esac
