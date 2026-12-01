#!/usr/bin/env bash
# THE ARTIFACT ROW TRIGGERS THE DEPLOY (Fable 30/11, option D item 1): once the release lane has written "installable by
# download: yes" for S, this drops ONE `deploy-proven --sha S` request into the box of every node listed in
# <git common dir>/wa-factory/deploy-nodes.tsv, waits for that node's verdict, and records it as one row:
#   <epoch> deploy <sha> <node>: running in <s>s (artifact row -> running)  |  <node>: failed <why>
#
#   bash scripts/deploy-proven-trigger.sh [--repo <checkout>] <sha>
#
# deploy-nodes.tsv: <name> TAB <WASM_AGENT_HOME> TAB <wa-sentinel binary>. ONLY THE CANARY is listed (Fable 30/11);
# adding a node is Fable's decision per node. A row naming the live node's home ($HOME) or the live install
# (~/.local/bin) is refused by name and never receives a file. This script never writes a node's deploy-policy: the
# node's own file decides, and a missing one is ask (scripts/test-deploy-policy-guard.sh).
# Seam (tests): WA_DEPLOY_PROVEN_WAIT bounds the wait for a verdict (default 300 s).
set -uo pipefail
repo=${WA_ARTIFACT_REPO:-$HOME/wasm-agent/checkout}
[ "${1:-}" = --repo ] && { repo=$2; shift 2; }
sha=$(git -C "$repo" rev-parse --verify -q "${1:-}^{commit}") || { echo "deploy-proven-trigger: refused(unknown_commit): ${1:-}" >&2; exit 2; }
items="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)/wa-factory"
rows="$items/artifacts.tsv"; nodes="$items/deploy-nodes.tsv"
row() { printf '%s\t%s\t%s\t%s\n' "$(date -u +%s)" "$1" "$2" "${3:-}" >> "$rows"; }
# The artifact row's own time is where the measurement starts: artifact row -> node running S.
since=$(awk -F'\t' -v s="$sha" '$3 == s && ($2 == "built" || $2 == "covered") && index($4, "installable by download: yes") { t = $1 } END { print t }' "$rows" 2>/dev/null)
[ -n "$since" ] || { echo "deploy-proven-trigger: refused(not_proven): ${sha:0:12} has no \"installable by download: yes\" row; nothing requested" >&2; exit 2; }
[ -f "$nodes" ] || { echo "deploy-proven-trigger: no deploy nodes ($nodes); nothing requested"; exit 0; }
live_home=$(cd "$HOME" && pwd -P)
# Only a verdict written AFTER this request counts: a node's box keeps earlier verdicts for the same sha, and this
# script never deletes anything from a node's box.
mark=$(mktemp); trap 'rm -f "$mark"' EXIT
while IFS=$'\t' read -r name home sentinel _rest; do
  case "$name" in ''|'#'*) continue ;; esac
  home_real=$(cd "$home" 2>/dev/null && pwd -P) || { row deploy "$sha" "$name: failed its home $home does not exist"; continue; }
  case "$sentinel" in "$HOME/.local/bin/"*|"$live_home/.local/bin/"*) row deploy "$sha" "$name: refused it names the live install ($sentinel)"; continue ;; esac
  [ "$home_real" != "$live_home" ] || { row deploy "$sha" "$name: refused it names the live home ($home)"; continue; }
  [ -x "$sentinel" ] || { row deploy "$sha" "$name: failed no sentinel at $sentinel"; continue; }
  box="$home/.wasm-agent/sentinel"
  touch "$mark"; sleep 1
  WASM_AGENT_HOME="$home" "$sentinel" request deploy-proven --sha "$sha" >/dev/null 2>&1 \
    || { row deploy "$sha" "$name: failed the request was not written"; continue; }
  result="$box/deploy-proven/${sha:0:12}.json"; waited=0; verdict=""
  while [ "$waited" -lt "${WA_DEPLOY_PROVEN_WAIT:-300}" ]; do
    if [ -f "$result" ] && [ "$result" -nt "$mark" ]; then verdict=$(cat "$result"); break; fi
    # A refusal before any effect (policy ask, backward, not proven) is the sentinel's own failed record.
    refused=$(find "$box/failed" -name '*.json' -newer "$mark" 2>/dev/null | xargs -r grep -l "\"sha\":\"$sha\"" 2>/dev/null | head -1)
    if [ -n "$refused" ]; then verdict="refused: $(sed -n 's/.*"detail":"\([^"]*\)".*/\1/p' "$refused" | cut -c1-200)"; break; fi
    sleep 2; waited=$((waited + 2))
  done
  case "$verdict" in
    *'"ok":true'*) at=$(sed -n 's/.*"at":"\([^"]*\)".*/\1/p' <<<"$verdict"); end=$(date -u -d "$at" +%s 2>/dev/null || date -u +%s)
                   row deploy "$sha" "$name: running in $((end - since))s (artifact row -> running)" ;;
    '') row deploy "$sha" "$name: failed no verdict within ${WA_DEPLOY_PROVEN_WAIT:-300}s" ;;
    refused:*) row deploy "$sha" "$name: failed $verdict" ;;
    *) row deploy "$sha" "$name: failed $(sed -n 's/.*"why":"\([^"]*\)".*/\1/p' <<<"$verdict")" ;;
  esac
  echo "deploy-proven-trigger: ${sha:0:12} -> $name: $(tail -1 "$rows" | cut -f4)"
done < "$nodes"
