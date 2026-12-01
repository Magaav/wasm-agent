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
run() { # <deploy-rc> <health-body> -> RES, RC
  rm -f "$W/rolled" "$W/r.json"
  printf '#!/bin/sh\necho "deploy: kept the current pair for a rollback in x"\n[ "%s" = 0 ] || echo "deploy: refused(x): stub"\nexit %s\n' "$1" "$1" > "$W/deploy"
  [ "$1" = 1 ] && printf '#!/bin/sh\necho "deploy: refused(target_not_proven): stub"\nexit 1\n' > "$W/deploy"
  printf '#!/bin/sh\necho "%s"\n' "$2" > "$W/health"
  printf '#!/bin/sh\ntouch "%s/rolled"\n' "$W" > "$W/rollback"
  chmod +x "$W/deploy" "$W/health" "$W/rollback"
  WA_DEPLOY_PROVEN_DEPLOY="$W/deploy" WA_DEPLOY_PROVEN_HEALTH="$W/health" WA_DEPLOY_PROVEN_ROLLBACK="$W/rollback" WA_DEPLOY_PROVEN_BOUND=4 \
    bash "$ROOT/scripts/deploy-proven-run.sh" --sha "$SHA" --request-id t --result "$W/r.json" --port 1 --install "$W" >/dev/null 2>&1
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
echo "test-deploy-proven-run: $checks checks, $failed failed"
[ "$failed" = 0 ]
