#!/usr/bin/env bash
# THE ARTIFACT ROW TRIGGERS THE DEPLOY (Fable 30/11, option D item 1): once the release lane has written "installable by
# download: yes" for S, this drops ONE `deploy-proven --sha S` request into the box of every node listed in
# <git common dir>/wa-factory/deploy-nodes.tsv, waits for that node's verdict, and records it as one row:
#   <epoch> deploy <sha> <node>: running in <s>s (artifact row -> running)  |  <node>: failed <why>
#
#   bash scripts/deploy-proven-trigger.sh [--repo <checkout>] <sha>
#
# deploy-nodes.tsv: <name> TAB <WASM_AGENT_HOME> TAB <wa-sentinel binary>. ONLY THE CANARY is listed (Fable 30/11);
# adding a node is Fable's decision per node. THE LIVE NODE NEVER RECEIVES A FILE (Fable 30/11): a row whose home resolves
# (realpath, symlinks included) to the live home or into the live config dir, whose sentinel resolves into the live
# install (~/.local/bin), or whose box - ASKED OF THAT SENTINEL (`wa-sentinel paths`, so the two cannot disagree) - is
# the live node's box, is refused by name before anything is written.
# A "covered" sha has the binaries of an earlier release: nothing to swap, so no node is asked (one row says so).
# A request still in its node's box when the wait ends reads "waiting for idle", not a failure. This script never writes a node's deploy-policy: the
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
live_home=$(realpath -m "$HOME")
live_config=$(realpath -m "$HOME/.wasm-agent")
live_bin=$(realpath -m "$HOME/.local/bin")
mark=$(mktemp); trap 'rm -f "$mark"' EXIT
kind=$(awk -F'\t' -v s="$sha" '$3 == s && ($2 == "built" || $2 == "covered") && index($4, "installable by download: yes") { k = $2 } END { print k }' "$rows")
if [ "$kind" = covered ]; then row deploy "$sha" "all: covered, nothing to install (an earlier release has these binaries)"; echo "deploy-proven-trigger: ${sha:0:12} is covered; nothing to install"; exit 0; fi
under() { case "$1/" in "$2"/*) return 0 ;; esac; return 1; }   # <path> <dir>: path is dir or inside it
box_of() { # <sentinel> [home] -> the box that sentinel resolves, asked of it (pure: it writes nothing)
  local out
  if [ -n "${2:-}" ]; then out=$(WASM_AGENT_HOME="$2" "$1" paths 2>/dev/null); else out=$(env -u WASM_AGENT_HOME HOME="$HOME" "$1" paths 2>/dev/null); fi
  sed -n 's/.*"box":"\([^"]*\)".*/\1/p' <<<"$out"
}
while IFS=$'\t' read -r name home sentinel _rest; do
  case "$name" in ''|'#'*) continue ;; esac
  home_real=$(realpath -m "$home"); sentinel_real=$(realpath -m "$sentinel")
  if [ "$home_real" = "$live_home" ] || under "$home_real" "$live_config"; then row deploy "$sha" "$name: refused it names the live home ($home)"; continue; fi
  if under "$sentinel_real" "$live_bin" || under "$(realpath -m "$(dirname "$sentinel")")" "$live_bin"; then row deploy "$sha" "$name: refused it names the live install ($sentinel)"; continue; fi
  [ -d "$home" ] || { row deploy "$sha" "$name: failed its home $home does not exist"; continue; }
  [ -x "$sentinel" ] || { row deploy "$sha" "$name: failed no sentinel at $sentinel"; continue; }
  box=$(box_of "$sentinel" "$home"); live_box=$(box_of "$sentinel")
  [ -n "$box" ] && [ -n "$live_box" ] || { row deploy "$sha" "$name: failed its sentinel cannot say where its box is (wa-sentinel paths)"; continue; }
  if [ "$(realpath -m "$box")" = "$(realpath -m "$live_box")" ] || under "$(realpath -m "$box")" "$live_config"; then
    row deploy "$sha" "$name: refused its box is the live node's ($box)"; continue
  fi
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
    '') if grep -lqs "\"sha\":\"$sha\"" "$box"/requests/*.json "$box"/claimed/*.json; then
          row deploy "$sha" "$name: waiting for idle (the request is in its box after ${WA_DEPLOY_PROVEN_WAIT:-300}s)"
        else row deploy "$sha" "$name: failed no verdict within ${WA_DEPLOY_PROVEN_WAIT:-300}s"; fi ;;
    refused:*) row deploy "$sha" "$name: failed $verdict" ;;
    *) row deploy "$sha" "$name: failed $(sed -n 's/.*"why":"\([^"]*\)".*/\1/p' <<<"$verdict")" ;;
  esac
  echo "deploy-proven-trigger: ${sha:0:12} -> $name: $(tail -1 "$rows" | cut -f4)"
done < "$nodes"
