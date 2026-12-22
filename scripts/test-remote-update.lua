-- Remote update: admit an authorized master, refuse a guest caller, record who asked, and hand the
-- outcome back to the requesting session exactly once.
--
-- The shape this exists for was measured on 2026-11-10, from `wasm_the_first`: no install could cross
-- a node boundary. `wa update <peer>` and `wa-sentinel request deploy` were both refused, because a
-- relayed shell on the peer carries `WASM_AGENT_PROVENANCE=child` - correctly, a child task may not
-- ask for an install. `lua/core/remote_update.lua` is the door that replaces the shell: a signed
-- master request, executed by the peer's own node process, which then writes the request the peer's
-- own `/update` writes.
--
-- What is proved here, one check at a time:
--   * a guest is refused (and nothing is written or executed);
--   * a master is admitted, the peer's tree is fast-forwarded to the named landed commit, and exactly
--     ONE `request deploy` is handed to the peer's own Sentinel - with `--if-no-pending`;
--   * a commit that is not on origin/main, a tree that cannot fast-forward, and a dirty tree are each
--     refused by name, with the audit record still written;
--   * the audit line names the requesting node, its id and the target commit, on the peer;
--   * the outcome is read from the peer's own durable files (`installed.txt`, the installer's
--     `deploy-result.json`, the sentinel's `done/`), reports the PREBUILT binary when that is what was
--     installed, and reaches the requesting session as `notice=true` exactly once;
--   * `--rendezvous` writes the wrapper the sentinel's `request run` can execute and issues that door;
--   * `wa update` with no node named is untouched (the local path is still the local path).
--
-- The fixture is a real directory under this run's home (the fast path gives every Lua test a scratch
-- home), so the module's own file writes are exercised rather than imitated. Only two things are
-- scripted: `git` (there is no repository here) and the peer's `wa-sentinel` (there is no watcher).
--
--   WA_SCRIPT=scripts/test-remote-update.lua wa --db /tmp/wa-remote-update.db
--
-- Prints `remote update ok`; a failed check raises, so the gate reads a verdict and not a summary.

local json = dofile("lua/vendor/json.lua")
local real_host = host
local records_root = host.paths().home .. "/remote-update-fixture/config/remote-update"
local fixture = host.paths().home .. "/remote-update-fixture"
local config = fixture .. "/config"
local install = fixture .. "/install"
local sentinel_dir = config .. "/sentinel"
local tree = fixture .. "/tree"

local BASE = string.rep("1", 40)
local TARGET = string.rep("2", 40)
local NEWER = string.rep("3", 40)

