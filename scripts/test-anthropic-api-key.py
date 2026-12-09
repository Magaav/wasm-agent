#!/usr/bin/env python3
"""The Anthropic API-KEY route end to end, offline: wa-vault -> a stub api.anthropic.com -> a real wa turn.

Nothing here reaches Anthropic. The REAL vault service (vault/wa_vault.py, the file the wa-vault.service unit
runs) is imported in this process with its Anthropic base pointed at a local stub, and every wa process gets a
scratch HOME and WASM_AGENT_HOME.

What it pins (mission anthropic-api-is-a-provider):

  * the vault's key route: a pasted key is stored trimmed (a fixture key that ends in a newline), 0600, and no
    answer, log line or wa output ever carries it;
  * the forward route: x-api-key and anthropic-version are set by the VAULT, every inbound auth header is
    dropped, an anthropic-beta on this route is refused by name, and a route with no key answers 401 without
    sending anything upstream;
  * a real turn: exactly claude-haiku-5-5, streamed, wa's own system prompt with NO Claude Code prefix, one
    tool (run), the adapter's cache breakpoints, round 2 replaying the tool result - and NOT ONE subscription
    header on any request;
  * the two named refusals, each answered in ONE request: 401 -> anthropic_api_key_refused (naming /login),
    400 billing_error -> anthropic_api_balance_exhausted;
  * the spend: the reply's cache-read and cache-write tokens are recorded and priced, and a daily ceiling in
    dollars refuses the next turn by name while the turn already running finished.

Usage: WA_BIN=<wa> python3 scripts/test-anthropic-api-key.py   (exit 0 = every check passed)
"""
import http.client
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
checks = 0
failures = 0


def ok(condition, label):
    global checks, failures
    checks += 1
    if not condition:
        failures += 1
        print("FAIL " + label, flush=True)


SECRETS = set()
KEY = "sk-ant-api03-fixture-KEY-0001"
messages_calls = []       # (headers, body) of every /v1/messages request the stub received
mode = {"reply": "turn"}  # turn | refuse_401 | refuse_billing


def secret(value):
    SECRETS.add(value)
    return value


class Stub(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, value):
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def sse(self, events):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        for event in events:
            self.wfile.write(("event: " + event["type"] + "\n").encode())
            self.wfile.write(("data: " + json.dumps(event) + "\n\n").encode())
            self.wfile.flush()
        self.close_connection = True

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        if not self.path.endswith("/v1/messages"):
            return self.reply(404, {"error": "no route " + self.path})
        messages_calls.append((dict((k.lower(), v) for k, v in self.headers.items()), body))
        if mode["reply"] == "refuse_401":
            return self.reply(401, {"type": "error", "error": {
                "type": "authentication_error", "message": "invalid x-api-key"}})
        if mode["reply"] == "refuse_billing":
            return self.reply(400, {"type": "error", "error": {
                "type": "invalid_request_error", "message": "Your credit balance is too low to access the API"}})
        had_result = any(isinstance(message.get("content"), list) and any(
            isinstance(block, dict) and block.get("type") == "tool_result" for block in message["content"])
            for message in body.get("messages", []))
        usage = {"input_tokens": 10, "output_tokens": 1,
                 "cache_read_input_tokens": 777 if had_result else 0,
                 "cache_creation_input_tokens": 55 if had_result else 900}
        start = {"type": "message_start", "message": {"id": "msg_%d" % len(messages_calls), "type": "message",
                 "role": "assistant", "model": body.get("model"), "content": [], "usage": usage}}
        if not had_result:
            return self.sse([start,
                {"type": "content_block_start", "index": 0,
                 "content_block": {"type": "tool_use", "id": "toolu_stub1", "name": "run", "input": {}}},
                {"type": "content_block_delta", "index": 0,
                 "delta": {"type": "input_json_delta", "partial_json": "{\"code\": \"return 'stub-ran' "}},
                {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": "\"}"}},
                {"type": "content_block_stop", "index": 0},
                {"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 9}},
                {"type": "message_stop"}])
        return self.sse([start,
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "stub "}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "answer"}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 2}},
            {"type": "message_stop"}])

    def do_GET(self):
        if self.path.endswith("/v1/models"):
            return self.reply(200, {"data": [{"id": "claude-haiku-5-5"}]})
        return self.reply(404, {"error": "no route " + self.path})


