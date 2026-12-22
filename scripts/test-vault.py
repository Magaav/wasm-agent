#!/usr/bin/env python3
"""wa-vault, offline: the agent can use a stored credential and cannot read one back.

Runs the real vault/wa_vault.py as a child process against a local fake opencode upstream and asserts, from the outside, what the boundary claims:

  * a stored key/token reaches the upstream, and the node's placeholder never does;
  * no endpoint on either listener returns a stored value (status, admin API, errors, 404s);
  * the admin API refuses without the token; the proxy refuses paths outside its routes;
  * SSE is streamed through, and an upstream redirect is passed back, never followed.

Usage: python3 scripts/test-vault.py   (exit 0 = all checks passed)
"""

import base64
import http.client
import json
import os
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import importlib.util
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Explicit Linux mode: use exactly the CLI and library from the caller's Cargo build.
if __name__ == '__main__' and sys.argv[1:2] == ['--owner-build']:
    parser = argparse.ArgumentParser()
    parser.add_argument('--owner-build', required=True)
    build = parser.parse_args().owner_build
    test = os.path.join(ROOT, 'scripts', 'test-vault-owner.py')
    sys.exit(subprocess.call([sys.executable, '-I', '-B', test, build]))

ADMIN_TOKEN = "t" * 40
OPENCODE_KEY = "sk-opencode-SECRET-0123456789"
REPLACEMENT_KEY = "sk-opencode-SECRET-replacement-5555"

checks = 0
failures = 0


def ok(condition, label):
    global checks, failures
    checks += 1
    if not condition:
        failures += 1
        print("FAIL " + label)


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


SECRETS = [OPENCODE_KEY, REPLACEMENT_KEY, ADMIN_TOKEN]

seen = []          # (path, headers) of every upstream request


class Upstream(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, value, content_type="application/json"):
        body = value if isinstance(value, bytes) else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    def do_GET(self):
        seen.append((self.path, dict(self.headers)))
        if self.path == "/go/v1/models":
            return self.reply(200, {"data": [{"id": "m1"}, {"id": "m2"}]})
        if self.path == "/go/v1/redirect":
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:1/steal")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.reply(404, {"error": "nope"})

    def do_POST(self):
        payload = self.body()
        seen.append((self.path, dict(self.headers)))
        if self.path == "/go/v1/chat/completions":
            return self.reply(200, {"echo": json.loads(payload or b"{}")})
        if self.path == "/go/v1/stream":
            # Streamed in pieces, so a buffering proxy would show up as one late write.
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for index in range(3):
                self.wfile.write(("data: {\"n\": %d}\n\n" % index).encode())
                self.wfile.flush()
                time.sleep(0.05)
            self.close_connection = True
            return
        self.reply(404, {"error": "nope"})


