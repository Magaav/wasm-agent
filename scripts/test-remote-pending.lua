-- A remote call is never killed for waiting (mission change/remote-pending, item 1).
--
--   WASM_AGENT_LUA_ROOT=$PWD WASM_AGENT_HOME=<scratch> WA_SCRIPT=scripts/test-remote-pending.lua \
--     wa --db <scratch>/t.db
--
-- TWO SCRATCH NODES IN ONE PROCESS, and never the real fleet: the PEER half is the real
-- wa_peer_dispatch/operation path this node runs for a verified peer (the same seam
-- scripts/test-session-isolation.lua reaches), and the CALLER half is the real pending-call executor
-- over a relay stand-in that carries the two halves' answers between them. What this pins:
--
--   * a peer call that NAMED a budget and outlived it answers {state:"pending", op, node}: the
--     command keeps running on the peer as a managed operation;
--   * the caller's wait(op) resumes it, through SHORT relayed operation calls, and answers the
--     command's real result;
--   * cancel(op) stops it;
--   * a non-idempotent command (it appends a line) ran EXACTLY once - the failure the relay bound
--     used to cause, and the duplicate bills it produced;
--   * a command that fits its budget answers its own result, with no handle at all.
--
-- What this does NOT prove, and the report says so: the real relay's stamped deadline
-- (rust/wa-rendezvous) and the peer's own cancel flag (rust/wa-capabilities) are not driven here -
-- the stand-in carries answers, it does not hold connections.
do
  local home = tostring(host.getenv("WASM_AGENT_HOME") or "")
  local trimmed = home:gsub("[/\\\\]+$", "")
  local scratch = trimmed:find("scratch", 1, true) ~= nil or trimmed:find("tmp", 1, true) ~= nil
    or trimmed:find("temp", 1, true) ~= nil or trimmed:find("TMP", 1, true) ~= nil
    or trimmed:match("^/var/folders/") ~= nil
  local real_node = trimmed:match("[/\\\\]%.wasm%-agent$") ~= nil
  if home == "" or not scratch or real_node then
    print("refusing to run: WASM_AGENT_HOME must be a scratch or temp directory, and never the node's own ~/.wasm-agent (got "
      .. tostring(home) .. ")")
    os.exit(2)
  end
end

local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua"); memory.setup()
local tools = dofile("lua/core/tools.lua")
local pending = dofile("lua/core/codemode_pending.lua")
local paths = dofile("lua/core/paths.lua")
dofile("lua/core/server.lua")

local checks = 0
local function check(value, label) assert(value, label); checks = checks + 1 end
local function decode(text)
  local ok, value = pcall(json.decode, text)
  return ok and type(value) == "table" and value or nil
end

local peer_caller = { node_id = "rp-scratch-peer", role = "master" }
local peer_ctx = { session_id = "peer:rp-scratch-peer", user_id = "master" }
local sid = memory.start_session("", "remote pending", { user_id = "master" })
local caller_ctx = { session_id = sid, user_id = "master" }
local scope = host.sha256(json.encode({ session = sid, user = "master", role = "master",
  workspace = memory.session_workspace and memory.session_workspace(sid) or nil,
  profile = nil }))

local data = paths.data() .. "/remote-pending-test"
local marker = data .. "/marker.txt"
assert(host.write_file(marker, ""))

local function lines_of(path)
  local text = host.read_file(path)
  if type(text) ~= "string" then return 0 end
  local n = 0
  for _ in text:gmatch("\n") do n = n + 1 end
  return n
end