def serve(handler):
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    server.daemon_threads = True
    server.handle_error = lambda request, address: None
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def call(port, method, path, body=None, headers=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    payload = json.dumps(body).encode() if body is not None else None
    connection.request(method, path, body=payload,
                       headers=dict({"Content-Type": "application/json"}, **(headers or {})))
    response = connection.getresponse()
    data = response.read()
    connection.close()
    return response.status, data


def carries_secret(text):
    return [value for value in SECRETS if value and value in text]


def main():
    scratch = tempfile.mkdtemp(prefix="anthropic-api-key-")
    try:
        return run(scratch)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def run(scratch):
    stub = serve(Stub)
    stub_url = "http://127.0.0.1:%d" % stub.server_address[1]

    # ---- the real vault, its data in the scratch, its Anthropic base at the stub -------------------
    os.environ["WA_VAULT_DATA"] = os.path.join(scratch, "vault-data")
    os.environ["WA_VAULT_ADMIN_TOKEN"] = "fixture-admin-token"
    spec = importlib.util.spec_from_file_location("wa_vault_under_test", os.path.join(ROOT, "vault", "wa_vault.py"))
    vault = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(vault)
    vault.ANTHROPIC_BASE = stub_url
    logged = []
    vault.log = lambda message: logged.append(message)
    os.makedirs(vault.DATA_DIR, mode=0o700, exist_ok=True)
    proxy = vault.serve(0, vault.ProxyHandler, "proxy", "127.0.0.1")
    proxy.handle_error = lambda request, address: None
    threading.Thread(target=proxy.serve_forever, daemon=True).start()
    vport = proxy.server_address[1]
    answers = []

    # ---- 1. the vault: no key yet ------------------------------------------------------------------
    status, raw = call(vport, "GET", "/status")
    answers.append(raw.decode())
    listed = json.loads(raw)["providers"]
    ok("anthropic-api" in listed and listed["anthropic-api"]["configured"] is False,
       "the vault lists an anthropic-api route and it has no key yet")
    before = len(messages_calls)
    status, raw = call(vport, "POST", "/anthropic-api/v1/messages", {"model": "claude-haiku-5-5", "max_tokens": 1, "messages": []})
    answers.append(raw.decode())
    refused = json.loads(raw)["error"]
    ok(status == 401 and refused["code"] == "vault_credential_absent",
       "a route with no key answers 401 vault_credential_absent: %d %s" % (status, refused))
    ok("/login" in refused["message"], "and its sentence names /login: " + refused["message"])
    ok(len(messages_calls) == before, "and nothing was sent upstream")

    # ---- 2. the /login door: a pasted key, trimmed, stored once ------------------------------------
    secret(KEY)
    status, raw = call(vport, "POST", "/login/anthropic-api", {"key": "  " + KEY + "\r\n"})
    answers.append(raw.decode())
    ok(status == 200, "the /login door stores a pasted key (got %d %s)" % (status, raw[:200]))
    entry = json.loads(raw)["providers"]["anthropic-api"]
    ok(entry["configured"] is True and entry["enabled"] is True, "and the status says configured and enabled")
    key_file = os.path.join(vault.KEYS_DIR, "anthropic-api.key")
    stored = open(key_file, "rb").read()
    ok((os.stat(key_file).st_mode & 0o777) == 0o600, "the key is a 0600 key file in the vault")
    ok(stored.strip() == KEY.encode() and b"\r" not in stored,
       "the pasted key was stored trimmed: %r" % stored)
    ok(not carries_secret(raw.decode()), "the /login answer never carries the key")
    ok(not any(KEY in line for line in logged), "and no vault log line carries it")
    # THE WHOLE PROXY IS NOT A BROWSER'S: a page's no-preflight text/plain POST carries Origin (and
    # Sec-Fetch-Site), and the vault must not spend the credential on a request the page wrote.
    for header, value in (("Origin", "https://evil.example"), ("Sec-Fetch-Site", "cross-site")):
        before = len(messages_calls)
        status, raw = call(vport, "POST", "/anthropic-api/v1/messages", {"model": "m", "max_tokens": 1, "messages": []},
                           {"Content-Type": "text/plain;charset=UTF-8", header: value})
        ok(status == 403 and json.loads(raw)["error"]["code"] == "vault_door_browser" and len(messages_calls) == before,
           "/anthropic-api/v1/messages carrying %s is refused 403 vault_door_browser, nothing sent upstream (answered %d)" % (header, status))

    # ---- 3. the forward route: the key, the version, and nothing the caller sent --------------------
    before = len(messages_calls)
    status, raw = call(vport, "POST", "/anthropic-api/v1/messages",
                       {"model": "claude-haiku-5-5", "max_tokens": 1, "messages": [{"role": "user", "content": "hi"}]},
                       {"Authorization": "Bearer wa-vault-brokered", "x-api-key": "wa-vault-brokered"})
    answers.append(raw.decode())
    sent = messages_calls[-1][0] if len(messages_calls) > before else {}
    ok(status == 200 and sent.get("x-api-key") == KEY, "the vault sets x-api-key from its own key file")
    ok("authorization" not in sent, "the caller's Authorization header is dropped: " + str(sorted(sent)))
    ok(sent.get("anthropic-version") == "2023-06-01", "the vault sets the API version")
    ok("wa-vault-brokered" not in json.dumps(sent), "the placeholder never reaches the upstream")

    before = len(messages_calls)
    status, raw = call(vport, "POST", "/anthropic-api/v1/messages",
                       {"model": "claude-haiku-5-5", "max_tokens": 1, "messages": []},
                       {"anthropic-beta": "oauth-2025-04-20"})
    answers.append(raw.decode())
    ok(status == 400 and json.loads(raw)["error"]["code"] == "vault_subscription_header",
       "a subscription beta on this route is refused by name: %d %s" % (status, raw[:200]))
    ok(len(messages_calls) == before, "and nothing is sent")

    # ---- 4. a real turn -----------------------------------------------------------------------------
    binary = os.environ.get("WA_BIN") or shutil.which("wa")
    if not binary:
        print("FAIL no wa binary (set WA_BIN)")
        return 1

    def env_for(label, **extra):
        home = os.path.join(scratch, "home-" + label)
        os.makedirs(os.path.join(home, ".wasm-agent"), exist_ok=True)
        base = {k: v for k, v in os.environ.items()
                if not k.startswith("WASM_AGENT_") and not k.startswith("WA_VAULT")
                and k not in ("OPENAI_API_KEY", "OPENCODE_GO_API_KEY", "ANTHROPIC_API_KEY")}
        # A row about the route's request shape ("exactly one tool, run"), not routing: its fresh node starts
        # with orchestration off - a new wa chat session otherwise declares route_task too (node default, 08/12).
        base.update({"HOME": home, "WASM_AGENT_HOME": home, "WASM_AGENT_LUA_ROOT": ROOT,
                     "WASM_AGENT_ORCHESTRATION_DEFAULT": "off",
                     "WASM_AGENT_RENDEZVOUS": "", "WASM_AGENT_RELAY": "", "WASM_AGENT_DB": "",
                     "WASM_AGENT_VAULT_URL": "http://127.0.0.1:%d" % vport,
                     "WASM_AGENT_PROVIDER": "anthropic-api"})
        base.update(extra)
        return base

    mode["reply"] = "turn"
    before = len(messages_calls)
    done = subprocess.run([binary, "chat", "--once", "--offline", "say hi", "--db", os.path.join(scratch, "turn.db")],
                          cwd=ROOT, capture_output=True, text=True, timeout=300, env=env_for("turn"))
    out = done.stdout + done.stderr
    turns = messages_calls[before:]
    ok(done.returncode == 0 and len(turns) == 2,
       "one turn = the run call and its answer, two requests (got %d, exit %d):\n%s" % (len(turns), done.returncode, out[-2000:]))
    ok("stub answer" in out, "the streamed answer reaches the chat")
    ok(not carries_secret(out), "the turn never prints the key")
    if turns:
        headers, body = turns[0]
        ok(headers.get("x-api-key") == KEY, "the turn's key is set by the vault, not held by wa")
        ok("authorization" not in headers, "no Authorization header on an api-key request")
        ok(headers.get("anthropic-version") == "2023-06-01", "the anthropic-version header")
        ok("anthropic-beta" not in headers, "no subscription beta: " + str(sorted(headers)))
        ok("x-app" not in headers and "anthropic-dangerous-direct-browser-access" not in headers,
           "no Claude Code identity headers")
        ok(not headers.get("user-agent", "").startswith("claude-cli/"), "and no claude-cli user agent: " + headers.get("user-agent", ""))
        ok(body.get("model") == "claude-haiku-5-5", "the model is claude-haiku-5-5: %s" % body.get("model"))
        ok(body.get("stream") is True, "streamed")
        system = body.get("system") or []
        ok(len(system) == 1, "ONE system block: wa's own, with no Claude Code prefix: %s" % [block.get("text") for block in system])
        ok(self_prefix := all(block.get("text") != "You are Claude Code, Anthropic's official CLI for Claude." for block in system),
           "the subscription's identity prefix is absent")
        ok([tool["name"] for tool in body.get("tools") or []] == ["run"], "exactly one tool, run")
        ok(all(block.get("cache_control") == {"type": "ephemeral"} for block in system),
           "the system block carries the adapter's cache breakpoint")
        ok((body.get("tools") or [{}])[-1].get("cache_control") == {"type": "ephemeral"},
           "and so does the last tool definition")
        ok(body.get("thinking") is None or body.get("thinking") == {"type": "adaptive"},
           "thinking is the API's shape, never pi's marker shape: %s" % body.get("thinking"))
        second_headers, second = turns[-1]
        results = [block for message in second.get("messages", [])
                   for block in (message["content"] if isinstance(message.get("content"), list) else [])
                   if block.get("type") == "tool_result"]
        ok(len(results) == 1 and results[0]["tool_use_id"] == "toolu_stub1",
           "round 2 sends the run result back as the tool_result of that call")
        ok("tool_use" not in json.dumps(second.get("tools")), "the tools are the same definitions, not calls")
        ok(second.get("system") == system, "round 2 sends the same system blocks, byte for byte")

    # ---- 5. /login: the route listed, the key pasted in a secret field, and /model's ids -----------
    login = subprocess.run([binary, "--db", os.path.join(scratch, "login.db")], cwd=ROOT, capture_output=True,
                           text=True, timeout=180,
                           env=env_for("login", WA_SCRIPT=os.path.join(ROOT, "scripts", "lib", "anthropic-api-key-login.lua")))
    login_text = login.stdout + login.stderr
    ok(login.returncode == 0, "the /login row passes:\n" + login_text[-2500:])
    ok(not carries_secret(login_text), "and it never prints the key")

    # ---- 6. the spend: the reply's cache tokens are recorded and priced ----------------------------
    spend = subprocess.run([binary, "--db", os.path.join(scratch, "turn.db")], cwd=ROOT, capture_output=True, text=True,
                           timeout=120, env=env_for("turn", WA_SCRIPT=os.path.join(ROOT, "scripts", "lib", "anthropic-api-key-spend.lua")))
    text = spend.stdout + spend.stderr
    ok(spend.returncode == 0, "the spend row passes:\n" + text[-2000:])
    ok("cache read 777" in text and "cache write" in text, "the day book carries round 2's cache read (777):\n" + text[-1200:])
    ok("$0.0" in text, "and the dollars it cost:\n" + text[-1200:])

    # ---- 7. the ceiling: a new turn is refused, by name --------------------------------------------
    mode["reply"] = "turn"
    before = len(messages_calls)
    done = subprocess.run([binary, "chat", "--once", "--offline", "say hi again", "--db", os.path.join(scratch, "turn.db")],
                          cwd=ROOT, capture_output=True, text=True, timeout=300,
                          env=env_for("turn", WASM_AGENT_SPEND_DAILY_USD="0.0001"))
    out = done.stdout + done.stderr
    ok("anthropic_api_daily_ceiling" in out,
       "at the ceiling the next turn is refused by name:\n" + out[-2000:])
    ok(len(messages_calls) == before, "and no request was sent (the ceiling is local)")

    # ---- 8. the two named refusals -----------------------------------------------------------------
    mode["reply"] = "refuse_401"
    before = len(messages_calls)
    done = subprocess.run([binary, "chat", "--once", "--offline", "say hi", "--db", os.path.join(scratch, "refused.db")],
                          cwd=ROOT, capture_output=True, text=True, timeout=300, env=env_for("refused"))
    out = done.stdout + done.stderr
    ok("anthropic_api_key_refused" in out, "a 401 is anthropic_api_key_refused:\n" + out[-1500:])
    ok("/login" in out, "and it names the door that fixes it")
    ok(len(messages_calls) - before == 1,
       "and it was NOT retried: %d request(s)" % (len(messages_calls) - before))

    mode["reply"] = "refuse_billing"
    before = len(messages_calls)
    done = subprocess.run([binary, "chat", "--once", "--offline", "say hi", "--db", os.path.join(scratch, "broke.db")],
                          cwd=ROOT, capture_output=True, text=True, timeout=300, env=env_for("broke"))
    out = done.stdout + done.stderr
    ok("anthropic_api_balance_exhausted" in out, "a spent balance is anthropic_api_balance_exhausted:\n" + out[-1500:])
    ok(len(messages_calls) - before == 1,
       "and it was NOT retried: %d request(s)" % (len(messages_calls) - before))

    everything = "\n".join(answers + logged)
    ok(not carries_secret(everything), "no vault answer or log line carries the key")
    print("anthropic api key: %d checks, %d failed" % (checks, failures))
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
