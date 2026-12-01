#!/usr/bin/env bash
# THE ARTIFACT ROW TRIGGERS THE DEPLOY, THROUGH A LIMITED DOOR (Fable 30/11, option D): scripts/deploy-proven-trigger.sh
# asks only the nodes in deploy-nodes.tsv, never the live home or the live install, records each node's verdict as one
# row, and never writes a deploy-policy file - a node with none stays with none (ask). Plus the grep-level guard: no
# factory script names deploy-policy except the files allowed to.
. "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/git-env.sh"
git() { wa_git "$@"; }
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
checks=0; failed=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); failed=$((failed + 1)); printf '  FAIL %s\n' "$*"; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: '$3' not in: $2" ;; esac; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
REPO="$W/repo"; mkdir -p "$REPO"
git -C "$REPO" init -q; git -C "$REPO" -c user.name=t -c user.email=t@e commit -q --allow-empty -m one
SHA=$(git -C "$REPO" rev-parse HEAD)
F="$REPO/.git/wa-factory"; mkdir -p "$F"
CANARY="$W/canary"; mkdir -p "$CANARY"
# The stub sentinel: records that it was asked, then answers as the node would (WA_STUB: ok | fail | refuse).
cat > "$W/sentinel" <<'EOF'
#!/bin/sh
h="${WASM_AGENT_HOME:-$HOME}"; box="$h/.wasm-agent/sentinel"
[ "$1" = paths ] && { printf '{"home":"%s","box":"%s"}\n' "$h" "$box"; exit 0; }
echo "$WASM_AGENT_HOME $*" >> "$STUB_LOG"
mkdir -p "$box/deploy-proven" "$box/failed" "$box/requests"
sha="$4"; short=$(printf '%s' "$sha" | cut -c1-12)
case "$WA_STUB" in
  ok) printf '{"sha":"%s","ok":true,"why":"running","at":"%s"}\n' "$sha" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$box/deploy-proven/$short.json" ;;
  fail) printf '{"sha":"%s","ok":false,"why":"/health did not report %s within 120s; rolled back to the previous build"}\n' "$sha" "$short" > "$box/deploy-proven/$short.json" ;;
  idle) printf '{"verb":"deploy-proven","sha":"%s"}\n' "$sha" > "$box/requests/r.json" ;;
  refuse) printf '{"request":{"verb":"deploy-proven","sha":"%s"},"ok":false,"detail":"deploy_proven_policy_ask: this node is ask"}\n' "$sha" > "$box/failed/x.json" ;;
esac
EOF
chmod +x "$W/sentinel"
export STUB_LOG="$W/asked"
trig() { WA_DEPLOY_PROVEN_WAIT=6 bash "$ROOT/scripts/deploy-proven-trigger.sh" --repo "$REPO" "$SHA" >/dev/null 2>&1; }
last() { tail -1 "$F/artifacts.tsv"; }

echo "test-deploy-proven-trigger: a sha with no 'yes' row"
WA_DEPLOY_PROVEN_WAIT=2 bash "$ROOT/scripts/deploy-proven-trigger.sh" --repo "$REPO" "$SHA" >/dev/null 2>&1
[ $? = 2 ] && ok "refused: only an installable artifact triggers" || bad "an unproven sha triggered"
printf '%s\tbuilt\t%s\tnode-x in 9s; installable by download: yes; code x\n' "$(($(date -u +%s) - 30))" "$SHA" > "$F/artifacts.tsv"

echo "test-deploy-proven-trigger: no deploy-nodes.tsv"
trig; [ ! -f "$STUB_LOG" ] && ok "nothing is asked" || bad "a node was asked with no list"

echo "test-deploy-proven-trigger: the canary"
printf 'canary\t%s\t%s\n' "$CANARY" "$W/sentinel" > "$F/deploy-nodes.tsv"
WA_STUB=ok trig
has "the node was asked with the sha only" "$(cat "$STUB_LOG")" "$CANARY request deploy-proven --sha $SHA"
has "the row: running, timed from the artifact row" "$(last)" "deploy	$SHA	canary: running in "
has "...measured from the artifact row (>= 30s)" "$(last | sed -n 's/.*running in \([0-9]*\)s.*/\1/p' | awk '{print ($1 >= 30) ? "yes" : "no"}')" "yes"
[ ! -e "$CANARY/.wasm-agent/deploy-policy" ] && ok "a missing deploy-policy stays missing" || bad "the trigger wrote a deploy-policy"
WA_STUB=fail trig
has "a failed deploy is recorded with its reason" "$(last)" "canary: failed /health did not report"
WA_STUB=refuse trig
has "a refusal is recorded by name" "$(last)" "canary: failed refused: deploy_proven_policy_ask"

