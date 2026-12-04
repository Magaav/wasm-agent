-- ESC STOPS A TURN THE SERVED NODE RUNS, THROUGH THE EXACT DOOR THE KEY USES (mission esc-cancel-served).
--
-- scripts/test-turn-cancel-attached.lua pins the composition with host.http STUBBED, so what really goes on
-- the wire and what the node really answers are only as true as the stub (its first stub answered {ok=true}
-- bare, the real host.http answers {status, body}, and every real stop was reported to the reader as a
-- failure). This row closes that seam with a REAL node on a NON-default port: a scratch 'wa serve' (its own
-- WASM_AGENT_HOME under the row's own scratch, free ports, a provider fixture that never answers), a served
-- run that stays running, and then the very call the CLI's Esc makes (lua/core/chat.lua attach ->
-- turn_tail.cancel_on_interrupt -> turn_tail.cancel), with the real host.http and the port picked the way
-- chat.lua picks it (WASM_AGENT_PORT). Verdicts: the reader is told "asked the node to stop this turn", and
-- the NODE settles the run as cancelled.
if not host then error("this row runs under the node (WA_SCRIPT), not plain Lua") end
local json = dofile("lua/vendor/json.lua")
local turn_tail = dofile("lua/core/turn_tail.lua")

local checks = 0
local function ok(value, label)
  checks = checks + 1
  if not value then error(label, 2) end
  print("  ok   " .. label)
end

local function sh(command, timeout)
  local raw = host.exec(command, "", timeout or 60, json.encode({ tool = "bash" }))
  local decoded = json.decode(raw or "{}") or {}
  return tonumber(decoded.code) or 1, tostring(decoded.stdout or ""), tostring(decoded.stderr or "")
end
local function q(s) return string.format("%q", s) end

local lua_root = tostring(host.canonical_path(host.getenv("WASM_AGENT_LUA_ROOT") or ".") or ".")
local runtime = json.decode(host.runtime_info() or "{}") or {}
local binary = host.getenv("WA_FAST_BIN") or host.getenv("WA_TEST_BIN") or host.getenv("WA_BIN")
  or tostring(runtime.binary_path or "")
if binary == "" or not host.canonical_path(binary) then
  print("SKIP esc-cancel-served: no node binary to start a scratch node with (WA_BIN, runtime_info().binary_path)")
  return
end
if not host.executable_on_path("node") or not host.executable_on_path("curl") or not host.executable_on_path("python3") then
  print("SKIP esc-cancel-served: node, curl and python3 are needed (provider fixture, the served run, a free port)")
  return
end
local function free_port()
  local code, out = sh("python3 -c 'import socket;s=socket.socket();s.bind((\"127.0.0.1\",0));"
    .. "print(s.getsockname()[1]);s.close()'")
  local port = code == 0 and tonumber((out:gsub("%s", ""))) or nil
  if not port or port == 8799 then return nil end
  return port
end
local node_port, client_port, mock_port = free_port(), free_port(), free_port()
if not (node_port and client_port and mock_port) then
  print("SKIP esc-cancel-served: no free port")
  return
end

-- The scratch tree: under the scratch the RUNNER gave this row (its own WASM_AGENT_HOME - fast.sh's env contract,
-- "every row gets its own scratch WASM_AGENT_HOME" - else TMPDIR), never derived from the Lua root: under main
-- health the tree itself is ~/.wasm-agent/main-health/tree, so a root built from it sat inside the operator store.
local scratch_base = host.getenv("WASM_AGENT_HOME") or ""
if scratch_base == "" then scratch_base = host.getenv("TMPDIR") or "" end
if scratch_base == "" then
  print("SKIP esc-cancel-served: the runner gave this row no scratch (WASM_AGENT_HOME, TMPDIR)")
  return
end
local root = scratch_base:gsub("/+$", "") .. "/esc-cancel-served-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
local home = root .. "/home"
ok(sh("mkdir -p " .. q(home)) == 0, "the scratch home exists: " .. home)
ok(home:find("/.wasm-agent", 1, true) == nil, "and it is not inside an operator store")

local started = {}
local OWNER = "esc-cancel-served"
local function start(name, argv)
  local receipt = json.decode(host.operation("start", json.encode({ program = "/usr/bin/env", args = argv,
    cwd = lua_root, timeout_seconds = 300, owner = OWNER })) or "{}") or {}
  if receipt.operation_id then started[name] = receipt.operation_id end
  return receipt.operation_id
end
local function stop_all()
  for name, id in pairs(started) do
    started[name] = nil
    pcall(host.operation, "cancel", json.encode({ id = id, owner = OWNER }))
    for _ = 1, 20 do
      local state = json.decode(host.operation("status", json.encode({ id = id, owner = OWNER })) or "{}") or {}
      local s = tostring(state.state)
      if s == "cancelled" or s == "failed" or s == "completed" then break end
      host.sleep(100)
    end
  end
end
local function wait_for(test, seconds)
  for _ = 1, seconds * 10 do
    local value = test()
    if value then return value end
    host.sleep(100)
  end
  return nil
end
local base = "http://127.0.0.1:" .. tostring(node_port)
local function get(path)
  local raw = host.http("GET", base .. path, "{}", "")
  local env = json.decode(raw or "{}") or {}
  return tonumber(env.status), env.body