def request(port, method, path, body=None, headers=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    data = json.dumps(body).encode() if isinstance(body, (dict, list)) else body
    connection.request(method, path, body=data, headers=headers or {})
    response = connection.getresponse()
    payload = response.read()
    connection.close()
    return response.status, payload


def admin(method, path, body=None, token=ADMIN_TOKEN):
    headers = {"Content-Type": "application/json"}
    if token is not None:
        headers["X-Vault-Token"] = token
    if path == '/api/opencode-go/key' and method in ('POST','DELETE') and token == ADMIN_TOKEN and (body is None or isinstance(body,dict)):
        generation = json.loads(request(ADMIN,'GET','/api/status',headers=headers)[1])['providers']['opencode-go']['generation']
        body = dict(body or {}, expected_generation=generation, operation=str(uuid.uuid4()))
    return request(ADMIN, method, path, body, headers)


def no_secret(payload, label):
    text = payload.decode("utf-8", "replace") if isinstance(payload, bytes) else str(payload)
    ok(not any(secret in text for secret in SECRETS), label + " carries no stored value")


upstream_port = free_port()
upstream = ThreadingHTTPServer(("127.0.0.1", upstream_port), Upstream)
threading.Thread(target=upstream.serve_forever, daemon=True).start()
base = "http://127.0.0.1:%d" % upstream_port

PROXY, ADMIN = free_port(), free_port()
data_dir = tempfile.mkdtemp(prefix="wa-vault-test-")
clean_env={k:v for k,v in os.environ.items() if not k.startswith(('WA_','WASM_AGENT_','OPENAI_','OPENCODE_','PI_'))}
env = dict(clean_env, WA_VAULT_ADMIN_TOKEN=ADMIN_TOKEN, WA_VAULT_DATA=data_dir,
           WA_VAULT_PROXY_PORT=str(PROXY), WA_VAULT_ADMIN_PORT=str(ADMIN), WA_VAULT_BIND="127.0.0.1",
           WA_VAULT_OPENCODE_BASE=base + "/go/v1", PYTHONDONTWRITEBYTECODE="1",
           WA_VAULT_PROXY_HOSTS=" Wa-Vault.Test:%d ," % PROXY)
log_file = tempfile.TemporaryFile()
child = subprocess.Popen([sys.executable, os.path.join(ROOT, "vault", "wa_vault.py")], env=env,
                         stdout=log_file, stderr=subprocess.STDOUT)
try:
    for _ in range(100):
        try:
            request(PROXY, "GET", "/status")
            request(ADMIN, "GET", "/")
            break
        except OSError:
            time.sleep(0.05)

    # --- refuses to start without a real admin token
    weak = subprocess.run([sys.executable, os.path.join(ROOT, "vault", "wa_vault.py")],
                          env=dict(env, WA_VAULT_ADMIN_TOKEN="short", WA_VAULT_PROXY_PORT=str(free_port()),
                                   WA_VAULT_ADMIN_PORT=str(free_port())), capture_output=True, timeout=10)
    ok(weak.returncode == 2, "a short admin token is refused at start")

    # --- nothing configured: clear refusals, no upstream call
    status, payload = request(PROXY, "POST", "/opencode-go/v1/chat/completions", {"model": "m"},
                              {"Authorization": "Bearer wa-vault-brokered"})
    ok(status == 401 and b"vault_credential_absent" in payload, "absent key is a 401 naming the vault page")
    ok(not seen, "an absent key makes no upstream call")

    # --- the admin API needs the token
    for method, path in (("GET", "/api/status"), ("POST", "/api/opencode-go/key"), ("DELETE", "/api/opencode-go/key")):
        status, _ = admin(method, path, {"key": "x"}, token=None)
        ok(status == 401, "%s %s without the token is refused" % (method, path))
        status, _ = admin(method, path, {"key": "x"}, token="wrong" * 10)
        ok(status == 401, "%s %s with a wrong token is refused" % (method, path))
    status, payload = admin("GET", "/")
    ok(status == 200 and b"wa-vault" in payload, "the page itself is served")

    # --- store the opencode key; it is used and never returned
    status, payload = admin("POST", "/api/opencode-go/key", {"key": " " + OPENCODE_KEY + " "})
    ok(status == 200 and json.loads(payload)["providers"]["opencode-go"]["configured"], "the key is stored")
    no_secret(payload, "the store answer")
    status, payload = admin("POST", "/api/opencode-go/key", {"key": "two words"})
    ok(status == 400, "a key with whitespace inside is refused")
    with open(os.path.join(data_dir, "vault.json")) as handle:
        ok(OPENCODE_KEY not in handle.read(), "vault.json never holds the key")
    key_file = os.path.join(data_dir, "keys", "opencode-go.key")
    with open(key_file) as handle:
        ok(handle.read().strip() == OPENCODE_KEY, "the trimmed key is opencode-go.key, one line")
    ok(os.name != "posix" or (os.stat(key_file).st_mode & 0o777) == 0o600, "and the key file is private (600)")
    if os.name == "posix":
        ok(os.stat(os.path.join(data_dir, "vault.json")).st_mode & 0o777 == 0o600, "the store is mode 600")
    else:
        print("SKIP Unix mode enforcement on Windows; fixture does not prove ACL isolation")

    seen.clear()
    status, payload = request(PROXY, "POST", "/opencode-go/v1/chat/completions", {"model": "m1"}, {
        "Authorization": "Bearer wa-vault-brokered", "Content-Type": "application/json",
        "x-opencode-session": "sess-1", "Host": "localhost:%d" % PROXY, "X-Forwarded-Host": "evil.example",
        "Cookie": "c=1"})
    ok(status == 200 and json.loads(payload)["echo"]["model"] == "m1", "a request reaches opencode through the vault")
    path, headers = seen[-1]
    lower = {k.lower(): v for k, v in headers.items()}
    ok(lower.get("authorization") == "Bearer " + OPENCODE_KEY, "the upstream receives the stored key")
    ok("wa-vault-brokered" not in json.dumps(headers), "the placeholder never reaches the upstream")
    ok(lower.get("x-opencode-session") == "sess-1", "the session header is forwarded")
    ok(lower.get("host", "").startswith("127.0.0.1"), "the caller's Host header is not forwarded")
    ok("x-forwarded-host" not in lower and "cookie" not in lower, "forwarding/cookie headers are dropped")
    no_secret(payload, "the proxied answer")

    status, payload = admin("POST", "/api/opencode-go/test")
    ok(status == 200 and json.loads(payload)["test"]["ok"] and "2 models" in json.loads(payload)["test"]["detail"],
       "the admin test calls the upstream with the stored key")
    no_secret(payload, "the test answer")

    # --- generation CAS, operator origin and pinned-request refusal
    current=json.loads(admin('GET','/api/status')[1])['providers']['opencode-go']
    raw_headers={'X-Vault-Token':ADMIN_TOKEN,'Content-Type':'application/json'}
    stale={'key':'synthetic-replacement','expected_generation':'absent','operation':str(uuid.uuid4())}
    status,payload=request(ADMIN,'POST','/api/opencode-go/key',stale,raw_headers)
    ok(status==409,'stale operator save refused')
    status,_=request(ADMIN,'POST','/api/opencode-go/key',dict(stale,expected_generation=current['generation']),dict(raw_headers,Origin='http://evil.invalid'))
    ok(status==401,'foreign origin refused even with token')
    status,_=request(ADMIN,'POST','/api/opencode-go/key',dict(stale,expected_generation=current['generation']),dict(raw_headers,**{'X-Vault-Instance':'wrong-vault'}))
    ok(status==401,'foreign vault identity refused even with token')
    proxy_identity=json.loads(request(PROXY,'GET','/status')[1])['vault_id']
    ok(json.loads(request(ADMIN,'GET','/identity')[1])['vault_id']==proxy_identity,'proxy/operator public identity binds the same durable vault')
    before_count=len(seen)
    status,_=request(PROXY,'POST','/opencode-go/v1/chat/completions',{'model':'m1'},{'X-Wa-Vault-Generation':'stale'})
    ok(status==409 and len(seen)==before_count,'pinned stale generation sends nothing upstream')
    operation=str(uuid.uuid4())
    status,payload=request(ADMIN,'POST','/api/opencode-go/key',dict(stale,key=REPLACEMENT_KEY,expected_generation=current['generation'],operation=operation),raw_headers)
    after=json.loads(admin('GET','/api/status')[1])['providers']['opencode-go']
    ok(status==200 and after['operation']==operation and after['generation']!=current['generation'],'exact operation/generation readback reconciles commit')
    old_count=len(seen)
    stale_status,_=request(PROXY,'POST','/opencode-go/v1/chat/completions',{'model':'m1'},{'X-Wa-Vault-Generation':current['generation']})
    ok(stale_status==409 and len(seen)==old_count,'old pinned generation cannot send with replacement account')
    updated_status,updated_payload=request(PROXY,'POST','/opencode-go/v1/chat/completions',{'model':'m1'},{'Authorization':'Bearer wa-vault-brokered','X-Wa-Vault-Generation':after['generation']})
    ok(updated_status==200 and seen[-1][1].get('Authorization')=='Bearer '+REPLACEMENT_KEY,'subsequent request uses the new operator key at fake upstream')
    no_secret(updated_payload,'updated Go response')
    status,_=request(ADMIN,'POST','/api/opencode-go/key',dict(stale,expected_generation=current['generation']),raw_headers)
    ok(status==409,'concurrent loser cannot overwrite winner')
    no_secret(payload,'CAS response')

    # --- no read path, anywhere
    for port, method, path in ((PROXY, "GET", "/status"), (PROXY, "GET", "/opencode-go/key"),
                               (PROXY, "GET", "/api/status"), (PROXY, "GET", "/openai-sub/accounts/me"),
                               (PROXY, "GET", "/opencode-go/v1/../../../data/vault.json"),
                               (ADMIN, "GET", "/api/opencode-go/key"), (ADMIN, "GET", "/vault.json"),
                               (ADMIN, "GET", "/../vault.json")):
        status, payload = request(port, method, path, headers={"X-Vault-Token": ADMIN_TOKEN})
        no_secret(payload, "%s :%s %s" % (method, "proxy" if port == PROXY else "admin", path))
    status, payload = admin("GET", "/api/status")
    no_secret(payload, "the admin status")
    status, _ = request(PROXY, "GET", "/openai-sub/accounts/me")
    ok(status == 404, "there is no ChatGPT route")
    status, _ = request(PROXY, "GET", "/opencode-go/v1/../../backend/wham/usage")
    ok(status == 404, "a dot-dot path is refused")

    # --- disable / enable
    admin("POST", "/api/opencode-go/enabled", {"enabled": False})
    status, payload = request(PROXY, "GET", "/opencode-go/v1/models")
    ok(status == 403 and b"vault_provider_disabled" in payload, "a disabled provider is refused")
    admin("POST", "/api/opencode-go/enabled", {"enabled": True})
    status, _ = request(PROXY, "GET", "/opencode-go/v1/models")
    ok(status == 200, "re-enabled, it works again")
    status, payload = request(PROXY, "GET", "/status")
    state = json.loads(payload)["providers"]
    ok(state["opencode-go"]["configured"] and "openai-sub" not in state, "/status reports presence only, for the one provider")

    # --- SSE streams through
    connection = http.client.HTTPConnection("127.0.0.1", PROXY, timeout=30)
    connection.request("POST", "/opencode-go/v1/stream", body=b"{}", headers={"Content-Type": "application/json"})
    response = connection.getresponse()
    started = time.monotonic()
    first = response.read1(4096)
    first_at = time.monotonic() - started
    rest = response.read()
    connection.close()
    stream = first + rest
    ok(response.status == 200 and stream.count(b"data:") == 3, "the SSE stream arrives whole")
    ok(b"data: {\"n\": 0}" in first and first_at < 0.1, "the first event arrives before the stream ends")

    # --- redirects are not followed (they would carry the credential elsewhere)
    before = len(seen)
    status, _ = request(PROXY, "GET", "/opencode-go/v1/redirect")
    ok(status == 302 and len(seen) == before + 1 and seen[-1][0] == "/go/v1/redirect",
       "an upstream redirect is passed back to the node, never followed")
    before = len(seen)
    for path in ("/openai-sub/codex/responses", "/opencode-go/v1/%2e%2e/keys",
                 "/opencode-go/v1//models", "/opencode-go/v1/./models"):
        status, _ = request(PROXY, "GET", path)
        ok(status == 404 and len(seen) == before, "allowlist refuses " + path)
    status, payload = request(PROXY, "POST", "/opencode-go/v1/chat/completions", b"", {"Content-Length": str(32 * 1024 * 1024 + 1)})
    ok(status == 413 and b"vault_body_too_large" in payload and len(seen) == before, "oversized body refused before credential use")
    # A MODEL REQUEST UP TO 32 MB IS FORWARDED (15/12: a thread with seven screenshots was ~8.5 MB and was refused at
    # 8 MiB on every turn), and one over it is REFUSED READABLY: the client sends the whole body and still gets the
    # 413 - the vault used to close with the body unread, so the client's write died with "Broken pipe" and wa
    # retried as if the network were down (session 3378fedb, 36 attempts).
    try:
        status, _ = request(PROXY, "POST", "/opencode-go/v1/chat/completions", b'{"p": "' + b"x" * (9 * 1024 * 1024) + b'"}')
    except OSError as error:
        status = "%s" % error
    ok(status != 413 and len(seen) == before + 1, "a 9 MB model request is forwarded (status %s)" % status)
    before = len(seen)
    try:
        status, payload = request(PROXY, "POST", "/opencode-go/v1/chat/completions", b"x" * (33 * 1024 * 1024))
        readable = status == 413 and b"vault_body_too_large" in payload
    except OSError as error:
        readable, payload = False, str(error).encode()
    ok(readable and len(seen) == before, "a 33 MB request is read and refused with a 413 the client can read, never a broken pipe (%r)" % payload[:80])

    # --- the CLI's door (/login on the proxy side): no token, write-only, never a value
    status, payload = request(PROXY, "POST", "/login/opencode-go", {"key": "sk-opencode-SECRET-cli-9999"},
                              {"Content-Type": "application/json"})
    SECRETS.append("sk-opencode-SECRET-cli-9999")
    ok(status == 200 and json.loads(payload)["providers"]["opencode-go"]["configured"],
       "/login places the pasted key, replacing the one stored")
    no_secret(payload, "the /login store answer")
    seen.clear()
    request(PROXY, "GET", "/opencode-go/v1/models")
    ok({k.lower(): v for k, v in seen[-1][1].items()}.get("authorization") == "Bearer " + SECRETS[-1],
       "the key pasted in wa chat is the one the next request carries")
    admin("POST", "/api/opencode-go/key", {"key": REPLACEMENT_KEY,
        "expected_generation": json.loads(admin("GET", "/api/status")[1])["providers"]["opencode-go"]["generation"],
        "operation": str(uuid.uuid4())})
    admin("DELETE", "/api/opencode-go/key")
    status, payload = request(PROXY, "POST", "/login/opencode-go", {"key": ""}, {"Content-Type": "application/json"})
    ok(status == 400, "/login refuses an empty first key")
    status, payload = request(PROXY, "POST", "/login/opencode-go", {"key": "sk-opencode-SECRET-cli-9999"}, {"Content-Type": "application/json"})
    ok(status == 200, "/login can store a first key after operator removal")
    no_secret(payload, "the first-key store answer")
    status, payload = request(PROXY, "POST", "/login/opencode-go", {"key": ""}, {"Content-Type": "application/json"})
    ok(status == 400, "/login rejects an empty key without changing the store")
    for method, path in (("GET", "/login"), ("GET", "/login/opencode-go"), ("GET", "/login/openai-sub")):
        status, payload = request(PROXY, method, path)
        no_secret(payload, "%s %s" % (method, path))
    status, _ = request(PROXY, "DELETE", "/login/opencode-go")
    ok(status == 404, "/login cannot delete a key (that stays on the admin page)")
    status,_=admin("POST","/api/opencode-go/key",[])
    ok(status==400,"admin JSON must be an object")
    admin("DELETE", "/api/opencode-go/key")
    first_results=[]
    barrier=threading.Barrier(2)
    def first_login():
        barrier.wait()
        first_results.append(request(PROXY,"POST","/login/opencode-go",{"key":OPENCODE_KEY},{"Content-Type":"application/json"})[0])
    first_threads=[threading.Thread(target=first_login) for _ in range(2)]
    for t in first_threads: t.start()
    for t in first_threads: t.join()
    ok(sorted(first_results)==[200,200],"concurrent pastes both land, one after the other under the store lock")
    with open(os.path.join(data_dir, "keys", "opencode-go.key")) as handle:
        ok(handle.read().strip()==OPENCODE_KEY,"and the key file holds one whole key")

    # --- every /login door is not a browser's, and the whole proxy listener answers only its own Host ------
    # A web page can POST text/plain to loopback with no preflight, always sends Origin or Sec-Fetch-Site,
    # and a DNS-rebound page sends its own name as Host. Each of the four is refused on each door, and after
    # each refusal the stored generations, the store and every key file are exactly what they were.
    import hashlib

    def door_state():
        status = json.loads(request(PROXY, "GET", "/status")[1])
        generations = {name: entry.get("generation") for name, entry in status["providers"].items()}
        generations.update({"mcp/" + name: (entry or {}).get("generation") for name, entry in (status.get("mcp") or {}).items()})
        files = {}
        for directory, _, names in os.walk(data_dir):
            for name in names:
                if name.endswith(".backup") or name.startswith("not-a-"):
                    continue
                path = os.path.join(directory, name)
                with open(path, "rb") as handle:
                    files[os.path.relpath(path, data_dir)] = hashlib.sha256(handle.read()).hexdigest()
        return generations, files

    DOOR_KEY = "sk-door-SECRET-7777777777"
    SECRETS.append(DOOR_KEY)
    doors = (("opencode-go", "/login/opencode-go", {"key": DOOR_KEY}),
             ("anthropic-api", "/login/anthropic-api", {"key": DOOR_KEY}),
             ("anthropic/start", "/login/anthropic/start", {}),
             ("anthropic/finish", "/login/anthropic/finish", {"code": "door-code#door-state"}),
             ("anthropic/use", "/login/anthropic/use", {"account": "door-account"}),
             ("mcp", "/login/mcp/door", {"value": DOOR_KEY, "upstream": base + "/mcp"}))
    refusals = (("text/plain", {"Content-Type": "text/plain;charset=UTF-8"}, 415, "vault_door_json_only"),
                ("Origin", {"Content-Type": "application/json", "Origin": "https://evil.example"}, 403, "vault_door_browser"),
                ("Sec-Fetch-Site", {"Content-Type": "application/json", "Sec-Fetch-Site": "cross-site"}, 403, "vault_door_browser"),
                ("foreign Host", {"Content-Type": "application/json", "Host": "rebound.evil.example:%d" % PROXY}, 403, "vault_door_host"))
    for door, path, body in doors:
        for what, headers, want, code in refusals:
            before = door_state()
            seen.clear()
            status, payload = request(PROXY, "POST", path, body, headers)
            ok(status == want and json.loads(payload).get("error", {}).get("code") == code,
               "door %s refuses %s with %d %s (answered %d)" % (door, what, want, code, status))
            ok(door_state() == before and not seen, "door %s: after the %s refusal no generation or key file changed" % (door, what))
            no_secret(payload, "door %s %s refusal" % (door, what))
        # The control: the same request with the CLI's headers reaches the door (it is the check that refused).
        status, payload = request(PROXY, "POST", path, body, {"Content-Type": "application/json; charset=utf-8"})
        ok(status not in (403, 415), "door %s answers the CLI's request (answered %d)" % (door, status))
        no_secret(payload, "door %s control answer" % door)
    status, payload = request(PROXY, "POST", "/login/opencode-go", {"key": OPENCODE_KEY}, {"Content-Type": "application/json"})
    ok(status == 200, "the opencode key is put back after the door rows")

    # The browser rule covers every route of the proxy listener too: Origin or Sec-Fetch-Site, refused before
    # the body is read and before any credential is used (the /anthropic* routes are in the anthropic rows).
    for method, path, body in (("GET", "/status", None), ("GET", "/opencode-go/v1/models", None),
                               ("POST", "/opencode-go/v1/chat/completions", {"model": "m1"}),
                               ("DELETE", "/mcp/door", None), ("GET", "/no-such-route", None)):
        for header, value in (("Origin", "https://evil.example"), ("Sec-Fetch-Site", "cross-site")):
            seen.clear()
            status, payload = request(PROXY, method, path, body, {"Content-Type": "text/plain;charset=UTF-8", header: value})
            ok(status == 403 and json.loads(payload).get("error", {}).get("code") == "vault_door_browser" and not seen,
               "%s %s carrying %s is refused 403 vault_door_browser, nothing sent upstream (answered %d)" % (method, path, header, status))
    seen.clear()
    status, _ = request(PROXY, "GET", "/opencode-go/v1/models", None, {"Sec-Fetch-Mode": "cors"})
    ok(status == 200 and seen, "Sec-Fetch-Mode alone (node fetch sends it) is not a browser header: the route answers")

    # The Host rule covers every route of the proxy listener, not only /login, and runs before the 404.
    for method, path, body in (("GET", "/status", None), ("GET", "/opencode-go/v1/models", None),
                               ("POST", "/opencode-go/v1/chat/completions", {"model": "m1"}),
                               ("DELETE", "/mcp/door", None), ("GET", "/no-such-route", None)):
        seen.clear()
        status, payload = request(PROXY, method, path, body, {"Content-Type": "application/json",
                                                               "Host": "rebound.evil.example:%d" % PROXY})
        ok(status == 403 and json.loads(payload).get("error", {}).get("code") == "vault_door_host" and not seen,
           "%s %s with a rebound Host is refused, nothing sent upstream" % (method, path))
        status, _ = request(PROXY, method, path, body, {"Content-Type": "application/json", "Host": "127.0.0.1:%d" % free_port()})
        ok(status == 403 and not seen, "%s %s with the loopback name on another port is refused" % (method, path))
    status, _ = request(PROXY, "GET", "/opencode-go/v1/models", None, {"Host": "[::1]:%d" % PROXY})
    ok(status == 200, "the [::1] spelling of the listener's Host is answered")
    status, _ = request(PROXY, "GET", "/opencode-go/v1/models", None, {"Host": "wa-vault.test:%d" % PROXY})
    ok(status == 200, "a Host named in WA_VAULT_PROXY_HOSTS is answered (case and spaces ignored)")
    status, _ = request(PROXY, "GET", "/status", None, {"Host": "wa-vault.test:%d" % free_port()})
    ok(status == 403, "WA_VAULT_PROXY_HOSTS names exact Host values: another port is still refused")

    # --- migration runs only with private synthetic files and real fixture HTTP
    spec=importlib.util.spec_from_file_location('migration',os.path.join(ROOT,'scripts','migrate-go-vault.py'))
    migration=importlib.util.module_from_spec(spec);spec.loader.exec_module(migration)
    with tempfile.TemporaryDirectory(prefix='wa-migration-fixture-') as directory:
        from pathlib import Path
        source=Path(directory)/'env';journal=Path(directory)/'journal.json'
        source.write_text('OPENCODE_GO_API_KEY='+OPENCODE_KEY+'\nUNRELATED=keep\nWASM_AGENT_OPENAI_SUB_VAULT_URL=native\n',encoding='utf-8')
        args=argparse.Namespace(env_file=str(source),vault_url='http://127.0.0.1:'+str(PROXY),admin_url='http://127.0.0.1:'+str(ADMIN),journal=str(journal),node_url=None,confirm_go_source=True,check=True,apply=False,reconcile=False)
        check=migration.execute(args,environ={})
        ok(check['variable']=='OPENCODE_GO_API_KEY' and check['present'],'migration check reports effective variable without values')
        no_secret(json.dumps(check),'migration check')
        args.check=False;args.apply=True
        real_request=migration.request
        def foreign_identity(url,*a,**kw):
            if url.endswith('/identity'): return {'vault_id':'foreign-vault'}
            return real_request(url,*a,**kw)
        try: migration.execute(args,environ={},token=ADMIN_TOKEN,http=foreign_identity);blocked=False
        except ValueError: blocked=True
        ok(blocked and not journal.exists(),'foreign operator vault identity refuses migration before any credential write')
        try: migration.execute(args,environ={},token=ADMIN_TOKEN);blocked=False
        except ValueError: blocked=True
        ok(blocked and not journal.exists(),'migration refuses an already configured vault without overwrite')
        admin('DELETE','/api/opencode-go/key')
        original_http=migration.request
        def ambiguous_http(url,*a,**kw):
            result=original_http(url,*a,**kw)
            if url.endswith('/api/opencode-go/key') and a and a[0]=='POST': raise OSError('synthetic lost write response')
            return result
        try: migration.execute(args,environ={},token=ADMIN_TOKEN,http=ambiguous_http);unknown=False
        except OSError: unknown=True
        ok(unknown and json.loads(journal.read_text())['phase']=='sending' and OPENCODE_KEY in source.read_text() and 'WASM_AGENT_OPENCODE_GO_VAULT_URL=' not in source.read_text(),'unknown credential write retains legacy source and has durable no-replay journal')
        args.apply=False;args.reconcile=True
        try: migration.execute(args,environ={},token=ADMIN_TOKEN);held=False
        except ValueError: held=True
        ok(held,'reconciliation requires effective node routing before retirement')
        ok(OPENCODE_KEY in source.read_text() and 'WASM_AGENT_OPENCODE_GO_VAULT_URL=' in source.read_text(),'apply retains plaintext until node route readback')
        no_secret(journal.read_text(),'migration journal')
        record=json.loads(journal.read_text())
        args.apply=False;args.reconcile=True;args.node_url='http://127.0.0.1:1'
        original=migration.request
        def wrong_route(url,*a,**kw):
            if url.startswith(args.node_url): return {'providers':[{'id':'opencode-go','source':'vault','vault_url':args.vault_url,'generation':'stale'}]}
            return original(url,*a,**kw)
        try: migration.execute(args,environ={},token=ADMIN_TOKEN,http=wrong_route);held=False
        except ValueError: held=True
        ok(held and OPENCODE_KEY in source.read_text(),'wrong node generation cannot retire legacy entry')
        def route_http(url,*a,**kw):
            if url.startswith(args.node_url): return {'providers':[{'id':'opencode-go','source':'vault','vault_url':args.vault_url,'vault_id':record['vault_id'],'generation':record['generation']}]}
            return original(url,*a,**kw)
        retired=migration.execute(args,environ={},token=ADMIN_TOKEN,http=route_http)
        ok(OPENCODE_KEY not in source.read_text() and 'UNRELATED=keep' in source.read_text() and 'WASM_AGENT_OPENAI_SUB_VAULT_URL=native' in source.read_text(),'retirement follows exact node route/generation and preserves unrelated/native subscription config')
        drift=Path(directory)/'drift.env';drift_journal=Path(directory)/'drift-journal.json'
        drift.write_text('OPENCODE_GO_API_KEY='+OPENCODE_KEY+'\nUNRELATED=keep\n',encoding='utf-8')
        drift_record=dict(record,source_path=str(drift),source_stamp=migration.stamp(drift),phase='awaiting_node_route')
        drift_journal.write_text(json.dumps(drift_record),encoding='utf-8')
        drift.write_text(drift.read_text()+'CONCURRENT=retain\n',encoding='utf-8')
        drift_args=argparse.Namespace(**vars(args));drift_args.env_file=str(drift);drift_args.journal=str(drift_journal)
        try:migration.execute(drift_args,environ={},token=ADMIN_TOKEN,http=route_http);held=False
        except ValueError:held=True
        ok(held and OPENCODE_KEY in drift.read_text() and 'CONCURRENT=retain' in drift.read_text(),'concurrent source edit refuses retirement without losing unrelated config')
        ok(migration.effective('OPENCODE_GO_API_KEY=file\nWASM_AGENT_LLM_API_KEY=first\n',{'OPENAI_API_KEY':'generic'})[:2]==('WASM_AGENT_LLM_API_KEY','first'),'effective aliases match per-variable process-over-file then route precedence')
        seen.clear()
        admin('POST','/api/opencode-go/enabled',{'enabled':True})
        request(PROXY,'POST','/opencode-go/v1/chat/completions',{'model':'m1'},{'Authorization':'Bearer wa-vault-brokered','X-Wa-Vault-Generation':record['generation']})
        ok(seen[-1][1].get('Authorization')=='Bearer '+OPENCODE_KEY,'migrated generation reaches fake upstream without placeholder')
        # Existing journals cannot re-send a credential write.
        args.reconcile=False;args.apply=True
        try: migration.execute(args,environ={},token=ADMIN_TOKEN);blocked=False
        except ValueError: blocked=True
        ok(blocked,'existing migration journal refuses effect replay')

    # Optional legacy scripted-reader compatibility, private native source + standalone embedding.
    if len(sys.argv)>1:
        SECRETS.append('sk-login-test-SECRET-4242')
        for embedded in (False,True):
            admin('DELETE','/api/opencode-go/key')
            home=os.path.join(data_dir,'lua-embedded' if embedded else 'lua-source');os.makedirs(home,exist_ok=True)
            clean={k:v for k,v in os.environ.items() if not k.startswith(('WA_','WASM_AGENT_','OPENAI_','OPENCODE_','PI_'))}
            clean.update(WASM_AGENT_HOME=home,WASM_AGENT_VAULT_URL='http://127.0.0.1:'+str(PROXY),WA_SCRIPT=os.path.join(ROOT,'scripts','test-vault-login.lua'))
            if not embedded: clean['WASM_AGENT_LUA_ROOT']=ROOT
            result=subprocess.run([os.path.abspath(sys.argv[1]),'--db',os.path.join(home,'fixture.db')],cwd=home,env=clean,capture_output=True,timeout=30)
            ok(result.returncode==0,'legacy scripted reader compatibility '+('embedded' if embedded else 'source'))
            no_secret(result.stdout,'legacy scripted reader stdout')
            no_secret(result.stderr,'legacy scripted reader diagnostics')

    # --- the release signing key is not a read path either -------------------------------------------
    # Same rule as every credential above, on the routes that were added for signed releases: the proxy
    # the agents use has no route for any of them, and the only time the seed leaves the process is the
    # ONE backup - after which no answer carries it, which is what the SECRETS list now includes.
    release_routes = (("GET", "/api/release-signing", None),
                      ("POST", "/api/release-signing/key", {}),
                      ("POST", "/api/release-signing/sign", {"sha256": "22" * 32}),
                      ("POST", "/api/release-signing/backup", {}))
    for method, path, body in release_routes:
        status, payload = request(PROXY, method, path, body, {"Content-Type": "application/json"})
        ok(status == 404, 'the proxy has no route for %s %s' % (method, path))
    admin("POST", "/api/release-signing/key", {})
    status, payload = admin("POST", "/api/release-signing/sign", {"sha256": "22" * 32})
    ok(status == 200 and b"signature" in payload, 'the admin signs a digest')
    no_secret(payload, 'the signing answer')
    backup_path = os.path.join(data_dir, 'release-signing.backup')
    status, payload = admin("POST", "/api/release-signing/backup", {"path": backup_path})
    ok(status == 200, 'the one backup is written to the named file')
    no_secret(payload, 'the backup answer (file form)')
    with open(backup_path, encoding='ascii') as handle:
        SECRETS.append(handle.read().strip())      # the seed: no answer may ever carry it again
    status, payload = admin("POST", "/api/release-signing/backup", {})
    ok(status == 409, 'a second backup is refused')
    no_secret(payload, 'the refused second backup')
    status, payload = admin("GET", "/api/release-signing")
    ok(status == 200 and b"public_key" in payload, 'the status route answers the public half')
    no_secret(payload, 'the release-signing status')

    admin("DELETE", "/api/opencode-go/key")
    status, _ = request(PROXY, "GET", "/opencode-go/v1/models")
    ok(status == 401, "a removed key is refused")
    with open(os.path.join(data_dir, "vault.json")) as handle:
        ok("sk-opencode-SECRET" not in handle.read(), "a removed key is gone from the store")

    # --- the CA bundle the machine names: checked, not silently skipped (review r1, item 2) ----------
    # Python's HTTPSConnection honours SSL_CERT_FILE/SSL_CERT_DIR through OpenSSL's default verify
    # paths, and OpenSSL silently SKIPS a file it cannot read: the handshake then fails as a verify
    # error and the operator is told the upstream is unreachable. These checks are the difference
    # between "the CA is wrong" and "the network is wrong", measured against a real TLS upstream
    # presenting the scratch CA from rust/wa-tls/fixtures/scratch-tls.
    fixtures = os.path.join(ROOT, "rust", "wa-tls", "fixtures", "scratch-tls")
    for name in ("server.pem", "server.key", "ca.pem"):
        ok(os.path.exists(os.path.join(fixtures, name)), "the scratch TLS fixture %s is present" % name)
    tls_port = free_port()
    tls_upstream = ThreadingHTTPServer(("127.0.0.1", tls_port), Upstream)
    tls_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls_context.load_cert_chain(os.path.join(fixtures, "server.pem"), os.path.join(fixtures, "server.key"))
    tls_upstream.socket = tls_context.wrap_socket(tls_upstream.socket, server_side=True)
    threading.Thread(target=tls_upstream.serve_forever, daemon=True).start()
    tls_base = "https://127.0.0.1:%d/go/v1" % tls_port

    def start_tls_vault(extra):
        proxy, admin_port = free_port(), free_port()
        directory = tempfile.mkdtemp(prefix="wa-vault-tls-")
        environment = dict(clean_env, WA_VAULT_ADMIN_TOKEN=ADMIN_TOKEN, WA_VAULT_DATA=directory,
                           WA_VAULT_PROXY_PORT=str(proxy), WA_VAULT_ADMIN_PORT=str(admin_port),
                           WA_VAULT_BIND="127.0.0.1", WA_VAULT_OPENCODE_BASE=tls_base,
                           PYTHONDONTWRITEBYTECODE="1")
        environment.pop("SSL_CERT_FILE", None)
        environment.pop("SSL_CERT_DIR", None)
        environment.update(extra)
        log = tempfile.TemporaryFile()
        process = subprocess.Popen([sys.executable, os.path.join(ROOT, "vault", "wa_vault.py")],
                                   env=environment, stdout=log, stderr=subprocess.STDOUT)
        for _ in range(100):
            try:
                request(proxy, "GET", "/status")
                break
            except OSError:
                time.sleep(0.05)
        generation = json.loads(request(admin_port, "GET", "/api/status",
                                        headers={"X-Vault-Token": ADMIN_TOKEN})[1])["providers"]["opencode-go"]["generation"]
        stored, _ = request(admin_port, "POST", "/api/opencode-go/key",
                            {"key": OPENCODE_KEY, "expected_generation": generation, "operation": str(uuid.uuid4())},
                            {"X-Vault-Token": ADMIN_TOKEN, "Content-Type": "application/json"})
        ok(stored == 200, "the key is stored in the tls vault")
        return process, proxy

    def through(proxy):
        return request(proxy, "POST", "/opencode-go/v1/chat/completions", {"model": "m1"},
                       {"Authorization": "Bearer wa-vault-brokered", "Content-Type": "application/json"})

    process, proxy = start_tls_vault({"SSL_CERT_FILE": os.path.join(fixtures, "ca.pem")})
    try:
        status, payload = through(proxy)
        ok(status == 200, "SSL_CERT_FILE naming the CA reaches an https upstream (answered %d)" % status)
        no_secret(payload, "the tls upstream answer")
    finally:
        process.terminate()
        process.wait(timeout=10)

    process, proxy = start_tls_vault({"SSL_CERT_FILE": "/nonexistent/wa-vault/typo.pem"})
    try:
        status, payload = through(proxy)
        ok(status == 502 and b"vault_ca_unreadable" in payload,
           "an unreadable SSL_CERT_FILE is a named refusal, not a verify failure (answered %d)" % status)
        ok(b"/nonexistent/wa-vault/typo.pem" in payload, "and the refusal names the path")
    finally:
        process.terminate()
        process.wait(timeout=10)

    without_certificate = os.path.join(data_dir, "not-a-certificate.pem")
    with open(without_certificate, "w") as handle:
        handle.write("this file is not a certificate\n")
    process, proxy = start_tls_vault({"SSL_CERT_FILE": without_certificate})
    try:
        status, payload = through(proxy)
        ok(status == 502 and b"vault_ca_without_certificate" in payload,
           "a bundle with no certificate is named as such (answered %d)" % status)
    finally:
        process.terminate()
        process.wait(timeout=10)

    process, proxy = start_tls_vault({"SSL_CERT_DIR": "/nonexistent/wa-vault/certs"})
    try:
        status, payload = through(proxy)
        ok(status == 502 and b"vault_ca_unreadable" in payload,
           "an unreadable SSL_CERT_DIR is a named refusal (answered %d)" % status)
        ok(b"/nonexistent/wa-vault/certs" in payload, "and it names the directory")
    finally:
        process.terminate()
        process.wait(timeout=10)
    tls_upstream.shutdown()

    log_file.seek(0)
    no_secret(log_file.read(), "the vault's own log")
finally:
    child.terminate()
    child.wait(timeout=10)
    upstream.shutdown()

print("%d checks, %d failed, %d skipped" % (checks, failures, 0 if os.name == "posix" else 1))
sys.exit(1 if failures else 0)
