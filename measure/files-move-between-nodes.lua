-- MEASURE: one file, one call, on a scratch pair (mission files-move-between-nodes, item 6).
--
-- Not a gate row: scripts/measure-*.lua is not discovered by the fast path. Run it by hand:
--   WA_SCRIPT=$PWD/measure/files-move-between-nodes.lua $BIN --db /tmp/m.db
-- with WASM_AGENT_HOME and TMPDIR under a scratch root. It starts a scratch rendezvous and a peer,
-- then for each size prints one CSV line: size, calls, chunks, ms, MB/s, peak RSS of this process and
-- of the peer, and the same numbers for a transfer cut at half and resumed.
if not host then error("this runs under the node (WA_SCRIPT)") end
local json = dofile("lua/vendor/json.lua")
local real_getenv = host.getenv
local rendezvous_url = nil
host.getenv = function(key)
  if key == "WASM_AGENT_RAW_CODE" then return nil end
  if key == "WASM_AGENT_RENDEZVOUS" and rendezvous_url then return rendezvous_url end
  return real_getenv(key)
end
local original_dofile = dofile
local nodes = original_dofile("lua/core/nodes.lua")
dofile = function(path)
  if path == "lua/core/nodes.lua" then return nodes end
  return original_dofile(path)
end
local function decode(value, what)
  if type(value) ~= "string" then error("decode(" .. tostring(what) .. ")", 2) end
  return json.decode(value)
end
local function sh(command, timeout)
  local raw = host.exec(command, "", timeout or 120, json.encode({ tool = "bash" }))
  local decoded = decode(raw or "{}") or {}
  return tonumber(decoded.code) or 1, tostring(decoded.stdout or ""), tostring(decoded.stderr or "")
end
local function field(text, name) return tostring(text):match('"' .. name .. '":"([^"]*)"') end
local function outside(dir)
  if type(dir) ~= "string" or dir == "" then return false end
  return sh("git -C " .. string.format("%q", dir) .. " rev-parse --show-toplevel >/dev/null 2>&1") ~= 0
end
local scratch
for _, candidate in ipairs({ os.getenv("MEASURE_ROOT"), os.getenv("TMPDIR"), "/tmp" }) do
  if outside(candidate) then scratch = candidate break end
end
if not scratch then print("measure: no scratch root outside a git checkout") return end
scratch = tostring(scratch):gsub("/+$", "")
local root = scratch .. "/measure-transfer-" .. tostring(os.time())
local home_b, home_rdv = root .. "/b", root .. "/rdv"
local lua_root = tostring(host.canonical_path(host.getenv("WASM_AGENT_LUA_ROOT") or ".") or ".")
local binary = host.getenv("WA_FAST_BIN") or host.getenv("WA_BIN")
  or tostring((decode(host.runtime_info() or "{}") or {}).binary_path or "")
local function free_port()
  local code, out = sh("python3 -c 'import socket;s=socket.socket();s.bind((\"127.0.0.1\",0));print(s.getsockname()[1]);s.close()'")
  return code == 0 and tonumber((out:gsub("%s", ""))) or nil
