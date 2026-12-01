#!/usr/bin/env bash
# THE NODE PUTS ITS PREVIOUS BUILD BACK BY ITSELF (Fable 30/11, option D item 4): scripts/deploy-proven-run.sh with a
# build that installs and then never starts must call the rollback and record "failed ... rolled back"; a good build is
# recorded "running"; a refusal before the swap rolls nothing back. Seams replace deploy.sh, /health and rollback-node.sh.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
checks=0; failed=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); failed=$((failed + 1)); printf '  FAIL %s\n' "$*"; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: '$3' not in: $2" ;; esac; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
SHA=0123456789abcdef0123456789abcdef01234567
run() { # <deploy-rc> <health-body> [kept] -> RES, RC.  The stub deploy KEEPS THE PAIR (the fact on disk) unless
  # its rc is 1 and no third argument says otherwise; it prints NO "kept" sentence at all.
  rm -f "$W/rolled" "$W/r.json"; rm -rf "$W/inst"; mkdir -p "$W/inst"
  local keep=1; [ "$1" = 1 ] && keep="${3:-0}"
  printf '#!/bin/sh\n[ "%s" = 1 ] && { mkdir -p "%s/inst/rollback"; echo replaced_by=x > "%s/inst/rollback/kept.txt"; }\n[ "%s" = 0 ] || echo "deploy: something went wrong"\nexit %s\n' "$keep" "$W" "$W" "$1" "$1" > "$W/deploy"
  printf '#!/bin/sh\necho "%s"\n' "$2" > "$W/health"
  printf '#!/bin/sh\ntouch "%s/rolled"\n' "$W" > "$W/rollback"
  chmod +x "$W/deploy" "$W/health" "$W/rollback"
  WA_DEPLOY_PROVEN_DEPLOY="$W/deploy" WA_DEPLOY_PROVEN_HEALTH="$W/health" WA_DEPLOY_PROVEN_ROLLBACK="$W/rollback" WA_DEPLOY_PROVEN_BOUND=4 \
    bash "$ROOT/scripts/deploy-proven-run.sh" --sha "$SHA" --request-id t --result "$W/r.json" --port 1 --install "$W/inst" --seams-from-env >/dev/null 2>&1
  RC=$?; RES="$(cat "$W/r.json" 2>/dev/null)"
}
echo "test-deploy-proven-run: a good build"
run 0 "build node-${SHA:0:12}"
[ "$RC" = 0 ] && ok "exit 0" || bad "exit $RC"
has "recorded running" "$RES" '"ok":true'
[ ! -f "$W/rolled" ] && ok "nothing rolled back" || bad "a good build was rolled back"
echo "test-deploy-proven-run: a build that installs and never starts"
run 0 "build node-000000000000"
[ "$RC" != 0 ] && ok "exit $RC" || bad "exit 0 for a build that never reported the sha"
[ -f "$W/rolled" ] && ok "the node put its previous build back by itself" || bad "no rollback"
has "recorded failed with the reason" "$RES" "did not report ${SHA:0:12} within 4s; rolled back"
has "...and rolled_back" "$RES" '"rolled_back":true'
echo "test-deploy-proven-run: a deploy that fails after the swap"
run 3 "build node-${SHA:0:12}"
[ -f "$W/rolled" ] && ok "installed-with-problems is rolled back too" || bad "exit 3 kept"
has "...named" "$RES" "deploy exit 3 after the swap"
echo "test-deploy-proven-run: a refusal before the swap"
run 1 ''
[ ! -f "$W/rolled" ] && ok "nothing was replaced, nothing is put back" || bad "rolled back after a refusal"
has "recorded the refusal" "$RES" "deploy refused before the swap (exit 1)"
echo "test-deploy-proven-run: the pair was kept and the log says nothing about it"
run 1 '' 1
[ -f "$W/rolled" ] && ok "a failure after keeping the pair rolls back, whatever the log says" || bad "the kept pair was ignored because no sentence said so"
echo "test-deploy-proven-run: seams in the environment without the flag are ignored"
# A copy of the run script beside a STUB deploy.sh that only leaves a marker: without --seams-from-env the script must run
# the deploy.sh beside it, never the one the environment names. Nothing real is ever run here.
mkdir -p "$W/pin/scripts"; cp "$ROOT/scripts/deploy-proven-run.sh" "$W/pin/scripts/"
printf '#!/bin/sh\ntouch "%s/beside-ran"\nexit 1\n' "$W" > "$W/pin/scripts/deploy.sh"
printf '#!/bin/sh\ntouch "%s/env-seam-ran"\nexit 0\n' "$W" > "$W/envdeploy"; chmod +x "$W/envdeploy"
rm -f "$W/rolled" "$W/r.json"; rm -rf "$W/inst"; mkdir -p "$W/inst"
WA_DEPLOY_PROVEN_DEPLOY="$W/envdeploy" WA_DEPLOY_PROVEN_HEALTH="$W/health" WA_DEPLOY_PROVEN_ROLLBACK="$W/rollback" WA_DEPLOY_PROVEN_BOUND=4 \
  timeout 30 bash "$W/pin/scripts/deploy-proven-run.sh" --sha "$SHA" --request-id t --result "$W/r.json" --port 1 --install "$W/inst" >/dev/null 2>&1
[ -f "$W/beside-ran" ] && ok "the deploy.sh beside the script ran" || bad "the deploy.sh beside the script did not run"
[ ! -f "$W/env-seam-ran" ] && ok "...not the one the environment named" || bad "a seam from the environment ran with install power"
[ ! -f "$W/rolled" ] && ok "...and the environment's rollback never ran" || bad "the environment's rollback ran"
echo "test-deploy-proven-run: $checks checks, $failed failed"
[ "$failed" = 0 ]
