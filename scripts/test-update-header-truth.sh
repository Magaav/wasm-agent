#!/usr/bin/env bash
# WHAT /update's HEADER SAYS A DEPLOY DOES IS WHAT scripts/deploy.sh DOES (C2 b, 03/12).
#
#   bash scripts/test-update-header-truth.sh
#
# lua/core/update.lua's header said a deploy "builds, runs the full test suite, and installs", and the queued
# message said "build, the full test suite, then the node ...". STEP 0 of mission wa-update-is-as-plain-as-mise-
# upgrade read deploy.sh and upgrade.sh and found no test suite: what runs is a LIVENESS PROOF (the candidate
# serves /health and / on a scratch port). The claims, read from the scripts so the comment cannot drift alone:
#   1. neither installer EXECUTES scripts/test*, fast.sh, test.sh or a gate (a line that runs one, not a comment
#      or a sentence inside a refusal message);
#   2. deploy.sh has the proving phase, and it is a scratch `serve` asked for /health;
#   3. lua/core/update.lua no longer claims a test suite, and names the liveness proof.
# Static: reads three files, runs nothing.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
checks=0
fail() { echo "FAIL test-update-header-truth: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }

for f in scripts/deploy.sh scripts/upgrade.sh; do
  # a line that RUNS a suite: an interpreter or a path at the start of a command, not a comment or a quoted sentence
  runs="$(grep -nE '^[[:space:]]*([A-Za-z_]+=[^ ]* )*(bash|sh|node|lua)[[:space:]]+[^#]*(scripts/test[^ ]*|fast\.sh|test\.sh)' "$f" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
  [ -z "$runs" ] || fail "$f runs a suite: $runs"
  ok
  gate="$(grep -nE '^[[:space:]]*[^#]*\bgate_run\b' "$f" || true)"
  [ -z "$gate" ] || fail "$f runs the gate: $gate"
  ok
done
P=$(grep -n '^wa_phase proving' scripts/deploy.sh | head -1 | cut -d: -f1)
[ -n "$P" ] || fail "deploy.sh has no proving phase"
ok
SEG="$(sed -n "${P},$((P + 60))p" scripts/deploy.sh)"
printf '%s\n' "$SEG" | grep -qF '"$NEW" --db "$SCRATCH_HOME/scratch.db" serve --port "$SCRATCH"' \
  || fail "the proving phase is not a scratch serve"
ok
printf '%s\n' "$SEG" | grep -qF 'http://127.0.0.1:$SCRATCH/health' || fail "the proving phase does not ask /health"
ok
HEAD_TEXT="$(sed -n '1,30p' lua/core/update.lua)"
printf '%s\n' "$HEAD_TEXT" | grep -qiE 'runs the full test suite|the full test suite' && fail "update.lua's header still claims a test suite"
ok
printf '%s\n' "$HEAD_TEXT" | grep -q 'PROVES THE CANDIDATE ALIVE, which is not a test suite' || fail "update.lua's header does not name the liveness proof"
ok
grep -q 'full test suite' lua/core/update.lua && fail "update.lua still says 'full test suite' somewhere a person reads it"
ok
echo "update header truth ok: $checks checks (a deploy proves liveness on a scratch port; it runs no suite)"