-- The caller's wait, in milliseconds as the rows below were written: the peer holds the call that long at most
-- (never longer than the transport's own hold) and then answers the local handle (mission peer-is-local P1).
local function peer_bash(command, wait_ms)
  return wa_peer_dispatch("bash", { command = command, wait_s = math.max(0, math.floor(wait_ms / 1000)) },
    peer_caller, "master")
end

-- A section that asserts about the ADOPTION LIMIT or the REAPING rule must start from a clean peer
-- session: every earlier section leaves handles behind, and a limit is only measured against an empty
-- share. This cancels what is open and waits for the peer's own list to agree - a test helper, never a
-- property of the code under test.
local function drain_peer()
  for _ = 1, 20 do
    local page = tools.supervise(memory, { action = "list" }, "master", peer_ctx) or {}
    local open = 0
    for _, row in ipairs(page.operations or {}) do
      if type(row) == "table" and row.settled ~= true and tostring(row.state or "") ~= "cancelled" then
        open = open + 1
        tools.supervise(memory, { action = "cancel", id = row.operation_id }, "master", peer_ctx)
      end
    end
    if open == 0 then return true end
    -- host.sleep takes whole MILLISECONDS; 0.3 was 0 ms.
    if host.sleep then host.sleep(300) end
  end
  return false
end

local function peer_await(id, steps)
  local last = nil
  for _ = 1, steps or 30 do
    last = tools.supervise(memory, { action = "await", id = id, wait_ms = 1000,
      tool = "operation", output = true, max_bytes = 24576 }, "master", peer_ctx) or {}
    if last.settled == true or last.error ~= nil then break end
  end
  return last or {}
end

-- A peer has no conversation to consume settlement notices. Old unread mirrors must
-- not permanently lock out every conversation on the calling node (Nextcloud).
do
  local key = host.sha256('peer-scope:peer:' .. peer_caller.node_id)
  local index = { ops = {} }
  for i = 1, pending.MAX_OPEN do
    local op = 'op-unread-' .. i
    index.ops[op] = { op = op, tool = 'bash', state = 'done', reported = false, settled_at = i }
  end
  assert(pending.save(key, index))
  local reply = peer_bash('echo capacity-restored', 5000)
  check((reply.stdout or ''):find('capacity-restored', 1, true), 'peer admission: ' .. json.encode(reply):sub(1, 240))
end

-- 1. A command that outlives the budget is ADOPTED: a handle, not a kill.
local slow = "printf 'run\\n' >> '" .. marker .. "'; sleep 6; echo rp-slow-done"
local adopted = peer_bash(slow, 3000)
check(type(adopted) == "table", "the peer answered something")
check(adopted.state == "pending", "a command past its budget answers a handle, not a kill: "
  .. json.encode(adopted):sub(1, 200))
check(type(adopted.op) == "string" and adopted.op ~= "", "the handle is the peer operation id")
-- The node is the CALLER's word about where the handle lives (section 4: the remote executor names it).
local settled = peer_await(adopted.op)
check(settled.settled == true, "the adopted command settles on the peer: " .. json.encode(settled):sub(1, 200))
check(tonumber(settled.code) == 0 or settled.ok == true, "and it succeeded")
local ran = peer_await(adopted.op, 1)
check(type(ran) == "table", "a second look at the same handle answers again, and re-runs nothing")

-- 2. A command that fits its budget answers its own result: no handle at all.
local quick = peer_bash("echo rp-quick-done", 9000)
check(quick.state ~= "pending", "a command inside its budget is not a handle")
check(tostring(quick.stdout or ""):find("rp-quick-done", 1, true) ~= nil,
  "and it answers the command's own output: " .. json.encode(quick):sub(1, 200))

-- 3. cancel(op) stops it.
local long = peer_bash("sleep 300", 1000)
check(long.state == "pending", "a long command is adopted")
local stopped = tools.supervise(memory, { action = "cancel", id = long.op },
  "master", peer_ctx) or {}
check(stopped.cancelled ~= false, "cancel stops the adopted operation: " .. json.encode(stopped):sub(1, 160))
local after = peer_await(long.op, 5)
check(after.settled == true, "and it is settled afterwards")

-- 4. The CALLER half: the pending executor over a relay stand-in carrying the two halves' answers. Since mission
-- peer-is-local P2 the call goes out as `remote` and its answer enters as the remote arm lets it in (its op named by
-- the node, lua/core/handle.lua qualify_answer) - since P3 as bash with its node (tools.at(node).bash); every later question goes through the ONE handle owner to the
-- peer's real handle route (wa_peer_handle), with the wire in process.
local handle_owner = pending.handle_owner
-- Records persisted before node-qualified handles keep their original lookup keys.
do
  local saved = handle_owner.call
  local seen = {}
  handle_owner.call = function(_, args)
    seen[args.id] = args.action
    return { operation_id = args.id, state = 'running', settled = false }
  end
  local key = host.sha256(scope .. '-legacy')
  local index = { ops = {} }
  for _, tool in ipairs({'operation', 'remote'}) do
    local id = 'op-legacy-' .. tool
    index.ops[id] = {op=id, tool=tool, kind='operation', state='running', scope=key,
      started_at=host.now(), node=tool == 'remote' and 'rp-scratch-peer' or nil}
  end
  assert(pending.save(key, index))
  local restored = pending.begin(function() error('unexpected dispatch') end, {scope=key})
  check(seen['op-legacy-operation'] == 'status', 'legacy local operation resumes')
  check(seen['rp-scratch-peer:op-legacy-remote'] == 'status' and not seen['op-legacy-remote'], 'legacy remote status uses peer')
  check(restored.ops['op-legacy-remote'].op == 'op-legacy-remote', 'legacy lookup key preserved')
  pending.cancel(nil, {scope=key}, 'op-legacy-remote')
  check(seen['rp-scratch-peer:op-legacy-remote'] == 'cancel' and not seen['op-legacy-remote'], 'legacy cancellation uses peer')
  handle_owner.call = saved
end
-- A supervisor cancel returns a snapshot. After restart it can still read an
-- operation without owning the process; a readable snapshot is not a stop.
do
  local saved = handle_owner.peer
  local node, id = 'rp-scratch-peer', 'op-recovered-peer'
  local opts = { scope = host.sha256(scope .. '-recovered-peer') }
  assert(pending.save(opts.scope, { ops = { [id] = { op=id, tool='operation', kind='operation',
    node=node, state='running', started_at=host.now() } } }))
  local reply, calls = nil, 0
  handle_owner.peer = function(where, args)
    assert(where == node and args.id == id)
    calls = calls + 1
    if args.action == 'status' then return { operation_id=id, state='running', settled=false } end
    assert(args.action == 'cancel')
    reply.operation_id = id
    return reply
  end
  for _, snapshot in ipairs({ { state='running', reattached=true }, { cancelled=false },
      { error='operation_not_owned' }, { state='completed', settled=true } }) do
    reply = snapshot
    local before = calls
    local answer = pending.cancel(nil, opts, id)
    check(calls == before + 2 and answer.cancelled == false and answer.error ~= nil,
      'a recovered peer snapshot is not proof of a stop: ' .. json.encode(answer))
    check(pending.open(opts.scope).ops[id].state == 'running', 'wait can still reconcile the original handle')
  end
  local index = pending.open(opts.scope)
  index.ops[id].tool = 'unknown_family'
  assert(pending.save(opts.scope, index))
  local before = calls
  check(pending.cancel(nil, opts, id).cancelled == false and calls == before,
    'a node alone cannot route a non-command cancel')
  handle_owner.peer = saved
end
-- A pre-P3 peer bash was persisted as remote, with an unqualified lookup key.
do
  local saved_peer = handle_owner.peer
  local node, id = "rp-scratch-peer", "op-legacy-exit"
  local command = "echo legacy-out; echo legacy-err >&2; exit 7"
  local calls = 0
  handle_owner.peer = function(where, args)
    check(where == node and args.id == id, "legacy wait routes to the peer with its plain supervisor id")
    calls = calls + 1
    if args.action == "read" then
      local text = args.stream == "stderr" and "legacy-err\n" or "legacy-out\n"
      return { content = text, available_bytes = #text, next_offset = #text }
    end
    check(args.action == "status", "legacy wait observes rather than re-dispatches")
    return { operation_id = id, state = "completed", settled = true, process_exit_code = 7,
      output_complete = true, owner = "peer-private", stdout_path = "/peer/stdout" }
  end
  local function no_dispatch() error("legacy wait must not dispatch") end
  local function fixture(suffix, start_nothrow, cmd, tool)
    local key = host.sha256(scope .. "-legacy-exit-" .. suffix)
    assert(pending.save(key, { ops = { [id] = { op = id, tool = tool or "remote", kind = "operation",
      state = "running", scope = key, node = node, command = cmd, started_at = host.now(),
      nothrow = start_nothrow } } }))
    return { scope = key }
  end
  local opts = fixture("default", nil, command)
  local outside = pending.wait(no_dispatch, { scope = scope }, id, { wait_s = 0 })
  check(outside.reason == "unknown_op" and calls == 0, "legacy record is scoped and cannot be polled from another scope")
  local value = pending.wait(no_dispatch, opts, id, { wait_s = 0 })
  local thrown = pending.thrown(opts, value)
  check(type(thrown) == "table" and thrown.error == "bash_exit" and thrown.code == 7,
    "persisted remote bash exit 7 must throw bash_exit; got " .. tostring(thrown and thrown.error))
  check(thrown.stdout == "legacy-out\n" and thrown.stderr == "legacy-err\n" and thrown.command == command
    and thrown.message:find(" on " .. node, 1, true), "legacy failure carries both streams and names its command and peer")
  check(value.op == id and value.tool == "remote" and value.node == node and value.operation_id == node .. ":" .. id,
    "legacy wait keeps the stored handle identity and qualified supervisor pointer")
  check(value.owner == nil and value.stdout_path == nil and value.process_exit_code == nil,
    "legacy peer exit uses the slim bash result")
  local retained = pending.retained(id, opts.scope)
  check(retained and retained.owner == "peer-private" and retained.stdout_path == "/peer/stdout",
    "full peer result remains retained under the original key")
  check(pending.open(opts.scope).ops[id].tool == "remote", "legacy record is not relabelled")
  check(pending.thrown(opts, value, true) == nil, "wait nothrow suppresses a legacy exit")
  local migrated = fixture("operation", false, command, "operation")
  local failed = pending.wait(no_dispatch, migrated, id, {wait_s=0})
  check(failed.owner == nil and pending.thrown(migrated, failed).code == 7,
    "peer operation records share bash slimming and failure rules")
  local quiet = fixture("nothrow", true, command)
  local returned = pending.wait(no_dispatch, quiet, id, { wait_s = 0 })
  check(returned.code == 7 and pending.thrown(quiet, returned) == nil, "persisted start nothrow returns the legacy exit")
  handle_owner.peer = saved_peer
end
-- The two "nodes" share one process, and so one run-cancelled flag: `in_peer` says which half is running, so a stop
-- of the CALLER's run (4b) is not also read as a stop by the peer half serving it.
local in_peer = false
handle_owner.peer = function(node, args)
  in_peer = true
  local answer = wa_peer_handle(args, peer_caller)
  in_peer = false
  if type(answer) == "table" then answer.node = node end
  return answer
end
local function relay(name, params, raw, node)
  if node == nil then return tools.dispatch(memory, name, params, "master", caller_ctx) end
  if name == "bash" then
    in_peer = true
    local answer = wa_peer_dispatch("bash", { command = params.command, wait_s = 1 }, peer_caller, "master")
    in_peer = false
    if type(answer) == "table" then answer.node = node end
    return handle_owner.qualify_answer(answer, node)
  end
  return { error = "relay_stand_in_unsupported", capability = tostring(name) }
end

local resumed_command = "printf 'run\\n' >> '" .. marker .. "'; sleep 5; echo rp-resumed"
local raw = json.encode({ command = resumed_command })
local first = pending.invoke(relay, { scope = scope }, "bash", { command = resumed_command }, raw, 0, nil, "rp-scratch-peer")
check(type(first) == "table" and first.state == "pending",
  "a remote call past its wait answers a pending handle: " .. json.encode(first or {}):sub(1, 220))
check(type(first.op) == "string" and first.op ~= "", "with the peer's operation id")
-- The handle names the machine the work is on: the node the call was ROUTED to. Since mission peer-is-local
-- P1 the peer answers the local handle and adds nothing; `node` is the transport's one word on an answer.
local this_node = "rp-scratch-peer"
check(first.node == this_node, "and the node it lives on: " .. tostring(first.node)
  .. " (this node is " .. tostring(this_node) .. ")")
local resumed = pending.wait(relay, { scope = scope }, first.op, { wait_s = 30 })
check(type(resumed) == "table" and resumed.state == "done",
  "wait(op) resumes it: " .. json.encode(resumed or {}):sub(1, 240))
-- The one-result-shape change (21/11): a settled entry IS the tool's own result, so the peer's stdout
-- is at the top level, not under a `result` key. Asserted as a STRING, which is stricter than before.
check(type(resumed.stdout) == "string" and resumed.stdout:find("rp-resumed", 1, true) ~= nil,
  "and answers the command's real output: " .. json.encode(resumed):sub(1, 200))

-- 4b. A STOP ON THE CALLER STOPS THE PEER'S PROCESS GROUP (week 1, "Esc stops what it started", item 4).
-- The call is one the caller is WAITING on (no wait_s, so its record is not detached), the run is
-- already cancelled when the wait begins, and the peer's own supervisor is what ends the group: the
-- caller only relays the request. What is asserted is the real thing - the peer's shell is gone - not
-- the sentence alone.
local stop_pids = data .. "/peer-stop-pid.txt"
local real_cancel = host.run_cancelled
-- The stop lands once the command RUNS on the peer (it has written its pid) and only on the caller's side: a stop
-- that is already set when the wait begins can beat the shell's first line under load (proof of 15bf3da07, red
-- twice: no pid file), and the peer's own process must not read the caller's stop as its own (in_peer).
host.run_cancelled = function()
  local written = tostring(host.read_file(stop_pids) or ""):match("%d+") ~= nil
  return json.encode({ cancelled = (not in_peer) and written })
end
local stop_command = "echo $$ > '" .. stop_pids .. "'; sleep 300"
local stop_raw = json.encode({ command = stop_command })
local stopped_call = pending.invoke(relay, { scope = scope }, "bash", { command = stop_command }, stop_raw, nil, nil,
  "rp-scratch-peer")
host.run_cancelled = real_cancel
-- The answer a stopped LOCAL wait gives (scripts/test-codemode-pending.lua 11(d)): a handle whose stop says what it
-- stopped. A peer op is the same handle (mission peer-is-local P2), so the same answer.
check(type(stopped_call) == "table" and stopped_call.state == "pending" and type(stopped_call.stop) == "table",
  "a stopped remote wait answers the handle with its stop: " .. json.encode(stopped_call or {}):sub(1, 240))
check(type(stopped_call) == "table" and type(stopped_call.stop_note) == "string"
  and stopped_call.stop_note:find("stopped: echo $$", 1, true) == 1,
  "and names the command it stopped, on the peer: " .. tostring(stopped_call and stopped_call.stop_note))
local stop_pid = tonumber((tostring(host.read_file(stop_pids) or "")):match("%d+") or "")
check(stop_pid ~= nil, "the stopped command on the peer wrote its own pid")
local peer_alive = peer_bash("kill -0 " .. tostring(stop_pid) .. " 2>/dev/null", 5000) or {}
local peer_code = tonumber(peer_alive.code or peer_alive.process_exit_code or -1)
check(peer_code ~= 0, "the peer's shell is gone after the stop (kill -0 answered " .. tostring(peer_code) .. ")")
-- The row stops only what it started: if a build of this tree ever left it running, this cleans up by
-- the pid it read, never by a process name.
if peer_code == 0 then peer_bash("kill -9 " .. tostring(stop_pid) .. " 2>/dev/null", 5000) end

-- 12 (22/11). The handle names its own next step, and the copy the MODEL reads does not invite a LOCAL
-- read of a PEER path. Measured on the base (ee38c015): the model was handed the handle itself - 617
-- bytes, the op id three times, stdout_path and log_path pointing at /home/ubuntu/... on the peer, and
-- no word about wait(op) - and it went to `remote operation list` on the peer instead (session
-- fece6285, 22/11 11:21:04Z, the two calls right after that message). A peer path is not a local file:
-- the view names the node and keeps the paths out, and the exact handle stays in full_result by hash.
check(type(first.next) == "string" and first.next:find('wait("' .. first.op .. '")', 1, true) ~= nil,
  "a remote handle names wait(op) as its next step, with its own id: " .. tostring(first.next))
check(first.next:find('cancel("' .. first.op .. '")', 1, true) ~= nil,
  "and offers cancel, which the peer's operation tool can do: " .. tostring(first.next))
-- The SCRIPT's value keeps every field it had.
check(first.operation_id == first.op and type(first.stdout_path) == "string" and first.log_path == first.stdout_path,
  "the script still reads operation_id, stdout_path and log_path")
-- The envelope `codemode.run` hands the loop for a script that returned this handle (`value` is the
-- returned value as JSON, `attempts` is what makes a result a script's). This row has no code-mode
-- assets, so the envelope is built here rather than run: the real end-to-end run of the same predicate
-- and the same function is in scripts/test-codemode-pending.lua (a real run block), and the projection
-- below is the one the loop calls.
local model_view = dofile("lua/core/tool_output.lua")
local envelope = { ok = true, status = 200, items = {}, calls = {}, attempts = {}, value = json.encode(first) }
local view = model_view.project("run", envelope)
-- In the text the model reads the handle is JSON, so the quotes inside `next` arrive escaped: the
-- literal the model sees is wait(\"op-...\"). Both spellings are checked, because the value a script
-- holds is the unescaped one.
local function says_wait(text, op)
  return text:find('wait(\\"' .. op .. '\\")', 1, true) ~= nil or text:find('wait("' .. op .. '")', 1, true) ~= nil
end
check(type(view) == "string" and says_wait(view, first.op),
  "the model's copy of a pending remote answer names the next step: " .. tostring(view):sub(1, 240))
check(view:find('"stdout_path"', 1, true) == nil and view:find('"log_path"', 1, true) == nil,
  "and shows no peer path a model could read locally: " .. tostring(view):sub(1, 240))
check(view:find(tostring(first.node), 1, true) ~= nil,
  "and still says which machine the work is on: " .. tostring(view):sub(1, 240))
-- The size rule, measured against the base's own text for this same handle (header lines unchanged,
-- body was json.encode(handle) before this change).
local view_header = view:match("^(.-)\n\n") or ""
local base_bytes = #view_header + 2 + #json.encode(first)
print("pending remote view: " .. tostring(#view) .. " bytes vs the base's " .. tostring(base_bytes)
  .. " bytes for the same handle, next field included")
check(#view <= base_bytes, "the model-facing text of a pending remote answer is no longer than the base's ("
  .. #view .. " vs " .. base_bytes .. " bytes, next field included)");

local cancel_raw = json.encode({ command = "sleep 300" })
local cancel_first = pending.invoke(relay, { scope = scope }, "bash", { command = "sleep 300" }, cancel_raw, 0, nil,
  "rp-scratch-peer")
check(type(cancel_first) == "table" and cancel_first.state == "pending", "a long remote call is a handle")
local cancelled = pending.cancel(relay, { scope = scope }, cancel_first.op)
check(type(cancelled) == "table" and cancelled.cancelled ~= false,
  "cancel(op) stops a remote op by routing to its node: " .. json.encode(cancelled or {}):sub(1, 200))

-- 5. Never a half-run and never a double run: two adopted commands, two lines, and no replay anywhere.
check(lines_of(marker) == 2, "each adopted command appended exactly ONE line (got "
  .. tostring(lines_of(marker)) .. ")")

-- 6. Item 3, re-based by mission peer-is-local P4: a call that outlives the transport's hold is a handle, so the
-- relay-deadline answer says whether it ran is NOT KNOWN, names no relay number and no adoption, and its fix is the
-- handle's own sentence with the node. Pinned here as well as in
-- scripts/test-remote-call-shape.lua, which needs the selfloop component this node does not have
-- (measured: it aborts at its line 158 on the BASE worktree too - a pre-existing refusal, not this
-- change, and the report says so).
local nodes_lib = dofile("lua/core/nodes.lua")
local note = nodes_lib.relay_deadline_note({ name = "rp-scratch-peer" }, "relay_timeout")
local function has(text, needle) return tostring(text):find(needle, 1, true) ~= nil end
check(has(note, "NOT KNOWN") and not has(note, "ADOPTED") and not note:find("%d"),
  "the note says whether it ran is not known, with no adoption and no relay number: " .. note)
local fix = nodes_lib.handle_fix({ name = "rp-scratch-peer" })
check(has(fix, 'state:"pending", op') and has(fix, "wait(op)") and has(fix, "cancel(op)"),
  "and the fix names the handle shape and the calls that route back to that node: " .. fix)
check(nodes_lib.RELAY_PEER_BUDGET_MS > 0
  and nodes_lib.RELAY_PEER_BUDGET_MS < nodes_lib.RELAY_DEADLINE_SECONDS * 1000,
  "the budget a peer adopts by is inside the relay hold")

-- 7. Items 5 and 2: the adopted op belongs to the CALLING peer's own session, never to another
-- session by name, and no wait this change adds can outlive the relay's hold.
local owned = peer_bash("sleep 4", 1000)
check(owned.state == "pending", "a peer op is adopted for the ownership check")
local function lists(session_ctx, ctx_user)
  local page = tools.supervise(memory, { action = "list" }, "master",
    { session_id = session_ctx, user_id = ctx_user or "master" }) or {}
  for _, entry in ipairs(page.operations or {}) do
    if tostring(entry.operation_id or "") == owned.op then return true end
  end
  return false
end
check(lists("peer:rp-scratch-peer"), "the peer that asked sees its own adopted operation")
check(not lists(sid), "a local session does not see it (nothing is visible by name)")
check(not lists("peer:rp-other-peer"), "and neither does another peer")
local stolen = tools.supervise(memory, { action = "status", id = owned.op }, "master",
  { session_id = sid, user_id = "master" }) or {}
check(stolen.error ~= nil, "and a local session cannot reach it by id: " .. tostring(stolen.error))
local peer_cancelled = tools.supervise(memory, { action = "cancel", id = owned.op },
  "master", peer_ctx) or {}
check(peer_cancelled.cancelled ~= false, "the peer that owns it can stop it")

-- The executor's own slice, and the budget the peer adopts by, both sit INSIDE the relay's hold:
-- that is what makes "the relay never carries the long wait" a number instead of a promise.
local pending_lib = dofile("lua/core/codemode_pending.lua")
local nodes_lib2 = dofile("lua/core/nodes.lua")
check(nodes_lib2.RELAY_PEER_BUDGET_MS < nodes_lib2.RELAY_DEADLINE_SECONDS * 1000,
  "the peer answers a handle inside the relay hold (" .. tostring(nodes_lib2.RELAY_PEER_BUDGET_MS) .. " ms)")
-- P3: a peer bash is the bash executor with a peer start; there is no executor of its own to name.
check(pending_lib.EXECUTORS["remote"] == nil and type(pending_lib.EXECUTORS["bash"].poll) == "function",
  "the caller half is the bash executor, so wait(op) resumes it")

-- 8. RETIRED with the remote executor (mission peer-is-local, P3): which call a peer start applies to is the call's
-- own name now - only `bash` with a node is a peer handle (codemode_pending.invoke); every other tool on a node is
-- one dispatch with the node, answered at once.

-- 9. Review r1 MUST 1: a cancel only claims the stop it OBSERVED. The peer's cancel answer carries the
-- operation_id even when it refused or the call had already finished, so "an answer with an id" is not a
-- stop; an earlier version read that as cancelled:true and left the command running.
local done_first = peer_bash("echo done-already", 9000)
check(done_first.state ~= "pending", "a fast command finishes inside its budget")
local stale_op = "op-0-0-0"
local finish_later = peer_bash("sleep 3", 1000)
check(finish_later.state == "pending", "a slow command is adopted before the cancel-honesty checks")
local finish_await = peer_await(finish_later.op, 20)
check(finish_await.settled == true, "and it is allowed to finish")
local cancel_raw2 = json.encode({ command = "sleep 300" })
local honesty = pending.invoke(relay, { scope = scope }, "bash", { command = "sleep 300" }, cancel_raw2, 0, nil,
  "rp-scratch-peer")
check(honesty.state == "pending", "a fresh handle for the honesty checks")
local real_cancel = pending.cancel(relay, { scope = scope }, honesty.op)
check(real_cancel.cancelled == true, "a stop the peer confirmed is cancelled:true")
-- The same handle again: it is settled/cancelled now, so this cancel must NOT claim a second stop.
local second = pending.cancel(relay, { scope = scope }, honesty.op)
check(second.cancelled == false, "a second cancel does not claim a stop it did not observe: "
  .. json.encode(second):sub(1, 200))
check(second.error ~= nil, "and it names the reason: " .. tostring(second.error))
-- A refusal with a known-looking id is not a stop either: cancel an id the peer does not own.
local bogus = pending.cancel(relay, { scope = scope }, stale_op)
check(bogus.cancelled == false or bogus.error == "unknown_op",
  "an unknown id is never reported as cancelled: " .. json.encode(bogus):sub(1, 160))

-- 10-12 (the adoption LIMIT, the 900 s CEILING and the REAP of an outlived adopted command) were deleted with
-- the adoption path they measured (mission peer-is-local P1): a peer bash is the local handle now, under the
-- call's own timeout and the session's own operation share, exactly as a local script's bash.

-- 13, 14 and 14b (the remote executor's cancel observation, its pause/backoff and its overdue stop) were deleted with
-- that executor (mission peer-is-local P2): a peer op is polled by the bash executor's own poll, on the one slice
-- schedule (codemode_pending M.slice_ms, P4/P5), through the handle owner, exactly as a local op is.

-- 15. VERIFICATION r2, SHOULD: a FAILING TRANSPORT never marks the record final.
--
-- A relay error during one slice says nothing about the operation: it may still be running there. The
-- caller-side executor must answer PENDING with the reason, so a later wait asks the peer again - the
-- failure this pins is "the handle silently became a failed call because the network hiccuped". It is
-- measured on the EXECUTOR's own poll, which is where the decision lives; the transport that fails is the handle
-- owner's (a peer op's every question goes there).
check(drain_peer(), "the peer session is clean before the failing-transport check")
local held_for_failure = peer_bash("sleep 30", 800)
check(held_for_failure.state == "pending", "a handle to watch across a failing transport")
local failure_calls = { n = 0 }
local real_peer = handle_owner.peer
handle_owner.peer = function(node, args)
  failure_calls.n = failure_calls.n + 1
  return { error = "remote_unreachable", node = tostring(node or "") }
end
local executor = pending.EXECUTORS["bash"]
local record = { op = "rp-scratch-peer:" .. held_for_failure.op, tool = "bash", node = "rp-scratch-peer" }
local state, reason = executor.poll(relay, {}, record, 3000)
handle_owner.peer = real_peer
check(state == nil, "with every call failing there is no state to report")
check(tostring(reason):find("remote_unreachable", 1, true) ~= nil,
  "and the reason is the transport's own word: " .. tostring(reason))
check(failure_calls.n >= 1 and failure_calls.n <= 40,
  "the failing calls are bounded by the same cap (" .. tostring(failure_calls.n) .. ")")
-- The operation itself is untouched: the peer still has it running.
-- A look, not a wait (wait_ms = 0): since 4e9d31da0 (28/11) a status of a running operation waits for it.
local after_failure = tools.supervise(memory, { action = "status", id = held_for_failure.op, wait_ms = 0 },
  "master", peer_ctx) or {}
check(after_failure.settled ~= true, "the operation itself was never cancelled by the transport failure")
tools.supervise(memory, { action = "cancel", id = held_for_failure.op }, "master", peer_ctx)

print("remote pending ok (" .. tostring(checks) .. " checks)")
