#!/usr/bin/env bash
# THE INSTALL A deploy-proven REQUEST STARTS (Fable 30/11, option D): run by the node's own sentinel, from the PROVEN
# PIN at the sha (never the tip's copy), detached so it outlives the swap it causes.
#
#   bash scripts/deploy-proven-run.sh --sha <40 hex> --request-id <id> --result <file> --port <n> --install <dir>
#
# 1. deploy.sh --commit <sha> from this same pin (forward only, proven only: deploy.sh refuses anything else).
# 2. /health must report the sha within WA_DEPLOY_PROVEN_BOUND seconds (default 120).
# 3. If the deploy fails after the swap, or the node never reports the sha, the node puts its previous build back BY
#    ITSELF (scripts/rollback-node.sh, the pair deploy.sh kept) - no operator step.
# The verdict is one JSON line in --result: {"sha","ok","seconds","why","rolled_back","at"}, which the release lane
# reads into the artifact row ("deploy: running in Ns" | "deploy: failed <why>").
# Seams (tests only): WA_DEPLOY_PROVEN_DEPLOY, _HEALTH, _ROLLBACK replace the three commands and WA_DEPLOY_PROVEN_BOUND the
# bound - honoured ONLY under --seams-from-env, which the sentinel never passes (and it strips the four from the
# environment it starts this with): nothing in a node's environment decides what runs with install power (Fable 30/11).
set -uo pipefail
here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
SHA="" ID="" RESULT="" PORT="" INSTALL="" SEAMS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --sha) SHA="${2:-}"; shift 2 ;;
    --request-id) ID="${2:-}"; shift 2 ;;
    --result) RESULT="${2:-}"; shift 2 ;;
    --port) PORT="${2:-}"; shift 2 ;;
    --install) INSTALL="${2:-}"; shift 2 ;;
    --seams-from-env) SEAMS=1; shift ;;
    *) echo "deploy-proven-run: unknown argument $1" >&2; exit 2 ;;
  esac
done
case "$SHA" in *[!0-9a-f]*|'') echo "deploy-proven-run: --sha must be a full sha" >&2; exit 2 ;; esac
[ "${#SHA}" = 40 ] && [ -n "$RESULT" ] && [ -n "$PORT" ] && [ -n "$INSTALL" ] || { echo "deploy-proven-run: --sha --result --port --install are required" >&2; exit 2; }
if [ "$SEAMS" != 1 ]; then unset WA_DEPLOY_PROVEN_DEPLOY WA_DEPLOY_PROVEN_HEALTH WA_DEPLOY_PROVEN_ROLLBACK WA_DEPLOY_PROVEN_BOUND; fi
start=$(date +%s)
BOUND="${WA_DEPLOY_PROVEN_BOUND:-120}"
# WAS ANYTHING REPLACED? A FACT ON DISK, NOT A LOG SENTENCE (Fable 30/11): deploy.sh writes <install>/rollback/kept.txt
# when it keeps the pair it is about to replace. Kept after this run started = there is something to put back.
mark="$(mktemp)"; kept="$INSTALL/rollback/kept.txt"
verdict() { # ok why rolled_back
  mkdir -p "$(dirname "$RESULT")"
  local why; why=$(printf '%s' "$2" | tr '\r\n"\\' '    ' | cut -c1-300)
  printf '{"sha":"%s","ok":%s,"seconds":%s,"why":"%s","rolled_back":%s,"at":"%s","request_id":"%s"}\n' \
    "$SHA" "$1" "$(( $(date +%s) - start ))" "$why" "$3" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ID" > "$RESULT.tmp" && mv "$RESULT.tmp" "$RESULT"
  echo "deploy-proven-run: ${SHA:0:12} ok=$1 rolled_back=$3: $why"
}
health() { if [ -n "${WA_DEPLOY_PROVEN_HEALTH:-}" ]; then $WA_DEPLOY_PROVEN_HEALTH; else curl -s -m 5 "http://127.0.0.1:$PORT/health" 2>/dev/null; fi; }
rollback() {
  if [ -n "${WA_DEPLOY_PROVEN_ROLLBACK:-}" ]; then $WA_DEPLOY_PROVEN_ROLLBACK
  else WA_INSTALL_DIR="$INSTALL" WA_PORT="$PORT" bash "$INSTALL/scripts/rollback-node.sh" --install "$INSTALL" --reason "deploy-proven ${SHA:0:12}: $1"; fi
}
log="$(mktemp)"; trap 'rm -f "$log" "$mark"' EXIT
sleep 1   # mtime granularity: anything kept from here on is newer than the mark
if [ -n "${WA_DEPLOY_PROVEN_DEPLOY:-}" ]; then $WA_DEPLOY_PROVEN_DEPLOY >"$log" 2>&1; rc=$?
else WA_INSTALL_DIR="$INSTALL" WA_PORT="$PORT" bash "$here/deploy.sh" --commit "$SHA" --request-id "$ID" --reason "artifact row ${SHA:0:12}" >"$log" 2>&1; rc=$?; fi
cat "$log"
last=$(grep -v '^\s*$' "$log" | tail -1)
# Refused before the swap (1, 2, 75) and nothing kept: nothing was replaced, so there is nothing to put back.
if [ "$rc" != 0 ] && [ "$rc" != 3 ] && ! [ "$kept" -nt "$mark" ]; then
  verdict false "deploy refused before the swap (exit $rc): $last" false; exit 1
fi
waited=0
while [ "$waited" -lt "$BOUND" ]; do
  case "$(health)" in *"${SHA:0:12}"*) [ "$rc" = 0 ] && { verdict true "running ${SHA:0:12}" false; exit 0; }; break ;; esac
  sleep 2; waited=$((waited + 2))
done
if [ "$rc" = 0 ]; then why="/health did not report ${SHA:0:12} within ${BOUND}s"; else why="deploy exit $rc after the swap: $last"; fi
if rollback "$why"; then verdict false "$why; rolled back to the previous build" true
else verdict false "$why; the rollback ALSO failed (rollback-node.sh exit $?) - the node needs a hand" false; fi
exit 1
