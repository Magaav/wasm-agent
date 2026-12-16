-- ONE FILE MOVES BETWEEN TWO REAL NODES, OVER THE SIGNED MESH (mission files-move-between-nodes).
--
-- scripts/test-remote-transfer.lua pins the ENGINE with the transport in process. This row closes the
-- seam it cannot: TWO REAL NODE PROCESSES on this machine, a scratch rendezvous, a signed roster, the
-- product's own discovery and the product's own admission - the same basis scripts/test-two-node-images.lua
-- uses (a peer admits a caller the rendezvous can vouch for NOW; no attestation is involved).
--
-- What it measures:
--   1. a 120 KB file and a 5 MB file come HERE from the peer, in pieces, each piece one signed call,
--      and the whole-file digest this node checked is the peer's own;
--   2. a local file GOES THERE the same way, and the peer's own digest of what it assembled is this
--      node's;
--   3. a transfer cut at half of the file resumes at the byte the destination held, and costs fewer
--      calls than a fresh one;
--   4. the peer's mount admitted every one of those calls from this node (its own stderr says so).
--
-- WHAT IS SIMULATED, and only that: the dropped link. The pieces are real signed mesh calls; the cut is
-- a transport that refuses to make the next one, which is what a dead link does one layer down.
--
-- Hermetic: the runner's own scratch home for this node, a scratch home for the peer and one for the
-- rendezvous, every port fresh, no live node and no live fleet; every process is stopped by the
-- operation id that started it.
if not host then error("this row runs under the node (WA_SCRIPT), not plain Lua") end
local json = dofile("lua/vendor/json.lua")
-- P3 (mission peer-is-local): the retired remote tool's call {node, capability, ...} is the tool's own call with the
-- node (tools.at(node).<tool>(args)), dispatched with one argument more.
local function at_dispatch(t, memory_arg, args, role, ctx_arg)
  local own = {}
  for key, value in pairs(args) do if key ~= 'node' and key ~= 'capability' then own[key] = value end end
  return t.dispatch(memory_arg, args.capability, own, role, ctx_arg, nil, nil, { node = args.node })
end

local real_getenv = host.getenv
local rendezvous_url = nil
host.getenv = function(key)
  if key == "WASM_AGENT_RAW_CODE" then return nil end
  if key == "WASM_AGENT_CODEMODE" then return "native" end
  if key == "WASM_AGENT_RENDEZVOUS" and rendezvous_url then return rendezvous_url end
  return real_getenv(key)
end

local original_dofile = dofile
local nodes = original_dofile("lua/core/nodes.lua")
local loaded = { ["lua/core/nodes.lua"] = nodes }
dofile = function(path)
  if loaded[path] then return loaded[path] end
  local module = original_dofile(path)
  loaded[path] = module
  return module
end

local function decode(value, what)
  if type(value) ~= "string" then error("decode(" .. tostring(what) .. ") got " .. type(value), 2) end
  return json.decode(value)
end
local guard = dofile("scripts/lib/test-home-guard.lua")
local reason = guard.reason({ home = os.getenv("WASM_AGENT_HOME") or "",
  scratch = os.getenv("GATE_ROOT") or os.getenv("TMPDIR") or "" })
if reason then error("this row refuses to run (" .. reason .. ")") end

local checks = 0
local function ok(value, label)
  checks = checks + 1
  if not value then error(label, 2) end
end
local function eq(got, want, label)
  ok(got == want, label .. ": got " .. tostring(got) .. ", want " .. tostring(want))
end

local function sh(command, timeout)
  local raw = host.exec(command, "", timeout or 60, json.encode({ tool = "bash" }))
  local decoded = decode(raw or "{}") or {}
  return tonumber(decoded.code) or 1, tostring(decoded.stdout or ""), tostring(decoded.stderr or "")
end
local function field(text, name)
  return tostring(text):match('"' .. name .. '":"([^"]*)"')
end
local function outside_any_repo(dir)
  if type(dir) ~= "string" or dir == "" then return false end
  return sh("git -C " .. string.format("%q", dir) .. " rev-parse --show-toplevel >/dev/null 2>&1") ~= 0
end
local scratch
for _, candidate in ipairs({ os.getenv("TMPDIR"), "/tmp", os.getenv("GATE_ROOT") }) do
  if outside_any_repo(candidate) then scratch = candidate break end
end
if not scratch then
  print("SKIP two-node transfer: every scratch candidate (TMPDIR, /tmp, GATE_ROOT) is inside a git checkout")
  return
