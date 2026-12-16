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
    local page = tools.dispatch(memory, "operation", { action = "list" }, "master", peer_ctx) or {}
    local open = 0
    for _, row in ipairs(page.operations or {}) do
      if type(row) == "table" and row.settled ~= true and tostring(row.state or "") ~= "cancelled" then
        open = open + 1
        tools.dispatch(memory, "operation", { action = "cancel", id = row.operation_id }, "master", peer_ctx)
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
    last = tools.dispatch(memory, "operation", { action = "await", id = id, wait_ms = 1000,
      tool = "operation", output = true, max_bytes = 24576 }, "master", peer_ctx) or {}
    if last.settled == true or last.error ~= nil then break end
  end
  return last or {}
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
local stopped = tools.dispatch(memory, "operation", { action = "cancel", id = long.op },
  "master", peer_ctx) or {}
check(stopped.cancelled ~= false, "cancel stops the adopted operation: " .. json.encode(stopped):sub(1, 160))
local after = peer_await(long.op, 5)
check(after.settled == true, "and it is settled afterwards")

-- 4. The CALLER half: the pending executor over a relay stand-in carrying the two halves' answers.
local function relay(name, params, raw)
  if name ~= "remote" then return tools.dispatch(memory, name, params, "master", caller_ctx) end
  if params.capability == "bash" then
    return wa_peer_dispatch("bash", { command = params.command, wait_s = 1 },
      peer_caller, "master")
  end
  if params.capability == "operation" then
    -- THE WIRE CARRIES THE CAPABILITY'S OWN ARGUMENTS, never the routing words: `tools.remote` strips
    -- `node` and `capability` before it calls nodes.remote_call (lua/core/tools.lua, remote_arguments), so the
    -- peer's `operation` never sees them. This stand-in used to forward `params` whole, which handed
    -- `operation` two fields its schema does not declare - harmless while an unknown field was ignored, and
    -- refused BY NAME now that it is not (mission tool-args-honest-and-same-on-peers). The stand-in is
    -- corrected to the seam it stands for, not the validator relaxed for it.
    local args = {}
    for key, value in pairs(params) do
      if key ~= "node" and key ~= "capability" then args[key] = value end
    end
    return tools.dispatch(memory, "operation", args, "master", peer_ctx)
  end
  return { error = "relay_stand_in_unsupported", capability = tostring(params.capability) }
end

local raw = json.encode({ node = "rp-scratch-peer", capability = "bash",
  command = "printf 'run\\n' >> '" .. marker .. "'; sleep 5; echo rp-resumed", wait_s = 0 })
local first = pending.invoke(relay, { scope = scope }, "remote",
  { node = "rp-scratch-peer", capability = "bash",
    command = "printf 'run\\n' >> '" .. marker .. "'; sleep 5; echo rp-resumed" }, raw, 0)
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
-- The stop lands once the command RUNS (it has written its pid), never before it: since peer-is-local P1 a peer bash
-- is the local handle path, and a stop that is already set when the wait begins can beat the shell's first line under
-- load (the proof of 15bf3da07 was red twice here: no pid file). What this case proves is that a stop on the caller
-- ends the peer's process group - so the group must exist first. Bounded: the pid appears within the first slices.
host.run_cancelled = function()
  local written = tostring(host.read_file(stop_pids) or ""):match("%d+") ~= nil
  return json.encode({ cancelled = written })
end
local stop_command = "echo $$ > '" .. stop_pids .. "'; sleep 300"
local stop_raw = json.encode({ node = "rp-scratch-peer", capability = "bash", command = stop_command })
local stopped_call = pending.invoke(relay, { scope = scope }, "remote",
  { node = "rp-scratch-peer", capability = "bash", command = stop_command }, stop_raw, nil)
host.run_cancelled = real_cancel
check(type(stopped_call) == "table" and stopped_call.reason == "run_cancelled",
  "a stopped remote wait answers run_cancelled: " .. json.encode(stopped_call or {}):sub(1, 240))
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

local cancel_raw = json.encode({ node = "rp-scratch-peer", capability = "bash",
  command = "sleep 300", wait_s = 0 })
local cancel_first = pending.invoke(relay, { scope = scope }, "remote",
  { node = "rp-scratch-peer", capability = "bash", command = "sleep 300" }, cancel_raw, 0)
