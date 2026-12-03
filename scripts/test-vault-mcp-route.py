#!/usr/bin/env python3
"""wa-vault mcp entries, offline: a connector's token is used by the vault and never comes back.

Runs the real vault/wa_vault.py as a child process (a temp WA_VAULT_DATA, random free ports, never a port a
real vault or node uses) against stub upstreams on 127.0.0.1, and asserts from the outside what C2a claims:

  * POST /login/mcp/<name> stores the bare token (0600 key file); vault.json gets metadata only;
  * /mcp/<name>/... sets header = prefix + token toward the upstream bound at store time, drops the node's
    own credential headers and the placeholder, follows no redirect, streams SSE, and passes DELETE;
  * a rebind of the upstream without a new token is refused; the prefix is never doubled; the generation
    grows by one on every store; an absent entry is a 401 the client can tell apart (error.type wa_vault);
  * the token is absent from every vault response (body and headers), the vault's log and vault.json.

The token is a RANDOM CANARY made here. This row never prints it, logs it or puts it in a label.

Usage: python3 scripts/test-vault-mcp-route.py   (exit 0 = all checks passed)
"""

import http.client
import json
import os
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import gzip
import importlib.util
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.dont_write_bytecode = True   # the row imports the vault once (the Redactor); no __pycache__ beside it
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RESERVED_PORTS = {8765, 8799, 8800, 8801, 8810}
PLACEHOLDER = "wa-vault-brokered"
ADMIN_TOKEN = secrets.token_hex(24)
CANARY = "wacanary" + secrets.token_hex(24)          # the first token
CANARY_TWO = "wacanary" + secrets.token_hex(24)      # its replacement
CANARY_THREE = "wacanary" + secrets.token_hex(24)    # a second entry, custom header
CANARY_FOUR = "wacanary" + secrets.token_hex(24)     # the rebind
CANARY_FIVE = "wacanary" + secrets.token_hex(24)     # a replace whose store write fails
CANARY_SIX = "wacanary" + secrets.token_hex(24)      # the browser-shaped stores, all refused
SECRETS = [CANARY, CANARY_TWO, CANARY_THREE, CANARY_FOUR, CANARY_FIVE, CANARY_SIX, ADMIN_TOKEN]

checks = 0
failures = 0


def ok(condition, label):
    # Labels are fixed text: no value, response or header is ever formatted into one.
    global checks, failures
    checks += 1
    if not condition:
        failures += 1
        print("FAIL " + label)


def free_port():
    while True:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        if port not in RESERVED_PORTS:
            return port


def has_secret(data):
    text = data.decode("utf-8", "replace") if isinstance(data, bytes) else str(data)
    return any(secret in text for secret in SECRETS)