end
scratch = tostring(scratch):gsub("/+$", "")
local root = scratch .. "/two-node-transfer-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
local home_b, home_rdv = root .. "/b", root .. "/rdv"
local lua_root = tostring(host.canonical_path(host.getenv("WASM_AGENT_LUA_ROOT") or ".") or ".")
local runtime = decode(host.runtime_info() or "{}") or {}
local binary = host.getenv("WA_FAST_BIN") or host.getenv("WA_TEST_BIN") or host.getenv("WA_BIN")
  or tostring(runtime.binary_path or "")
if binary == "" or not host.canonical_path(binary) then
  print("SKIP two-node transfer: no node binary to start a peer with (WA_BIN/WA_FAST_BIN, runtime_info().binary_path)")
  return
end
local function free_port()
  local code, out = sh("python3 -c 'import socket;s=socket.socket();s.bind((\"127.0.0.1\",0));"
    .. "print(s.getsockname()[1]);s.close()'")
  local port = code == 0 and tonumber((out:gsub("%s", ""))) or nil
  if not port or port == 8799 then return nil end
  return port
end
local mesh_port, node_port, client_port = free_port(), free_port(), free_port()
local rendezvous_port, own_node_port, own_client_port = free_port(), free_port(), free_port()
if not (mesh_port and node_port and client_port and rendezvous_port and own_node_port and own_client_port) then
  print("SKIP two-node transfer: no free-port probe here (python3 is needed to ask the kernel)")
  return
end
rendezvous_url = "http://127.0.0.1:" .. tostring(rendezvous_port)
print("two-node transfer: the pair's tree is " .. root)