check(type(cancel_first) == "table" and cancel_first.state == "pending", "a long remote call is a handle")
local cancelled = pending.cancel(relay, { scope = scope }, cancel_first.op)
check(type(cancelled) == "table" and cancelled.cancelled ~= false,
  "cancel(op) stops a remote op by routing to its node: " .. json.encode(cancelled or {}):sub(1, 200))

-- 5. Never a half-run and never a double run: two adopted commands, two lines, and no replay anywhere.
check(lines_of(marker) == 2, "each adopted command appended exactly ONE line (got "
  .. tostring(lines_of(marker)) .. ")")

-- 6. Item 3: the relay-deadline note is no longer the whole story. A model that reads only "the call
-- stopped waiting" re-issues the same long call for ever, so the sentence now names the pending answer
-- and the two calls that route back to the peer. Pinned here as well as in
-- scripts/test-remote-call-shape.lua, which needs the selfloop component this node does not have
-- (measured: it aborts at its line 158 on the BASE worktree too - a pre-existing refusal, not this
-- change, and the report says so).
local nodes_lib = dofile("lua/core/nodes.lua")
local note = nodes_lib.relay_deadline_note({ name = "rp-scratch-peer" }, "relay_timeout")
local function has(text, needle) return tostring(text):find(needle, 1, true) ~= nil end
check(has(note, "ADOPTED"), "the note says a long relayed bash is adopted, not killed")
check(has(note, 'state:"pending", op, node'), "and names the handle shape it answers")
check(has(note, "wait(op)") and has(note, "cancel(op)"), "and the calls that route back to that node")
check(nodes_lib.RELAY_PEER_BUDGET_MS > 0
  and nodes_lib.RELAY_PEER_BUDGET_MS < nodes_lib.RELAY_DEADLINE_SECONDS * 1000,
  "the budget a peer adopts by is inside the relay hold")

-- 7. Items 5 and 2: the adopted op belongs to the CALLING peer's own session, never to another
-- session by name, and no wait this change adds can outlive the relay's hold.
local owned = peer_bash("sleep 4", 1000)
check(owned.state == "pending", "a peer op is adopted for the ownership check")
local function lists(session_ctx, ctx_user)
  local page = tools.dispatch(memory, "operation", { action = "list" }, "master",
    { session_id = session_ctx, user_id = ctx_user or "master" }) or {}
  for _, entry in ipairs(page.operations or {}) do
    if tostring(entry.operation_id or "") == owned.op then return true end
  end
  return false
end
check(lists("peer:rp-scratch-peer"), "the peer that asked sees its own adopted operation")
check(not lists(sid), "a local session does not see it (nothing is visible by name)")
check(not lists("peer:rp-other-peer"), "and neither does another peer")
local stolen = tools.dispatch(memory, "operation", { action = "status", id = owned.op }, "master",
  { session_id = sid, user_id = "master" }) or {}
check(stolen.error ~= nil, "and a local session cannot reach it by id: " .. tostring(stolen.error))
local peer_cancelled = tools.dispatch(memory, "operation", { action = "cancel", id = owned.op },
  "master", peer_ctx) or {}
check(peer_cancelled.cancelled ~= false, "the peer that owns it can stop it")

-- The executor's own slice, and the budget the peer adopts by, both sit INSIDE the relay's hold:
-- that is what makes "the relay never carries the long wait" a number instead of a promise.
local pending_lib = dofile("lua/core/codemode_pending.lua")
local nodes_lib2 = dofile("lua/core/nodes.lua")
check(nodes_lib2.RELAY_PEER_BUDGET_MS < nodes_lib2.RELAY_DEADLINE_SECONDS * 1000,
  "the peer answers a handle inside the relay hold (" .. tostring(nodes_lib2.RELAY_PEER_BUDGET_MS) .. " ms)")
check(pending_lib.EXECUTORS["remote"] ~= nil and type(pending_lib.EXECUTORS["remote"].poll) == "function",
  "the caller half is a real executor, so wait(op) resumes it")

-- 8. Item 1 names bash, batch and operation. Two of those are already safe and must not be turned into
-- handles by this change: a batch is read-only on the wire (so it can carry no long effect), and a
-- remote operation await past the relay bound is INTERRUPTED (await_interrupted), never cancelled. So
-- the executor refuses to adopt anything but bash, and an interrupted await still answers "running".
local executor = pending_lib.EXECUTORS["remote"]
check(executor.applies({ node = "rp-scratch-peer", capability = "batch", calls = {} }) == false,
  "a batch is not adopted: it is read-only on the wire and has no long effect to protect")