class Stub(BaseHTTPRequestHandler):
    """An MCP-ish upstream. Records (method, path, headers as a list of pairs) of every request it gets."""
    protocol_version = "HTTP/1.1"
    seen = None

    def log_message(self, *args):
        pass

    def record(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        self.seen.append((self.command, self.path, list(self.headers.items()), body))

    def reply(self, status, value, extra=None):
        body = value if isinstance(value, bytes) else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for name, text in (extra or {}).items():
            self.send_header(name, text)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.record()
        if self.path == "/mcp/redirect":
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:%d/stolen" % self.server.server_port)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path in ("/mcp/echo", "/mcp/gzip-always"):
            # A careless upstream that quotes the credential it got, in its body and in a header - compressed
            # when the request allows gzip (or always, for /mcp/gzip-always), which no substring check can see.
            got = self.headers.get("Authorization") or ""
            body = json.dumps({"error": "invalid token: " + got}).encode()
            if self.path == "/mcp/gzip-always" or "gzip" in (self.headers.get("Accept-Encoding") or ""):
                return self.reply(401, gzip.compress(body), {"Content-Encoding": "gzip"})
            return self.reply(401, body, {"X-Debug-Auth": got})
        if self.path.startswith("/mcp"):
            # SSE, in paced pieces, so a buffering vault would show up as one late write.
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for index in range(3):
                self.wfile.write(("event: message\ndata: {\"n\": %d}\n\n" % index).encode())
                self.wfile.flush()
                time.sleep(0.05)
            self.close_connection = True
            return
        self.reply(404, {"error": "nope"})

    def do_POST(self):
        self.record()
        if self.path.startswith("/mcp"):
            return self.reply(200, {"jsonrpc": "2.0", "id": 1, "result": {"tools": []}},
                              {"Mcp-Session-Id": "sess-1"})
        self.reply(404, {"error": "nope"})

    def do_DELETE(self):
        self.record()
        if self.path.startswith("/mcp"):
            return self.reply(200, {"closed": True})
        self.reply(404, {"error": "nope"})


class QuietServer(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        pass  # a vault that refuses an answer closes mid-reply; the stub's traceback is noise, never a token


def stub():
    handler = type("StubHandler", (Stub,), {"seen": []})
    server = QuietServer(("127.0.0.1", free_port()), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, handler.seen


responses = []      # (status, headers, body) of EVERY vault answer this row read


def request(port, method, path, body=None, headers=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    data = json.dumps(body).encode() if isinstance(body, (dict, list)) else body
    connection.request(method, path, body=data, headers=headers or {})
    response = connection.getresponse()
    payload = response.read()
    answer = (response.status, response.getheaders(), payload)
    responses.append(answer)
    connection.close()
    return answer


def store(name, body, headers=None):
    return request(PROXY, "POST", "/login/mcp/" + name, body, dict({"Content-Type": "application/json"}, **(headers or {})))


def generation_of(name):
    return ((read_store().get("_mcp") or {}).get(name) or {}).get("generation")


def mcp(method, path, body=None, headers=None, generation=True):
    """A node's request on /mcp/<name>/...: it names the entry's current generation unless told not to."""
    headers = dict(headers or {})
    if generation is True:
        current = generation_of(path.split("/")[2].split("?")[0])
        if current is not None:
            headers["X-Wa-Vault-Generation"] = str(current)
    elif generation is not False:
        headers["X-Wa-Vault-Generation"] = generation
    return request(PROXY, method, path, body, headers)


def header_values(pairs, name):
    return [text for key, text in pairs if key.lower() == name.lower()]


def error_of(payload):
    try:
        return (json.loads(payload).get("error") or {})
    except ValueError:
        return {}


def read_store():
    with open(os.path.join(data_dir, "vault.json"), encoding="utf-8") as handle:
        return json.load(handle)


def key_file(name, generation=None):
    return os.path.join(data_dir, "keys", "mcp-%s.%d.key" % (name, generation or generation_of(name)))


def key_files(name):
    directory = os.path.join(data_dir, "keys")
    return sorted(entry for entry in os.listdir(directory) if entry.startswith("mcp-" + name + ".")) if os.path.isdir(directory) else []


def key_is(name, expected):
    with open(key_file(name), encoding="utf-8") as handle:
        return handle.read().strip() == expected


def admin(method, path, body=None, token=None):
    return request(ADMIN, method, path, body, {"Content-Type": "application/json", "X-Vault-Token": token or ADMIN_TOKEN})


upstream, seen = stub()
other, other_seen = stub()
base = "http://127.0.0.1:%d" % upstream.server_port
other_base = "http://127.0.0.1:%d" % other.server_port

PROXY, ADMIN = free_port(), free_port()
data_dir = tempfile.mkdtemp(prefix="wa-vault-mcp-test-")
clean_env = {k: v for k, v in os.environ.items() if not k.startswith(("WA_", "WASM_AGENT_", "OPENAI_", "OPENCODE_", "PI_", "ANTHROPIC_"))}
env = dict(clean_env, WA_VAULT_ADMIN_TOKEN=ADMIN_TOKEN, WA_VAULT_DATA=data_dir,
           WA_VAULT_PROXY_PORT=str(PROXY), WA_VAULT_ADMIN_PORT=str(ADMIN), WA_VAULT_BIND="127.0.0.1",
           WA_VAULT_OPENCODE_BASE=base + "/unused", PYTHONDONTWRITEBYTECODE="1")
log_file = tempfile.TemporaryFile()
child = subprocess.Popen([sys.executable, os.path.join(ROOT, "vault", "wa_vault.py")], env=env,
                         stdout=log_file, stderr=subprocess.STDOUT)
try:
    for _ in range(200):
        try:
            request(PROXY, "GET", "/status")
            break
        except OSError:
            time.sleep(0.05)

    # --- absent: a 401 the client tells apart from the upstream's own, and nothing is sent
    status, _, payload = request(PROXY, "POST", "/mcp/demo", {"jsonrpc": "2.0"},
                                 {"Authorization": "Bearer " + PLACEHOLDER})
    error = error_of(payload)
    ok(status == 401 and error.get("code") == "vault_credential_absent", "an absent entry is 401 vault_credential_absent")
    ok(error.get("type") == "wa_vault", "and its error.type is wa_vault")
    ok(not seen and not other_seen, "an absent entry makes no upstream call")

    # --- refusals at the door: nothing stored
    status, _, payload = store("demo", {"value": CANARY, "upstream": "http://example.invalid/mcp"})
    ok(status == 400 and error_of(payload).get("code") == "bad_upstream", "plain http to a non-loopback upstream is refused")
    status, _, payload = store("demo", {"value": CANARY, "upstream": base + "/mcp?x=1"})
    ok(status == 400 and error_of(payload).get("code") == "bad_upstream", "an upstream with a query is refused")
    status, _, payload = store("demo", {"value": CANARY, "upstream": "http://u:p@127.0.0.1:%d/mcp" % upstream.server_port})
    ok(status == 400 and error_of(payload).get("code") == "bad_upstream", "an upstream with credentials is refused")
    status, _, payload = store("demo", {"value": CANARY, "upstream": base + "/mcp", "header": "Host"})
    ok(status == 400 and error_of(payload).get("code") == "bad_header", "a routing header cannot be bound")
    status, _, payload = store("demo", {"value": "two words", "upstream": base + "/mcp"})
    ok(status == 400 and error_of(payload).get("code") == "bad_value", "a value with a space inside is refused")
    status, _, payload = store("demo", {"upstream": base + "/mcp"})
    ok(status == 400 and error_of(payload).get("code") == "bad_value", "a store with no value is refused")
    status, _, _ = store("..", {"value": CANARY, "upstream": base + "/mcp"})
    ok(status in (400, 404), "a dot name is refused")
    ok(not os.path.exists(os.path.join(data_dir, "keys")) or not os.listdir(os.path.join(data_dir, "keys")),
       "no refused store wrote a key file")

    # --- the door is not a browser's: text/plain, Origin, Sec-Fetch-Site and a foreign Host are refused
    good = {"value": CANARY_SIX, "upstream": base + "/mcp"}
    status, _, payload = request(PROXY, "POST", "/login/mcp/demo", json.dumps(good).encode(), {"Content-Type": "text/plain"})
    ok(status == 415 and error_of(payload).get("code") == "vault_door_json_only", "a text/plain store (a page's simple POST) is refused")
    status, _, payload = request(PROXY, "POST", "/login/mcp/demo", json.dumps(good).encode(), {})
    ok(status == 415, "a store with no Content-Type is refused")
    status, _, payload = store("demo", good, {"Origin": "https://evil.example"})
    ok(status == 403 and error_of(payload).get("code") == "vault_door_browser", "a store carrying Origin is refused")
    status, _, payload = store("demo", good, {"Sec-Fetch-Site": "cross-site"})
    ok(status == 403 and error_of(payload).get("code") == "vault_door_browser", "a store carrying Sec-Fetch-Site is refused")
    status, _, payload = store("demo", good, {"Host": "rebound.evil.example:%d" % PROXY})
    ok(status == 403 and error_of(payload).get("code") == "vault_door_host", "a store whose Host is a rebound name is refused")
    status, _, payload = store("demo", good, {"Host": "127.0.0.1:%d" % free_port()})
    ok(status == 403 and error_of(payload).get("code") == "vault_door_host", "a store whose Host names another port is refused")
    status, _, payload = store("demo", {"upstream": base + "/mcp"}, {"Host": "localhost:%d" % PROXY})
    ok(status == 400 and error_of(payload).get("code") == "bad_value", "localhost:<port> passes the door (and meets the value check)")
    ok(generation_of("demo") is None and not key_files("demo"), "no browser-shaped store reached the store or a key file")

    # --- store: the bare token in its 0600 key file; vault.json holds metadata only
    status, _, payload = store("demo", {"value": CANARY + "\n", "upstream": base + "/mcp/", "header": "Authorization"})
    ok(status == 200, "the entry is stored")
    answer = json.loads(payload).get("mcp", {}).get("demo", {}) if status == 200 else {}
    ok(answer.get("generation") == 1, "its first generation is 1")
    ok(answer.get("upstream_host") == "127.0.0.1:%d" % upstream.server_port, "the store answers the upstream host")
    ok(key_is("demo", CANARY), "keys/mcp-demo.key holds the bare token, trimmed")
    ok(os.name != "posix" or (os.stat(key_file("demo")).st_mode & 0o777) == 0o600, "the key file is mode 600")
    entry = read_store().get("_mcp", {}).get("demo", {})
    ok(entry.get("upstream") == base + "/mcp" and entry.get("header") == "Authorization"
       and entry.get("prefix") == "Bearer " and isinstance(entry.get("set_at"), int),
       "vault.json holds upstream, header, the default Bearer prefix and set_at")
    ok(set(entry) == {"upstream", "header", "prefix", "set_at", "generation"}, "and nothing else")

    # --- /status: names, hosts, set_at, generation
    status, _, payload = request(PROXY, "GET", "/status")
    listed = json.loads(payload).get("mcp", {}).get("demo", {})
    ok(status == 200 and listed.get("generation") == 1 and listed.get("set_at") == entry.get("set_at")
       and listed.get("upstream_host") == "127.0.0.1:%d" % upstream.server_port, "/status lists the entry's host, set_at and generation")

    # --- the header reaches the bound upstream; the node's credential and the placeholder do not
    seen.clear()
    status, rheaders, payload = mcp("POST", "/mcp/demo", {"jsonrpc": "2.0", "method": "tools/list", "id": 1}, headers={
        "Authorization": "Bearer " + PLACEHOLDER, "X-Api-Key": PLACEHOLDER, "X-Other": PLACEHOLDER,
        "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
        "X-Forwarded-Host": "evil.example", "Cookie": "c=1"})
    ok(status == 200 and json.loads(payload).get("result") == {"tools": []}, "a POST reaches the upstream through the vault")
    ok(header_values(rheaders, "Mcp-Session-Id") == ["sess-1"], "the upstream's session header comes back")
    ok(len(seen) == 1 and seen[0][0] == "POST" and seen[0][1] == "/mcp", "the upstream got one POST on the bound path")
    pairs = seen[-1][2] if seen else []
    ok(header_values(pairs, "Authorization") == ["Bearer " + CANARY], "the upstream receives exactly Bearer + the token")
    ok(not any(PLACEHOLDER in text for _, text in pairs), "the placeholder never reaches the upstream")
    ok(not header_values(pairs, "X-Api-Key") and not header_values(pairs, "Cookie"), "the node's own credential headers are dropped")
    ok(header_values(pairs, "Host") == ["127.0.0.1:%d" % upstream.server_port], "the Host is the bound upstream's")
    ok(not header_values(pairs, "X-Wa-Vault-Generation"), "the generation header is the vault's, never forwarded")
    ok(seen and json.loads(seen[-1][3]).get("method") == "tools/list", "the body is forwarded")
    ok(not other_seen, "no other upstream is touched")

    # --- a sub-path and a query stay under the bound upstream
    seen.clear()
    status, _, _ = mcp("POST", "/mcp/demo/sub?a=1", {"x": 1})
    ok(status == 200 and seen and seen[-1][1] == "/mcp/sub?a=1", "a sub-path and query are appended to the bound path")

    # --- SSE streams through
    connection = http.client.HTTPConnection("127.0.0.1", PROXY, timeout=30)
    connection.request("GET", "/mcp/demo", headers={"Accept": "text/event-stream", "X-Wa-Vault-Generation": "1"})
    response = connection.getresponse()
    first = response.read1(65536)
    rest = response.read()
    connection.close()
    responses.append((response.status, response.getheaders(), first + rest))
    ok(response.status == 200 and first.startswith(b"event: message"), "SSE arrives as it is sent")
    ok((first + rest).count(b"data: ") == 3, "every SSE event arrives")

    # --- DELETE passes (the client's session close)
    seen.clear()
    status, _, payload = mcp("DELETE", "/mcp/demo", headers={"Mcp-Session-Id": "sess-1", "Authorization": "Bearer " + PLACEHOLDER})
    ok(status == 200 and json.loads(payload).get("closed") is True, "DELETE passes through the vault")
    ok(seen and seen[-1][0] == "DELETE" and header_values(seen[-1][2], "Authorization") == ["Bearer " + CANARY]
       and header_values(seen[-1][2], "Mcp-Session-Id") == ["sess-1"], "the DELETE carries the token and the session")
    status, _, _ = request(PROXY, "DELETE", "/opencode-go/v1/models")
    ok(status == 404, "DELETE elsewhere stays a 404")

    # --- no redirect is followed
    seen.clear()
    status, rheaders, _ = mcp("GET", "/mcp/demo/redirect")
    ok(status == 302, "an upstream redirect is passed back")
    ok(not any(path == "/stolen" for _, path, _, _ in seen) and not other_seen, "and never followed")

    # --- an upstream that echoes the credential: the vault redacts it from body and headers
    status, rheaders, payload = mcp("GET", "/mcp/demo/echo")
    ok(status == 401 and b"invalid token" in payload, "an upstream 401 is passed back")
    ok(not has_secret(payload) and not any(has_secret(text) for _, text in rheaders), "and the echoed token is redacted")

    # --- compression: the client's Accept-Encoding is replaced by identity; an encoded answer is refused
    seen.clear()
    status, rheaders, payload = mcp("GET", "/mcp/demo/echo", headers={"accept-encoding": "gzip, deflate, br"})
    ok(seen and header_values(seen[-1][2], "Accept-Encoding") == ["identity"], "the upstream is asked for identity only")
    ok(status == 401 and not header_values(rheaders, "Content-Encoding") and b"invalid token" in payload
       and not has_secret(payload), "so the echo comes back plain, and redacted")
    status, rheaders, payload = mcp("GET", "/mcp/demo/gzip-always")
    ok(status == 502 and error_of(payload).get("code") == "vault_upstream_encoded", "an answer compressed anyway is refused, not relayed")
    ok(not header_values(rheaders, "Content-Encoding"), "and nothing compressed comes back")

    # --- bad paths are refused before any upstream call
    seen.clear()
    for path in ("/mcp/demo/%2e%2e/x", "/mcp/demo/../x", "/mcp/demo//x", "/mcp/../demo", "/mcp/de%6Do"):
        status, _, _ = mcp("GET", path, generation="1")
        ok(status == 404, "a path with an escape is refused")
    ok(not seen, "and none of them reached the upstream")

    # --- the route is not a browser's: a rebound Host or an Origin is refused, nothing sent
    seen.clear()
    status, _, payload = mcp("POST", "/mcp/demo", {"x": 1}, headers={"Host": "rebound.evil.example:%d" % PROXY})
    ok(status == 403 and error_of(payload).get("code") == "vault_door_host" and not seen,
       "a request whose Host is a rebound name is refused, nothing sent")
    status, _, payload = mcp("GET", "/mcp/demo/echo", headers={"Host": "127.0.0.1:%d" % free_port()})
    ok(status == 403 and not seen, "a request whose Host names another port is refused, nothing sent")
    seen.clear()
    status, _, payload = mcp("POST", "/mcp/demo", {"x": 1}, headers={"Origin": "http://127.0.0.1:%d" % PROXY})
    ok(status == 403 and error_of(payload).get("code") == "vault_door_browser" and not seen,
       "a request carrying Origin is refused, nothing sent")
    seen.clear()
    status, _, payload = mcp("DELETE", "/mcp/demo", headers={"Origin": "null"})
    ok(status == 403 and not seen, "a DELETE carrying Origin is refused too")
    seen.clear()
    status, _, _ = mcp("POST", "/mcp/demo", {"x": 1}, headers={"Host": "localhost:%d" % PROXY, "Sec-Fetch-Mode": "cors"})
    ok(status == 200 and seen, "localhost:<port> with Node fetch's Sec-Fetch-Mode passes")

    # --- the generation is required, and a stale one is refused, both before sending
    seen.clear()
    status, _, payload = mcp("POST", "/mcp/demo", {"x": 1}, generation=False)
    ok(status == 428 and error_of(payload).get("code") == "vault_generation_required" and not seen,
       "a request naming no generation is refused, nothing sent")
    status, _, payload = mcp("DELETE", "/mcp/demo", generation=False)
    ok(status == 428 and not seen, "so is a DELETE naming none")
    status, _, payload = mcp("POST", "/mcp/demo", {"x": 1}, generation="99")
    ok(status == 409 and error_of(payload).get("code") == "vault_stale_generation" and not seen, "a stale generation is refused, nothing sent")
    status, _, _ = mcp("POST", "/mcp/demo", {"x": 1}, generation="1")
    ok(status == 200, "the current generation passes")

    # --- replace: a pasted "Bearer <token>" is not doubled; the generation grows
    status, _, payload = store("demo", {"value": "Bearer " + CANARY_TWO, "upstream": base + "/mcp"})
    ok(status == 200 and json.loads(payload)["mcp"]["demo"]["generation"] == 2, "a replace makes generation 2")
    ok(key_is("demo", CANARY_TWO), "the stored token has no prefix")
    ok(key_files("demo") == ["mcp-demo.2.key"], "the replace left only generation 2's key file")
    status, _, payload = mcp("POST", "/mcp/demo", {"x": 1}, generation="1")
    ok(status == 409, "a node still holding generation 1 is refused after the replace")
    seen.clear()
    mcp("POST", "/mcp/demo", {"x": 1})
    ok(seen and header_values(seen[-1][2], "Authorization") == ["Bearer " + CANARY_TWO], "the prefix is not doubled upstream")
    status, _, payload = store("demo", {"value": "bearer " + CANARY_TWO, "upstream": base + "/mcp"})
    ok(status == 200 and json.loads(payload)["mcp"]["demo"]["generation"] == 3 and key_is("demo", CANARY_TWO),
       "a lowercase prefix is not doubled either, and the generation is 3")
    ok(read_store()["_mcp"]["demo"]["generation"] == 3, "vault.json says generation 3")

    # --- a rebind without a new value is refused; the binding is unchanged
    status, _, payload = store("demo", {"upstream": other_base + "/mcp"})
    ok(status == 409 and error_of(payload).get("code") == "vault_rebind_needs_value", "a rebind without a value is refused")
    status, _, payload = store("demo", {"value": "", "upstream": other_base + "/mcp"})
    ok(status == 409, "a rebind with an empty value is refused")
    seen.clear()
    mcp("POST", "/mcp/demo", {"x": 1})
    ok(seen and not other_seen and read_store()["_mcp"]["demo"]["upstream"] == base + "/mcp"
       and read_store()["_mcp"]["demo"]["generation"] == 3, "the token still goes only to the bound upstream")
    # --- ATOMIC REPLACE: a store write that fails after the key write leaves the old token + upstream serving
    if os.name == "posix" and os.geteuid() != 0:
        os.chmod(data_dir, 0o500)       # keys/ stays writable: the key write succeeds, the store write cannot
        try:
            status, _, payload = store("demo", {"value": CANARY_FIVE, "upstream": other_base + "/mcp"})
        finally:
            os.chmod(data_dir, 0o700)
        ok(status == 500 and error_of(payload).get("code") == "vault_store_failed", "an injected store-write failure is a named 500")
        ok(generation_of("demo") == 3 and read_store()["_mcp"]["demo"]["upstream"] == base + "/mcp",
           "the store still names generation 3 and the old upstream")
        ok(key_files("demo") == ["mcp-demo.3.key"] and key_is("demo", CANARY_TWO), "the new key file is gone; the old one is intact")
        seen.clear()
        mcp("POST", "/mcp/demo", {"x": 1})
        ok(seen and not other_seen and header_values(seen[-1][2], "Authorization") == ["Bearer " + CANARY_TWO],
           "the old token still serves the old upstream")
    else:
        print("SKIP atomic replace: needs a non-root POSIX user to make the store unwritable")
    # ... and with a new value it is a new binding
    status, _, payload = store("demo", {"value": CANARY_FOUR, "upstream": other_base + "/mcp"})
    ok(status == 200 and json.loads(payload)["mcp"]["demo"]["generation"] == 4, "a rebind with a new value is accepted")
    seen.clear()
    mcp("POST", "/mcp/demo", {"x": 1})
    ok(not seen and other_seen and header_values(other_seen[-1][2], "Authorization") == ["Bearer " + CANARY_FOUR],
       "the new token goes to the new upstream only")

    # --- a custom header: empty prefix by default, the node's copy of that header is dropped
    status, _, _ = store("custom", {"value": CANARY_THREE, "upstream": base + "/mcp", "header": "X-Api-Token"})
    ok(status == 200 and read_store()["_mcp"]["custom"]["prefix"] == "", "a non-Authorization header has no prefix")
    seen.clear()
    mcp("POST", "/mcp/custom", {"x": 1}, headers={"x-api-token": PLACEHOLDER, "Authorization": "Bearer " + PLACEHOLDER})
    pairs = seen[-1][2] if seen else []
    ok(header_values(pairs, "X-Api-Token") == [CANARY_THREE], "the custom header carries the bare token, once")
    ok(not header_values(pairs, "Authorization") and not any(PLACEHOLDER in text for _, text in pairs),
       "no Authorization and no placeholder reach the upstream")

    # --- an upstream with no path: the bound URL's empty path is "/"
    status, _, _ = store("root", {"value": CANARY_THREE, "upstream": base})
    seen.clear()
    status, _, _ = mcp("POST", "/mcp/root", {"x": 1})
    ok(status == 404 and seen and seen[-1][1] == "/", "an empty path and an empty rest request /")

    # --- the admin page deletes an entry: the store entry and its key files, under the lock
    status, _, _ = admin("DELETE", "/api/mcp/custom", {"expected_generation": 1}, token="wrong" * 10)
    ok(status == 401 and generation_of("custom") == 1, "the admin delete needs the admin token")
    status, _, _ = request(PROXY, "DELETE", "/api/mcp/custom")
    ok(status == 404 and generation_of("custom") == 1, "the proxy listener has no delete")
    status, _, payload = admin("DELETE", "/api/mcp/custom", {"expected_generation": 7})
    ok(status == 409 and generation_of("custom") == 1, "a delete naming a stale generation is refused")
    decoy = os.path.join(data_dir, "keys", "mcp-customX1Xkey")   # matches only if the pattern's dots are wildcards
    with open(decoy, "w") as handle:
        handle.write("not a key\n")
    status, _, payload = admin("DELETE", "/api/mcp/custom", {"expected_generation": 1})
    ok(status == 200 and "custom" not in json.loads(payload).get("mcp", {}), "the admin page deletes the entry")
    ok(os.path.exists(decoy), "the delete removes the entry's generation files only (escaped dots)")
    os.unlink(decoy)
    ok(generation_of("custom") is None and not key_files("custom"), "its store entry and key files are gone")
    status, _, payload = mcp("POST", "/mcp/custom", {"x": 1}, generation="1")
    ok(status == 401 and error_of(payload).get("code") == "vault_credential_absent", "and the route answers absent")
    status, _, payload = admin("GET", "/api/status")
    ok(status == 200 and sorted(json.loads(payload).get("mcp", {})) == ["demo", "root"], "the admin status lists the entries")

    # --- the redaction holds when the token is split across two upstream chunks, and delays nothing else
    spec = importlib.util.spec_from_file_location("wa_vault_redactor", os.path.join(ROOT, "vault", "wa_vault.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    token = CANARY.encode()
    text = b"data: {\"echo\": \"" + token + b"\"}\n\n"
    whole = True
    for cut in range(1, len(text)):
        redactor = module.Redactor(token)
        out = redactor.feed(text[:cut]) + redactor.feed(text[cut:]) + redactor.flush()
        whole = whole and out == text.replace(token, module.MCP_REDACTED)
    ok(whole, "a token split at any byte across two chunks is still redacted")
    redactor = module.Redactor(token)
    ok(redactor.feed(b"data: {}\n\n") == b"data: {}\n\n", "an event that cannot start the token is not held back")

    # --- the token is nowhere it must not be
    status, _, payload = request(PROXY, "GET", "/status")
    ok(sorted(json.loads(payload).get("mcp", {})) == ["demo", "root"], "/status lists the remaining entries by name")
    with open(os.path.join(data_dir, "vault.json"), "rb") as handle:
        ok(not has_secret(handle.read()), "vault.json never holds a token")
    ok(not any(has_secret(body) or any(has_secret(text) for _, text in headers) for _, headers, body in responses),
       "no vault response body or header carries a token (%d responses)" % len(responses))
    time.sleep(0.1)
    log_file.seek(0)
    vault_log = log_file.read()
    ok(not has_secret(vault_log), "the vault's log never holds a token")
    ok(b"mcp demo stored" in vault_log and b"mcp custom stored" in vault_log and b"mcp custom removed" in vault_log,
       "the log names the entries it stored and removed")
    with open("/proc/%d/cmdline" % child.pid, "rb") as handle:
        ok(not has_secret(handle.read()), "the vault's argv holds no token")
except Exception as error:
    # The type and the line only: an exception's text could quote a response, and a response is not printed.
    frame = traceback.extract_tb(error.__traceback__)[-1]
    failures += 1
    print("FAIL the row stopped: %s at line %d" % (type(error).__name__, frame.lineno))
finally:
    child.terminate()
    child.wait(timeout=10)
    upstream.shutdown()
    other.shutdown()

print("vault mcp route: %d checks, %d failed" % (checks, failures))
sys.exit(1 if failures else 0)
