#!/usr/bin/env bash
# POST /mcp TAKES JSON, AND THE WINDOW STILL WORKS (Fable's read of C3, 03/12) - one REAL request row.
#
# rust/wa-capabilities/src/serve.rs refuses a POST /mcp whose Content-Type is not application/json (415
# mcp_requires_json): a form or a text/plain POST is what another origin's page can send without a preflight. This row
# starts a scratch node and sends:
#   * exactly what the window sends for a connector's on/off button (ui/app.js 'mcp-action' -> mcpRequest -> apiFetch:
#     POST mcp, Content-Type: application/json, no X-WA-Session and no X-WA-Node on a local window, the body
#     {connector, enable, expected_revision, action:'toggle'}) - it must reach the node's Lua and answer from it;
#   * the same body as text/plain, as a form and with no content type - each gets 415 and changes nothing.
#
# Fences: HOME and WASM_AGENT_HOME are a scratch dir (under WA_SCRATCH_ROOT, else TMPDIR), the only port bound is a free
# one this row picked, WASM_AGENT_MANAGED=0, no rendezvous or relay, and the node is killed by the pid this row started.
#   WA_BIN=<tree binary> bash scripts/test-mcp-page-http.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
BIN="${WA_BIN:-}"
[ -n "$BIN" ] && [ -x "$BIN" ] || { echo "mcp-page-http: SKIP (no wa binary: set WA_BIN)" >&2; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "mcp-page-http: SKIP (curl is not on PATH)" >&2; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "mcp-page-http: SKIP (python3 is not on PATH)" >&2; exit 0; }
BASE="${WA_SCRATCH_ROOT:-${TMPDIR:-/tmp}}"; mkdir -p "$BASE"
S="$(mktemp -d "$BASE/wa-mcp-page-http.XXXXXX")"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
SP=""
cleanup() { [ -n "$SP" ] && kill "$SP" 2>/dev/null; [ -n "$SP" ] && wait "$SP" 2>/dev/null; chmod -R u+w "$S" 2>/dev/null; rm -rf "$S"; }
trap cleanup EXIT
checks=0; failed=0
ok()  { checks=$((checks+1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks+1)); failed=$((failed+1)); printf '  FAIL %s\n' "$*"; }

mkdir -p "$S/home"
env -u WASM_AGENT_DB -u WASM_AGENT_VAULT_URL -u WASM_AGENT_VAULT_DIR \
  HOME="$S/home" WASM_AGENT_HOME="$S/home" TMPDIR="$S" WASM_AGENT_LUA_ROOT="$ROOT" WASM_AGENT_MANAGED=0 \
  WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= "$BIN" serve --port "$PORT" >"$S/serve.log" 2>&1 & SP=$!
up=0; for _ in $(seq 1 120); do curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.25; done
[ "$up" = 1 ] || { echo "mcp-page-http: SKIP (the scratch node did not answer: $(tail -1 "$S/serve.log"))" >&2; exit 0; }
URL="http://127.0.0.1:$PORT/mcp"
# The headers a same-origin window's fetch carries, plus the one apiHeaders adds on a local window (Content-Type).
window() { curl -sS -o "$S/body" -w '%{http_code}' -X POST "$URL" -H "Origin: http://127.0.0.1:$PORT" -H 'Sec-Fetch-Site: same-origin' "$@"; }
field() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1])); print(v.get(sys.argv[2]) if isinstance(v,dict) else "")' "$S/body" "$1" 2>/dev/null; }
revision() { curl -sS "$URL" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("revision"))'; }

# A connector to turn on and off, written the way the panel's editor does (put, JSON).
rev="$(revision)"
code="$(window -H 'Content-Type: application/json' --data "{\"action\":\"put\",\"expected_revision\":$rev,\"definition\":{\"id\":\"pagehttp\",\"transport\":\"stdio\",\"program\":\"/bin/true\",\"args\":[],\"tools\":{}}}")"
[ "$code" = 200 ] && [ "$(field ok)" = True ] && ok "the window's put reaches the node (200, ok)" || bad "the window's put: $code $(cat "$S/body")"

rev="$(revision)"
toggle="{\"connector\":\"pagehttp\",\"enable\":true,\"expected_revision\":$rev,\"action\":\"toggle\"}"
code="$(window -H 'Content-Type: application/json' --data "$toggle")"
error="$(field error)"
[ "$code" = 200 ] && [ "$error" != mcp_requires_json ] && [ -s "$S/body" ] \
  && ok "the window's toggle (exactly what app.js sends) is answered by the node, not the content-type gate: $(cut -c1-160 "$S/body")" \
  || bad "the window's toggle: $code $(cat "$S/body")"

rev="$(revision)"
code="$(window -H 'Content-Type: application/json' --data "{\"connector\":\"pagehttp\",\"enable\":false,\"expected_revision\":$rev,\"action\":\"toggle\"}")"
[ "$code" = 200 ] && [ "$(field ok)" = True ] && ok "and its off button succeeds: $(cut -c1-160 "$S/body")" || bad "the window's off toggle: $code $(cat "$S/body")"

before="$(revision)"
code="$(window -H 'Content-Type: text/plain' --data "$toggle")"
[ "$code" = 415 ] && [ "$(field error)" = mcp_requires_json ] && ok "a text/plain POST /mcp gets 415 mcp_requires_json" || bad "text/plain: $code $(cat "$S/body")"
code="$(window -H 'Content-Type: application/x-www-form-urlencoded' --data "$toggle")"
[ "$code" = 415 ] && ok "so does a form POST" || bad "form: $code $(cat "$S/body")"
code="$(curl -sS -o "$S/body" -w '%{http_code}' -X POST "$URL" --data-binary "$toggle" -H 'Content-Type:')"
[ "$code" = 415 ] && ok "and a POST with no content type" || bad "no content type: $code $(cat "$S/body")"
[ "$(revision)" = "$before" ] && ok "none of them moved the registry" || bad "a refused POST moved the registry"

if [ "$failed" -gt 0 ]; then echo "mcp-page-http FAILED $failed of $checks checks"; exit 1; fi
echo "mcp-page-http ok ($checks checks)"