check(executor.applies({ node = "rp-scratch-peer", capability = "operation", action = "await", id = "x" }) == false,
  "a remote operation await is not adopted: the peer interrupts that wait and never cancels the work")
check(executor.applies({ node = "rp-scratch-peer", capability = "bash", command = "sleep 300" }) == true,
  "bash is the one capability adopted")
check(executor.applies({ capability = "bash", command = "sleep 1" }) == false,
  "a local bash with no node is not the remote executor's business")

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
local cancel_raw2 = json.encode({ node = "rp-scratch-peer", capability = "bash",
  command = "sleep 300", wait_s = 0 })
local honesty = pending.invoke(relay, { scope = scope }, "remote",
  { node = "rp-scratch-peer", capability = "bash", command = "sleep 300" }, cancel_raw2, 0)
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

-- 13. VERIFICATION r2, MUST 2: the cancel observation is a handful of calls, not a spin.
--
-- host.sleep takes whole MILLISECONDS; the old window called it with 0.2, which is 0 ms, and sent
-- back-to-back status calls for three seconds. This counts them.
local count_ctx = { user_id = "master", node_id = "rp-scratch-peer", peer_call = true,
  session_id = "peer:rp-scratch-peer" }
local status_calls = { n = 0 }
local counting = function(name, params, raw)
  if name == "remote" and type(params) == "table" and params.capability == "operation"
    and tostring(params.action or "") == "status" then
    status_calls.n = status_calls.n + 1
  end
  return relay(name, params, raw)
end
local spin_raw = json.encode({ node = "rp-scratch-peer", capability = "bash",
  command = "sleep 60", wait_s = 0 })
local spin = pending.invoke(counting, { scope = scope }, "remote",
  { node = "rp-scratch-peer", capability = "bash", command = "sleep 60" }, spin_raw, 0)
check(spin.state == "pending", "a handle to cancel for the call count")
status_calls.n = 0
local began = host.monotonic_ms and host.monotonic_ms() or 0
local spin_cancel = pending.cancel(counting, { scope = scope }, spin.op)
local spent = (host.monotonic_ms and host.monotonic_ms() or 0) - began
check(spin_cancel.cancelled == true, "the cancel still stops it: " .. json.encode(spin_cancel):sub(1, 160))
check(status_calls.n <= 5, "the observation made at most 5 status calls (made "
  .. tostring(status_calls.n) .. ")")
check(spent <= 3200, "and it took a bounded time (" .. tostring(spent) .. " ms)")

-- 14. VERIFICATION r2, MUST 3: no hot retry. A peer that answers instantly WITHOUT settling (here: a
-- status-shaped answer that never settles) must not let the caller spin - every call costs at least the
-- minimum charge, and a wait is capped in calls.
local instant = { n = 0 }
local instant_relay = function(name, params, raw)
  if name == "remote" and type(params) == "table" and params.capability == "operation" then
    instant.n = instant.n + 1
    return { operation_id = tostring(params.id or "op"), settled = false, state = "running" }
  end
  return relay(name, params, raw)
end
local hot_raw = json.encode({ node = "rp-scratch-peer", capability = "bash",
  command = "sleep 60", wait_s = 0 })
local hot = pending.invoke(relay, { scope = scope }, "remote",
  { node = "rp-scratch-peer", capability = "bash", command = "sleep 60" }, hot_raw, 0)
if hot and hot.op then
  instant.n = 0
  local hot_began = host.monotonic_ms and host.monotonic_ms() or 0
  pending.wait(instant_relay, { scope = scope }, hot.op, { wait_s = 5 })
  local hot_spent = (host.monotonic_ms and host.monotonic_ms() or 0) - hot_began
  check(instant.n <= 40, "a peer answering instantly without settling is capped in calls (made "
    .. tostring(instant.n) .. ")")
  -- TIME PER CALL (review r3, item 1): the charge alone lowered the budget but never waited, so N calls
  -- were a burst. Every call after the first is now followed by a real pause of at least
  -- REMOTE_MIN_PAUSE_MS (200 ms), so the wall time must be at least (calls - 1) * 200 ms. A count-only
  -- assertion passes on a hot loop; this one cannot.
  check(instant.n >= 2, "the loop really made more than one call (made " .. tostring(instant.n) .. ")")
  check(hot_spent >= (instant.n - 1) * 200,
    "each call was followed by a real pause, so the loop cannot be a burst ("
    .. tostring(instant.n) .. " calls in " .. tostring(hot_spent) .. " ms, floor "
    .. tostring((instant.n - 1) * 200) .. " ms)")
  local per_call = hot_spent / math.max(1, instant.n)
  check(per_call >= 100, "and the average time per call is well above a burst ("
    .. string.format("%.0f", per_call) .. " ms per call)")
  tools.dispatch(memory, "operation", { action = "cancel", id = hot.op }, "master", peer_ctx)