end
-- The run's own state, asked the way the window asks (no credential: the node's default account, which is
-- also whose run the served chat below is).
local function runs(thread)
  local raw = host.http("POST", base .. "/runs", json.encode({ ["content-type"] = "application/json" }),
    json.encode({ action = "status", thread = thread }))
  local env = json.decode(raw or "{}") or {}
  local okb, body = pcall(json.decode, tostring(env.body or ""))
  return okb and type(body) == "table" and body.runs or {}
end

local function run()
  ok(node_port ~= 8799, "the scratch node is on a NON-default port (" .. node_port .. "), so the default 8799 cannot be what answers")
  ok(start("mock", { "node", lua_root .. "/scripts/mock-provider-silent.cjs", tostring(mock_port) }) ~= nil,
    "the silent provider fixture is started on " .. mock_port)
  ok(start("serve", { "NO_PROXY=127.0.0.1,localhost,::1", "HTTP_PROXY=", "HTTPS_PROXY=", "ALL_PROXY=",
      "WASM_AGENT_HOME=" .. home, "WASM_AGENT_LUA_ROOT=" .. lua_root,
      "WASM_AGENT_RENDEZVOUS=", "WASM_AGENT_RELAY=", "WASM_AGENT_MANAGED=0",
      "WASM_AGENT_LLM_BASE_URL=http://127.0.0.1:" .. tostring(mock_port),
      "WASM_AGENT_LLM_API_KEY=test-only", "WASM_AGENT_LLM_MODEL=fixture", "WASM_AGENT_WORKERS_MAX=4",
      binary, "--db", home .. "/memory.db", "serve", "--port", tostring(node_port),
      "--client-port", tostring(client_port), "--ui", lua_root .. "/ui" }) ~= nil,
    "a scratch node is served on " .. node_port)
  ok(wait_for(function() return get("/health") == 200 end, 30), "and it answers /health")

  -- A served run that stays running: the provider sends headers and then nothing.
  local thread = "esc-served-" .. tostring(math.random(100000, 999999))
  ok(start("chat", { "curl", "-sN", "-m", "120", "-o", root .. "/chat.sse", "-X", "POST",
      "-H", "content-type: application/json", "-H", "accept: text/event-stream",
      "-d", json.encode({ text = "answer with the literal text RUN-MARKER-SILENT-BODY", thread = thread }),
      base .. "/chat" }) ~= nil, "a served run is started in conversation " .. thread)
  local run_id = wait_for(function()
    for _, r in ipairs(runs(thread)) do if r.state == "running" then return tonumber(r.run_id) end end
  end, 20)
  ok(run_id ~= nil, "the node reports it running, run " .. tostring(run_id))

  -- THE ESC: the tail has drawn this run's id, one pending interrupt, and the exact call chat.lua makes
  -- (turn_tail.cancel_on_interrupt(view, agent.session_id, tail_state, input)) - the CLI's session id IS
  -- the conversation the node runs. Only the port is named, because this node is not on 8799.
  local answer
  local real_cancel = turn_tail.cancel
  turn_tail.cancel = function(...) answer = real_cancel(...); return answer end
  local drawn = {}
  local view = { line = function(_, text) drawn[#drawn + 1] = text end, live = true }
  local made = 0
  local input = { interrupt = function() made = made + 1; if made > 1 then return nil end; return 0x1b, 1000 end }
  -- The port exactly as chat.lua picks it: WASM_AGENT_PORT, the node this run is on.
  local real_getenv = host.getenv
  host.getenv = function(key) if key == "WASM_AGENT_PORT" then return tostring(node_port) end return real_getenv(key) end
  local asked = turn_tail.cancel_on_interrupt(view, thread, { cursor = 1, run_id = run_id }, input,
    { port = tonumber(host.getenv("WASM_AGENT_PORT")) })
  host.getenv = real_getenv
  turn_tail.cancel = real_cancel
  print("  evidence: cancel answer seen by the CLI = " .. json.encode(answer or {}))
  print("  evidence: line the reader is shown = " .. tostring(drawn[1]))
  ok(asked == true, "the key asked the node to stop the run")
  ok(type(answer) == "table" and answer.ok == true and answer.cancel_requested == true,
    "the CLI reads the node's own reply (ok, cancel_requested), not host.http's envelope")
  ok(drawn[1] == "  asked the node to stop this turn", "the reader is told the stop was asked: " .. tostring(drawn[1]))

  local state = wait_for(function()
    for _, r in ipairs(runs(thread)) do
      if tonumber(r.run_id) == run_id and (r.state == "cancelled" or r.state == "completed") then return r.state end
    end
  end, 15)
  local last = {}
  for _, r in ipairs(runs(thread)) do last[#last + 1] = tostring(r.run_id) .. ":" .. tostring(r.state)
    .. (r.cancel_requested and "(cancel_requested)" or "") end
  print("  evidence: node /runs status after the Esc = " .. table.concat(last, " "))
  ok(state == "cancelled", "the node settled the run as cancelled (got " .. tostring(state) .. ")")
end

local ran, err = pcall(run)
stop_all()
if ran then sh("rm -rf -- " .. q(root)) else print("  scratch kept for diagnosis: " .. root) end
if not ran then error("esc-cancel-served: " .. tostring(err)) end
print(string.format("ok esc-cancel-served: %d checks", checks))