end
local mesh_port, node_port, client_port = free_port(), free_port(), free_port()
local rendezvous_port, own_node_port, own_client_port = free_port(), free_port(), free_port()
rendezvous_url = "http://127.0.0.1:" .. tostring(rendezvous_port)
local started = {}
local function start(name, env, args)
  local argv = {}
  for _, item in ipairs(env) do argv[#argv + 1] = item end
  for _, item in ipairs(args) do argv[#argv + 1] = item end
  local receipt = decode(host.operation("start", json.encode({ program = "/usr/bin/env", args = argv,
    cwd = lua_root, timeout_seconds = 1800, owner = "measure-transfer" })) or "{}", "operation start") or {}
  if receipt.operation_id then started[name] = receipt.operation_id end
  return receipt.operation_id
end
local function pid_of(name)
  local id = started[name]
  if not id then return nil end
  local state = decode(host.operation("status", json.encode({ id = id, owner = "measure-transfer" })) or "{}", "status") or {}
  return tonumber(state.owner_process_id)
end
local function stop_all()
  for name, id in pairs(started) do
    pcall(host.operation, "cancel", json.encode({ id = id, owner = "measure-transfer" }))
  end
end
local function peak_rss(pid)
  if not pid then return -1 end
  local text = host.read_file("/proc/" .. tostring(pid) .. "/status") or ""
  local kb = tonumber(text:match("VmHWM:%s*(%d+)%s*kB") or "") or 0
  return math.floor(kb / 1024)
end
local function health(port, path)
  local ran, raw = pcall(host.http, "GET", "http://127.0.0.1:" .. tostring(port) .. path, json.encode({}), "")
  if not ran or type(raw) ~= "string" then return nil end
  local decoded = decode(raw, "health") or {}
  if tonumber(decoded.status) ~= 200 then return nil end
  return decode(decoded.body or "{}", "health body") or {}
end
local function wait_for(test, seconds)
  local waited = 0
  while waited < seconds * 10 do
    local value = test()
    if value then return value end
    host.sleep(100)
    waited = waited + 1
  end
end

local function run()
  sh("mkdir -p " .. string.format("%q %q %q %q", home_b .. "/.wasm-agent", home_rdv, root .. "/fleet", home_b .. "/files"))
  local id_a = decode(host.node_identity(), "identity") or {}
  local function rdv_env()
    return { "NO_PROXY=127.0.0.1,localhost,::1", "WASM_AGENT_HOME=" .. home_rdv, "WASM_AGENT_LUA_ROOT=" .. lua_root,
      "WASM_AGENT_RENDEZVOUS=", "WASM_AGENT_RELAY=", "WASM_AGENT_MANAGED=0", "WASM_AGENT_NETWORK_ADMINS=" .. id_a.node_id }
  end
  local function rdv_argv()
    return { binary, "rendezvous", "--port", tostring(rendezvous_port), "--bind", "127.0.0.1", "--db", home_rdv .. "/rendezvous.db" }
  end
  start("rendezvous", rdv_env(), rdv_argv())
  wait_for(function() return health(rendezvous_port, "/health") end, 20)
  local _, out_b = sh("WASM_AGENT_HOME=" .. string.format("%q", home_b) .. " " .. string.format("%q", binary) .. " node 2>/dev/null")
  local id_b = decode(out_b, "peer identity")
  local key_code, keygen = sh(string.format("%q", binary) .. " fleet keygen --out " .. string.format("%q", root .. "/fleet/k.key"))
  local fleet_pub = key_code == 0 and field(keygen, "public_key") or nil
  local roster = { version = 1, fleet = "scratch", issued_at = 0, expires_at = 0, nodes = {
    { node_id = id_a.node_id, public_key = id_a.public_key, name = "m-a", level = 0, addresses = {}, revoked_at = 0 },
    { node_id = id_b.node_id, public_key = id_b.public_key, name = "m-b", level = 1,
      addresses = { "127.0.0.1:" .. tostring(mesh_port) }, revoked_at = 0 } } }
  host.write_file(root .. "/roster.json", json.encode(roster))
  sh(string.format("%q", binary) .. " fleet sign " .. string.format("%q", root .. "/roster.json")
    .. " --key " .. string.format("%q", root .. "/fleet/k.key") .. " --expires-days 1")
  local signed = host.read_file(root .. "/roster.signed.json")
  local paths = dofile("lua/core/paths.lua")
  local function policy(dir, port)
    local mesh = { version = 1, roster_key = fleet_pub, roster = "mesh-roster.json", enabled = true }
    if port then mesh.port = mesh_port mesh.bind = "127.0.0.1" end
    return host.write_file(dir .. "/policy.json", json.encode({ version = 1, components = {}, mesh = mesh }))
      and host.write_file(dir .. "/mesh-roster.json", signed)
  end
  policy(paths.config(), false)
  policy(home_b .. "/.wasm-agent", true)
  start("own-serve", { "NO_PROXY=127.0.0.1,localhost,::1", "WASM_AGENT_HOME=" .. tostring(real_getenv("WASM_AGENT_HOME") or ""),
      "WASM_AGENT_LUA_ROOT=" .. lua_root, "WASM_AGENT_RENDEZVOUS=" .. rendezvous_url, "WASM_AGENT_RELAY=",
      "WASM_AGENT_MANAGED=0" },
    { binary, "--db", root .. "/a-reg/memory.db", "serve", "--port", tostring(own_node_port),
      "--client-port", tostring(own_client_port), "--ui", lua_root .. "/ui" })
  start("peer", { "NO_PROXY=127.0.0.1,localhost,::1", "WASM_AGENT_HOME=" .. home_b, "WASM_AGENT_LUA_ROOT=" .. lua_root,
      "WASM_AGENT_RENDEZVOUS=" .. rendezvous_url, "WASM_AGENT_RELAY=", "WASM_AGENT_MANAGED=0" },
    { binary, "--db", home_b .. "/.wasm-agent/memory.db", "serve", "--port", tostring(node_port),
      "--client-port", tostring(client_port), "--ui", lua_root .. "/ui" })
  wait_for(function()
    local answer = health(mesh_port, "/mesh/health")
    if type(answer) == "table" and answer.roster_verified == true then return answer end
  end, 45)
  wait_for(function()
    local seen = {}
    for _, node in ipairs(nodes.list({ cached = false, live_capabilities = false })) do seen[tostring(node.node_id)] = true end
    if seen[id_b.node_id] then return seen end
  end, 45)
  -- the admin list is applied when the registry opens, so the pair's rendezvous is restarted once
  pcall(host.operation, "cancel", json.encode({ id = started.rendezvous, owner = "measure-transfer" }))
  host.sleep(500)
  start("rendezvous", rdv_env(), rdv_argv())
  wait_for(function() return health(rendezvous_port, "/health") end, 20)
  wait_for(function()
    local answer = nodes.verify_caller(id_a.node_id, id_a.public_key, { fresh = true })
    if type(answer) == "table" and tostring(answer.role or "") == "master" then return answer end
  end, 20)

  local transfer = dofile("lua/core/remote_transfer.lua")
  local memory = dofile("lua/core/memory.lua") memory.setup()
  local tools = dofile("lua/core/tools.lua")
  local ctx = { user_id = "master" }
  local here = tostring(real_getenv("WASM_AGENT_HOME"))
  local peer_pid = pid_of("peer")
  local own = decode(host.process_identity() or "{}") or {}
  local own_pid = tonumber(own.pid or own.process_id) or nil
  local function make(path, bytes)
    host.write_file(path, "")
    local block = {}
    math.randomseed(bytes)
    for i = 1, 8192 do block[i] = string.char(math.random(0, 255)) end
    local base = table.concat(block)
    local written, counter = 0, 0
    while written < bytes do
      counter = counter + 1
      local piece = string.format("%08d", counter) .. base
      if written + #piece > bytes then piece = piece:sub(1, bytes - written) end
      host.append_bytes(path, piece)
      written = written + #piece
    end
    return host.file_sha256(path)
  end
  print("size,calls,chunks,ms,MB_per_s,rss_this_mb,rss_peer_mb,resumed_from")
  local sizes = {}
  local requested = real_getenv("MEASURE_SIZES") or "120K,5M,200M"
  local specs = {}
  for part in tostring(requested):gmatch("[^,]+") do specs[#specs + 1] = part end
  for _, spec in ipairs(specs) do
    local number, unit = tostring(spec):match("(%d+)(%a?)")
    local bytes = tonumber(number) or 0
    if unit == "K" then bytes = bytes * 1024 elseif unit == "M" then bytes = bytes * 1024 * 1024 end
    if bytes > 0 then sizes[#sizes + 1] = bytes end
  end
  for _, bytes in ipairs(sizes) do
    local source = home_b .. "/files/source-" .. tostring(bytes) .. ".bin"
    local digest = make(source, bytes)
    local to = here .. "/got-" .. tostring(bytes) .. ".bin"
    local at = math.floor(host.monotonic_ms())
    local answer = tools.dispatch(memory, "remote", { node = id_b.node_id, capability = "fetch",
      path = source, to = to }, "master", ctx)
    local ms = math.floor(host.monotonic_ms()) - at
    if type(answer) ~= "table" or answer.ok ~= true then
      print(tostring(bytes) .. ",FAILED," .. json.encode(answer):sub(1, 200))
    else
      print(string.format("%d,%d,%d,%d,%.2f,%d,%d,%d", bytes, tonumber(answer.calls), tonumber(answer.chunks), ms,
        (bytes / (1024 * 1024)) / math.max(1, ms / 1000), peak_rss(own_pid), peak_rss(peer_pid), tonumber(answer.resumed_from) or 0))
      if tostring(answer.sha256) ~= tostring(digest) then print("MEASURE WRONG DIGEST at " .. tostring(bytes)) end
    end
    host.remove_file(to)
  end
  -- the same file sent the other way, and one cut at half and resumed
  local local_source = here .. "/send-5m.bin"
  local local_digest = make(local_source, 5 * 1024 * 1024)
  local at = math.floor(host.monotonic_ms())
  local sent = tools.dispatch(memory, "remote", { node = id_b.node_id, capability = "put",
    path = local_source, to = home_b .. "/files/landed-5m.bin" }, "master", ctx)
  local put_ms = math.floor(host.monotonic_ms()) - at
  if type(sent) == "table" and sent.ok == true then
    print(string.format("%d,%d,%d,%d,%.2f,%d,%d,%d", 5 * 1024 * 1024, tonumber(sent.calls), tonumber(sent.chunks),
      put_ms, 5.0 / math.max(1, put_ms / 1000), peak_rss(own_pid), peak_rss(peer_pid), 0))
  else
    print("PUT FAILED " .. json.encode(sent):sub(1, 200))
  end
  local resume_to = here .. "/resumed-5m.bin"
  local count = 0
  local cutting = { remote_call = function(selector, capability, args)
    count = count + 1
    if count > 10 then return { error = "transfer_interrupted" } end
    return nodes.remote_call(selector, capability, args)
  end }
  local cut = transfer.fetch(id_b.node_id, home_b .. "/files/source-" .. tostring(5 * 1024 * 1024) .. ".bin", resume_to, {}, cutting)
  local resumed = transfer.fetch(id_b.node_id, home_b .. "/files/source-" .. tostring(5 * 1024 * 1024) .. ".bin", resume_to, {})
  if type(resumed) == "table" and resumed.ok == true then
    print(string.format("%d,%d,%d,%d,%.2f,%d,%d,%d", 5 * 1024 * 1024, tonumber(resumed.calls), tonumber(resumed.chunks),
      math.floor(tonumber(resumed.ms) or 0), 5.0 / math.max(1, (tonumber(resumed.ms) or 1) / 1000), peak_rss(own_pid), peak_rss(peer_pid),
      tonumber(resumed.resumed_from) or 0))
    print("RESUME cut after " .. tostring((cut or {}).bytes_done) .. " bytes; digest "
      .. (host.file_sha256(resume_to) == local_digest and "ok" or "MISMATCH"))
  else
    print("RESUME FAILED " .. json.encode(resumed):sub(1, 200))
  end
end
local ran, problem = pcall(run)
stop_all()
pcall(sh, "rm -rf " .. string.format("%q", root))
if not ran then error("measure: " .. tostring(problem), 0) end