end

-- 14b. VERIFICATION r3, item 1: operation_supervisor_overdue STOPS the wait at once, by name.
--
-- An overdue supervisor has stopped making progress on that operation, so another await is exactly the hot
-- retry this change exists to remove. The wait must stop on the first such answer and carry its name.
local overdue_calls = { n = 0 }
local overdue_relay = function(name, params, raw)
  if name == "remote" and type(params) == "table" and params.capability == "operation" then
    overdue_calls.n = overdue_calls.n + 1
    return { operation_id = tostring(params.id or ""), settled = false, state = "running",
      error = "operation_supervisor_overdue" }
  end
  return relay(name, params, raw)
end
local overdue_raw = json.encode({ node = "rp-scratch-peer", capability = "bash",
  command = "sleep 60", wait_s = 0 })
local overdue_handle = pending.invoke(relay, { scope = scope }, "remote",
  { node = "rp-scratch-peer", capability = "bash", command = "sleep 60" }, overdue_raw, 0)
if overdue_handle and overdue_handle.op then
  overdue_calls.n = 0
  local overdue_entry = pending.wait(overdue_relay, { scope = scope }, overdue_handle.op, { wait_s = 30 })
  check(overdue_calls.n == 1, "an overdue answer stops the wait at the FIRST call (made "
    .. tostring(overdue_calls.n) .. ")")
  check(type(overdue_entry) == "table" and overdue_entry.state == "pending",
    "and the handle stays pending, never failed: " .. json.encode(overdue_entry or {}):sub(1, 200))
  check(tostring(overdue_entry and overdue_entry.reason or ""):find("operation_supervisor_overdue", 1, true) ~= nil,
    "and it names the reason: " .. tostring(overdue_entry and overdue_entry.reason))
  tools.dispatch(memory, "operation", { action = "cancel", id = overdue_handle.op }, "master", peer_ctx)
end

-- 15. VERIFICATION r2, SHOULD: a FAILING TRANSPORT never marks the record final.
--
-- A relay error during one slice says nothing about the operation: it may still be running there. The
-- caller-side executor must answer PENDING with the reason, so a later wait asks the peer again - the
-- failure this pins is "the handle silently became a failed call because the network hiccuped". It is
-- measured on the EXECUTOR's own poll, which is where the decision lives.
check(drain_peer(), "the peer session is clean before the failing-transport check")
local held_for_failure = peer_bash("sleep 30", 800)
check(held_for_failure.state == "pending", "a handle to watch across a failing transport")
local failure_calls = { n = 0 }
local failing = function(name, params, raw)
  if name == "remote" and type(params) == "table" and params.capability == "operation" then
    failure_calls.n = failure_calls.n + 1
    return { error = "remote_unreachable", node = tostring(params.node or "") }
  end
  return relay(name, params, raw)
end
local executor = pending.EXECUTORS["remote"]
local record = { op = held_for_failure.op, tool = "remote", node = "rp-scratch-peer" }
local state, reason = executor.poll(failing, {}, record, 3000)
check(state == nil, "with every call failing there is no state to report")
check(tostring(reason):find("remote_unreachable", 1, true) ~= nil,
  "and the reason is the transport's own word: " .. tostring(reason))
check(failure_calls.n >= 1 and failure_calls.n <= 40,
  "the failing calls are bounded by the same cap (" .. tostring(failure_calls.n) .. ")")
-- The operation itself is untouched: the peer still has it running.
-- A look, not a wait (wait_ms = 0): since 4e9d31da0 (28/11) a status of a running operation waits for it.
local after_failure = tools.dispatch(memory, "operation", { action = "status", id = held_for_failure.op, wait_ms = 0 },
  "master", peer_ctx) or {}
check(after_failure.settled ~= true, "the operation itself was never cancelled by the transport failure")
tools.dispatch(memory, "operation", { action = "cancel", id = held_for_failure.op }, "master", peer_ctx)

print("remote pending ok (" .. tostring(checks) .. " checks)")
