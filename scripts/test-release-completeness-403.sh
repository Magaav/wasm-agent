#!/usr/bin/env bash
# A 403 FROM THE RELEASE API IS NOT "NOT PUBLISHED" (work update retry #3, 27/11). A tokenless node is rate-limited; the
# deploy turned that into `components_unknown: ... unknown is not published`, telling the operator a bundle did not exist
# when the API had simply refused to answer. The node already holds a release list for its own updates: that list answers,
# and the answer names its source. With no list, the honest answer is unknown - never a verdict.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB="$ROOT/scripts/lib/release-completeness.sh"
NBL="$ROOT/scripts/lib/node-binaries.sh"
[ -r "$LIB" ] && [ -r "$NBL" ] || { echo "SKIP release-completeness-403: libs missing"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo 'SKIP release-completeness-403: no python3'; exit 0; }
case "${TMPDIR:-/tmp}" in /home/*/.wasm-agent/*) TMPBASE="${TMPDIR}" ;; *) TMPBASE="$ROOT/.tmp" ;; esac
mkdir -p "$TMPBASE"; W=$(mktemp -d "$TMPBASE/wa-r403.XXXXXX") || exit 2
checks=0; failed=0
ok()  { checks=$((checks+1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks+1)); failed=$((failed+1)); printf '  FAIL %s\n' "$*"; }
SERVER_PID=""
cleanup() { [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT

python3 - "$W" <<'PYEOF' &
import http.server, socketserver, sys
root = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def answer(self):
        # the download URL of one published tag answers; the API (and everything else) is rate limiting
        code = 200 if self.path.endswith('/releases/download/components-eeeeeeeeeeee/components.lock') else (404 if '/releases/download/' in self.path else 403)
        self.send_response(code); self.send_header('Content-Length','0'); self.end_headers()
    def do_GET(self): self.answer()
    def do_HEAD(self): self.answer()
    def log_message(self, *a): pass
srv = socketserver.TCPServer(('127.0.0.1', 0), H)
open(root + '/port', 'w').write(str(srv.server_address[1]))
srv.serve_forever()
PYEOF
SERVER_PID=$!
for _ in $(seq 1 60); do [ -s "$W/port" ] && break; sleep 0.05; done
PORT=$(cat "$W/port" 2>/dev/null)
[ -n "$PORT" ] || { echo 'SKIP release-completeness-403: the 403 server did not start'; exit 0; }

mkdir -p "$W/shelf" "$W/empty"
printf 'node-aaaaaaaaaaaa\ncomponents-bbbbbbbbbbbb\n' > "$W/shelf/releases.txt"
# shellcheck disable=SC1090
. "$NBL"; . "$LIB"
export WA_RELEASE_API_BASE="http://127.0.0.1:$PORT"
export WA_NODE_BINARIES_URL="$W/shelf"
answer=$(wa_release_tag_state Magaav/wasm-agent components-bbbbbbbbbbbb 2>&1); rc=$?
[ "$rc" = 0 ] && ok '403 + a tag the node list holds answers published (rc 0)' || bad "not published (rc $rc): $answer"
case "$answer" in *'release list the node already holds'*) ok 'and the answer names its source' ;; *) bad "no source named: $answer" ;; esac
# A HELD LIST THAT DOES NOT MENTION THE TAG MAY STILL PREDATE THE RELEASE: unknown, never missing (review, 27/11).
answer2=$(wa_release_tag_state Magaav/wasm-agent components-cccccccccccc 2>&1); rc=$?
[ "$rc" = 2 ] && ok '403 + a tag the list does not hold stays UNKNOWN (rc 2), never missing' || bad "expected unknown, got rc $rc: $answer2"
case "$answer2" in *'may predate the release'*) ok 'and the reason says the list may be older than the release' ;; *) bad "reason unclear: $answer2" ;; esac
# THE DOWNLOAD URL ANSWERS WHAT THE RATE-LIMITED API WILL NOT (30/11): a tokenless node's first install.
export WA_RELEASE_DOWNLOAD_BASE="http://127.0.0.1:$PORT"
answer5=$(wa_release_tag_state Magaav/wasm-agent components-eeeeeeeeeeee 2>&1); rc=$?
[ "$rc" = 0 ] && ok '403 + the tag answers 200 at its download URL: published (rc 0)' || bad "expected published, got rc $rc: $answer5"
case "$answer5" in *'download URL'*) ok 'and the answer names the download URL as its source' ;; *) bad "no source named: $answer5" ;; esac
export WA_NODE_BINARIES_URL="$W/empty"
answer3=$(wa_release_tag_state Magaav/wasm-agent components-dddddddddddd 2>&1); rc=$?
[ "$rc" = 2 ] && ok '403 with no list stays unknown (rc 2), never a verdict' || bad "expected unknown, got rc $rc: $answer3"
case "$answer3" in *'rate limiting'*) ok 'and the reason names rate limiting' ;; *) bad "reason unclear: $answer3" ;; esac

# AN AUTHENTICATED gh THAT SAYS "release not found" ANSWERS MISSING (30/11), without asking the tokenless API.
unset WA_RELEASE_API_BASE
mkdir -p "$W/bin"
printf '#!/bin/sh\necho "release not found" >&2; exit 1\n' > "$W/bin/gh"
printf '#!/bin/sh\necho called >> "%s/curl-calls"; printf 403\n' "$W" > "$W/bin/curl"
chmod +x "$W/bin/gh" "$W/bin/curl"
answer4=$(PATH="$W/bin:$PATH" wa_release_tag_state Magaav/wasm-agent components-eeeeeeeeeeee 2>&1); rc=$?
[ "$rc" = 1 ] && [ "$answer4" = missing ] && ok 'gh "release not found" is missing (rc 1)' || bad "expected missing, got rc $rc: $answer4"
[ ! -e "$W/curl-calls" ] && ok 'and the tokenless API is not asked' || bad 'the tokenless API was asked after gh had answered'

printf 'release completeness 403: %s checks, %s failed\n' "$checks" "$failed"
[ "$failed" -eq 0 ] && echo 'release completeness 403 ok'
exit $([ "$failed" -eq 0 ] && echo 0 || echo 1)