echo "test-deploy-proven-trigger: a request the node has not reached yet"
rm -f "$CANARY/.wasm-agent/sentinel/deploy-proven/"*.json
WA_STUB=idle trig
has "it reads waiting for idle, not failed" "$(last)" "canary: waiting for idle"

echo "test-deploy-proven-trigger: the live node is never asked (HOME is a fake live home here)"
FAKE="$W/live"; mkdir -p "$FAKE/.wasm-agent/sentinel" "$FAKE/.local/bin"
cp "$W/sentinel" "$FAKE/.local/bin/wa-sentinel"; chmod +x "$FAKE/.local/bin/wa-sentinel"
ln -s "$FAKE" "$W/link-home"; ln -s "$FAKE/.wasm-agent" "$W/link-config"; ln -s "$FAKE/.local/bin/wa-sentinel" "$W/link-sentinel"
ltrig() { HOME="$FAKE" WA_DEPLOY_PROVEN_WAIT=4 bash "$ROOT/scripts/deploy-proven-trigger.sh" --repo "$REPO" "$SHA" >/dev/null 2>&1; }
: > "$STUB_LOG"
for case in "home	$FAKE	$W/sentinel" "config	$FAKE/.wasm-agent	$W/sentinel" "linkhome	$W/link-home	$W/sentinel" \
            "linkconfig	$W/link-config	$W/sentinel" "linksentinel	$CANARY	$W/link-sentinel" "livebin	$CANARY	$FAKE/.local/bin/wa-sentinel"; do
  printf '%s\n' "$case" > "$F/deploy-nodes.tsv"
  WA_STUB=ok ltrig
  has "refused: ${case%%	*}" "$(last)" "${case%%	*}: refused"
done
[ ! -s "$STUB_LOG" ] && ok "...and no request was written for any of them" || bad "the live node was asked: $(cat "$STUB_LOG")"
[ -z "$(ls -A "$FAKE/.wasm-agent/sentinel")" ] && ok "the live box is untouched" || bad "something was written into the live box"

echo "test-deploy-proven-trigger: a covered sha has nothing to swap"
printf 'canary\t%s\t%s\n' "$CANARY" "$W/sentinel" > "$F/deploy-nodes.tsv"
printf '%s\tcovered\t%s\tnode-y covered in 2s; installable by download: yes; code y\n' "$(date -u +%s)" "$SHA" >> "$F/artifacts.tsv"
: > "$STUB_LOG"; WA_STUB=ok trig
has "one row says covered" "$(last)" "all: covered, nothing to install"
[ ! -s "$STUB_LOG" ] && ok "...and no node was asked" || bad "a covered sha asked a node"

echo "test-deploy-proven-trigger: the guard - no factory script writes a deploy-policy"
allowed='rust/wa-sentinel/src/deploy_proven.rs rust/wa-sentinel/src/deploy_proven_tests.rs scripts/test-deploy-proven-trigger.sh scripts/deploy-proven-trigger.sh lua/core/factory.lua scripts/test-factory-status.lua'
named=$(cd "$ROOT" && grep -rlE --exclude-dir=target -e 'deploy-policy([^-a-z_]|$)' scripts lua rust factory 2>/dev/null | sort)
extra=""; for f in $named; do case " $allowed " in *" $f "*) ;; *) extra="$extra $f" ;; esac; done
[ -z "$extra" ] && ok "only the allowed files name deploy-policy" || bad "files naming deploy-policy outside the allowed list:$extra"
writes=$(cd "$ROOT" && grep -nE "(>|tee|cp|mv|install)[^#]*deploy-policy([^-a-z_]|$)" scripts/deploy-proven-trigger.sh scripts/factory-artifact.sh 2>/dev/null)
[ -z "$writes" ] && ok "the lane's scripts have no write to deploy-policy" || bad "a write: $writes"

echo "test-deploy-proven-trigger: $checks checks, $failed failed"
[ "$failed" = 0 ]