local started = {}
local function start(name, env, args, cwd)
  local argv = {}
  for _, item in ipairs(env) do argv[#argv + 1] = item end
  for _, item in ipairs(args) do argv[#argv + 1] = item end
  local receipt = decode(host.operation("start", json.encode({ program = "/usr/bin/env", args = argv,
    cwd = cwd or lua_root, timeout_seconds = 900, owner = "two-node-transfer" })) or "{}", "operation start") or {}
  if receipt.operation_id then started[name] = receipt.operation_id end
  return receipt.operation_id
end
local function stop_one(name)
  local id = started[name]
  if not id then return end
  started[name] = nil
  pcall(host.operation, "cancel", json.encode({ id = id, owner = "two-node-transfer" }))
  for _ = 1, 20 do
    local state = decode(host.operation("status", json.encode({ id = id, owner = "two-node-transfer" })) or "{}", "status") or {}
    local settled = tostring(state.state)
    if settled == "cancelled" or settled == "failed" or settled == "completed" then return end
    host.sleep(100)
  end
  local state = decode(host.operation("status", json.encode({ id = id, owner = "two-node-transfer" })) or "{}", "status") or {}
  local pid = tonumber(state.owner_process_id)
  if pid then sh("kill " .. tostring(pid) .. " 2>/dev/null") end
end
local function stop_all()
  for name in pairs(started) do stop_one(name) end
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
  return nil
end

local function run()
  ok(sh("mkdir -p " .. string.format("%q %q %q %q", home_b .. "/.wasm-agent", home_rdv, root .. "/fleet", home_b .. "/files")) == 0,
    "the scratch tree exists under the scratch root: " .. root)
  local id_a = decode(host.node_identity(), "this node's identity") or {}
  ok(type(id_a.node_id) == "string" and #id_a.node_id == 32, "node A has a real identity")

  local function rendezvous_args()
    return { "NO_PROXY=127.0.0.1,localhost,::1", "WASM_AGENT_HOME=" .. home_rdv,
      "WASM_AGENT_LUA_ROOT=" .. lua_root, "WASM_AGENT_RENDEZVOUS=", "WASM_AGENT_RELAY=",
      "WASM_AGENT_MANAGED=0", "WASM_AGENT_NETWORK_ADMINS=" .. id_a.node_id }
  end
  local function rendezvous_argv()
    return { binary, "rendezvous", "--port", tostring(rendezvous_port), "--bind", "127.0.0.1",
      "--db", home_rdv .. "/rendezvous.db" }
  end
  ok(start("rendezvous", rendezvous_args(), rendezvous_argv()) ~= nil, "the scratch rendezvous is started")
  ok(wait_for(function() return health(rendezvous_port, "/health") end, 20) ~= nil,
    "and it answers /health on " .. tostring(rendezvous_port))

  local code_b, out_b = sh("WASM_AGENT_HOME=" .. string.format("%q", home_b) .. " "
    .. string.format("%q", binary) .. " node 2>/dev/null")
  local id_b = code_b == 0 and decode(out_b, "the peer's identity") or {}
  ok(type(id_b.node_id) == "string" and #id_b.node_id == 32 and id_b.node_id ~= id_a.node_id,
    "node B has a different one: two nodes, not one")

  local keygen_code, keygen = sh(string.format("%q", binary) .. " fleet keygen --out "
    .. string.format("%q", root .. "/fleet/pair.key"))
  local fleet_pub = keygen and field(keygen, "public_key")
  ok(keygen_code == 0 and type(fleet_pub) == "string" and #fleet_pub == 64,
    "the fleet key that signs the roster: " .. tostring(keygen):sub(1, 160))
  local roster = { version = 1, fleet = "scratch", issued_at = 0, expires_at = 0, nodes = {
    { node_id = id_a.node_id, public_key = id_a.public_key, name = "pair-a", level = 0, addresses = {}, revoked_at = 0 },
    { node_id = id_b.node_id, public_key = id_b.public_key, name = "pair-b", level = 1,
      addresses = { "127.0.0.1:" .. tostring(mesh_port) }, revoked_at = 0 } } }
  ok(host.write_file(root .. "/roster.json", json.encode(roster)), "the roster is written")
  local sign_code, sign_out = sh(string.format("%q", binary) .. " fleet sign " .. string.format("%q", root .. "/roster.json")
    .. " --key " .. string.format("%q", root .. "/fleet/pair.key") .. " --expires-days 1")
  ok(sign_code == 0 and sign_out:find('"ok":true', 1, true) ~= nil, "the roster is signed: " .. tostring(sign_out):sub(1, 200))
  local signed = host.read_file(root .. "/roster.signed.json")
  ok(type(signed) == "string" and #signed > 0, "the signed roster is on disk")
  local paths = dofile("lua/core/paths.lua")
  local function policy(config_dir, with_port)
    local mesh = { version = 1, roster_key = fleet_pub, roster = "mesh-roster.json", enabled = true }
    if with_port then mesh.port = mesh_port mesh.bind = "127.0.0.1" end
    return host.write_file(config_dir .. "/policy.json", json.encode({ version = 1, components = {}, mesh = mesh }))
      and host.write_file(config_dir .. "/mesh-roster.json", signed)
  end
  ok(policy(paths.config(), false) and policy(home_b .. "/.wasm-agent", true),
    "both nodes hold the signed roster and the mesh setting")

  ok(start("own-serve", { "NO_PROXY=127.0.0.1,localhost,::1", "WASM_AGENT_HOME=" .. tostring(real_getenv("WASM_AGENT_HOME") or ""),
      "WASM_AGENT_LUA_ROOT=" .. lua_root, "WASM_AGENT_RENDEZVOUS=" .. rendezvous_url, "WASM_AGENT_RELAY=",
      "WASM_AGENT_MANAGED=0", "WASM_AGENT_LLM_BASE_URL=http://127.0.0.1:1/v1", "WASM_AGENT_LLM_API_KEY=fixture-only" },
    { binary, "--db", root .. "/a-reg/memory.db", "serve", "--port", tostring(own_node_port),
      "--client-port", tostring(own_client_port), "--ui", lua_root .. "/ui" }) ~= nil,
    "this node is served once, so its key is registered at the rendezvous")
  ok(start("peer", { "NO_PROXY=127.0.0.1,localhost,::1", "WASM_AGENT_HOME=" .. home_b,
      "WASM_AGENT_LUA_ROOT=" .. lua_root, "WASM_AGENT_RENDEZVOUS=" .. rendezvous_url, "WASM_AGENT_RELAY=",
      "WASM_AGENT_MANAGED=0", "WASM_AGENT_LLM_BASE_URL=http://127.0.0.1:1/v1", "WASM_AGENT_LLM_API_KEY=fixture-only" },
    { binary, "--db", home_b .. "/.wasm-agent/memory.db", "serve", "--port", tostring(node_port),
      "--client-port", tostring(client_port), "--ui", lua_root .. "/ui" }) ~= nil,
    "the peer node is started as an operation")
  local mesh = wait_for(function()
    local answer = health(mesh_port, "/mesh/health")
    if type(answer) == "table" and answer.roster_verified == true then return answer end
    return nil
  end, 45)
  ok(type(mesh) == "table" and tostring(mesh.node_id) == id_b.node_id, "the peer's mount verified the roster and is listening")
  local listed = wait_for(function()
    local seen = {}
    for _, node in ipairs(nodes.list({ cached = false, live_capabilities = false })) do seen[tostring(node.node_id)] = true end
    if seen[id_a.node_id] and seen[id_b.node_id] then return seen end
    return nil
  end, 45)
  ok(type(listed) == "table" and listed[id_b.node_id], "the scratch rendezvous knows both nodes")
  stop_one("rendezvous")
  ok(start("rendezvous", rendezvous_args(), rendezvous_argv()) ~= nil, "the scratch rendezvous is started again")
  ok(wait_for(function() return health(rendezvous_port, "/health") end, 20) ~= nil, "and answers again")
  local promoted = wait_for(function()
    local answer = nodes.verify_caller(id_a.node_id, id_a.public_key, { fresh = true })
    if type(answer) == "table" and tostring(answer.role or "") == "master" then return answer end
    return nil
  end, 20)
  ok(type(promoted) == "table", "and this node is promoted to master, as the fleet's registry does")

  -- ---- the two sources: one small, one 5 MB, written on B byte-exactly ---------------------------
  local transfer = dofile("lua/core/remote_transfer.lua")
  local memory = dofile("lua/core/memory.lua") memory.setup()
  local tools = dofile("lua/core/tools.lua")
  local ctx = { user_id = "master" }
  local function make_source(path, bytes)
    math.randomseed(bytes)
    ok(host.write_file(path, "") == true, "the source starts empty: " .. path)
    local block = {}
    for i = 1, 4096 do block[i] = string.char(math.random(0, 255)) end
    local base = table.concat(block)
    local written = 0
    local counter = 0
    while written < bytes do
      counter = counter + 1
      local piece = string.format("%08d", counter) .. base
      if written + #piece > bytes then piece = piece:sub(1, bytes - written) end
      ok(host.append_bytes(path, piece) == true, "block " .. counter .. " of " .. path)
      written = written + #piece
    end
    return host.file_sha256(path)
  end
  local small_b, large_b = home_b .. "/files/small.bin", home_b .. "/files/large.bin"
  local small_digest = make_source(small_b, 120 * 1024)
  local large_digest = make_source(large_b, 5 * 1024 * 1024)
  ok(small_digest ~= large_digest, "the two sources are different files")

  -- WHICH NODE the call reaches, printed and checked: this row first asked to fetch from 8d1c4cb4
  -- into 8d1c4cb4 and the mount refused self_call, so the peer the call names is a claim this row
  -- makes before it moves a byte.
  local peer = nodes.find(id_b.node_id)
  ok(type(peer) == "table" and tostring(peer.node_id) == id_b.node_id and peer.local_node ~= true,
    "the peer resolves to node B, not to this node: " .. json.encode(peer or {}):sub(1, 400))
  print("two-node transfer: peer is " .. tostring(peer and peer.name) .. " / " .. tostring(peer and peer.node_id))

  -- ---- 1. FETCH: the peer's file comes here, in pieces, checked --------------------------------
  local small_here = tostring(real_getenv("WASM_AGENT_HOME")) .. "/fetched-small.bin"
  local started_ms = host.monotonic_ms()
  local small = at_dispatch(tools, memory, { node = id_b.node_id, capability = "fetch",
    path = small_b, to = small_here }, "master", ctx)
  local small_ms = math.floor(host.monotonic_ms() - started_ms)
  ok(type(small) == "table" and small.ok == true, "the 120 KB file arrives in ONE call: " .. json.encode(small):sub(1, 700))
  eq(tostring(small.sha256), small_digest, "and the digest this node checked is the peer's own")
  eq(host.file_sha256(small_here), small_digest, "the file here is that file")
  ok(tonumber(small.chunks) >= 1, "it travelled in pieces: " .. tostring(small.chunks))
  ok(tonumber(small.calls) == tonumber(small.chunks) + 1, "one probe plus one signed call per piece")
  print(string.format("two-node transfer: 120 KB fetched in %d calls, %d ms", tonumber(small.calls), small_ms))

  local large_here = tostring(real_getenv("WASM_AGENT_HOME")) .. "/fetched-large.bin"
  started_ms = host.monotonic_ms()
  local large = at_dispatch(tools, memory, { node = id_b.node_id, capability = "fetch",
    path = large_b, to = large_here }, "master", ctx)
  local large_ms = math.floor(host.monotonic_ms() - started_ms)
  ok(type(large) == "table" and large.ok == true, "the 5 MB file arrives in ONE call: " .. json.encode(large):sub(1, 700))
  eq(tostring(large.sha256), large_digest, "with the digest the peer named")
  eq(host.file_sha256(large_here), large_digest, "and the file here is that file, byte for byte")
  print(string.format("two-node transfer: 5 MB fetched in %d calls, %d chunks, %d ms",
    tonumber(large.calls), tonumber(large.chunks), large_ms))

  -- ---- 2. PUT: a file of this node's lands on the peer --------------------------------------
  local local_source = tostring(real_getenv("WASM_AGENT_HOME")) .. "/to-send.bin"
  local local_digest = make_source(local_source, 2 * 1024 * 1024)
  local landed_b = home_b .. "/files/landed.bin"
  local sent = at_dispatch(tools, memory, { node = id_b.node_id, capability = "put",
    path = local_source, to = landed_b }, "master", ctx)
  ok(type(sent) == "table" and sent.ok == true, "the file is sent in one call: " .. json.encode(sent):sub(1, 700))
  eq(tostring(sent.sha256), local_digest, "with this node's digest of it")
  eq(host.file_sha256(landed_b), local_digest, "and the peer assembled exactly that file")
  ok(host.path_kind(landed_b .. transfer.PART_SUFFIX) == "missing", "the peer's partial name is gone once it is placed")
  print(string.format("two-node transfer: 2 MB sent in %d calls, %d chunks", tonumber(sent.calls), tonumber(sent.chunks)))

  -- ---- 3. A CUT AT HALF RESUMES WHERE IT STOPPED (the pieces are real; the LINK is what is cut) --
  local resumed_to = tostring(real_getenv("WASM_AGENT_HOME")) .. "/resumed-large.bin"
  local count = 0
  local halfway = math.max(2, math.floor(tonumber(large.chunks) / 2))
  local cutting = { remote_call = function(selector, capability, args)
    count = count + 1
    if count > halfway then
      return { error = "transfer_interrupted", note = "the link dropped after " .. tostring(halfway) .. " calls" }
    end
    return nodes.remote_call(selector, capability, args)
  end }
  local cut = transfer.fetch(id_b.node_id, large_b, resumed_to, {}, cutting)
  eq(cut.error, "transfer_interrupted", "a cut in the middle of the wire stops it by name: " .. json.encode(cut):sub(1, 300))
  local done_bytes = tonumber(cut.bytes_done) or 0
  ok(done_bytes > 0 and done_bytes < 5 * 1024 * 1024, "the answer says how much arrived: " .. tostring(done_bytes))
  eq(host.path_kind(resumed_to), "missing", "nothing appeared at the destination")
  local resumed = transfer.fetch(id_b.node_id, large_b, resumed_to, {})
  ok(type(resumed) == "table" and resumed.ok == true, "the same call finishes it: " .. json.encode(resumed):sub(1, 500))
  eq(tonumber(resumed.resumed_from), done_bytes, "and it resumed at the byte the destination held")
  eq(host.file_sha256(resumed_to), large_digest, "the resumed file is byte-for-byte the peer's")
  ok(tonumber(resumed.calls) < tonumber(large.calls), "for fewer calls than a fresh transfer: "
    .. tostring(resumed.calls) .. " < " .. tostring(large.calls))

  -- ---- 4. THE TRANSPORT WAS THE MESH, and the peer admitted every call -------------------------
  local peer_state = decode(host.operation("status", json.encode({ id = started.peer, owner = "two-node-transfer" })) or "{}", "status") or {}
  local admitted, peer_stderr = nil, ""
  for _ = 1, 30 do
    peer_stderr = tostring(host.read_file(tostring(peer_state.stderr_path or "")) or "")
    admitted = peer_stderr:find("mesh recv from=" .. id_a.node_id:sub(1, 8), 1, true)
    if admitted then break end
    host.sleep(100)
  end
  ok(admitted ~= nil, "the peer's mount admitted the calls from this node: " .. peer_stderr:sub(-400))

  -- ---- 5. THE TWO DIRECTIONS ARE TOOLS OF THEIR OWN (mission peer-is-local, P3): remote is retired, and a transfer is
  -- tools.at(node).fetch / tools.at(node).put, each described by its own schema.
  local catalog = tools.catalog("master")
  local by_name = {}
  for _, tool in ipairs(catalog) do
    if type(tool) == "table" and tool["function"] then by_name[tool["function"].name] = tool["function"] end
  end
  ok(by_name.remote == nil, "the remote tool is in no catalogue")
  ok(by_name.fetch ~= nil and tostring(by_name.fetch.description):find("tools.at(node).fetch", 1, true) ~= nil,
    "fetch is described as a call on a node")
  ok(by_name.put ~= nil and tostring(by_name.put.description):find("tools.at(node).put", 1, true) ~= nil,
    "and put too")
end

local ran, problem = pcall(run)
stop_all()
pcall(sh, "rm -rf " .. string.format("%q", root))
if not ran then error("two-node transfer: " .. tostring(problem), 0) end
print(string.format("two-node transfer ok (%d checks)", checks))