-- ---- the host the module is given ----------------------------------------------------------------
--
-- Files are real (fixture paths under this run's home). `git` answers from the scripted repository
-- state below; the sentinel answers as a running watcher whose `request` verbs name a request file,
-- which is exactly what the real one prints.

local issued, log_lines = {}, {}
local head = BASE
local origin_main = TARGET
local ancestor = { [TARGET] = true, [BASE] = true }
local ff_fails = false
local dirty = ""
local sentinel_pid = 4242

local function trim(value) return (tostring(value or ''):gsub('^%s+', ''):gsub('%s+$', '')) end

local function escaped(text)
  return (tostring(text or ""):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\r", "\\r"):gsub("\n", "\\n"))
end

local function wrapper(code, stdout, stderr)
  return '{"code":' .. tostring(code) .. ',"stdout":"' .. escaped(stdout) .. '","stderr":"' .. escaped(stderr) .. '"}'
end

local function listing(dir)
  local result = real_host.exec and real_host.exec("ls -1 \"" .. dir .. "\" 2>/dev/null", "")
  if type(result) ~= "string" then return "" end
  local ok, decoded = pcall(json.decode, result)
  return (ok and decoded and decoded.stdout) or ""
end

local function git_answer(command)
  if command:find("fetch", 1, true) and command:find(" fetch ", 1, true) then return wrapper(0, "", "") end
  if command:find("merge%-base %-%-is%-ancestor") then
    -- The first quoted word is the tree (`git -C '<tree>'`); the commit under test comes after the verb.
    local target = (command:match("is%-ancestor (.*)") or ""):match("'([^']+)'")
    return wrapper(ancestor[target] and 0 or 1, "", "")
  end
  if command:find("merge %-%-ff%-only") then
    if ff_fails then return wrapper(1, "", "fatal: Not possible to fast-forward, aborting.") end
    local target = (command:match("%-%-ff%-only %-%-quiet (.*)") or ""):match("'([^']+)'")
    head = target or head
    return wrapper(0, "", "")
  end
  if command:find("status %-%-porcelain") then return wrapper(0, dirty, "") end
  local spec = command:match("rev%-parse '([^']+)'")
  -- `lua/core/update.lua` asks unquoted (`rev-parse --short HEAD`, `rev-parse HEAD`); this module asks
  -- quoted. Both are the same question.
  if not spec then spec = command:match("rev%-parse (%-%-short HEAD)") end
  if not spec then spec = command:match("rev%-parse (HEAD)") end
  if not spec then spec = command:match("rev%-parse (origin/main)") end
  if spec then
    if spec == "origin/main" then return wrapper(0, origin_main .. "\n", "") end
    if spec == "HEAD" then return wrapper(0, head .. "\n", "") end
    if spec == "--short HEAD" then return wrapper(0, head:sub(1, 7) .. "\n", "") end
    local commit = spec:gsub("%^%{commit%}$", "")
    if ancestor[commit] or commit == NEWER then return wrapper(0, commit .. "\n", "") end
    return wrapper(128, "", "unknown revision " .. commit)
  end
  return nil
end

host = {
  platform = function() return real_host.platform() end,
  paths = function() return real_host.paths() end,
  getenv = function(name) return os.getenv(name) end,
  now = function() return os.time() end,
  uuid = function() return "fixture-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999)) end,
  node_identity = function() return json.encode({ node_id = "peer-node-id", public_key = string.rep("ab", 32) }) end,
  read_file = function(path) return real_host.read_file(path) end,
  write_file = function(path, text) return real_host.write_file(path, text) end,
  exec = function(command, cwd)
    issued[#issued + 1] = command
    local answer = git_answer(command)
    if answer then return answer end
    if command:find(" preflight", 1, true) then
      return wrapper(0, json.encode({
        schema = 1, watcher = "running", watcher_pid = sentinel_pid, ownership = "watcher_lifetime_lock",
        stop_file = false, pending_deploys = {}, inventory_verified = true,
        capabilities = { health_free = true, atomic_deploy_dedupe = true },
      }), "")
    end
    if command:find(" request deploy", 1, true) then
      return wrapper(0, "  requested deploy: " .. sentinel_dir .. "/requests/1700000000-11.json\n", "")
    end
    if command:find(" request run", 1, true) then
      return wrapper(0, "  requested run: " .. sentinel_dir .. "/requests/1700000000-22.json\n", "")
    end
    -- A claim that cannot be MADE (mkdir unanswered) is not a claim that was lost: the row drives that.
  if break_claim and command:find("mkdir ", 1, true) then return "{}" end
  if command:find("chmod %+x", 1) then return wrapper(0, "", "") end
    if command:find("^ls %-1t ", 1) then return wrapper(0, listing((command:match("^ls %-1t '([^']+)'") or "")), "") end
    -- `test -s` and anything else the module asks about this machine: answered for real.
    return real_host.exec(command, cwd)
  end,
}
setmetatable(host, { __index = function(_, key) return real_host[key] end })

-- THE NODE'S OPERATION MANAGER, as the accept seam uses it (lua/core/accepted.lua, host.operation).
-- A start is RECORDED and not run: this row then runs the child's own code in-process
-- (remote.run_accepted below), which is exactly what `wa update --accept <id>` runs, so the seam and the
-- tail are both exercised on one machine without a second process. A status answers what this row sets,
-- so a phase is never invented by the fixture.
started_operations = {}
operations = {}
break_claim = false
host.operation = function(action, payload)
  local request = json.decode(payload or "{}") or {}
  if action == "start" then
    local id = "op-" .. tostring(#started_operations + 1)
    operations[id] = { request = request, settled = false, code = nil }
    started_operations[#started_operations + 1] = { id = id, request = request }
    return json.encode({ operation_id = id, state = "accepted", settled = false })
  elseif action == "status" then
    local entry = operations[request.id]
    if not entry then return json.encode({ error = "operation_not_found" }) end
    return json.encode({ operation_id = request.id, settled = entry.settled == true,
      state = entry.settled and "done" or "running", code = entry.code })
  end
  return json.encode({ error = "operation_action_unknown", action = tostring(action) })
end

-- One audit line per admit/refuse/settle, captured the way the node captures its own log.
emit = function(event)
  if type(event) == "table" and event.message then log_lines[#log_lines + 1] = tostring(event.message) end
end

local remote = dofile("lua/core/remote_update.lua")
-- The records live under this fixture, not under this node's real config: the test must be able to
-- write and read them without touching the machine it runs on.
remote.records_root = records_root
remote.facts_options = { install = install, sentinel_dir = sentinel_dir }

-- ---- the fixture --------------------------------------------------------------------------------

local MASTER = { role = "master", node_id = "master-node-id", public_key = string.rep("cd", 32),
  name = "wasm_the_first", mesh = "roster", level = 0 }
local GUEST = { role = "guest", node_id = "guest-node-id", public_key = string.rep("ef", 32), name = "a-guest" }

local function put(path, text)
  assert(host.write_file(path, text) == true, "fixture write failed: " .. path)
end

put(install .. "/runtime-worktree.txt", tree .. "\n")
put(install .. "/installed.txt", "commit=" .. BASE .. "\nbranch=main\n")
put(install .. "/wa-sentinel", "#!/bin/sh - the fixture's sentinel\n")
-- The name `update.lua` looks for is the platform's (wa-sentinel.exe on Windows); both are written so
-- this test means the same thing whichever host runs it.
put(install .. "/wa-sentinel.exe", "#!/bin/sh - the fixture's sentinel\n")
put(sentinel_dir .. "/sentinel.pid", tostring(sentinel_pid) .. "\n")

local checks = 0
local function ok(condition, label, detail)
  checks = checks + 1
  if not condition then error("FAIL " .. label .. (detail and (" - " .. tostring(detail)) or ""), 2) end
  print("  ok: " .. label)
end

local function issued_matching(fragment)
  local found = {}
  for _, command in ipairs(issued) do if command:find(fragment, 1, true) then found[#found + 1] = command end end
  return found
end

local function record_of(id)
  local ok_read, text = pcall(host.read_file, records_root .. "/" .. id .. ".json")
  if not ok_read or type(text) ~= "string" then return nil end
  local decoded_ok, value = pcall(json.decode, text)
  return (decoded_ok and type(value) == "table") and value or nil
end

-- ---- 0. the capability is WIRED, not only implemented --------------------------------------------
-- Measured 2026-11-10 (openclaw, 3ea2917f): the branch that serves `update` in
-- lua/core/server.lua was added with its comment and WITHOUT the line that calls this module, so
-- every remote update answered `plugin_not_found:update` - the call fell through to the plugin
-- dispatcher. This test calls the module directly, so it was green; nothing here could see the
-- wiring. These two checks read the server the way the node loads it: the branch must return this
-- module, and the capability must be named in the managed allow-list (else a bound peer answers
-- `capability_not_granted` before the branch is reached).
local server_source = host.read_file("lua/core/server.lua") or ""
local lines = {}
for line in server_source:gmatch("%C+") do lines[#lines + 1] = line end
local branch = nil
for index, line in ipairs(lines) do
  -- Since mission peer-is-local P5 `update` is a node-protocol ROUTE, served by serve_protocol's `route == "update"`
  -- branch (an older caller's capability of that name reaches the same branch, MIGRATION until P6).
  if line:find('elseif route == "update" then', 1, true) then branch = index break end
end
ok(branch ~= nil, "lua/core/server.lua has an `update` branch in serve_protocol")
local call
for index = (branch or 0) + 1, #lines do
  local line = lines[index]
  if line:match("^%s*%-%-") then
    -- a comment is not a statement; keep looking
  else
    call = line
    break
  end
end
ok(call ~= nil and call:find('return dofile("lua/core/remote_update.lua").serve(args, caller)', 1, true) ~= nil,
  "and its first statement hands the call to this module (a comment alone is an empty block, and Lua accepts it)",
  tostring(call))
ok(server_source:find("update=true", 1, true) ~= nil,
  "the capability is named in the managed allow-list a bound peer checks first")
ok(server_source:find('MESH_VERBS', 1, true) ~= nil and server_source:find("update = true", 1, true) == nil,
  "and it is NOT classified in MESH_VERBS, so a roster attestation grades it `call`")

-- ---- 1. a guest is refused, and nothing happens -------------------------------------------------
issued = {}
local refused = remote.serve({ action = "request", commit = TARGET }, GUEST)
ok(refused and refused.error == "forbidden_role", "a guest is refused", refused and refused.error)
ok(#issued_matching("request deploy") == 0, "and no install was asked for")
ok(#issued_matching("git") == 0, "and the guest could not even move this node's tree")
ok(head == BASE, "the tree did not move for a guest")
-- A REFUSED ROLE WRITES NO ACCEPT RECORD (review): the role check is the FIRST thing serve() does, so a
-- caller this node will not admit must leave nothing behind - no claim, no accept record, no operation.
local accepted_dir = dofile("lua/core/accepted.lua").root(remote.accept_root())
local before_accepts = #(listing(accepted_dir) or "")
local refused_guest = remote.serve({ action = "request", commit = TARGET }, GUEST)
ok(refused_guest and refused_guest.error == "forbidden_role", "a guest is refused before anything else",
  refused_guest and tostring(refused_guest.error))
ok(#(listing(accepted_dir) or "") == before_accepts, "and no accept record exists for it",
  listing(accepted_dir))

-- Simulate a managed guest in memory. A master label alone isn't an operator grant.
do
  local enrollment = dofile('lua/core/enrollment.lua')
  local path, getenv, read_file = enrollment.path(), host.getenv, host.read_file
  local profile = {schema=1, service='https://example.invalid', local_role='guest',
    active=true, expires_at=host.now()+3600, operators={{node_id=MASTER.node_id, public_key=MASTER.public_key}}}
  host.getenv = function(name)
    if name == 'WASM_AGENT_MANAGED' then return '1' end
    return getenv(name)
  end
  host.read_file = function(file)
    if file == path then return json.encode(profile) end
    return read_file(file)
  end
  local peer = remote.serve({action='check'}, MASTER)
  ok(peer.ok and peer.target_role == 'guest', 'the pinned operator can inspect a managed guest')
  local other = {role='master', name=MASTER.name, node_id=MASTER.node_id, public_key=GUEST.public_key}
  local function refused(caller, why)
    local reply = remote.serve({action='check'}, caller)
    ok(reply.error == 'forbidden_role' and reply.effect == 'none', why)
  end
  refused(other, 'a different operator key cannot inspect the guest')
  profile.active = false
  refused(MASTER, 'revocation blocks the pinned operator')
  profile.active, profile.expires_at = true, host.now()-1
  refused(MASTER, 'expiry blocks the pinned operator')
  host.getenv, host.read_file = getenv, read_file
end

-- The peer may itself be a guest. Authority comes from the verified caller,
-- not from promoting the target. Checking prerequisites must not queue work.
local saved_getenv = host.getenv
host.getenv = function(name)
  if name == 'WASM_AGENT_NODE_ROLE' then return 'guest' end
  return saved_getenv(name)
end
ok(dofile('lua/core/nodes.lua').role() == 'guest', 'the receiving node is a guest')
local denied_check = remote.serve({ action = 'check' }, GUEST)
ok(denied_check.error == 'forbidden_role', 'a guest caller cannot inspect another peer through update')
local checked_guest = remote.serve({ action = 'check' }, MASTER)
ok(checked_guest.ok and checked_guest.target_role == 'guest' and checked_guest.installed_commit == BASE,
  'the authorized master can inspect the guest and see its installed commit', json.encode(checked_guest))
ok(#started_operations == 0 and #issued_matching('request deploy') == 0 and head == BASE,
  'checks neither change the tree nor start an operation or install')

-- ---- 2. a master is admitted, and the peer's own installer door is used -------------------------
issued, log_lines = {}, {}
local admitted = remote.serve({ action = "request", commit = TARGET, reason = "the fabric update test",
  session = "session-1" }, MASTER)
host.getenv = saved_getenv
-- ACCEPTED, NOT QUEUED (mission fleet-update-survives-a-slow-relay, item 2): the pre-update backup and
-- the sentinel request are 108 s on `work` against a 42 s relay deadline, so they are handed to a child
-- of this node's own operation manager and the peer answers at once. The child runs the SAME update.run()
-- the inline path ran, and this row runs it in-process below - so what follows still checks the record
-- that deploy writes, not a promise.
ok(admitted and admitted.ok == true and admitted.state == "accepted", "a master is admitted at once",
  admitted and (admitted.error or admitted.state))
ok(admitted.detached == true, "and the answer says the work is detached, not done")
ok(head == TARGET, "the peer's tree is at the requested landed commit", head)
ok(admitted.record ~= nil and admitted.record ~= "", "the answer names an audit record")
local spawned = started_operations[#started_operations]
ok(spawned ~= nil, "the accept started one operation on this node")
local spawn_args = spawned and spawned.request and spawned.request.args or {}
ok(spawn_args[#spawn_args - 1] == "--accept" and spawn_args[#spawn_args] == admitted.record,
  "the child is `wa update --accept <the id this request was accepted under>`", table.concat(spawn_args, " "))
-- THE SAME ID AGAIN STARTS NOTHING (item 2): a caller whose relay deadline expired retries, and a
-- retry must not run a second update.
local before_retry = #started_operations
local retried = remote.serve({ action = "request", commit = TARGET, reason = "the fabric update test",
  session = "session-1", id = admitted.record }, MASTER)
ok(retried and retried.ok == true and retried.already == true and retried.record == admitted.record,
  "a retry with the same request id is answered from the record, not run again",
  retried and tostring(retried.error or retried.already))
ok(#started_operations == before_retry, "and it started nothing new")
local tail = remote.run_accepted(admitted.record)
ok(tail and tail.ok == true and tail.already ~= true, "the detached tail ran and queued the deploy", json.encode(tail or {}))
-- ONCE (review item b): the verb that prepares a deploy is a claim. A second run for the same id answers
-- what it is and starts NOTHING - one request, one deploy, however many times it is asked.
local second_tail = remote.run_accepted(admitted.record)
ok(second_tail and second_tail.already == true, "the verb twice starts nothing the second time",
  second_tail and (second_tail.error or tostring(second_tail.already)))
ok(#started_operations == before_retry, "and no second operation was started for it (the child IS this call, in a real run)", tostring(#started_operations))
ok(#issued_matching("request deploy") == 1, "nor a second sentinel request: one deploy for one id",
  table.concat(issued, " | "))
operations[spawned.id].settled = true
operations[spawned.id].code = 0
-- The phase the caller polls is the accept record's own (not the deploy's outcome, which section 5 reads
-- from installed.txt): after the tail has queued the deploy it answers "queued", which is a phase and
-- not the word "installed".
-- A CHILD STARTED FOR AN ID THIS NODE CANNOT FIND IS A FAILURE, NOT A QUIET RETURN (review item a):
-- the deploying call writes its record BEFORE it starts the child, so a missing record means the child
-- has no work - and an accept left reading "accepted" forever is exactly what that ordering bug did.
local orphan = remote.run_accepted("orphan-request-id-0001")
ok(orphan.ok == false and orphan.error == "accept_record_missing",
  "a child with no record fails by name", orphan and tostring(orphan.error))
local orphan_phase = remote.accept_phase("orphan-request-id-0001")
ok(orphan_phase.record == true and orphan_phase.state == "failed",
  "and the accept it settles says failed", tostring(orphan_phase.state))
local phase = remote.accept_phase(admitted.record)
ok(phase.record == true and phase.state == "queued", "the phase is readable by the id the caller holds",
  tostring(phase.record) .. "/" .. tostring(phase.state))
local deploy_calls = issued_matching("request deploy")
ok(#deploy_calls == 1, "exactly one deploy request was written", tostring(#deploy_calls))
ok(deploy_calls[1]:find("--if-no-pending", 1, true) ~= nil, "and it dedupes like the local /update")
-- The peer's host stamps `child` on every shell it runs for an inbound peer call, and the sentinel
-- refuses a child; this command is a signed master request the binding/roster already admitted, so
-- the marker is cleared for exactly this command and nothing else.
ok(deploy_calls[1]:sub(1, 23) == "WASM_AGENT_PROVENANCE= ",
  "the one sentinel command runs without the child marker (and only this command)", deploy_calls[1]:sub(1, 40))
ok(deploy_calls[1]:find("the fabric update test", 1, true) ~= nil, "and it carries the reason the master gave")
ok(#issued_matching("preflight") >= 1, "the peer's own watcher was proved before queueing")

-- ---- 3. the audit line names the requester, its id and the target commit ------------------------
local record = record_of(admitted.record)
ok(record ~= nil, "the audit record was written on the peer")
ok(record.requester.node_id == MASTER.node_id, "it names the requesting node's id", record.requester.node_id)
ok(record.requester.name == MASTER.name, "and its name", record.requester.name)
ok(record.requester.basis == "roster", "and the basis it was admitted on", record.requester.basis)
ok(record.requester.session == "session-1", "and the requesting session", record.requester.session)
ok(record.target_commit == TARGET, "and the target commit", record.target_commit)
ok(record.state == "queued" and record.door == "deploy", "and which door performed it", record.door)
local audited = false
for _, line in ipairs(log_lines) do
  if line:find("remote-update admitted", 1, true) and line:find(MASTER.node_id, 1, true)
    and line:find(TARGET:sub(1, 12), 1, true) then audited = true end
end
ok(audited, "the audit LINE carries the requester id and the commit prefix")
-- One line per EVENT, never a stream: the accept writes "accepted" and the tail writes "admitted", which
-- is the whole point of separating them - an operator reading the node's log sees when it took the
-- request and when it queued the deploy, two facts that used to be one and were lost when the caller's
-- deadline expired in between.
ok(#log_lines == 2, "exactly one accepted line and one admitted line for one request", tostring(#log_lines) .. ": " .. table.concat(log_lines, " | "))
ok(log_lines[1]:find("remote-update accepted", 1, true) ~= nil, "the first line is the accept", tostring(log_lines[1]))

-- A CLAIM THAT CANNOT BE MADE IS NOT A CLAIM THAT WAS LOST (Fable's review of a+b): with mkdir
-- unanswered the node cannot prove the run has not already happened, so the accept is settled FAILED with
-- that reason - never answered "already", which would leave the caller polling "accepted" forever.
local unclaimable_request = remote.serve({ action = "request", commit = TARGET, reason = "claim test" }, MASTER)
ok(unclaimable_request and unclaimable_request.ok == true, "a second request is accepted",
  unclaimable_request and tostring(unclaimable_request.error))
local accepted_dir_before = listing(accepted_dir)
break_claim = true
local unclaimable = remote.run_accepted(unclaimable_request.record)
break_claim = false
ok(unclaimable and unclaimable.ok == false and unclaimable.error == "accept_claim_unavailable",
  "a claim that cannot be made is refused by name, not answered already", json.encode(unclaimable or {}))
local unclaimable_phase = remote.accept_phase(unclaimable_request.record)
ok(unclaimable_phase.state == "failed", "and the accept it settles says failed, so no caller polls forever", tostring(unclaimable_phase.state))
ok(accepted_dir_before ~= nil, "(the records directory is readable)")


-- ---- 4. a commit that is not on main, a tree that cannot fast-forward, a dirty tree -------------
issued = {}
local not_landed = remote.serve({ action = "request", commit = NEWER }, MASTER)
ok(not_landed.error == "commit_not_on_main", "a commit that is not on origin/main is refused", not_landed.error)
ok(#issued_matching("request deploy") == 0, "and nothing was queued for it")
ok(not_landed.audit_id ~= nil and record_of(not_landed.audit_id) ~= nil, "the refusal is recorded too")

head = BASE
ff_fails = true
local unreachable = remote.serve({ action = "request", commit = TARGET }, MASTER)
ok(unreachable.error == "commit_not_reachable", "a tree that cannot fast-forward is refused", unreachable.error)
ok(#issued_matching("request deploy") == 0, "and nothing was queued for it either")
ff_fails = false
head = TARGET
dirty = " M lua/core/update.lua\n"
local dirty_refusal = remote.serve({ action = "request", commit = TARGET }, MASTER)
ok(dirty_refusal.error == "tree_dirty", "a dirty tree is refused, as the gate refuses it", dirty_refusal.error)
dirty = ""

-- ---- 5. the outcome comes back from the peer's own files, and says PREBUILT ---------------------
-- The installer's own verdict for this exact request id, in the install directory, and an install
-- record that names the requested commit with the prebuilt release it came from.
put(install .. "/deploy-result.json", json.encode({ ok = true, commit = TARGET:sub(1, 8),
  request_id = record.sentinel_request_id, detail = "installed " .. TARGET:sub(1, 8), at = os.date("!%Y-%m-%dT%H:%M:%SZ") }))
put(install .. "/installed.txt", "commit=" .. TARGET .. "\nbranch=main\nbinary_source=prebuilt-release\nbinary_release=node-" .. TARGET:sub(1, 12) .. "\n")

local peer_status = remote.serve({ action = "status", id = admitted.record }, MASTER)
ok(peer_status.ok == true and peer_status.state == "installed", "status reads it as installed", peer_status.state)
ok(peer_status.verified == true, "and says it is verified by installed.txt")
ok(peer_status.installed_binary and peer_status.installed_binary.source == "prebuilt-release",
  "and names the prebuilt release that was installed", peer_status.installed_binary and peer_status.installed_binary.source)
ok(record_of(admitted.record).outcome == "installed", "the peer's record settled once, in place")

-- The install went further than the request: main moved while the request waited, so installed.txt names
-- a DESCENDANT of the commit that was asked for. That is installed, not "running" - the requested commit
-- is contained in what was installed (measured on `work`, 2026-11-10).
put(install .. "/installed.txt", "commit=" .. NEWER .. "\nbranch=main\n")
local descendant = remote.serve({ action = "status", id = admitted.record }, MASTER)
ok(descendant.state == "installed", "an install of a descendant counts as installed", descendant.state)
ok(descendant.contains_target == true, "and the answer says the requested commit is contained, not equal")
ok(tostring(descendant.detail):find("contains the requested", 1, true) ~= nil, "in words a caller can act on", descendant.detail)
put(install .. "/installed.txt", "commit=" .. TARGET .. "\nbranch=main\nbinary_source=prebuilt-release\nbinary_release=node-" .. TARGET:sub(1, 12) .. "\n")

-- Another master's record is not readable through this node's id.
local stranger = remote.serve({ action = "status", id = admitted.record },
  { role = "master", node_id = "another-master", name = "elsewhere" })
ok(stranger.error == "not_your_record", "a record is readable by the node that asked for it", stranger.error)

-- ---- 6. one outcome notice, back to the requesting session -------------------------------------
-- The master half speaks to the peer through the same signed call the fabric uses; here that call is
-- this node answering itself, so the notice path is exercised end to end rather than imitated.
local function loopback(selector, capability, args)
  assert(capability == "update", "the master must call the update capability")
  return remote.serve(args, MASTER)
end

local asked = remote.request(loopback, "peer", { commit = TARGET, reason = "notice test", session = "session-1" })
ok(asked.ok == true and asked.record ~= nil, "the master's request returns the peer's record id")
local pending = remote.pending(asked.record)
ok(pending ~= nil and pending.session == "session-1", "the master remembers which session asked",
  pending and pending.session)

local first = remote.status(loopback, "peer", { id = asked.record, session = "session-1" })
ok(first.state == "installed", "status reports the settled state", first.state)
ok(first.notice == true and first.notice_text ~= nil, "the first read hands the outcome to the requesting session")
ok(first.notice_text:find("installed", 1, true) ~= nil, "and the notice says what happened", first.notice_text)
local second = remote.status(loopback, "peer", { id = asked.record, session = "session-1" })
ok(second.state == "installed" and second.notice == false, "a second read does not tell the session twice")
local other_session = remote.status(loopback, "peer", { id = asked.record, session = "session-99" })
ok(other_session.notice == false, "and a different session is not handed someone else's notice")
ok(remote.pending(asked.record).notified_at ~= nil, "the delivery is recorded, not inferred")

-- ---- 7. the rendezvous door ---------------------------------------------------------------------
-- `request run` takes a script and no arguments, so the arguments live in a wrapper written into a
-- directory this node's sentinel may execute from (`WA_SENTINEL_SCRIPTS`).
local scripts_dir = install .. "/scripts"
put(scripts_dir .. "/.keep", "")
local previous_scripts = os.getenv("WA_SENTINEL_SCRIPTS")
local scripts_env = scripts_dir
host.getenv = function(name)
  if name == "WA_SENTINEL_SCRIPTS" then return scripts_env end
  return os.getenv(name)
end
issued = {}
local rendezvous = remote.serve({ action = "request", rendezvous = true, commit = TARGET, reason = "rendezvous test" }, MASTER)
ok(rendezvous.ok == true and rendezvous.kind == "rendezvous", "the rendezvous door is admitted",
  rendezvous and (rendezvous.error or rendezvous.kind))
local run_calls = issued_matching("request run")
ok(#run_calls == 1, "and exactly one run request was written", tostring(#run_calls))
local wrapper_path = run_calls[1] and run_calls[1]:match("%-%-script '([^']+)'")
ok(wrapper_path ~= nil and wrapper_path:find((scripts_dir:gsub("\\", "/")), 1, true) == 1,
  "the script is inside a directory WA_SENTINEL_SCRIPTS names", wrapper_path)
local wrapper_text = wrapper_path and host.read_file(wrapper_path) or ""
ok(wrapper_text:find("deploy-rendezvous.sh", 1, true) ~= nil, "the wrapper calls the supported script")
ok(wrapper_text:find("exec bash ", 1, true) ~= nil,
  "through bash, because the script is mode 100644 and `exec <script>` answers EACCES")
ok(wrapper_text:find(TARGET, 1, true) ~= nil, "with the exact landed commit")
ok(wrapper_text:find(MASTER.name, 1, true) ~= nil or wrapper_text:find("rendezvous test", 1, true) ~= nil,
  "and a reason that names who asked")
-- A finished rendezvous deploy: the sentinel's own run record is the outcome.
put(sentinel_dir .. "/done/1700000000-22.json", json.encode({ at = os.time(), ok = true, phase = "completed",
  detail = "rendezvous installed " .. TARGET:sub(1, 8) }))
local rendezvous_status = remote.serve({ action = "status", id = rendezvous.record }, MASTER)
ok(rendezvous_status.state == "installed", "the run record settles the rendezvous request", rendezvous_status.state)
-- A node whose sentinel has no script directory refuses by name rather than queueing something that
-- cannot run. (`host.getenv` here reports the node's own `WA_SENTINEL_SCRIPTS`; the test controls it so
-- both answers are reachable.)
scripts_env = ""
local unconfigured = remote.serve({ action = "request", rendezvous = true, commit = TARGET }, MASTER)
ok(unconfigured.error == "rendezvous_scripts_unconfigured", "an unconfigured run door is refused by name",
  tostring(unconfigured.error) .. " / " .. tostring(unconfigured.observed))
scripts_env = scripts_dir
host.getenv = real_host.getenv

-- ---- 7b. a rollback writes the pin ON THE NODE, naming the commit it went back from -------------------------
-- A pin that lives only in the coordinator's store protects the node from requests made through that coordinator
-- and from nothing else: an install started ON the node (its sentinel's tree deploy, a hand-run upgrade.sh or
-- fleet-install.sh) read nothing at all. So the rollback records the same move in the node's own store, named by
-- its own name AND its id, with the commit it went back from as the awaited commit - a pin that can never release
-- is a pin that has to be lifted by hand, which is the failure this whole round is about.
-- the rollback door runs a script from WA_SENTINEL_SCRIPTS, so the stub above is put back for it
host.getenv = function(name)
  if name == "WA_SENTINEL_SCRIPTS" then return scripts_dir end
  return os.getenv(name)
end
local rollback = remote.serve({ action = "request", rollback = true, reason = "back to the pair that worked" }, MASTER)
ok(rollback.ok == true and rollback.kind == "rollback", "a rollback is queued",
  rollback and (rollback.error or rollback.kind))
ok(rollback.pin ~= nil, "and it writes the node's own pin",
  tostring(rollback.pin_problem and rollback.pin_problem.error))
local pins_text = host.read_file(dofile('lua/core/pins.lua').path()) or ""
ok(pins_text:find("kind=rollback", 1, true) ~= nil, "the node's store carries a rollback record")
ok(pins_text:find("state=active", 1, true) ~= nil, "as an active pin")
-- the commit the rollback goes BACK FROM is the one the install record names before it runs (the deploy above
-- moved it to TARGET), and that is what the pin must name: "unknown" is what this used to say.
ok(pins_text:find("rolled_back_from=" .. TARGET, 1, true) ~= nil, "which names the commit it went back from", pins_text:sub(1, 220))
ok(pins_text:find("await=", 1, true) == nil,
  "and awaits NOTHING by default: the commit it went back from contains the change being held off", pins_text:sub(1, 260))
ok(pins_text:find("rolled_back_from=" .. TARGET, 1, true) ~= nil,
  "the commit it went back from is kept for the reader", pins_text:sub(1, 260))
ok(pins_text:find("node_id=", 1, true) ~= nil, "and carries the node's id, so a pin is found by either spelling")

-- ---- 7c. the coordinator's own pin says the same thing ------------------------------------------------
local loopback = function(selector, capability, args) return remote.serve(args, MASTER) end
host.getenv = function(name)
  if name == "WA_SENTINEL_SCRIPTS" then return scripts_dir end
  return os.getenv(name)
end
local moved = remote.request(loopback, "peer", { rollback = true, reason = "and the coordinator records it too" })
ok(moved.ok == true, "the coordinator's rollback request is admitted", tostring(moved.error))
ok(moved.pin ~= nil, "and the coordinator writes its own pin",
  tostring(moved.pin_problem and moved.pin_problem.error))
ok(moved.pin and moved.pin.rolled_back_from == TARGET, "which names the commit it went back from",
  moved.pin and tostring(moved.pin.rolled_back_from))
ok(moved.pin and trim(moved.pin.await) == "",
  "and does NOT default its awaited commit to that commit (item 2: that is the history containing the bad change)",
  moved.pin and tostring(moved.pin.await))
ok(moved.pin_next ~= nil and moved.pin_next:find("--unpin", 1, true) ~= nil,
  "and says how to get out of it", tostring(moved.pin_next))
-- ...and a plain deploy of a pinned node is refused, with the ways out named. (The pin below is written for the
-- SELECTOR the request uses; in the field the node's own record names the node and this one names the operator's
-- alias for it, which is why pins.active matches both spellings.)
dofile('lua/core/pins.lua').set({ node = "peer", commit = NEWER, reason = "held where the operator put it" })
local gate = remote.request(loopback, "peer", { commit = TARGET, reason = "an ordinary deploy" })
ok(gate.error == "node_pinned", "a pinned node refuses an ordinary deploy", tostring(gate.error))
ok(gate.next ~= nil and gate.next:find("--unpin", 1, true) ~= nil, "and names the way out", tostring(gate.next))
-- ...while --force without a reason is not an override at all.
local forced = remote.request(loopback, "peer", { commit = TARGET, force = true })
ok(forced.error == "override_reason_required", "--force without a reason does not move a pinned node",
  tostring(forced.error))
host.getenv = real_host.getenv

-- ---- 7d. round-3 item 2: the pin does not release on the commit it rolled back from ------------------
-- The released-by-ancestry rule is the operator's own statement: a target that CONTAINS the commit an operator
-- NAMED with --await. A rollback pin names none, so the ordinary deploy of main - which contains the very commit
-- the rollback went back from - must not release it.
local pins_mod = dofile('lua/core/pins.lua')
local held_back = pins_mod.active("peer")
ok(held_back ~= nil, "the pinned node is still pinned before the case")
local released_by_from = pins_mod.released(held_back, TARGET, install)
ok(released_by_from and released_by_from.released == false,
  "a target that contains the commit it went back from does NOT release the pin",
  released_by_from and tostring(released_by_from.why))
ok(tostring(released_by_from and released_by_from.why):find("names no awaited commit", 1, true) ~= nil,
  "and says why: the pin names no awaited commit", released_by_from and tostring(released_by_from.why))
local named = pins_mod.set({ node = "peer2", commit = "unknown", rolled_back_from = TARGET,
  await = TARGET, reason = "held until the fix lands" })
local released_by_named = pins_mod.released(named, TARGET, install)
ok(released_by_named and released_by_named.released == true,
  "the awaited commit an operator NAMED releases the pin",
  released_by_named and tostring(released_by_named.why))
pins_mod.clear("peer2", { reason = "case done" })

-- ---- 7e. round-3 item 6: a plain update does not claim it releases a pin ------------------------------
local plain = remote.request(loopback, "peer", { reason = "an ordinary deploy, no commit named" })
ok(plain.error == "node_pinned", "a plain update of a pinned node is refused", tostring(plain.error))
ok(tostring(plain.message):find("releases nothing", 1, true) ~= nil,
  "and the message says it releases nothing", tostring(plain.message))
ok(tostring(plain.message):find("names no target to compare", 1, true) ~= nil,
  "...because it names no target to compare", tostring(plain.message))
ok(tostring(plain.next):find("no ordinary deploy releases it", 1, true) ~= nil,
  "and the way out does not promise a deploy releases a pin that names no awaited commit", tostring(plain.next))

-- ---- 7f. round-3 item 5: --unpin names the node, needs a reason, and reaches the node's own store ----
-- Two halves, tested separately because they run on different machines. The CLI clears THIS coordinator's store
-- and then asks the node; the peer action clears the node's OWN store. In this fixture there is no peer called
-- "peer", so the CLI's call comes back refused - which is exactly the case the message has to describe without
-- pretending: "this coordinator's store: released; the node refused (...), so its own pin is still in force".
ok(remote.cli({ "update", "peer", "--unpin" }) == 1,
  "an unpin with no reason is refused by the CLI", "no reason given")
ok(pins_mod.active("peer") ~= nil, "and the pin is still in force")
local unreachable_unpin = remote.cli({ "update", "peer", "--unpin", "--reason", "release-glibc landed" })
ok(unreachable_unpin == 1, "a release that cannot reach the node fails, and says so",
  tostring(unreachable_unpin))
ok(pins_mod.active("peer") == nil, "this coordinator's copy was released")
local node_name = tostring(dofile('lua/core/nodes.lua').node_name() or "")
ok(node_name ~= "", "the fixture node has a name", node_name)
pins_mod.set({ node = node_name, commit = TARGET, reason = "held where the operator put it" })
ok(pins_mod.active(node_name) ~= nil, "the node carries its own pin")
local bare = remote.serve({ action = "unpin" }, MASTER)
ok(bare.error == "unpin_reason_required",
  "the peer action refuses an unpin with no reason", tostring(bare.error))
ok(pins_mod.active(node_name) ~= nil, "and the node's pin is untouched")
local released = remote.serve({ action = "unpin", reason = "release-glibc landed" }, MASTER)
ok(released.ok == true and released.released == true,
  "the peer action releases the node's OWN pin", tostring(released.error or released.status))
ok(released.node == node_name, "and names the node it released", tostring(released.node))
ok(tostring(released.message):find("released the pin on this node", 1, true) ~= nil,
  "saying what it released", tostring(released.message))
ok(pins_mod.active(node_name) == nil, "and the node is no longer pinned")
local cleared_text = host.read_file(pins_mod.path()) or ""
ok(cleared_text:find("state=cleared", 1, true) ~= nil, "the release is a record, not a deletion")
ok(cleared_text:find("released on request by", 1, true) ~= nil, "which names who asked")
local caller_only = remote.serve({ action = "unpin", reason = "someone below the master asks" },
  { role = "guest", node_id = "guest-1", name = "guest" })
ok(caller_only.error == "forbidden_role", "and a guest may not release a pin", tostring(caller_only.error))

-- ---- 7g. round-3 item 5: the NODE honours a forced deploy only with a reason, and records it -------
local force_bare = remote.serve({ action = "request", commit = TARGET, force_note = "forced past pin x" }, MASTER)
ok(force_bare.error == "override_reason_required",
  "a forced deploy with no reason is refused on the NODE", tostring(force_bare.error))
local forced_ok = remote.serve({ action = "request", commit = TARGET, force_note = "forced past pin x",
  reason = "the operator overrode the pin" }, MASTER)
ok(forced_ok.ok == true, "a forced deploy WITH a reason is admitted",
  tostring(forced_ok.error or forced_ok.status))
-- the deploy door is detached now: the tail is what writes the installer's command line
local forced_tail = remote.run_accepted(forced_ok.record)
ok(forced_tail and forced_tail.ok == true, "and its detached tail queued it",
  forced_tail and tostring(forced_tail.detail))
local forced_record = forced_ok.record and remote.record(forced_ok.record) or {}
ok(forced_record.forced == true, "and the node's own record says it was forced")
ok(forced_record.force_note == "forced past pin x", "with the note the coordinator sent",
  tostring(forced_record.force_note))
ok(forced_record.override_reason == "the operator overrode the pin",
  "and the reason, in the node's own words", tostring(forced_record.override_reason))
local forced_deploy = issued_matching("request deploy")
local forced_command = ""
for _, line in ipairs(forced_deploy) do
  if tostring(line):find("--force", 1, true) ~= nil then forced_command = tostring(line) end
end
ok(forced_command ~= "", "and the force reaches the installer's own command line", tostring(#forced_deploy))
ok(forced_command:find("--reason", 1, true) ~= nil, "with its reason beside it", forced_command)

-- ---- 7h. item 28: a node installed FROM a release takes the release mode ------------------------
-- A node installed from a release has no tree at all, so prepare_tree refuses it before anything is
-- attempted (no_runtime_tree) and the only remaining path was a hand-run upgrade.sh on the machine.
-- `release` is that procedure as one mode: fetch the signed release, install it with scripts/upgrade.sh as
-- a NEIGHBOUR process, then prove the result from the kernel (/proc/<pid>/exe) and from the binary itself
-- (--build-info). The fixture's tree is taken away below, which is exactly the state of such a node.
local real_tree = tree
local saved_runtime = host.read_file(install .. "/runtime-worktree.txt")

-- Without the mode the same fixture is refused by name, which is the behaviour item 28 replaces.
-- The tree is removed from the FACTS, not only from the record: M.runtime_tree falls back to the working
-- directory when runtime-worktree.txt is gone (a checkout IS a tree), and the suite runs inside one. A
-- release-installed node has neither, so that is what this stubs.
local real_facts = remote.facts
remote.facts = function()
  local facts = real_facts()
  facts.tree, facts.tree_source = nil, nil
  facts.candidate, facts.candidate_bytes = nil, nil
  return facts
end
issued = {}
local treeless = remote.serve({ action = "request", commit = TARGET, reason = "treeless binary request" }, MASTER)
ok(treeless.error == "no_runtime_tree", "a node with no tree is refused for an ordinary deploy",
  tostring(treeless.error))
ok(#issued_matching("request deploy") == 0, "and nothing was queued for it")

-- The release mode uses the same run door as the rendezvous, so this node must name the directory its
-- sentinel may execute from (section 7 restored the real environment, which names none).
scripts_env = scripts_dir
host.getenv = function(name)
  if name == "WA_SENTINEL_SCRIPTS" then return scripts_env end
  return os.getenv(name)
end
issued, log_lines = {}, {}
local release_answer = remote.serve({ action = "request", mode = "release", commit = TARGET,
  reason = "release mode" }, MASTER)
ok(release_answer.ok == true, "the release mode is admitted on a node with no tree",
  tostring(release_answer.error or release_answer.status))
ok(release_answer.kind == "release", "and the node records it as a release install, not a deploy",
  tostring(release_answer.kind))
ok(#issued_matching("request deploy") == 0, "no tree deploy was asked for")
local release_runs = issued_matching("request run")
ok(#release_runs == 1, "exactly one run request was written", tostring(#release_runs))
local release_wrapper_path = release_runs[1] and release_runs[1]:match("%-%-script '([^']+)'")
ok(release_wrapper_path ~= nil and release_wrapper_path:find((scripts_dir:gsub("\\", "/")), 1, true) == 1,
  "the script is inside a directory WA_SENTINEL_SCRIPTS names", release_wrapper_path)
local release_wrapper = release_wrapper_path and host.read_file(release_wrapper_path) or ""
ok(release_wrapper ~= "", "the run names a wrapper inside WA_SENTINEL_SCRIPTS")
ok(release_wrapper:find("scripts/release%-install%.sh") ~= nil,
  "and it runs the supported script, not a composed shell", release_wrapper)
ok(release_wrapper:find(TARGET, 1, true) ~= nil, "with the commit to install")

-- 7h-f. THE OPERATOR'S OVERRIDE REACHES THE SCRIPT THAT INSTALLS. release-install.sh runs upgrade.sh, and
-- upgrade.sh is what asks the ancestry question again - so a forced request whose reason stops at this
-- module is a force that did nothing. MEASURED 21/11: a release install with --force --reason was refused
-- by upgrade.sh (ancestry_unknown) and the reason appears in no record. The wrapper the sentinel runs is
-- where the decision has to be visible, so that is what the assertions read.
issued = {}
local forced_release = remote.serve({ action = "request", mode = "release", commit = TARGET,
  force_note = "forced past pin pin-abc: the aarch64 node must reach bfad4f8f", reason = "the aarch64 node must reach bfad4f8f" }, MASTER)
ok(forced_release.ok == true, "a forced release request is admitted", tostring(forced_release.error or forced_release.status))
local forced_runs = issued_matching("request run")
ok(#forced_runs == 1, "and one run request was written", tostring(#forced_runs))
local forced_path = forced_runs[1] and forced_runs[1]:match("%-%-script '([^']+)'")
local forced_wrapper = forced_path and host.read_file(forced_path) or ""
ok(forced_wrapper:find("WA_UPGRADE_FORCE_REASON=", 1, true) ~= nil,
  "the wrapper exports WA_UPGRADE_FORCE_REASON, the one variable upgrade.sh reads as its override", forced_wrapper)
ok(forced_wrapper:find("the aarch64 node must reach bfad4f8f", 1, true) ~= nil,
  "and it carries the operator's own reason, so installed.txt can say who decided and why", forced_wrapper)

-- AND AN UNFORCED RELEASE CLEARS IT. A node's environment can carry a reason from an earlier forced install
-- (measured 2026-10-20: a deploy's reason outlived the deploy and was recorded by a later hand-run upgrade),
-- so the ordinary path must say "no override" out loud rather than inherit one.
issued = {}
local plain_release = remote.serve({ action = "request", mode = "release", commit = TARGET, reason = "ordinary release" }, MASTER)
ok(plain_release.ok == true, "an ordinary release request is admitted", tostring(plain_release.error or plain_release.status))
local plain_runs = issued_matching("request run")
local plain_path = plain_runs[1] and plain_runs[1]:match("%-%-script '([^']+)'")
local plain_wrapper = plain_path and host.read_file(plain_path) or ""
ok(plain_wrapper:find("export WA_UPGRADE_FORCE_REASON=''", 1, true) ~= nil,
  "an unforced release exports an EMPTY override, so it cannot inherit an earlier install's reason", plain_wrapper)
ok(plain_wrapper:find("the aarch64 node must reach bfad4f8f", 1, true) == nil,
  "and none of the previous request's reason survives into it", plain_wrapper)


-- The mode is refused by name when it is misspelled, so a typo cannot perform the default deploy.
issued = {}
local typo = remote.serve({ action = "request", mode = "relase", commit = TARGET }, MASTER)
ok(typo.error == "mode_unknown", "a misspelled mode is refused by name", tostring(typo.error))
ok(#issued_matching("request deploy") == 0 and #issued_matching("request run") == 0,
  "and nothing was asked of the node")


-- 7h-g. THE OVERRIDE SURVIVES A REAL SHELL. The assertions above read the wrapper text; this one RUNS it,
-- because a bug that crosses a process boundary is only proved across one. The script the wrapper execs is a
-- fixture that prints its own environment, so the assertion reads what an install path actually inherits.
local probe_scripts = fixture .. "/release-probe/scripts"
host.exec("mkdir -p " .. probe_scripts)
put(probe_scripts .. "/release-install.sh", "#!/usr/bin/env bash\nenv\n")
host.exec("chmod +x " .. probe_scripts .. "/release-install.sh")
local real_facts_probe = remote.facts
local probe_install = fixture .. "/release-probe"
remote.facts = function()
  local f = real_facts_probe()
  f.tree, f.tree_source = nil, nil
  -- The record names the install directory this node reports, and the wrapper execs THAT path: the probe
  -- script must be the one the wrapper would really run, or the assertion would prove a shell ran something.
  f.install = probe_install
  return f
end
issued = {}
local probed = remote.serve({ action = "request", mode = "release", commit = TARGET,
  force_note = "forced past pin pin-abc: the aarch64 node must reach bfad4f8f",
  reason = "the aarch64 node must reach bfad4f8f" }, MASTER)
ok(probed.ok == true, "a forced release install over a probe script is admitted", tostring(probed.error or probed.status))
local probe_runs = issued_matching("request run")
local probe_wrapper = probe_runs[1] and probe_runs[1]:match("%-%-script '([^']+)'")
local probe_out = tostring(probe_wrapper and host.exec("bash " .. probe_wrapper .. " 2>&1") or "")
-- The exported text is record.override_reason (the operator's own sentence), not the pin-prefixed force_note:
-- that is the value upgrade.sh writes into installed.txt as the reason for the move.
ok(probe_out:find("WA_UPGRADE_FORCE_REASON=the aarch64 node must reach bfad4f8f", 1, true) ~= nil,
  "RUNNING the wrapper hands upgrade.sh the override in WA_UPGRADE_FORCE_REASON, not only in a comment", probe_out)
ok(probe_out:find("WA_UPGRADE_VIA=remote-update.sh", 1, true) ~= nil,
  "and names the caller that asked, so installed.txt can record which path installed it", probe_out)
remote.facts = real_facts_probe

-- And the CLI has the flag, so an operator can reach it.
ok(remote.cli({ "update", "peer", "--release", "--help" }) == 0, "wa update --release is a known option")

-- put the tree and the environment back for the rows that follow
host.getenv = real_host.getenv
remote.facts = real_facts
put(install .. "/runtime-worktree.txt", real_tree .. "\n")
remote.facts_options = { install = install, sentinel_dir = sentinel_dir }
ok(saved_runtime ~= nil, "the fixture tree record was restored after the treeless case")

-- A remote check has its own read-only path. Stub the transport, not the CLI parser.
do
  local inspect, request, status, output = remote.inspect, remote.request, remote.status, print
  local calls, lines = 0, {}
  print = function(line) lines[#lines+1] = line end
  remote.request = function() error('check reached install') end
  remote.status = function() error('check followed an update') end
  remote.inspect = function(_, selector)
    return inspect(function(peer, capability, args)
      assert(peer == 'peer' and capability == 'update' and args.action == 'check')
      calls = calls + 1
      return {ok=true, target_role='guest', watcher=false, preconditions={error='no_watcher'}}
    end, selector)
  end
  local code = remote.cli({'update','peer','--check','--json'})
  assert(code == 0 and calls == 1 and #lines == 1 and json.decode(lines[1]).preconditions.error == 'no_watcher',
    'the check succeeded, the watcher did not: preserve both facts')
  assert(remote.cli({'update','peer','--check'}) == 0 and lines[#lines]:find('no_watcher',1,true))
  for _, flag in ipairs({'--pin','--unpin','--rollback','--release','--detach','--follow','--status','--force'}) do
    assert(remote.cli({'update','peer',flag,'--check'}) == 1)
    assert(remote.cli({'update','peer','--check',flag}) == 1)
  end
  assert(calls == 2, 'mixed modes must not contact the peer')
  remote.inspect = function() return {error='forbidden_role'} end
  assert(remote.cli({'update','peer','--check'}) == 1 and lines[#lines]:find('forbidden_role',1,true))
  remote.inspect, remote.request, remote.status, print = inspect, request, status, output
  ok(true, 'remote --check is read-only, reports missing prerequisites and propagates refusals')
end

-- ---- 8. `wa update` with no node still means this node -----------------------------------------
ok(remote.cli({ "update", "--check" }) == nil, "`wa update --check` is not the remote form")
ok(remote.cli({ "update" }) == nil, "`wa update` is not the remote form")
ok(remote.cli({ "update", "peer", "--bogus" }) == 1, "an unknown option is refused without asking anyone")
ok(remote.cli({ "update", "peer", "--help" }) == 0, "and asking what the remote form does writes nothing")

-- ---- 9. an install WITH PROBLEMS must still be the commit that was asked for ------------------
-- The guard that "the installed commit is the target" ran only for outcome == 'success', so an install that finished
-- with a problem on the WRONG commit was reported as a clean installed of the commit that was asked for. Both
-- directions are checked here, through the module's own decision (`M._outcome_of`, the seam added for this) against
-- a real fixture install and sentinel dir, under the PRODUCT's interpreter (WA_SCRIPT).
put(sentinel_dir .. "/deploy-outcome/req-problems.json",
  '{"state":"settled","outcome":"installed_with_problems","problems":1,"detail":"node installed, but the sentinel did not start watching","settled_at":"2026-11-25T00:00:00Z"}')
put(install .. "/installed.txt", "commit=" .. TARGET .. "\nbranch=main\n")
local asked = remote._outcome_of({ sentinel_request_id = "req-problems", target_commit = TARGET, kind = "deploy" })
ok(asked.state == "installed",
  "an install with problems on the ASKED commit reads as installed", tostring(asked.state))
put(install .. "/installed.txt", "commit=" .. BASE .. "\nbranch=main\n")
local other = remote._outcome_of({ sentinel_request_id = "req-problems", target_commit = TARGET, kind = "deploy" })
ok(other.state ~= "installed",
  "an install with problems on a DIFFERENT commit is NOT installed - it is a commit nobody asked for",
  tostring(other.state) .. " " .. tostring(other.detail))
put(install .. "/installed.txt", "commit=" .. TARGET .. "\nbranch=main\n")

print(string.format("remote update ok (%d checks)", checks))
