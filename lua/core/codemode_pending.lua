-- One pending-call handle for every code-mode call (docs/CODEMODE.md, "Pending calls").
--
-- A call that can outlive its wait is the general case: a build, `scripts/fast.sh`, a deploy, a
-- download, a remote call, a long `bash`, an outbound message. Until 12/11 every one of them blocked
-- the script that started it, and the model could only choose a timeout and hope. The operator's
-- decision (Victor, 12/11) is one pattern for all of them: the call answers a *handle* when it is
-- still running after its wait, and `wait(op)` resumes it later - in the same script, the next step,
-- the next turn or a resumed session of the same scope. `pending()` lists the handles a scope still
-- holds, so a later step needs no memory of them, and `wait([...], {until:"any"})` answers every op it
-- was asked about, which is what lets a step drop the finished ones and add new calls: a work pool
-- that grows and shrinks.
--
-- This module is that pattern, built on what the node already has rather than beside it. An
-- **executor** (`M.EXECUTORS`) is how one kind of work is started, polled and collected:
--
--   * `operation` - the managed operations (`rust/wa-operation`, `operation start/status/wait/read/
--     cancel`). An operation already owns a child, an absolute budget, output cursors, a durable
--     per-operation record on disk and a terminal outcome, so a handle here *is* the operation id,
--     the very id `operation read` and `/operations` already answer. `bash` and `operation` use it.
--   * `outbox` - a WhatsApp send's durable queue job: the message is queued by the connector and the
--     id it answers is the handle, so a wait reads the queue and a cancel says why it cannot stop a
--     message that is already sent.
--
-- No second registry of running work is invented: this file only remembers *which* call a handle is,
-- for which scope, and how to ask its executor what happened.
--
-- The three rules that make it safe:
--
--   1. **Starting is an effect; waiting is a read.** `invoke` is only ever called where the loop
--      already dispatches, in the loop's serial order. `wait`/`pending`/`cancel` dispatch nothing
--      that has an effect of its own: they poll work that is already running.
--   2. **Nothing here holds a lock or a lease.** Every wait is a bounded slice of the executor's own
--      wait (<= 1 s) followed by a status read, looped until the deadline; the node's settlement
--      does the blocking. A cancelled run, a stop/steer or a dead peer therefore ends a wait at once
--      and answers `pending`, never a hang and never a false `failed`.
--   3. **A resume never re-runs an effect.** The handle *is* the work's id: `wait` reads a settled
--      call's retained answer, and a second `wait` on the same handle answers the same bytes from
--      disk. There is no code path from here back into the tool's dispatch.
--
-- What a handle does NOT do, named rather than hidden: work that runs *inside* this interpreter
-- cannot be moved off it, so a call becomes pending only where the node has a detached executor
-- (`M.EXECUTORS`). A tool with no executor answers exactly as it did before this file existed; it is
-- never turned into a handle that cannot settle. A `remote`/peer call has an executor for a bash
-- command (M.EXECUTORS["remote"], below): a command that outlives its peer's budget is adopted there and
-- resumed with wait(op). Any other remote capability is answered synchronously and cannot be resumed
-- (named in docs/CODEMODE.md).
local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")
-- The one redactor the transcript uses (remote-waiting-costs-no-turns, item 1): every emit of a handle's command goes through it.
local redact = dofile("lua/core/redact.lua")
local output = dofile("lua/core/pure.lua")("lua/core/tool_output.lua")
-- ONE instance, so the pause budget below can be moved in a fixture and every reader sees it: dofile
-- re-evaluates a file, which would give each caller its own numbers and make the shared budget
-- untestable. The idiom is lua/core/refusal.lua's (package.loaded, published once).
if package.loaded['codemode_pending'] then return package.loaded['codemode_pending'] end
-- What a command's answer keeps for the caller (lua/core/bash_result.lua). A call that SETTLES through
-- a handle is slimmed by the same function the dispatcher uses, so wait(op) and a direct call answer
-- one shape (this module's script_result, mission slim-settled-handle).
local bash_result = dofile("lua/core/bash_result.lua")
local M = {}

-- The wait a call gets when it names none, and the ceiling on any wait. There is no third bound from
-- bound any more (18/11): a script is never killed for waiting, so there is no "remaining
-- script time" for a wait to outlive (the loop sets neither remaining_ms nor remaining). A caller
-- that passes one still gets the old clamp (M.effective_ms); the only other stop is the CPU guard.
M.DEFAULT_WAIT_S = 60
-- An id-less await only looks: short enough that a stop never finds it waiting.
M.LOOK_WAIT_S = 1
-- THE ONE PAUSE BUDGET (Victor 27/11). “how long may this script pause” is ONE number, owned here: a
-- single pause (the 5 s of one sleep(ms), and so of every timer built on it) and the total a script may
-- pause across all of its pauses (the wait ceiling). sleep(ms), setTimeout/setInterval and wait(op) all
-- read THESE two fields - a change to either reaches all three with no other edit, and a script can never
-- be talked into a longer pause than a call's own wait by mixing them.
M.MAX_WAIT_S = 300

-- ONE OWNER FOR "HOW LONG MAY THIS WAIT" (law 17, 28/11). The clamp below used to exist only inline where the shared
-- wait computed its budget; a status of a running operation needs the SAME rule, so it is named once, here, and both
-- callers use it. Nothing outside this file may write a wait budget of its own, and nothing reads one from the
-- environment: a product that lets an env var set a wait has two owners again.
function M.clamp_wait_s(seconds)
  seconds = tonumber(seconds)
  if seconds == nil then return M.DEFAULT_WAIT_S end
  return math.max(0, math.min(M.MAX_WAIT_S, seconds))
end

-- Wait for ONE operation to settle inside the shared budget, and return its record.
--
-- <call> is the caller's own dispatch (it carries the session; a bare host.operation answers operation_not_yours),
-- <wait_s> is optional - nil means this file's default and any value is clamped by this file's ceiling.
-- Returns the last record it saw, or nil when the budget was zero. The caller reports what it got, so an operation
-- that outlives the budget still yields an honest answer.
function M.wait_for_settle(call, id, wait_s)
  local budget_ms = math.floor(M.clamp_wait_s(wait_s) * 1000)
  if budget_ms <= 0 then return nil end
  local function now() return host.monotonic_ms and host.monotonic_ms() or (os.time() * 1000) end
  local deadline = now() + budget_ms
  local answer = nil
  while true do
    local left = deadline - now()
    if left <= 0 then break end
    local slice = math.min(1000, math.max(1, left))
    local decoded = call({ action = "wait", id = id, wait_ms = slice, tool = "operation" })
    if type(decoded) ~= "table" or decoded.error ~= nil then break end
    answer = decoded
    local st = tostring(decoded.state or "")
    if decoded.settled == true or (st ~= "running" and st ~= "accepted" and st ~= "pending" and st ~= "queued") then break end
  end
  return answer
end
M.PAUSE_MS_MAX = 5000
-- Reserved for the answer itself, the delivery into the guest and the script's return: a wait that
-- spent the script's last millisecond would answer a handle nobody could read.
M.MARGIN_MS = 2000
-- Concurrent pending calls one session may hold. Refused by name past it (`codemode_pending_limit`),
-- never by silently dropping the oldest - a dropped handle is work nobody can find again.
M.MAX_OPEN = 16
-- Operations one `wait` or `cancel` may ask about at once.
M.MAX_BATCH = 20
-- Bytes of an operation's output kept in `progress`, and how many handles `pending()` lists.
M.PROGRESS_BYTES = 400
M.MAX_LIST = 50
-- The page a settled operation's stdout/stderr is read at. One pair of numbers, the same ones
-- rust/wa-capabilities/src/operations.rs reads with (24 * 1024 / 8 * 1024), because a handle and a
-- direct bash answer must clip at the same byte and report the same `stdout_bytes`: two copies of
-- "24 KB" drifting apart is how a result reads complete on one path and truncated on the other
-- (item 4). tools.lua's operation schema and its adopted-tree result read these too.
M.STDOUT_PAGE_BYTES = bash_result.VIEW.stdout.page  -- one owner of the budget: lua/core/bash_result.lua M.VIEW
M.STDERR_PAGE_BYTES = bash_result.VIEW.stderr.page
-- Records kept per scope once they are closed: a settled handle is kept so `results.get(op)` can
-- re-read it, but the index cannot grow without bound in a long session.
M.KEEP_CLOSED = 256
-- The longest single blocking slice. The node does the blocking natively, so this is not a relay
-- limit; it is what keeps a wait interruptible by a stop/steer without a long call to unwind.
M.SLICE_MS = 1000
-- How many times ONE script may be told the same op is still pending WITHOUT PROGRESS before the
-- script ends by name (18/11 round 2, finding 7; narrowed 18/11 round 3, item 2).
--
-- A script that re-waited on an op that never settles used to loop for as long as the op lived and
-- held one of the sandbox's four session slots the whole time: it now ends with a named reason and
-- the slot is released. What counts is narrow on purpose, because the first cut of this bound counted
-- every pending ANSWER and that is a wall clock under another name:
--
--   * only a wait that spent its WHOLE budget (>= M.full_wait_ms()) counts. A poll (wait_s:0, or a
--     wait that returned early because a short op of the same batch settled under until:"any") spends
--     none of the budget the bound is about, so a pool loop that finishes 25 short ops while one long
--     build runs can no longer kill the build, and a wait_s:0 call awaited at once is untouched;
--   * a wait that saw PROGRESS (bytes written, a progress counter that moved, a promotion) resets the
--     count, so a long build with steady output survives however long the script watches it;
--   * the count is per op, so a script that waits on four different calls for five minutes each is
--     untouched.
--
-- This is NOT a wall clock on waiting (the approved rule stands: a script is never killed for waiting,
-- and the CPU guard is the only hard stop for computing). It is the one case where "wait a little
-- longer" and "this handle will never change" are the same thing: an op that shows nothing at all
-- while it is waited on for the whole budget, again and again.
M.PENDING_ANSWER_LIMIT = 20
-- The shortest wait that can count against it: anything under this is a poll, and a poll is not a
-- wait. A caller does not have to know the number; it is the difference between "I asked to wait" and
-- "I glanced".
M.FULL_WAIT_MS = 30000
-- How far short of its budget a wait may return and still be read as having spent it.
M.WHOLE_WAIT_SLACK_MS = 250
-- The name the script's end carries, so the failure layer, the explainer and a test agree on it.
M.WAIT_BOUND_CODE = "codemode_wait_never_settles"
function M.pending_answer_limit()
  local raw = (host.getenv and host.getenv("WASM_AGENT_CODEMODE_WAIT_ANSWERS")) or nil
  local value = tonumber(raw)
  if value and value >= 1 then return math.floor(value) end
  return M.PENDING_ANSWER_LIMIT
end

-- The same for the whole-budget threshold M.FULL_WAIT_MS, so a test can hold the rule with one-second
-- waits instead of fifteen-minute ones. Production default: 30 s.
function M.full_wait_ms()
  local raw = (host.getenv and host.getenv("WASM_AGENT_CODEMODE_WAIT_FULL_MS")) or nil
  local value = tonumber(raw)
  if value and value >= 1 then return math.floor(value) end
  return M.FULL_WAIT_MS
end

-- The fields of a pending answer that mean the op DID something. The clock fields the same answer
-- carries (elapsed_ms, remaining_ms, output_idle_ms) are deliberately absent: they move on their own,
-- and a fingerprint over them would read the passing of time as progress - which is the bug this
-- bound exists to not have (18/11 round 3, item 2).
M.PROGRESS_FIELDS = { "output_bytes", "bytes", "progress", "promoted", "shell_exited", "state" }
function M.progress_fingerprint(progress)
  if type(progress) ~= "table" then return "" end
  local parts = {}
  for _, key in ipairs(M.PROGRESS_FIELDS) do
    local value = progress[key]
    if value ~= nil then parts[#parts + 1] = key .. "=" .. tostring(value) end
  end
  return table.concat(parts, ";")
end

-- ---------------------------------------------------------------------------- the record on disk
--
-- One index per scope (`<data>/codemode-pending/<scope>.json`), bounded. It holds the mapping
-- handle -> call and nothing else: the work, its output and its outcome stay with its executor. A
-- scope is the same hash the guest store and the results journal use (session x user x role x
-- workspace x profile), so "the same scope" is one meaning in this node.
function M.dir() return paths.data() .. "/codemode-pending" end

-- WHERE THE RUNNER WRITES WHAT IT SAW (28/11, the orchestrator's decision): the signal and the survivors are
-- observed only by the one owner of the process, so they are written beside this scope's index by that owner,
-- while the answer the reader got carries a count and a record id and never waits for them. A reader of the
-- record finds them next to it; nothing here invents them.
function M.stop_record_path(scope)
  return M.dir() .. "/" .. tostring(scope) .. ".stop.json"
end
local function index_path(scope) return M.dir() .. "/" .. tostring(scope) .. ".json" end

local function now_seconds()
  local clock = host.now and host.now() or nil
  return tonumber(clock) or 0
end

-- Is this record still something a caller can act on: running, of-unknown-outcome, or settled and not
-- yet reported to a script? Only these count against MAX_OPEN.
local function open_record(record)
  return record.state == "running" or record.state == "unknown" or record.state == "pending"
    or (record.reported == false)
end

-- THE READ MARK (R1, ruling 2). Every path that shows the model a handle's outcome comes here: the record is
-- reported, and the session's inbox item for it (lua/core/session_inbox.lua) is closed by the same act, so a
-- result already read is never delivered. A ledger this process cannot reach is not in the reader's way.
local function read_mark(record, by)
  record.reported = true
  local session = tostring(record.session or "")
  pcall(function() dofile("lua/core/session_inbox.lua").mark_read(session ~= "" and session or nil, record.op, by or "wait") end)
end
M.read_mark = read_mark

local function read_only_call(name, command)
  if name ~= "bash" and name ~= "remote" and name ~= "operation" then return false end
  if type(command) ~= "string" or command == "" then return false end
  local ok, answer = pcall(function() return dofile("lua/core/orchestration_mode.lua").read_only_command(command) end)
  return ok and answer == true
end

local function open_count(index)
  local count = 0
  for _, record in pairs(index.ops or {}) do if open_record(record) then count = count + 1 end end
  return count
end

function M.open(scope)
  local raw = host.read_file(index_path(scope))
  if type(raw) == "string" and raw ~= "" then
    local ok, decoded = pcall(json.decode, raw)
    if ok and type(decoded) == "table" then
      -- `[]` decodes to an empty table, so both spellings of "no handles yet" land here.
      if type(decoded.ops) ~= "table" then decoded.ops = {} end
      decoded.count = open_count(decoded)
      return decoded
    end
  end
  return { ops = {}, count = 0 }
end

-- ------------------------------------------------------------------- session_open(session_id)
-- How many handles ONE SESSION still holds, across every scope it can have. A scope is a hash of
-- session x user x role x workspace x profile, and a reader that holds only the session - the idle
-- compaction route - cannot rebuild that hash; the record already carries the session it was started
-- for, so the answer is read out of the records instead of recomputed from the key.
--
-- A read: nothing is opened, polled, waited on or settled, and no index is rewritten.
--
-- Two answers, because a zero must never be read out of a file nobody could see: `unreadable` counts
-- the index files whose contents could not be decoded, and the caller decides (the compaction route
-- refuses rather than compacting on a state it cannot observe). A directory that does not exist yet is
-- the ordinary state of a node that has never left a call running: no handles, nothing unreadable.
--
-- The suffix an index file carries, beside the path builder above.
local INDEX_SUFFIX = ".json"
function M.session_open(session_id)
  session_id = tostring(session_id or "")
  if session_id == "" then return 0, 0 end
  if type(host.list_dir) ~= "function" or type(host.path_kind) ~= "function" then return 0, 1 end
  local dir = M.dir()
  local kind = host.path_kind(dir)
  if kind == "missing" then return 0, 0 end
  if kind ~= "dir" then return 0, 1 end
  local ok, raw = pcall(host.list_dir, dir)
  local decoded = nil
  if ok then
    local dec_ok, value = pcall(json.decode, tostring(raw))
    if dec_ok then decoded = value end
  end
  if type(decoded) ~= "table" or type(decoded.entries) ~= "table" then return 0, 1 end
  local open, unreadable = 0, 0
  for _, entry in ipairs(decoded.entries) do
    local name = tostring(entry.name or "")
    if entry.kind == "file" and name:sub(-#INDEX_SUFFIX) == INDEX_SUFFIX then
      local text = host.read_file(dir .. "/" .. name)
      local index = nil
      if type(text) == "string" and text ~= "" then
        local index_ok, value = pcall(json.decode, text)
        if index_ok and type(value) == "table" and type(value.ops or {}) == "table" then index = value end
      end
      if not index then
        unreadable = unreadable + 1
      else
        for _, record in pairs(index.ops or {}) do
          if type(record) == "table" and open_record(record)
            and tostring(record.session or "") == session_id then
            open = open + 1
          end
        end
      end
    end
  end
  return open, unreadable
end

-- Closed handles are kept so `results.get(op)` keeps working, but the index stays bounded: past
-- KEEP_CLOSED the oldest closed ones are dropped (their retained result bytes stay in the node's
-- tool-results directory; only the name stops resolving, and `results.get` says so).
local function prune(index)
  local closed = {}
  for op, record in pairs(index.ops or {}) do
    if not open_record(record) then closed[#closed + 1] = { op = op, at = tonumber(record.settled_at) or 0 } end
  end
  if #closed <= M.KEEP_CLOSED then return index end
  table.sort(closed, function(a, b) return a.at < b.at end)
  local drop = #closed - M.KEEP_CLOSED
  for position = 1, drop do index.ops[closed[position].op] = nil end
  return index
end

function M.save(scope, index)
  prune(index)
  index.count = open_count(index)
  local ok, encoded = pcall(json.encode, { ops = index.ops or {} })
  if not ok then return false end
  -- Best effort: a node that cannot write its index still has the work's own record, so the work is
  -- never lost - only the name the model was given stops resolving, and `wait` says so.
  return host.write_file(index_path(scope), encoded) and true or false
end

-- ---------------------------------------------------------------------------- time and arguments
-- What is left of the script, from the loop's own clock: a function (re-read per call) or a number.
local function remaining_of(opts)
  if type(opts.remaining) == "function" then
    local ok, value = pcall(opts.remaining)
    if ok then return tonumber(value) end
  end
  return tonumber(opts.remaining_ms)
end

-- The one bound every wait obeys: what the call asked for (default 60 s), the ceiling (300 s) and
-- what is left of the script after the answer's own margin.
function M.effective_ms(wait_s, remaining_ms)
  local seconds = tonumber(wait_s)
  if seconds == nil then seconds = M.DEFAULT_WAIT_S end
  seconds = math.max(0, math.min(M.MAX_WAIT_S, seconds))
  local budget = math.floor(seconds * 1000)
  if type(remaining_ms) == "number" then
    budget = math.min(budget, math.max(0, math.floor(remaining_ms) - M.MARGIN_MS))
  end
  return budget
end

-- `wait_s` on any call. It is a property of the call's *wait*, never an argument of the tool, so it
-- is taken out before the arguments meet the tool's own schema (a strict schema would refuse it).
-- When a call names no `wait_s` this returns the original text unchanged: a script that does not use
-- the knob takes exactly the path it took before this file existed.
function M.strip(raw)
  if type(raw) ~= "string" or raw == "" or raw == "undefined" then return raw, nil end
  local ok, decoded = pcall(json.decode, raw)
  if not ok or type(decoded) ~= "table" or decoded.wait_s == nil then return raw, nil end
  local wait_s = tonumber(decoded.wait_s)
  decoded.wait_s = nil
  -- A `wait_s` that is not a number is refused by name rather than quietly replaced with the
  -- default: "how long should I wait" answered by a guess is how a call gets abandoned silently.
  if wait_s == nil then return json.encode(decoded), nil, "invalid_wait_s" end
  return json.encode(decoded), wait_s, nil
end

-- ---------------------------------------------------------------------------- the executors
-- One entry per family of work the node can run detached. Each provides:
--   start(dispatch, opts, params, raw) -> {op=…} to register, or {result=…} when the call answered
--                                        at once (a refusal is an answer, never a second attempt);
--   poll(dispatch, opts, record, ms)   -> (state, reason), where `state.settled` is the fact;
--   settle(dispatch, opts, record, state) -> the value the tool would have answered;
--   progress(dispatch, opts, record, state) -> the bounded `progress` a pending answer carries;
--   cancel(dispatch, opts, record)      -> only for kinds whose effect can be stopped.
M.EXECUTORS = {}

-- The query family: `whatsapp_search/read/media/reactions/download/backfill` are ONE durable queue job
-- in `wa-whatsapp` (`rust/wa-capabilities/src/whatsapp_query.rs`), so the job id the host answers when its
-- budget runs out IS the handle. `wait_s: 0` asks once and keeps the id; `wait(op)` asks about that id with
-- the call's remaining budget. Before this, a read that outlived the host's wait answered
-- `ok = false ... _slow`, a script saw a THROW, and a sibling call in the same `Promise.all` lost its own
-- answer with it (whatsapp-read-slow-is-not-an-error).
--
-- The two internal fields ride in the RAW argument text (`ctx.tool_arguments_json`, which `mcp.lua:1464`
-- hands the host) and never in `params`: an unknown name there is refused by name
-- (`tool_arguments.lua:192`), so a tool's closed schema stays closed and the host strips `__wait_ms` /
-- `__job` itself. The budget is the shared one (`M.effective_ms`), never a constant in a crate - see
-- `scripts/test-waits-follow-the-shared-rule.lua`.
do
  local QUERY = {
    mcp_whatsapp_read = true, mcp_whatsapp_search = true, mcp_whatsapp_media = true,
    mcp_whatsapp_reactions = true, mcp_whatsapp_download = true, mcp_whatsapp_backfill = true,
  }
  local function slow(answer)
    return type(answer) == "table" and answer.ok == false and type(answer.error) == "string"
      and answer.error:sub(-5) == "_slow"
  end
  local function send(dispatch, tool, params, extra)
    local wire = {}
    for key, value in pairs(params or {}) do wire[key] = value end
    for key, value in pairs(extra or {}) do wire[key] = value end
    local ok, answer = pcall(dispatch, tool, params or {}, json.encode(wire))
    if not ok then return nil, tostring(answer) end
    return answer, nil
  end
  for tool in pairs(QUERY) do
    M.EXECUTORS[tool] = {
      kind = "whatsapp_query",
      start = function(dispatch, opts, params, raw)
        -- Ask once without waiting: either the answer is already settled (the ordinary case, answered
        -- exactly as before this executor existed) or the host names the job it put on the queue.
        local answer, reason = send(dispatch, tool, params, { __wait_ms = 0 })
        if not answer then return { result = { ok = false, error = reason, effect = "unknown" } } end
        if type(answer) ~= "table" then return { result = answer } end
        if slow(answer) and tonumber(answer.id) then
          local id = tonumber(answer.id)
          return { op = "waq-" .. tostring(id), id = id }
        end
        return { result = answer }
      end,
      poll = function(dispatch, opts, record, ms)
        -- The id is the whole question: no arguments are kept, so nothing of the caller's is replayed or
        -- written down.
        local answer, reason = send(dispatch, record.tool or tool, {}, {
          __job = record.id, __wait_ms = math.max(1, math.floor(tonumber(ms) or 0)),
        })
        if not answer then return nil, reason end
        if type(answer) ~= "table" then return nil, "query_answer_malformed" end
        if slow(answer) then return { settled = false }, "still_running" end
        answer.settled = true
        return answer, nil
      end,
      settle = function(dispatch, opts, record, state) return state end,
    }
  end
end


local function cancelled()
  local ok, raw = pcall(function() return host.run_cancelled and host.run_cancelled() end)
  if not ok or type(raw) ~= "string" then return false end
  -- Both returns of pcall, or a cancelled run reads as "not cancelled" and the wait runs to its
  -- deadline: that is the bug this line exists to not have (measured 12/11, caught by
  -- scripts/test-codemode-pending.lua's stop/steer check).
  local decoded_ok, decoded = pcall(json.decode, raw)
  return decoded_ok and type(decoded) == "table" and decoded.cancelled == true
end

local function operation_call(dispatch, action, args)
  local ok, value = pcall(dispatch, "operation", args, json.encode(args))
  if not ok then return nil, tostring(value) end
  if type(value) ~= "table" then return nil, "operation_" .. action .. "_malformed" end
  if value.error and not value.operation_id then return nil, tostring(value.error) end
  return value, nil
end

local function snapshot(dispatch, op)
  -- A PLAIN SNAPSHOT, ON DEMAND (29/11). A status of a RUNNING operation now blocks up to wait_ms (default 5 s) so a
  -- model's look replaces N polls - but this call is the PENDING LAYER's own read, and the layer already owns the wait:
  -- it spends the caller's wait_s in slices in `operation_poll`. Without wait_ms=0 every `wait_s: 0` call burned the
  -- 5 s default inside its first snapshot, so a script that started work and resumed it got a SETTLED record instead of
  -- a handle (`wait` was then called with no op), and three rows on main were red for it. One budget, one owner (law 17):
  -- the tool waits for a model, the layer waits for a script.
  return operation_call(dispatch, "status", { action = "status", id = op, wait_ms = 0 })
end

local function tail(dispatch, op, state)
  local bytes = tonumber(type(state) == "table" and state.output_bytes or nil) or 0
  if bytes <= 0 then return nil end
  local from = math.max(0, bytes - M.PROGRESS_BYTES)
  local page = operation_call(dispatch, "read", { action = "read", id = op, stream = "stdout",
    offset = from, limit = M.PROGRESS_BYTES })
  local content = type(page) == "table" and page.content or nil
  if type(content) ~= "string" or content == "" then return nil end
  return content
end

-- The result a settled operation answers. It is the operation's own state record, which is byte for
-- byte what `bash` already answers for an adopted tree (`operations::foreground` returns the same
-- snapshot): stdout, stderr, `output_complete`, `code`/`ok` and the timing all come from the record,
-- so a call that finished inside its wait reads exactly as it did before handles existed.
local function operation_result(dispatch, op, state)
  local out = {}
  for key, value in pairs(type(state) == "table" and state or {}) do out[key] = value end
  out.operation_id = out.operation_id or op
  -- Both streams through the one view (lua/core/bash_result.lua attach_streams): the beginning AND the end of a
  -- stream that passed its page, the marker between them, and a hint only when bytes were left out.
  bash_result.attach_streams(out, op, function(stream, offset, limit)
    return operation_call(dispatch, "read", { action = "read", id = op, stream = stream, offset = offset, limit = limit })
  end)
  if out.code == nil then out.code = tonumber(out.process_exit_code) or tonumber(out.command_code) or -1 end
  if out.ok == nil then out.ok = out.code == 0 end
  if out.output_complete == nil then out.output_complete = out.output_streams_closed == true end
  return out
end

-- Wait for one operation up to `ms`, in bounded slices. Answers the state and, when the wait ended
-- without settlement, the reason (`still_running`, `run_cancelled`, or the supervisor's own words).
-- THE STOP (defined below, after the executors: it needs their own cancel/relay paths).
local stop_work

local function operation_poll(dispatch, opts, record, ms)
  local op = record.op
  local left = math.max(0, math.floor(tonumber(ms) or 0))
  local state, reason = snapshot(dispatch, op)
  if not state then return nil, reason end
  if state.settled == true then return state, nil end
  while left > 0 do
    if cancelled() then return stop_work(dispatch, opts, record, state) end
    local slice = math.min(left, M.SLICE_MS)
    local waited, wait_reason = operation_call(dispatch, "wait",
      { action = "wait", id = op, wait_ms = slice, tool = "operation" })
    if not waited then return state, wait_reason end
    state = waited
    left = left - slice
    if state.settled == true then return state, nil end
    -- THE STOP LANDS HERE (week 1, items 1-2): the wait woke because the run was cancelled - not
    -- because its slice ran out - and the node's answer says so with `interrupted`.
    if state.interrupted == true then return stop_work(dispatch, opts, record, state) end
    if state.overdue == true then return state, "operation_supervisor_overdue" end
  end
  return state, "still_running"
end

local function operation_progress(dispatch, opts, record, state)
  state = state or {}
  local entry = { state = tostring(state.state or "running"), elapsed_ms = tonumber(state.elapsed_ms) }
  if state.remaining_ms ~= nil then entry.remaining_ms = tonumber(state.remaining_ms) end
  if state.shell_exited ~= nil then entry.shell_exited = state.shell_exited end
  if state.output_idle_ms ~= nil then entry.output_idle_ms = tonumber(state.output_idle_ms) end
  if state.promoted ~= nil then entry.promoted = state.promoted end
  entry.output_bytes = tonumber(state.output_bytes) or 0
  -- WHAT IT IS WAITING ON, when the node knows (item 1, 23/11). The operation's own state carries
  -- `blocked_on` + `blocked_note` when its process tree is parked on a file lock
  -- (rust/wa-operation/src/blocked.rs): the measured case is a mission suite queued behind another
  -- mission's ~/Work/missions/.suite.lock, which answered a bare "running" for 20-50 minutes and sent
  -- workers probing with ps. The facts and the sentence travel together, so a pending answer says what a
  -- human would have to run ps to find out.
  --
  -- Deliberately NOT added to M.PROGRESS_FIELDS: the sentence carries how long the lock has been held,
  -- which changes every second, so fingerprinting it would read a wait that is still parked as progress
  -- and the whole-budget bound (M.PENDING_ANSWER_LIMIT) would never count a parked wait at all.
  if type(state.blocked_on) == "table" then
    local facts = state.blocked_on
    entry.blocked = { kind = tostring(facts.kind or "file_lock") }
    if type(facts.lock_path) == "string" then entry.blocked.lock = facts.lock_path end
    if tonumber(facts.holder_pid) then entry.blocked.holder_pid = math.floor(tonumber(facts.holder_pid)) end
    if type(state.blocked_note) == "string" and state.blocked_note ~= "" then
      entry.blocked_note = state.blocked_note
    end
  end
  local line = tail(dispatch, record.op, state)
  if line then entry.tail = line end
  return entry
end

-- ---- a script's command changed files (chat-view-round-2, item 2) --------------------------------
--
-- The watcher for a shell command lives in the dispatcher's bash branch (lua/core/tools.lua), and a
-- script's bash never reaches the end of it: that branch starts a MANAGED OPERATION and returns
-- (`ctx.parallel_start`), so a command run inside code mode - the one execution path this node has -
-- changed files with no card at all. Measured 23/11 in a scratch work tree through the real
-- dispatcher: `tools.bash({command:"printf C > tracked.txt"})` inside a `run` block emitted NOTHING,
-- while the very same command dispatched directly emitted `bash_changes[1] tracked.txt`.
--
-- So the snapshot is taken HERE, before the operation starts, and compared when it settles - the only
-- moment at which what the command did is a fact. Both halves are lua/core/bash_changes.lua's own
-- functions, the event is the same `bash_changes` the view already draws cards from, and it goes to
-- the run's change queue (lua/core/agent.lua drains it after this call's result row, so the card
-- cannot land inside the code block that is still open). A read-only command takes no snapshot, an
-- operation that never settles claims nothing, and a caller with no listener pays nothing.
local bash_changes = dofile("lua/core/bash_changes.lua")

-- A caller on ANOTHER node that asked for the change list (ctx.record_change on a peer call, lua/core/server.lua
-- wa_peer_dispatch): its bash takes this same handled path, so the list is computed here when the handle settles.
local function for_peer(ctx)
  return type(ctx) == "table" and ctx.peer_call == true and ctx.record_change == true
end

local function watch_before(opts, params)
  local ctx = type(opts) == "table" and opts.ctx or nil
  if type(ctx) ~= "table" then return nil end
  if not for_peer(ctx) and (type(ctx.emit) ~= "function" or not ctx.watch_changes) then return nil end
  local command = type(params) == "table" and tostring(params.command or "") or ""
  if command == "" then return nil end
  local cwd = type(params) == "table" and tostring(params.cwd or "") or ""
  local read_only = nil
  if type(ctx.read_only_command) == "function" then read_only = ctx.read_only_command(command) end
  local watched = bash_changes.before(cwd, read_only)
  if type(watched) ~= "table" then return nil end
  watched.command = command
  return watched
end

local function watch_settle(opts, record, state, result)
  local ctx = type(opts) == "table" and opts.ctx or nil
  local watched = type(record) == "table" and record.watch or nil
  if type(watched) ~= "table" or type(ctx) ~= "table" then return end
  record.watch = nil
  -- Only a settled operation is an answer: an op still running has not finished changing files yet,
  -- and comparing now would report half of what it did.
  if type(state) ~= "table" or state.settled ~= true then return end
  local files, refused = bash_changes.changed(watched)
  if #files == 0 and #refused == 0 then return end
  if for_peer(ctx) and type(result) == "table" then result.changes = bash_changes.summary(files, refused) end
  local event = { type = "bash_changes", command = watched.command, files = files, refused = refused }
  local queue = type(ctx.change_queue) == "table" and ctx.change_queue or nil
  if queue then queue[#queue + 1] = event
  elseif type(ctx.emit) == "function" then ctx.emit(event) end
  -- A file this run wrote that the command then removed (lua/core/tools.lua, announce_gone): the
  -- run's own record still holds its text, so the reader gets a Delete with its real lines.
  if type(ctx.changes) == "table" and type(ctx.emit) == "function" then
    local loaded, tools_module = pcall(dofile, "lua/core/tools.lua")
    local announce = loaded and type(tools_module) == "table" and tools_module.announce_gone or nil
    if type(announce) == "function" then
      local reported = {}
      for _, item in ipairs(files) do reported[item.path] = true end
      for _, item in ipairs(refused) do reported[item.path] = true end
      pcall(announce, ctx, reported)
    end
  end
end

-- The managed-operation family: `bash` starts one through the tool's own serial path, and the
-- `operation` tool's `start` registers the receipt it just answered while `await` becomes a bounded
-- wait on the id the caller already has.
do
  M.EXECUTORS["bash"] = {
    kind = "operation",
    start = function(dispatch, opts, params, raw)
      local copy = {}
      for key, value in pairs(type(params) == "table" and params or {}) do copy[key] = value end
      -- The deadline the synchronous path would have used: the configured default and any active
      -- child budget, so a subagent's remaining time still bounds the operation it starts.
      if copy.timeout_seconds == nil then
        local ok, seconds = pcall(function() return host.exec_timeout and host.exec_timeout() end)
        if ok and tonumber(seconds) then copy.timeout_seconds = math.floor(tonumber(seconds)) end
      end
      -- The path guard is applied by the `operation` branch of the dispatcher, which this path goes
      -- through (`lua/core/tools.lua`): one wall, one wrap, one refusal shape, the same one `bash`
      -- and `host.exec` answer.
      local ctx = opts.ctx or {}
      local saved = ctx.parallel_start
      local saved_background = ctx.background_operation
      -- Before the command runs: the files it may change, for the reader only (watch_settle).
      local watched = watch_before(opts, copy)
      ctx.parallel_start = true
      -- The CPU priority of the operation this starts: low only for a call nobody waits for
      -- (18/11 round 2, finding 9).
      ctx.background_operation = opts.background == true
      local ok, result = pcall(dispatch, "bash", copy, raw)
      ctx.parallel_start = saved
      ctx.background_operation = saved_background
      if not ok then return { result = { error = tostring(result), effect = "unknown", replay_allowed = false } } end
      if type(result) == "table" and type(result.operation_id) == "string" and result.operation_id ~= "" then
        -- The command text rides with the handle for the ONE field built from it when the handle
        -- settles (script_result: the rg --replace note). Never copied into an answer, and never
        -- written for a call that answered at once - this line is reached only by a started operation.
        return { op = result.operation_id, watch = watched,
          command = type(copy.command) == "string" and copy.command ~= "" and copy.command or nil }
      end
      -- A refusal, a guarded command, a rejected timeout: the call finished, and it answers as it
      -- always did. A refusal is never permission to run the command a second way.
      return { result = result }
    end,
  }
  M.EXECUTORS["operation"] = {
    kind = "operation",
    applies = function(params)
      local action = type(params) == "table" and tostring(params.action or "") or ""
      return action == "await" or action == "start"
    end,
    start = function(dispatch, opts, params, raw)
      if params.action == "start" then
        local ok, result = pcall(dispatch, "operation", params, raw)
        if not ok then return { result = { error = tostring(result) } } end
        if type(result) == "table" and type(result.operation_id) == "string" then
          return { op = result.operation_id, register = true, result = result }
        end
        return { result = result }
      end
      local id = tostring(params.id or "")
      if id == "" then
        -- AN AWAIT WITH NO ID, IN A SCRIPT THAT STARTED EXACTLY ONE THING (28/11). A model that starts an
        -- operation and then awaits it wrote the id once and forgot it once, and the refusal cost the whole
        -- turn (`operation needs an id`, measured in the detached scenario). The store already knows which
        -- calls this script started, so the unambiguous case is answered instead of refused: one open
        -- operation started in this scope, and nothing else. Two candidates stay a refusal - guessing between
        -- someone else's work is exactly the ambiguity the id exists for.
        local scope = type(opts) == "table" and opts.scope or nil
        local only = nil
        local index = M.open(scope)
        for _, record in pairs(index.ops or {}) do
          if type(record) == "table" and record.state == "running"
              and (record.tool == "operation" or record.kind == "operation") then
            if only ~= nil then only = false break end
            only = record
          end
        end
        if type(only) == "table" and type(only.op) == "string" then
          id = only.op
          params.id = id
          -- AND IT LOOKS, IT DOES NOT WAIT (28/11): an await that had to be given an id names work the script
          -- is not waiting for - the handle is the answer. Without this the default 60 s wait overran the
          -- code-mode budget every time the reader stopped such a script (`TimeoutError: the script ran past
          -- the budget`, measured in the detached scenario). A caller that wants to wait says the id and the
          -- seconds it wants, which is unchanged.
          if params.wait_s == nil then params.wait_s = M.LOOK_WAIT_S end
        else
          return { result = { error = "id_required" } }
        end
      end
      -- `wait_for=settled` and the adoption rules are the operation tool's; the wait here only
      -- decides how long this call watches before it hands back a handle.
      return { op = id, attach = true }
    end,
  }
end
for _, name in ipairs({ "bash", "operation" }) do
  M.EXECUTORS[name].poll = operation_poll
  M.EXECUTORS[name].progress = operation_progress
  M.EXECUTORS[name].settle = function(dispatch, opts, record, state)
    return operation_result(dispatch, record.op, state)
  end
  -- One step below the node, after the fact (18/11 round 3, item 5): the operation tool action
  -- "background" re-nices a running operation in its own process group and answers the record with
  -- the priority it now runs at. Best effort by design - a node that cannot renice keeps running the
  -- work at the node's priority and the wait still works - so a refusal is recorded, never thrown.
  M.EXECUTORS[name].demote = function(dispatch, record)
    local answer, why = operation_call(dispatch, "background", { action = "background", id = record.op })
    if not answer then record.demote_error = tostring(why) return nil, why end
    if type(answer) == "table" and answer.cpu_priority ~= nil then
      record.cpu_priority = tostring(answer.cpu_priority)
    end
    return answer
  end
end

-- A script's bash, watched when it settles: the same event a direct bash emits.
do
  local shared = M.EXECUTORS["bash"].settle
  M.EXECUTORS["bash"].settle = function(dispatch, opts, record, state)
    local result = shared(dispatch, opts, record, state)
    watch_settle(opts, record, state, result)
    return result
  end
end

-- The outbox family: a WhatsApp send is a durable queue job (`lua/core/whatsapp.lua`), so the id the
-- connector answers is the handle. `wait_s:0` queues and answers at once; the id alone resumes. The
-- message is never sent twice, and a cancel says so rather than pretending.
--
-- The same tool answers a DRAFT when operator approval is on for the chat (docs/APPROVE.md): nothing
-- was queued, the handle is the draft, and the three things an op does still hold - `wait` re-reads
-- what the operator decided, `pending` shows the draft's state, and `cancel` is possible HERE,
-- because nothing has been sent yet. That last difference is why this kind's cancel is a function and
-- no longer the fixed `false` it used to be.
do
  local function read_call(dispatch, asked)
    local ok, answer = pcall(dispatch, "mcp_whatsapp_send", asked, json.encode(asked))
    if not ok then return nil, tostring(answer) end
    if type(answer) ~= "table" then return nil, "outbox_answer_malformed" end
    if answer.ok == false and answer.error then return nil, tostring(answer.error) end
    return answer, nil
  end
  local function queue_read(dispatch, record, seconds)
    local asked = record.draft and { draft = record.draft } or { id = record.id }
    if seconds ~= nil then asked.wait_s = seconds end
    return read_call(dispatch, asked)
  end
  M.EXECUTORS["mcp_whatsapp_send"] = {
    kind = "outbox",
    applies = function(params)
      if type(params) ~= "table" then return false end
      return params.chat ~= nil and params.id == nil and params.ids == nil and params.draft == nil
    end,
    start = function(dispatch, opts, params, raw)
      local copy = {}
      for key, value in pairs(params) do copy[key] = value end
      -- Queue and answer at once: the wait is this layer's, the same one every other call gets.
      copy.wait_s = 0
      copy["until"] = nil
      local ok, answer = pcall(dispatch, "mcp_whatsapp_send", copy, raw)
      if not ok then return { result = { error = tostring(answer), effect = "unknown", replay_allowed = false } } end
      if type(answer) ~= "table" or answer.state ~= "pending" then return { result = answer } end
      if type(answer.draft) == "string" and answer.draft ~= "" then
        -- A draft IS the handle: nothing is queued, and the operator's decision settles it.
        return { op = "draft-" .. answer.draft, draft = answer.draft }
      end
      local id = tonumber(answer.id)
      if not id then return { result = answer } end
      return { op = "msg-" .. tostring(id), id = id }
    end,
    poll = function(dispatch, opts, record, ms)
      -- The connector's own bounded wait does the polling, one short call at a time; `seconds` 0 is a
      -- status read. A cancelled run ends it inside the connector (`M.settle`).
      local answer, reason = queue_read(dispatch, record, math.max(0, math.ceil((tonumber(ms) or 0) / 1000)))
      if not answer then return nil, reason end
      answer.settled = answer.state ~= "pending"
      return answer, (answer.settled and nil or (reason or "still_running"))
    end,
    settle = function(dispatch, opts, record, state) return state end,
    -- The one kind whose effect can be stopped: a cancelled DRAFT was never sent, and the operator
    -- never had to decide it. A queued message keeps the old answer, in its own words.
    cancel = function(dispatch, opts, record)
      if not record.draft then
        return { op = record.op, tool = "mcp_whatsapp_send", cancelled = false,
          error = "not_cancellable", why = "a sent message stays sent" }
      end
      local asked = { action = "decide", draft = record.draft, decision = "cancel" }
      local ok, answer = pcall(dispatch, "mcp_whatsapp_approve", asked, json.encode(asked))
      if not ok or type(answer) ~= "table" or answer.ok == false then
        local why = not ok and tostring(answer)
          or tostring(type(answer) == "table" and answer.error or "the account node answered nothing")
        return { op = record.op, tool = "mcp_whatsapp_send", cancelled = false,
          error = "not_cancellable", why = why }
      end
      return { op = record.op, tool = "mcp_whatsapp_send", cancelled = true, draft = record.draft,
        note = "the draft was cancelled: nothing was sent, and nobody had to decide it" }
    end,
    progress = function(dispatch, opts, record, state)
      local entry = { state = tostring(type(state) == "table" and state.state or "pending"), kind = "outbox",
        job = record.id }
      if record.draft then entry.draft = record.draft end
      if type(state) == "table" and state.waited_s ~= nil then entry.waited_s = tonumber(state.waited_s) end
      if type(state) == "table" and state.queue_state ~= nil then entry.queue_state = tostring(state.queue_state) end
      if type(state) == "table" and state.draft_state ~= nil then entry.draft_state = tostring(state.draft_state) end
      return entry
    end,
  }
end

-- The mail index family: a query is a durable queue job on `email.query`, and the id the connector
-- answers IS the handle - the same shape as a WhatsApp send's outbox job above, because it is the same
-- question (how long may a call wait before it is a handle instead of an answer).
--
-- The rule it obeys (Victor, 27/11: a slow answer is not an error): a crate may not keep a private wait.
-- `rust/wa-email-index` had `WAIT_MS = 2_000` and `rust/wa-capabilities/src/email_query.rs` spent it on
-- every call, so a busy index turned a read into a 2 s deadline that then crossed the seam as a throw.
-- Now the crate waits for nobody, the caller's wait is this file's shared one (`DEFAULT_WAIT_S`, 60 s,
-- `MAX_WAIT_S`, 300 s), and a slow query answers a handle here and settles through `wait` like every
-- other call that outlives its wait.
--
-- The three tools are one family on purpose: `email_search`, `email_read` and `email_media` are the same
-- job on the same queue, so they cannot drift into three different waits.
-- The factory both queue-job families use (the mail index here, the WhatsApp index in its own change): a
-- tool that ENQUEUES a durable job and answers its id is the same question wherever it lives, so the answer
-- - a handle named after the job, polled by id, never cancellable - is written once and registered per tool.
-- A second copy would drift, and drift is how two crates ended up with two private 2 s waits.
function M.queue_job_family(tool, opts)
  opts = opts or {}
  return {
      -- The kind is the caller's, so a family that already has a name keeps it (`whatsapp_query`): the shape
      -- is shared, the label is not something this factory should decide for it.
      kind = opts.kind or "queue_job",
      start = function(dispatch, opts, params, raw)
        -- Queue and answer at once: the wait is this layer's, the same one every other call gets. The
        -- two internal fields ride in the RAW argument text and never in `params` - an unknown name in a
        -- tool's arguments is refused by name (`tool_arguments.lua`), so a closed schema stays closed.
        local wire = {}
        for key, value in pairs(type(params) == "table" and params or {}) do wire[key] = value end
        wire.__wait_ms = 0
        local ok, answer = pcall(dispatch, tool, params or {}, json.encode(wire))
        if not ok then return { result = { error = tostring(answer), effect = "unknown", replay_allowed = false } } end
        if type(answer) ~= "table" then return { result = answer } end
        local id = tonumber(answer.id)
        -- Only a still-running query becomes a handle: anything the connector already answered (a hit
        -- list, a refusal by name, a lost job) is the answer and stays one.
        if answer.state == "running" and id then
          return { op = "email-" .. tostring(id), id = id, tool = tool }
        end
        return { result = answer }
      end,
      poll = function(dispatch, opts, record, ms)
        -- The crate's own bounded read: `{job: <id>, wait_ms: <slice>}` answers the job's state, and one
        -- short slice at a time keeps the wait interruptible by a stop.
        local asked = { __job = record.id, __wait_ms = math.max(0, math.floor(tonumber(ms) or 0)) }
        local ok, answer = pcall(dispatch, record.tool, {}, json.encode(asked))
        if not ok then return nil, tostring(answer) end
        if type(answer) ~= "table" then return nil, "email_answer_malformed" end
        local running = answer.state == "running"
        answer.settled = not running
        return answer, (running and "still_running" or nil)
      end,
      settle = function(dispatch, opts, record, state) return state end,
      -- A query is a read: it is already on the queue and it will answer. Saying so is different from
      -- pretending it was stopped.
      cancel = function(dispatch, opts, record)
        return { op = record.op, tool = record.tool, cancelled = false, error = "not_cancellable",
          why = "a query already queued is a read: it answers, and stopping the caller does not stop the index" }
      end,
      progress = function(dispatch, opts, record, state)
        return { state = tostring(type(state) == "table" and state.state or "running"),
          kind = opts.kind or "queue_job", job = record.id, tool = record.tool }
      end,
  }
end

do
  for _, tool in ipairs({ "email_search", "email_read", "email_media" }) do
    M.EXECUTORS[tool] = M.queue_job_family(tool)
  end
end

-- The peer family (change/remote-pending, item 1): a remote bash is ADOPTED, not killed.
--
-- The call itself is dispatched first, exactly as it always was, and it now comes back as either the
-- command's own result (it fitted in the peer's budget) or {state:"pending", op, node, ...}: the peer
-- started a managed operation on ITSELF and kept it running. From here on the handle is the peer's
-- operation id plus the node it lives on, and every wait and cancel is a SHORT relayed
-- operation call to that node - never one long relay connection (item 2). The effect already ran
-- once, on the peer, and no path here dispatches it again.
--
-- Only bash is adopted: it is the one effectful capability whose work can outlive the relay's hold.
-- A batch is read-only on the wire and an operation start answers a receipt at once, so neither is
-- turned into work nobody can collect.
do
  -- One slice is a bounded relayed wait (review r1, SHOULD 2). It must stay under BOTH bounds: the
  -- operation tool's own wait_ms maximum (nodes.OPERATION_AWAIT_MAX_MS, 10 s - a larger number is refused
  -- by the peer's schema, so the 15 s this used to name was a slice no call could ask for) and the
  -- relay's hold (nodes.RELAY_PEER_BUDGET_MS). The smaller of the two, in one place, so a change to
  -- either number cannot leave a slice the peer will not accept.
  local nodes_lib = dofile("lua/core/nodes.lua")
  local REMOTE_SLICE_MS = math.min(nodes_lib.OPERATION_AWAIT_MAX_MS, nodes_lib.RELAY_PEER_BUDGET_MS)

  -- One relayed operation call: the peer's own operation tool, reached through the same remote call
  -- everything else uses, so the peer keeps its own admission, its own session and its own answer.
  local function remote_operation(dispatch, record, args)
    local params = { node = record.node, capability = "operation" }
    for key, value in pairs(args) do params[key] = value end
    local ok, answer = pcall(dispatch, "remote", params, json.encode(params))
    if not ok then return nil, tostring(answer) end
    if type(answer) ~= "table" then return nil, "remote_operation_malformed" end
    if answer.error and answer.operation_id == nil then return nil, tostring(answer.error) end
    return answer, nil
  end

  M.EXECUTORS["remote"] = {
    kind = "remote",
    applies = function(params)
      if type(params) ~= "table" then return false end
      if params.capability ~= "bash" then return false end
      return params.node ~= nil and params.node ~= ""
    end,
    start = function(dispatch, opts, params, raw)
      local ok, result = pcall(dispatch, "remote", params, raw)
      if not ok then
        return { result = { error = tostring(result), effect = "unknown", replay_allowed = false } }
      end
      if type(result) ~= "table" then return { result = result } end
      if result.state == "pending" and type(result.op) == "string" and result.op ~= "" then
        -- The peer adopted it: the handle is its operation id, and the node is what routes every later
        -- wait and cancel back to the machine the work is actually on.
        return { op = result.op, node = tostring(result.node or params.node),
          command = type(params.command) == "string" and params.command ~= "" and params.command or nil }
      end
      -- A refusal, a settled command, an unreachable peer: an answer, never a second attempt.
      return { result = result }
    end,
    poll = function(dispatch, opts, record, ms)
      local left = math.max(0, math.floor(tonumber(ms) or 0))
      local last, reason = nil, "still_running"
      local function elapsed_ms() return tonumber(host.monotonic_ms and host.monotonic_ms() or 0) or 0 end
      -- A wait is only asked for when there is a wait to spend: a POLL (wait_s:0, or a batch sibling
      -- that settled early) asks the peer for its STATUS instead of an await with no budget, because a
      -- zero-length await is not a glance - it is a call whose stop condition the peer decides.
      -- A CAP, A MINIMUM CHARGE **AND A PAUSE** (review r2 MUST 3, review r3 item 1).
      --
      -- The charge alone lowered the budget but never waited: a peer that answers AT ONCE without
      -- settling (an overdue supervisor, an interrupted await, an old peer) still got up to
      -- min(40, budget/250) relayed awaits back to back - the burst this fix removes. Two things change:
      --
      --   * every call is followed by a real pause before the next one, whole milliseconds with a
      --     doubling backoff (200 -> 400 -> ... capped at 2 s), so N calls cost N pauses of wall time and
      --     can never be a burst;
      --   * operation_supervisor_overdue STOPS the wait at once and is named, because that answer means
      --     the peer's own supervisor has stopped making progress: asking it again is the hot loop.
      --
      -- host.sleep takes whole MILLISECONDS (rust/wa-capabilities: "Block this interpreter for a bounded
      -- number of milliseconds"), so a fractional value would be 0 ms and this pause would not exist.
      local REMOTE_MAX_CALLS = 40
      local REMOTE_MIN_CHARGE_MS = 250
      local REMOTE_MIN_PAUSE_MS = 200
      local REMOTE_MAX_PAUSE_MS = 2000
      local pause = REMOTE_MIN_PAUSE_MS
      local calls = 0
      while left > 0 and calls < REMOTE_MAX_CALLS do
        calls = calls + 1
        if cancelled() then return stop_work(dispatch, opts, record, last) end
        local slice = math.min(left, REMOTE_SLICE_MS)
        local before = elapsed_ms()
        local answer, why = remote_operation(dispatch, record,
          { action = "await", id = record.op, wait_ms = slice, output = true, max_bytes = 24576, tool = "operation" })
        -- Decrement by the time the call ACTUALLY spent, not by the slice asked for (review r1, SHOULD 2):
        -- a peer that answered at once used to be charged the whole slice, so a budget bought fewer
        -- round trips than it paid for.
        left = math.max(0, left - math.max(REMOTE_MIN_CHARGE_MS, elapsed_ms() - before))
        if not answer then
          -- AN UNREACHABLE PEER IS NOT A FAILED COMMAND (review r1, SHOULD 3). A transport error during
          -- one slice says nothing about the operation: it may still be running there, and marking the
          -- local record final would hide work nobody stopped. Report it as PENDING with the reason; the
          -- next wait(op) - or the caller's own next step - asks the peer again.
          if cancelled() then return stop_work(dispatch, opts, record, last) end
          if last ~= nil and last.settled == true then return last, nil end
          return last, tostring(why)
        end
        last = answer
        if answer.settled == true then return answer, nil end
        if tostring(answer.error or "") == "operation_supervisor_overdue" then
          -- STOP, and say why: the peer's supervisor has stopped making progress on this operation, so
          -- another await would be the hot retry this loop exists to avoid. The handle stays resumable.
          return answer, "operation_supervisor_overdue"
        end
        if answer.error ~= nil and tostring(answer.error) ~= "await_interrupted" then
          -- The peer answered with an error that is not the harness interrupting its own wait: still not
          -- a settled command. Carry the word, keep the handle alive.
          reason = tostring(answer.error)
        end
        -- THE PAUSE: after every call that did not settle, before the next one. Bounded by what is left
        -- of the caller's own budget, so a pause never overshoots the wait it belongs to.
        if left > 0 and calls < REMOTE_MAX_CALLS then
          local wait = math.min(pause, left)
          if host.sleep then host.sleep(wait) end
          left = math.max(0, left - wait)
          pause = math.min(pause * 2, REMOTE_MAX_PAUSE_MS)
        end
      end
      if last == nil then
        local state, why = remote_operation(dispatch, record, { action = "status", id = record.op, wait_ms = 0 })
        if not state then return nil, why end
        last = state
      end
      return last, reason
    end,
    settle = function(dispatch, opts, record, state)
      local out = {}
      for key, value in pairs(type(state) == "table" and state or {}) do out[key] = value end
      out.operation_id = out.operation_id or record.op
      out.node = record.node
      out.adopted = true
      if out.code == nil then out.code = tonumber(out.process_exit_code) or tonumber(out.command_code) or -1 end
      if out.ok == nil then out.ok = out.code == 0 end
      return out
    end,
    progress = function(dispatch, opts, record, state)
      state = state or {}
      local entry = { state = tostring(state.state or "running"), node = record.node,
        op = record.op }
      if state.elapsed_ms ~= nil then entry.elapsed_ms = tonumber(state.elapsed_ms) end
      if state.output_bytes ~= nil then entry.output_bytes = tonumber(state.output_bytes) end
      if type(state.stdout) == "string" and state.stdout ~= "" then
        local tail = state.stdout:sub(-M.PROGRESS_BYTES)
        entry.tail = tail
      end
      return entry
    end,
    cancel = function(dispatch, opts, record)
      -- UNKNOWN IS NOT YES (review r1, MUST 1). The peer's cancel answer has four shapes and only one of
      -- them is a stop it observed: cancelled:true. A refusal and an already-settled operation both come
      -- back carrying the operation_id (operations.rs: the caller's own refusal, and "finished"), so an
      -- answer with an id is NOT proof of a stop - the earlier "answer.cancelled ~= false" read a refusal
      -- as a success and left the command running while the script had been told it was dead.
      local answer, why = remote_operation(dispatch, record, { action = "cancel", id = record.op })
      if not answer then
        return { op = record.op, tool = "remote", node = record.node, cancelled = false,
          error = "not_cancellable", why = tostring(why) }
      end
      if answer.error ~= nil then
        -- "finished" is news (the outcome is retained: wait(op) re-reads it), never a cancel.
        return { op = record.op, tool = "remote", node = record.node, cancelled = false,
          error = tostring(answer.error), state = answer.state,
          note = answer.note or (tostring(answer.error) == "finished"
            and "the call had finished first; wait(op) re-reads its retained result, and nothing was re-run"
            or nil) }
      end
      if answer.cancelled == true then
        return { op = record.op, tool = "remote", node = record.node, cancelled = true,
          state = "cancelled" }
      end
      -- The peer's cancel is a REQUEST: it sets the flag and answers the operation's own snapshot
      -- (rust/wa-operation/src/lib.rs "pub fn cancel" -> self.snapshot(id)), so the snapshot still says
      -- "running" for as long as the supervisor takes to notice. That is not a failure and not a success:
      -- watch it, briefly and by observation, and answer what was SEEN.
      -- OBSERVED, NOT SPUN (review r2, MUST 2). host.sleep takes whole MILLISECONDS (rust/wa-capabilities:
      -- "Block this interpreter for a bounded number of milliseconds"), so 0.2 was 0 ms and the old loop
      -- sent back-to-back relayed status calls for three seconds. Now: whole milliseconds, a doubling
      -- pause between calls, and a HARD CALL CAP, so the observation is a handful of calls by construction.
      local clock = function() return tonumber(host.monotonic_ms and host.monotonic_ms() or 0) or 0 end
      local CALL_CAP = 5
      local stop_by = clock() + 3000
      local pause = 200
      local state = answer
      local calls = 0
      while calls < CALL_CAP and clock() < stop_by do
        calls = calls + 1
        local observed, why_state = remote_operation(dispatch, record, { action = "status", id = record.op, wait_ms = 0 })
        if not observed then
          return { op = record.op, tool = "remote", node = record.node, cancelled = false,
            cancel_requested = true, error = "cancel_not_confirmed", state = state.state,
            why = tostring(why_state), calls = calls,
            note = "the stop was requested and the peer could not be asked again; the operation may still "
              .. "be running there - wait(op, {wait_s:0}) reads its state, cancel(op) asks again" }
        end
        state = observed
        local name = tostring(observed.state or "")
        if observed.cancelled == true or name == "cancelled" then
          return { op = record.op, tool = "remote", node = record.node, cancelled = true,
            state = "cancelled", calls = calls }
        end
        if observed.settled == true then
          return { op = record.op, tool = "remote", node = record.node, cancelled = false,
            error = "finished", state = name, calls = calls,
            note = "the call had finished first; wait(op) re-reads its retained result, and nothing was re-run" }
        end
        if clock() >= stop_by then break end
        if host.sleep then host.sleep(pause) end
        pause = math.min(pause * 2, 800)
      end
      return { op = record.op, tool = "remote", node = record.node, cancelled = false,
        cancel_requested = true, error = "cancel_not_confirmed", state = tostring(state.state or "running"),
        note = "the stop was requested and the operation had not settled when this answer was formed; it "
          .. "may still be running there - wait(op, {wait_s:0}) reads its state, then cancel(op) again" }
    end,
  }
  -- The stop path (below) relays through the same one call this family already uses.
  M.EXECUTORS["remote"].relay = remote_operation
end

-- ---------------------------------------------------------------------------- the stop
-- A STOP STOPS WHAT THE RUN STARTED (week 1, "Esc stops what it started"). Esc, /stop, a steer that
-- cancels and a turn's deadline all cancel the run; that cancellation reaches this file as `cancelled()`
-- turning true while a call is in flight - and until this existed, the call's work was LEFT RUNNING: the
-- reader got the prompt back and the shell behind it went on to its own end. Now:
--
--   * the work IS stopped: the operation's own cancel is dispatched, which is what makes the node's
--     supervisor send TERM to the command's whole process group and KILL what is left after its stated
--     grace (rust/wa-operation, STOP_GRACE_MS). This then READS the answer back for a moment, so what it
--     says is what the node observed, not what it hoped;
--   * the answer says it: `stopped: <command>, after <n> s`, and whether the grace was enough, whether
--     the kill was needed, or whether a process was still listed after it;
--   * WORK THE CALLER STARTED DETACHED ON PURPOSE IS NOT STOPPED. The two are told apart by WHEN THE
--     CALL STARTED, never by how it is being waited on now: a call left with `wait_s: 0`, and anything
--     the `operation` tool started or attached to (record.detached), belongs to no turn any more - a
--     background server the person asked for outlives Esc - and the answer says it is still running,
--     with its command and the node it lives on.
M.STOP_CONFIRM_MS = 120
-- How long the stop's own answer may look for confirmation (above). WASM_AGENT_STOP_CONFIRM_MS lets a test force the
-- path a loaded machine takes - the answer comes back before the group is confirmed gone - so the facts the owner
-- writes afterwards are proven to complete the record (30/11: under fast.sh's load the record stayed unconfirmed).
local function stop_confirm_ms()
  local raw = host and host.getenv and host.getenv("WASM_AGENT_STOP_CONFIRM_MS") or nil
  local n = tonumber(raw)
  if n and n >= 0 then return n end
  return M.STOP_CONFIRM_MS
end
M.STOP_COMMAND_MAX = 80
local function stop_clock()
  return tonumber(host.monotonic_ms and host.monotonic_ms() or 0) or 0
end
local function stop_command(record)
  local text = M.identity_command(record.command)
  if text == nil and type(record.watch) == "table" then text = M.identity_command(record.watch.command) end
  if type(text) ~= "string" or text == "" then return nil end
  text = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #text > M.STOP_COMMAND_MAX then text = text:sub(1, M.STOP_COMMAND_MAX - 1) .. "…" end
  return text
end
local function stop_seconds(state, record)
  local ms = tonumber(type(state) == "table" and state.elapsed_ms or nil)
  if ms == nil and type(record.progress) == "table" then ms = tonumber(record.progress.elapsed_ms) end
  if ms == nil then return nil end
  return math.floor(ms / 100) / 10
end
-- One entry per family whose work a stop can end. `request` sends the stop and `read` answers the
-- operation's state as it stands; neither waits for anything, so the stop's own bound stays the caller's.
local STOPPERS = {
  operation = {
    request = function(dispatch, record)
      return operation_call(dispatch, "cancel", { action = "cancel", id = record.op })
    end,
    read = function(dispatch, record) return snapshot(dispatch, record.op) end,
  },
  remote = {
    -- The peer's own operation tool, relayed exactly as every other remote call is: the stop is the
    -- peer's supervisor's to carry out, on the machine the work is actually running on.
    request = function(dispatch, record)
      return M.EXECUTORS["remote"].relay(dispatch, record, { action = "cancel", id = record.op })
    end,
    read = function(dispatch, record)
      return M.EXECUTORS["remote"].relay(dispatch, record, { action = "status", id = record.op, wait_ms = 0 })
    end,
  },
}

-- What the stop did, said in one sentence, and the facts beside it in the record.
stop_work = function(dispatch, opts, record, state)
  if type(record) ~= "table" then return state, "run_cancelled" end
  local command = stop_command(record)
  if command == nil then
    -- An await names the operation, not the command: the record of the call that STARTED it does, and it
    -- is in the same scope's index (the handle the caller is holding came from there).
    local index = M.open(record.scope or (type(opts) == "table" and opts.scope) or nil)
    local source = type(index.ops) == "table" and index.ops[record.op] or nil
    if type(source) == "table" then command = stop_command(source) end
  end
  local after = stop_seconds(state, record)
  local where = record.node ~= nil and (" on " .. tostring(record.node)) or ""
  -- NOT "op op-..." (28/11): a record whose command could not be looked up is named by its op id ONCE.
  local name = command or tostring(record.op)
  local span = after ~= nil and (", after " .. tostring(after) .. " s") or ""
  local note, observed, confirmed = nil, state, false
  if record.detached == true then
    -- NOTHING IS STOPPED: this call was left running on purpose when it was started, so it is not the
    -- turn's to end. The answer names it instead of pretending it went with the run.
    -- THE WORK ITSELF IS NAMED (28/11): the command this record carries, or its op id if it never had one -
    -- never a sentence that says `op` twice (`still running: op op-...`), which is what the reader got.
    -- THE RECORD'S OWN COMMAND, never the watch's (28/11): `watch.command` is a display string, and using it here
    -- produced `still running: op op-<id>`. When the record has none, its op id names it once.
    local named = M.identity_command(record.command)
    note = "still running: " .. tostring(named or record.op) .. span
      .. " (op " .. tostring(record.op) .. where
      .. "), left alone because it was started detached (wait_s:0, or the operation tool)"
  else
    -- A record names its FAMILY in `kind`: a `bash` record IS the operation family (M.EXECUTORS["bash"]
    -- is registered below with kind="operation"), so the stopper is looked up by kind, and by name for
    -- a family that carries no kind of its own.
    local head = "stopped: " .. name .. span
    local stopper = STOPPERS[record.kind or record.tool] or STOPPERS[record.tool]
    local _, why = nil, nil
    if stopper ~= nil then _, why = stopper.request(dispatch, record) end
    local deadline = stop_clock() + stop_confirm_ms()
    while stop_clock() < deadline do
      local read = stopper ~= nil and stopper.read and stopper.read(dispatch, record) or nil
      if type(read) == "table" then
        observed = read
        if read.settled == true or tostring(read.state or "") == "cancelled" then
          confirmed = true
          break
        end
      end
      if host.sleep then host.sleep(10) end
    end
    local stop = type(observed) == "table" and type(observed.stop) == "table" and observed.stop or nil
    if stopper == nil then
      note = head .. " (this build has no stop for a " .. tostring(record.kind or record.tool) .. " call)"
    elseif why ~= nil and stop == nil and not confirmed then
      note = head .. " (the stop could not be asked for: " .. tostring(why) .. ")"
    elseif not confirmed then
      note = head .. " (the stop was requested" .. where .. " and the node had not confirmed it gone within "
        .. tostring(stop_confirm_ms()) .. " ms; the owner records how it ended beside this record)"
    elseif stop == nil then
      note = head .. " (the node reports it ended; the record of how was already gone)"
    elseif stop.signal == "TERM" then
      note = head .. " (nothing survived the " .. tostring(stop.grace_ms) .. " ms grace)"
    elseif stop.signal == "KILL" then
      note = head .. " (it did not end on the stop, so its group was killed after the "
        .. tostring(stop.grace_ms) .. " ms grace"
        .. (stop.survivors and "; a process was still listed after the kill" or "") .. ")"
    elseif stop.signal == "JOB" then
      note = head .. (stop.survivors and " (the job object was ended; a process was still listed after it)"
        or " (the job object ends every process at once; nothing was left)")
    else
      note = head .. " (its group was already gone when the stop arrived)"
    end
    record.state = "cancelled"
    read_mark(record)
  end
  record.stop = {
    command = command, after_s = after, detached = record.detached == true, note = note,
    confirmed = confirmed or nil,
    signal = type(observed) == "table" and type(observed.stop) == "table" and observed.stop.signal or nil,
    needed_kill = type(observed) == "table" and type(observed.stop) == "table" and observed.stop.needed_kill or nil,
    survivors = type(observed) == "table" and type(observed.stop) == "table" and observed.stop.survivors or nil,
  }
  -- The state answered is the one from BEFORE the stop: an operation this call stopped is a cancelled
  -- call, never a done one (a settled state would be read as the command's own result and the reason
  -- would be lost). The facts of the stop travel in record.stop.
  return state, "run_cancelled"
end

local function executor_of(record)
  return M.EXECUTORS[record.tool]
end

local function executor_poll(executor, dispatch, opts, record, ms)
  local poller = executor.poll or operation_poll
  return poller(dispatch, opts, record, ms)
end

local function executor_progress(executor, dispatch, opts, record, state)
  local progress = executor.progress or operation_progress
  local ok, value = pcall(progress, dispatch, opts, record, state)
  if ok and type(value) == "table" then return value end
  return { state = tostring(type(state) == "table" and state.state or "running") }
end

local function executor_settle(executor, dispatch, opts, record, state)
  local settle = executor.settle
  if not settle then return state end
  local ok, value = pcall(settle, dispatch, opts, record, state)
  if ok and value ~= nil then return value end
  return state
end

local function retain(result)
  local ok, encoded = pcall(json.encode, result)
  if not ok then return nil end
  local stored, reference = pcall(output.store, encoded)
  if not stored then return nil end
  return reference.sha256
end

-- Record that this handle settled, exactly once. `reported` is flipped by the waiter that observed
-- the outcome, so an op nobody resumed is announced on the next turn and never twice; a second
-- `wait` reads the retained result instead of writing the row again.
local function settle(executor, dispatch, opts, scope, index, record, state)
  local result = executor_settle(executor, dispatch, opts, record, state)
  record.reason = nil
  local executor_state = tostring(type(state) == "table" and state.state or "")
  if executor_state == "cancelled" then
    -- A cancelled operation is a failed call, never a done one: "it finished" is not what happened.
    record.state = "failed"
    record.error = "cancelled"
  else
    record.state = (type(result) == "table" and result.error) and "failed" or "done"
    record.error = record.state == "failed"
      and (type(result) == "table" and tostring(result.error or result.reason or result.state or "failed") or "failed") or nil
  end
  record.ok = record.state == "done"
  record.settled_at = now_seconds()
  record.result = retain(result)
  if record.result == nil then record.result_error = "result_not_retained" end
  record.reported = false
  record.progress = nil
  M.save(scope, index)
  return result
end

-- The retained result of a settled handle, read from disk: this is what a second `wait` and
-- `results.get(op)` answer. Never re-runs anything.
function M.retained(op, scope)
  local function look(index)
    local record = type(index) == "table" and index.ops and index.ops[op] or nil
    return type(record) == "table" and record or nil
  end
  local record = look(M.open(scope))
  if not record and scope == nil then
    -- No scope named: the handle alone is the question. The index directory is small (one file per
    -- scope, bounded per file); a handle is unique, so one match is the answer and two would be an
    -- error, never a guess.
    -- `host.list_dir` answers a JSON string (`{path, entries}` or `{error, path}`), not a table: a
    -- string put through `ipairs` yields its length, which is exactly the kind of silence that reads
    -- as "found nothing". Decoded once, here, and a directory that does not exist yet is not an error.
    local listing = host.list_dir and host.list_dir(M.dir()) or nil
    if type(listing) == "string" then listing = json.decode(listing) end
    local entries = type(listing) == "table" and (listing.entries or {}) or {}
    local seen = 0
    for _, item in ipairs(entries) do
      local name = tostring(type(item) == "table" and item.name or "")
      if name:match("%.json$") then
        seen = seen + 1
        if seen > 64 then break end
        local found = look(M.open(name:gsub("%.json$", "")))
        if found then
          if record then return nil, "ambiguous_op" end
          record = found
        end
      end
    end
  end
  if not record then return nil, "unknown_op" end
  if not record.result then return nil, record.state == "pending" and "still_running" or "no_retained_result" end
  local text = output.read(record.result, 0, 262144)
  if type(text) ~= "table" or type(text.content) ~= "string" then return nil, "retained_result_unreadable" end
  local ok, value = pcall(json.decode, text.content)
  if not ok then return nil, "retained_result_malformed" end
  return value, nil
end

-- Item #37: a pending call always answers its handle in PLAIN fields - `operation_id`,
-- `stdout_path` and `stderr_path` - not only inside `progress`. A script that must record where the
-- work's output will be cannot be made to reach through a nested table that a running op may not have
-- filled yet, and "which file do I read when this settles" is the first question a detached call
-- raises: stdout for the answer, stderr for why it failed, and both are the operation record's own
-- (absent is nil, never a guess). `op` stays beside `operation_id`: it is the name every existing
-- script and `wait(op)` already use.
-- CAN THIS HANDLE BE STOPPED (22/11). The next step a handle names offers `cancel(op)` only where a
-- cancel can do something: a kind whose effect cannot be stopped says so by name (`executor.cancel ==
-- false` plus its own `cancel_why`), and an outbox handle is stoppable only while it is still a
-- DRAFT - a sent message stays sent (`M.cancel`'s own words, and the reason its cancel is a function).
-- Every other kind answers through the local operation cancel.
local function stoppable(record)
  local executor = M.EXECUTORS[record.tool]
  if type(executor) == "table" then
    if executor.cancel == false then return false end
    if executor.kind == "outbox" then return record.draft ~= nil end
  end
  return true
end

-- HOW THIS CALL IS RESUMED (22/11, Victor). The handle said everything about WHERE the work is and
-- nothing about what to do with it: a real run (session fece6285, 22/11 11:21:04Z) read `stdout_path`
-- on the PEER and spent two round-trips - remote operation list, then await - on a call that
-- `wait(op)` answers in one. So every pending answer - bash, operation, remote, outbox, one shape -
-- carries ONE plain field naming the next step, with its own id in it.
-- ONE OWNER OF A HANDLE'S IDENTITY (mission remote-waiting-costs-no-turns, items 2+3). A handle read later says
-- WHICH command it is (its first line, cut at 80 bytes), WHEN it started (UTC) and WHERE it runs (the node).
-- The record holds all three; nothing else builds them.
local IDENTITY_LINE_BYTES = 80
function M.identity_command(text)
  if type(text) ~= "string" or text == "" then return nil end
  local line = redact.text(text:match("([^\n]*)") or "")
  if #line > IDENTITY_LINE_BYTES then line = line:sub(1, IDENTITY_LINE_BYTES) .. "..." end
  return line
end
local function identity_started(epoch)
  local seconds = tonumber(epoch)
  if not seconds or seconds <= 0 then return nil end
  return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(seconds))
end
function M.identity(record)
  return { command = M.identity_command(record.command), started_at = identity_started(record.started_at), node = record.node }
end

local function next_step(record)
  local op = tostring(record.op)
  if stoppable(record) then
    return string.format('wait("%s") returns this call\'s result; cancel("%s") stops it', op, op)
  end
  return string.format('wait("%s") returns this call\'s result', op)
end

local function handle(record, waited_s, state)
  local out = { state = "pending", op = record.op, operation_id = record.op, tool = record.tool,
    waited_s = waited_s, progress = record.progress, next = next_step(record) }
  -- A remote op names the node it lives on: wait(op) and cancel(op) route there, and a caller that
  -- holds only the handle can always tell WHICH machine is still running its work (item 1).
  if record.node ~= nil then out.node = record.node end
  -- Items 2+3: the handle says WHICH command it runs and WHEN it started, so a result read later is never an
  -- unlabelled answer. M.identity is the one builder of these fields.
  local identity = M.identity(record)
  out.command = identity.command
  out.started_at = identity.started_at
  -- The query family reports milliseconds BESIDE seconds (whatsapp-read-slow-is-not-an-error, item 4a): a
  -- call that waited 2.4 s and one that waited 59 s are the same shape, and the caller deciding whether to
  -- wait again needs the finer number. Other kinds keep the shape they always had.
  if record.kind == "whatsapp_query" then
    out.waited_ms = math.floor((tonumber(waited_s) or 0) * 1000)
  end
  -- A stopped call says what was stopped, in one sentence the reader (and the model) can act on.
  if type(record.stop) == "table" then
    out.stop = record.stop
    out.stop_note = record.stop.note
  end
  local source = type(state) == "table" and state or (type(record.progress) == "table" and record.progress or nil)
  if source then
    out.stdout_path = source.stdout_path
    out.stderr_path = source.stderr_path
    out.log_path = source.stdout_path
    out.output_bytes = source.output_bytes
    out.settled = source.settled
    out.state_name = source.state
  end
  return out
end

-- THE ANSWER A SCRIPT READS, NOT THE RECORD IT POINTS AT (mission slim-settled-handle, 23/11).
--
-- A command that settles through a handle answered the WHOLE operation record: measured on this branch's
-- base, one real run block - `const h = await tools.bash({command:"sleep 3; echo done", wait_s:0});
-- await wait(h.op)` - answered 46 fields and 1,624 bytes for 5 bytes of stdout, while the same command
-- called directly answers 12 fields and 261 bytes. Same function, same allow-list as the direct path and
-- the script's inline call (lua/core/bash_result.lua `slim_for`), so a call is one shape whatever settled
-- it. Nothing is lost: every dropped field is on the operation record, and
-- `operation {action="status", id=<operation_id>}` answers that record whole (M.snapshot - the pointer,
-- deliberately NOT slimmed).
--
-- The command text travels with the handle (`record.command`, set by the executor that started it) for the
-- ONE field built from it, the `note` that says `rg -rn` is ripgrep's --replace (parity with the direct
-- path, bash_result.rg_replace). A peer's handle is slimmed with the capability its executor only ever
-- adopts for a command (`bash`), so a peer that answers fat costs the caller nothing new. A handle whose
-- tool is neither is answered exactly as its executor built it.
local function script_result(record, result)
  if type(result) ~= "table" or type(record) ~= "table" then return result end
  local tool = tostring(record.tool or "")
  if tool ~= "bash" and tool ~= "remote" then return result end
  return bash_result.slim_for(tool, { command = record.command, capability = tool == "remote" and "bash" or nil }, result)
end

-- ONE RESULT SHAPE (21/11). A call that settles inside its wait answers the tool's own result - stdout,
-- code, ok - and wait(op) on the very same handle used to answer it one level down, under result. Two
-- shapes for one call is a cost the model paid: it read r.result.stdout on a flat answer, got nothing,
-- and spent three calls working out which shape it was holding. So a settled entry carries the tool's
-- result fields at the TOP LEVEL and the handle's own facts beside them:
--
--   {op, tool, state = "done", ...the tool's result fields...}
--
-- A failed entry is the same shape with state = "failed" and reason; a pending entry has no result to
-- flatten and keeps {op, tool, state = "pending", waited_s, progress}. The handle's own fields win where
-- a tool result uses the same word (an operation result's own state - "completed" - is kept as
-- state_name), so a script never has to guess which state it is reading. A list wait answers a list of
-- exactly these, in the order asked, and a settled handle's row in pending_settled carries the same
-- shape with result_sha256 added for results.get().
function M.flat_entry(op, tool, state, result, reason, retained)
  local entry = {}
  if type(result) == "table" then
    for key, value in pairs(result) do entry[key] = value end
  elseif result ~= nil then
    -- An executor that answers a bare value (nothing in this build does): keep it, under a name that
    -- cannot be mistaken for a handle field.
    entry.value = result
  end
  if state == "done" or state == "failed" then
    if entry.state ~= nil and entry.state ~= state then entry.state_name = entry.state end
    entry.state = state
    if entry.ok == nil then entry.ok = state == "done" end
  end
  entry.op = op
  if entry.tool == nil then entry.tool = tool end
  if retained ~= nil then entry.result_sha256 = retained end
  if reason ~= nil then entry.reason = tostring(reason) end
  return entry
end

-- ---------------------------------------------------------------------------- the call itself
-- Where the loop dispatches a tool, it calls this instead. No executor, or a tool whose executor does
-- not apply to these arguments, takes exactly the old path: `dispatch(name, params, raw)`.
function M.invoke(dispatch, opts, name, params, raw, wait_s, nothrow)
  local executor = M.EXECUTORS[name]
  if not executor then return dispatch(name, params, raw) end
  if executor.applies and not executor.applies(params) then return dispatch(name, params, raw) end
  local scope = opts.scope
  local index = M.open(scope)
  if index.count >= M.MAX_OPEN then
    return { error = "codemode_pending_limit", limit = M.MAX_OPEN, open = index.count, effect = "none",
      note = "wait for, cancel or collect a handle you already have before starting another (" ..
        M.MAX_OPEN .. " pending calls per session; pending() lists them)" }
  end
  local started_at = now_seconds()
  -- AN AWAIT THAT NAMES NO ID ONLY LOOKS (28/11): the id it attaches to is the one call this script started,
  -- so the call is a look at a handle, not a wait for it. Without this the default 60 s wait spent the whole
  -- code-mode budget and the reader's stop found a dead script (`TimeoutError: the script ran past the budget`,
  -- measured twice in the detached scenario). A caller that wants to wait names the id and the seconds.
  if name == "operation" and type(params) == "table" and tostring(params.action or "") == "await"
      and (params.id == nil or params.id == "") and wait_s == nil then
    wait_s = M.LOOK_WAIT_S
  end
  local budget = M.effective_ms(wait_s, remaining_of(opts))
  -- The call starts at the node's own priority, whatever wait it named (18/11 round 3, item 5). The
  -- priority of work nobody waits for is applied at the ONE boundary where that becomes a fact - the end
  -- of the script that left the handle behind (M.background, called by lua/core/codemode.lua): at spawn
  -- the only knowable thing is the wait the caller asked for, which is a guess, and a wait_s:0 call the
  -- script resumes at once is foreground work from beginning to end.
  local started = executor.start(dispatch, opts, params, raw)
  if type(started) ~= "table" then return dispatch(name, params, raw) end
  if started.result ~= nil then
    -- The call finished as it always did: a refusal, a guarded command, an immediate answer.
    if started.op and started.register then
      index.ops[started.op] = { op = started.op, tool = name, kind = executor.kind, scope = scope,
        started_at = started_at, state = "running", reported = false, node = started.node,
        -- THE WORK ITS OWN NAME (28/11): a stop that leaves this running says `still running: sleep 30 (op ...)`, and
        -- the command was never carried onto the record, so the answer could only say `op op-...`. The name is the
        -- caller's own, taken at the moment it was given.
        -- THE COMMAND THE RECEIPT CARRIES (28/11): a `start` answers the node's own record of the work, which
        -- names its command even when the call did not. Reading it here makes `still running: <command> (op <id>)`
        -- the same sentence on every run instead of depending on how the caller spelled the call.
        command = (type(started.result) == "table" and type(started.result.command) == "string"
          and started.result.command ~= "" and started.result.command)
          or (type(params) == "table" and type(params.command) == "string" and params.command ~= ""
            and params.command) or nil,
        -- Started by the `operation` tool: the caller asked for work that outlives the call, so a
        -- stop leaves it running and says so.
        detached = true,
        read_only = read_only_call(name, type(params) == "table" and params.command or nil) or nil }
      M.save(scope, index)
    end
    return started.result
  end
  local record = { op = started.op, tool = name, kind = executor.kind or "operation", scope = scope,
    started_at = started_at, state = "running", reported = false, id = started.id,
    -- The shell command's before-snapshot, kept with the handle it belongs to and read once, when
    -- that handle settles (watch_settle). It is this call's own evidence: a map of path -> porcelain
    -- status, never a file's text, and it is dropped at the moment it is compared.
    watch = started.watch,
    -- What a STOP needs, taken at the moment the call STARTED (never at the moment of the stop): the
    -- command it can name, and whether this call was left running on purpose. A call left with
    -- wait_s:0, and anything the `operation` tool started or attached to, is work no turn owns any
    -- more - a background server the person asked for - and a stop must not kill it.
    detached = (type(wait_s) == "number" and wait_s <= 0) or name == "operation" or nil,
    session = tostring(opts.session or ""), args = tostring(host.sha256(raw or "{}")),
    node = started.node,
    -- ONE WRITER OF THE COMMAND (items 2+3): the executor names the command it started (bash and remote both
    -- do, from the call's own text). This constructor sets it here and nowhere else; it used to be set twice.
    command = started.command,
    -- QUIET NEWS (Victor 15/12): a command that only reads is judged ONCE, here, by the one classifier
    -- (lua/core/orchestration_mode.lua); its settle rides the next turn and never starts one. Unknown is loud.
    read_only = read_only_call(name, started.command) or nil,
    -- An outbox handle can be a DRAFT, and a draft is the one outbox handle a cancel can stop
    -- (`stoppable`): the executor answers it in `started.draft`, so the record keeps it.
    draft = started.draft,
    -- The script's `nothrow` on the call that started it: wait(op) on this handle returns a failed exit
    -- instead of throwing it, as the direct call would have (M.thrown, lua/core/bash_fails.lua).
    nothrow = nothrow == true or nil }
  index.ops[record.op] = record
  local state, reason = executor_poll(executor, dispatch, opts, record, budget)
  if not state then
    record.state = "unknown"
    record.error = tostring(reason)
    M.save(scope, index)
    local out = handle(record, 0, nil)
    out.progress = { state = "unknown", reason = tostring(reason) }
    out.reason = tostring(reason)
    return out
  end
  if state.settled == true then
    local result = settle(executor, dispatch, opts, scope, index, record, state)
    read_mark(record)
    M.save(scope, index)
    return result
  end
  record.progress = executor_progress(executor, dispatch, opts, record, state)
  record.reason = reason
  M.save(scope, index)
  -- The script is being told "not yet": that is the fact the script_cut_at_cap counter counts, once
  -- per script (opts is this script's own table), never once per call (lua/core/counters.lua).
  opts.cut_at_cap = true
  return handle(record, math.floor(budget / 1000), state)
end

-- ---------------------------------------------------------------------------- background(scope)
-- The end of a script's wait. A handle the script leaves behind is work NOBODY is waiting for any more,
-- and that is the one fact that should put it a step below the node (18/11 round 3, item 5). It is
-- applied here, once, at the boundary where the harness stops waiting - not at the spawn (where the only
-- knowable fact is the wait_s the caller asked for, which is a guess) and not on the way to pending (a
-- wait_s:0 call the script resumes at once must keep the node's own priority while it is waited on).
--
-- A read in every other sense: it dispatches no effect of the call, only the re-nice of work that is
-- already running. Best effort, and said: an executor with nothing to lower (the outbox: a queued
-- message is not this process's CPU) is skipped, and a node that refuses the call keeps the priority it
-- had with the refusal on the record, never in the way of the caller.
function M.background(scope, dispatch, opts)
  opts = type(opts) == "table" and opts or {}
  local index = M.open(scope)
  local lowered, failed = {}, {}
  for id, record in pairs(index.ops or {}) do
    local executor = executor_of(record)
    if open_record(record) and record.state == "running" and executor
      and type(executor.demote) == "function" then
      local ok, why = pcall(executor.demote, dispatch, record)
      if ok then
        lowered[#lowered + 1] = tostring(id)
      else
        record.demote_error = tostring(why)
        failed[#failed + 1] = tostring(id)
      end
    end
  end
  if #failed > 0 or #lowered > 0 then M.save(scope, index) end
  if #lowered == 0 and #failed == 0 then return nil end
  local answer = { count = #lowered, ops = lowered }
  if #failed > 0 then answer.failed = failed end
  return answer
end

-- ---------------------------------------------------------------------------- pending(): the pool
-- A READ: the handles this scope still holds, oldest first, so a later step or turn needs no memory
-- of them. It dispatches nothing, changes nothing, and reports progress from what the executor
-- already knows.
function M.list(dispatch, opts)
  local scope = opts and opts.scope
  local index = M.open(scope)
  local rows = {}
  for _, record in pairs(index.ops or {}) do
    if open_record(record) then rows[#rows + 1] = record end
  end
  table.sort(rows, function(a, b) return (tonumber(a.started_at) or 0) < (tonumber(b.started_at) or 0) end)
  local now = now_seconds()
  local ops = {}
  for position = 1, math.min(#rows, M.MAX_LIST) do
    local record = rows[position]
    local executor = executor_of(record) or {}
    local progress = record.progress
    if (not progress) and dispatch then
      local state, reason = executor_poll(executor, dispatch, opts, record, 0)
      if state then
        progress = executor_progress(executor, dispatch, opts, record, state)
        if reason and not progress.reason then progress.reason = reason end
      elseif reason then
        progress = { state = "unknown", reason = tostring(reason) }
      end
    end
    ops[#ops + 1] = { op = record.op, tool = record.tool, state = tostring(record.state or "running"),
      kind = record.kind, age_s = math.floor(now - (tonumber(record.started_at) or now)),
      node = record.node, progress = progress }
  end
  return { ok = true, ops = ops, count = #rows, limit = M.MAX_OPEN, shown = #ops,
    truncated = #rows > #ops }
end

-- ---------------------------------------------------------------------------- resume: wait(op)
-- `wait` is a READ. It dispatches nothing with an effect, takes no lock, and answers one entry per op
-- in the order asked - including every op `until:"any"` did not have to wait for, which is what lets
-- a step drop the finished ones, add new calls and wait again.
--
-- WAIT(OP) WAITS (one-command-tool, Victor 30/11 + 15/12; law 7). With no `wait_s` it BLOCKS until the op
-- settles: no early "still running" answer that sends the script round a poll loop, and no model turn spent on
-- it. Measured on the base: a 90 s command answered `state:"pending"` after the 60 s default, so one wait was
-- never one result. The pause is the host's (the sandbox's computing clock is stopped while a host call runs),
-- it is cut in passes of BLOCK_PASS_MS so a stop or a steer lands within one slice, and it has a cap with a
-- reason (law 15): the op's own deadline ends a command, and an op that shows NO progress at all for
-- M.block_quiet_ms() ends the script by name (WAIT_BOUND_CODE) - the same bound as twenty whole 300 s waits,
-- kept in one call instead of twenty. `wait_s` still asks for a bounded look: wait_s:0 is a poll, wait_s:N waits
-- at most N s (capped at MAX_WAIT_S) and keeps the whole-budget rule below.
M.BLOCK_PASS_MS = 5000
function M.block_quiet_ms()
  return M.pending_answer_limit() * M.full_wait_ms() * math.floor(M.MAX_WAIT_S * 1000 / M.FULL_WAIT_MS)
end

-- One op, one look of at most `allowance` ms. Answers the entry and whether it settled. `counted` is false for
-- a blocking wait's passes: their bound is the quiet clock, not the whole-budget count.
local function wait_one(dispatch, opts, scope, index, id, allowance, used, counted)
  local record = index.ops[id]
  if type(record) ~= "table" then
    -- `reason`, not `error`: a failed entry is an answer a script branches on, not a refusal that
    -- throws. A refusal (a malformed request, 21 ops) still throws, because that is a bug in the
    -- script rather than news about a call.
    return { op = id, state = "failed", reason = "unknown_op",
      note = "no handle with this id in this scope; op ids come from {state:\"pending\", op} or pending()" }, true
  end
  local executor = executor_of(record)
  if not executor then
    return { op = id, tool = record.tool, state = "failed", reason = "no_executor",
      note = "this handle's tool has no detached executor in this build, so it cannot be resumed" }, true
  end
  -- How much of its budget THIS op was given, and how much of it the poll really spent: the ground of the
  -- bound below. A wait that returned early (a short op of the same batch settled) spent only part of what
  -- the call asked for, and a poll was given none of it.
  local poll_started = now_seconds()
  local state, reason = executor_poll(executor, dispatch, opts, record, allowance)
  local spent_ms = math.max(0, math.floor((now_seconds() - poll_started) * 1000))
  if not state then
    return { op = id, tool = record.tool, state = "pending", waited_s = 0,
      progress = { state = "unknown", reason = tostring(reason) } }, false, true
  end
  if state.settled == true then
    local result = settle(executor, dispatch, opts, scope, index, record, state)
    read_mark(record)
    M.save(scope, index)
    -- The same flat shape a direct call answers (M.flat_entry): the tool's result fields at the top level,
    -- the handle's facts beside them.
    return M.flat_entry(id, record.tool, record.state, script_result(record, result),
      record.state ~= "done" and record.error or nil), true
  end
  record.progress = executor_progress(executor, dispatch, opts, record, state)
  record.reason = reason
  M.save(scope, index)
  opts.cut_at_cap = true
  local entry = { op = id, tool = record.tool, state = "pending",
    waited_s = math.floor((tonumber(used()) or 0) / 1000), progress = record.progress }
  if record.node ~= nil then entry.node = record.node end
  local stuck = reason ~= nil and reason ~= "still_running"
  if stuck then entry.reason = reason end
  if not counted then return entry, false, stuck end
  -- One op that never settles is bounded (18/11 round 2, finding 7): after the limit the script ends BY NAME
  -- instead of looping on a handle that will not change, and the sandbox slot comes back. The handle itself is
  -- untouched and still resumable - nothing is lost but this script's loop.
  --
  -- The count only moves for a wait that SPENT ITS WHOLE BUDGET and saw NO PROGRESS (18/11 round 3, item 2): a
  -- poll spends none of it, a wait cut short by a settled sibling did not use what it asked for, and any change
  -- in the op's own progress fields resets the count.
  local answers = opts.pending_answers
  if type(answers) ~= "table" then answers = {}; opts.pending_answers = answers end
  local seen = answers[id]
  if type(seen) ~= "table" then seen = { count = 0, progress = nil }; answers[id] = seen end
  local fingerprint = M.progress_fingerprint(record.progress)
  if seen.progress ~= fingerprint then
    seen.count = 0
    seen.progress = fingerprint
  elseif allowance >= M.full_wait_ms() and spent_ms + M.WHOLE_WAIT_SLACK_MS >= allowance then
    seen.count = seen.count + 1
  end
  local limit = M.pending_answer_limit()
  if seen.count >= limit then
    error(string.format("%s: op %s (%s) was waited on %d times in this script for its whole "
      .. "budget without progress: no output, no counter, no state change. The call itself is "
      .. "still running and its handle is kept. This is not a CPU stop and not a wall-clock "
      .. "limit on waiting, and a wait that saw any progress does not count: it is the bound "
      .. "on ONE op that never settles and never moves. Take the handle to a new step "
      .. "(pending() lists it, wait(op) resumes it there) or stop it with cancel(%s).",
      M.WAIT_BOUND_CODE, id, tostring(record.tool or "call"), seen.count, id), 0)
  end
  return entry, false, stuck
end

function M.wait(dispatch, opts, asked, wait_opts)
  wait_opts = type(wait_opts) == "table" and wait_opts or {}
  local single = type(asked) == "string"
  local list = single and { asked } or (type(asked) == "table" and asked or nil)
  if type(list) ~= "table" or #list == 0 then
    return { error = "wait_requires_an_op_or_a_list", effect = "none" }
  end
  if #list > M.MAX_BATCH then
    return { error = "wait_accepts_at_most_" .. M.MAX_BATCH .. "_ops", asked = #list, effect = "none" }
  end
  -- The options a wait takes, by name: an undeclared one is refused, never ignored (law 6).
  for key in pairs(wait_opts) do
    if key ~= "wait_s" and key ~= "until" and key ~= "nothrow" then
      return { error = "wait_unknown_option", option = tostring(key), accepted = { "wait_s", "until", "nothrow" }, effect = "none" }
    end
  end
  if wait_opts.wait_s ~= nil and tonumber(wait_opts.wait_s) == nil then
    return { error = "invalid_wait_s", got = tostring(wait_opts.wait_s), effect = "none" }
  end
  if wait_opts.nothrow ~= nil and type(wait_opts.nothrow) ~= "boolean" then
    return { error = "invalid_nothrow", got = tostring(wait_opts.nothrow), effect = "none" }
  end
  local until_kind = tostring(wait_opts["until"] or "all")
  if until_kind ~= "all" and until_kind ~= "any" then
    return { error = "wait_until_must_be_all_or_any", got = until_kind, effect = "none" }
  end
  local scope = opts.scope
  local index = M.open(scope)
  local answered = {}
  local started = now_seconds()
  local function used_ms() return math.floor((now_seconds() - started) * 1000) end
  if wait_opts.wait_s ~= nil then
    -- A BOUNDED LOOK. One budget for the whole batch, spent by what the batch waited: five ops in one
    -- `wait` do not buy five waits, they share the one the call asked for.
    local budget = M.effective_ms(wait_opts.wait_s, remaining_of(opts))
    local stop_waiting = false
    for _, op in ipairs(list) do
      local id = tostring(op)
      local allowance = stop_waiting and 0 or math.max(0, budget - used_ms())
      local entry, settled = wait_one(dispatch, opts, scope, index, id, allowance,
        function() return math.min(budget, used_ms()) end, true)
      if settled and until_kind == "any" and index.ops[id] ~= nil then stop_waiting = true end
      answered[#answered + 1] = entry
    end
    if single then return answered[1] end
    return answered
  end
  -- BLOCKING: passes over the ops still open until the call's condition holds (all settled, or one under
  -- until:"any"), the run is stopped, an op answers something other than "still running" (a peer that cannot
  -- be reached, an overdue supervisor - honest news, never a silent retry), or one op stays quiet past the
  -- bound. A settled op is answered once and not polled again.
  local open = {}
  for position, op in ipairs(list) do
    answered[position] = nil
    open[#open + 1] = position
  end
  local quiet = {}
  local quiet_limit = M.block_quiet_ms()
  while true do
    local still, halted, settled_any = {}, false, false
    local pass = (until_kind == "any" and #open > 1) and M.SLICE_MS or M.BLOCK_PASS_MS
    for _, position in ipairs(open) do
      local id = tostring(list[position])
      local allowance = (until_kind == "any" and settled_any) and 0 or pass
      local entry, settled, stuck = wait_one(dispatch, opts, scope, index, id, allowance, used_ms, false)
      answered[position] = entry
      if settled then
        settled_any = true
      else
        still[#still + 1] = position
        if stuck then halted = true end
        local fingerprint = M.progress_fingerprint(entry.progress)
        local seen = quiet[id]
        if type(seen) ~= "table" or seen.fingerprint ~= fingerprint then
          quiet[id] = { fingerprint = fingerprint, since = now_seconds() }
        elseif (now_seconds() - seen.since) * 1000 >= quiet_limit then
          error(string.format("%s: op %s (%s) showed no progress for %d s while wait(op) blocked on it: no "
            .. "output, no counter, no state change. The call itself is still running and its handle is kept. "
            .. "This is not a CPU stop and not a wall-clock limit on waiting - a wait that sees any progress "
            .. "never ends here: it is the bound on ONE op that never settles and never moves. Take the handle "
            .. "to a new step (pending() lists it, wait(op) resumes it there) or stop it with cancel(%s).",
            M.WAIT_BOUND_CODE, id, tostring((index.ops[id] or {}).tool or "call"),
            math.floor(quiet_limit / 1000), id), 0)
        end
      end
    end
    open = still
    if #open == 0 or (until_kind == "any" and settled_any) or halted or cancelled() then break end
  end
  if single then return answered[1] end
  return answered
end

-- ---------------------------------------------------------------------------- the failure rule of a wait
-- ONE FAILURE RULE (bash contract step 5, item 4). A command handle that settles with a non-zero exit is
-- answered through wait(op) exactly as the same command called directly in the script: it THROWS with code,
-- stdout and stderr, an expected "no" (grep, diff, test ... exiting 1) returns, and `nothrow` - given to the
-- call that started it, or to the wait - returns it. The rule itself is lua/core/bash_fails.lua's `thrown`,
-- never a copy here: this only names the command the handle ran. Answers the thrown value or nil. A list
-- wait throws for its first failed command, as Promise.all of the same direct calls rejects with its first.
local bash_fails = dofile("lua/core/bash_fails.lua")
function M.thrown(opts, value, nothrow)
  if nothrow == true or type(value) ~= "table" then return nil end
  local index = M.open(opts and opts.scope)
  local entries = value.state ~= nil and { value } or value
  for _, entry in ipairs(entries) do
    local record = type(entry) == "table" and index.ops[tostring(entry.op)] or nil
    if type(record) == "table" and record.nothrow ~= true and (entry.state == "done" or entry.state == "failed") then
      local tool = tostring(record.tool or "")
      local params = { command = record.command, capability = tool == "remote" and "bash" or nil, node = record.node }
      local thrown = bash_fails.thrown(tool, params, entry, false)
      if thrown then return thrown end
    end
  end
  return nil
end

-- ---------------------------------------------------------------------------- read(op): the stream
-- ONE HANDLE (bash contract step 5, item 2). `read(op, {offset, limit, stream})` pages a command's output from
-- a byte cursor: the page `operation read` answers, field for field (lua/core/bash_result.lua owns the
-- request and the page; this only routes it). A handle started on a peer is read ON that peer, through the
-- handle's own record - the same call, the same answer, plus the node. An id this scope never held is read
-- locally (the operation layer refuses another session's operation by name), or on `node` when the caller
-- names one: the id a peer's direct answer carries in `operation_id`.
function M.read(dispatch, opts, asked, read_opts)
  if type(asked) ~= "string" or asked == "" then
    return { error = "read_requires_an_op", effect = "none",
      note = "read(op, {offset, limit, stream}) takes one op id: the one a call answered as op or operation_id" }
  end
  local request, refused = bash_result.page_request(read_opts)
  if not request then return refused end
  local index = M.open(opts and opts.scope)
  local record = index.ops[asked]
  -- A node the CALLER names that is this node's own is not a peer: a local answer names its node too
  -- (bash_result.slim_for). A handle's own record decides by itself: its node is where the peer adopted it.
  local node = request.node
  if node ~= nil and node == bash_result.this_node() then node = nil end
  if type(record) == "table" then node = record.node end
  if type(record) == "table" then
    local executor = executor_of(record) or {}
    if executor.kind ~= "operation" and executor.kind ~= "remote" then
      return { error = "read_not_a_stream", op = asked, tool = record.tool, effect = "none",
        note = "only a command handle has a stream to read; wait(op) answers this call's result" }
    end
  end
  local args = { action = "read", id = asked, stream = request.stream, offset = request.offset, limit = request.limit }
  local page, why
  if node ~= nil then
    page, why = M.EXECUTORS["remote"].relay(dispatch, { op = asked, node = node }, args)
  else
    page, why = operation_call(dispatch, "read", args)
  end
  if not page then return { error = tostring(why), op = asked, node = node, effect = "none" } end
  return bash_result.page_answer(page, asked, node)
end

-- ---------------------------------------------------------------------------- cancel(op)
-- Stopping is the one thing a handle can do to work that is still running. Where the effect cannot be
-- stopped the answer says so by name with the reason - a sent message stays sent, a landed deploy
-- stays landed - and nothing here pretends otherwise.
function M.cancel(dispatch, opts, asked)
  local ids = type(asked) == "string" and { asked } or (type(asked) == "table" and asked or nil)
  if type(ids) ~= "table" or #ids == 0 then
    return { error = "cancel_requires_an_op_or_a_list", effect = "none" }
  end
  if #ids > M.MAX_BATCH then
    return { error = "cancel_accepts_at_most_" .. M.MAX_BATCH .. "_ops", asked = #ids, effect = "none" }
  end
  local scope = opts.scope
  local index = M.open(scope)
  local out = {}
  for _, op in ipairs(ids) do
    local id = tostring(op)
    local record = index.ops[id]
    if type(record) ~= "table" then
      out[#out + 1] = { op = id, cancelled = false, error = "unknown_op" }
    elseif (executor_of(record) or {}).cancel == false then
      -- The kind says its effect cannot be stopped once it started: the answer is the reason, in the
      -- kind's own vocabulary, never a silent success (`a sent message stays sent`).
      local executor = executor_of(record) or {}
      out[#out + 1] = { op = id, tool = record.tool, cancelled = false,
        error = "not_cancellable", why = tostring(executor.cancel_why or
          "this effect cannot be stopped once it has started") }
    elseif type((executor_of(record) or {}).cancel) == "function" then
      local ok, answer = pcall(executor_of(record).cancel, dispatch, opts, record)
      out[#out + 1] = ok and answer or { op = id, tool = record.tool, cancelled = false,
        error = "not_cancellable", why = tostring(answer) }
      if ok and type(answer) == "table" and answer.cancelled then
        record.state = "cancelled"; read_mark(record, "cancel"); record.progress = nil
        M.save(scope, index)
      end
    else
      local state = snapshot(dispatch, id)
      if type(state) == "table" and state.settled == true then
        out[#out + 1] = { op = id, tool = record.tool, cancelled = false, state = record.state,
          error = "finished",
          note = "the call had finished first; the outcome is retained and wait(op) re-reads it" }
      else
        local stopped, reason = operation_call(dispatch, "cancel", { action = "cancel", id = id })
        if not stopped then
          out[#out + 1] = { op = id, tool = record.tool, cancelled = false,
            error = "not_cancellable", why = tostring(reason) }
        else
          record.state = "cancelled"
          read_mark(record)
          record.progress = nil
          M.save(scope, index)
          out[#out + 1] = { op = id, tool = record.tool, cancelled = stopped.cancelled ~= false,
            state = "cancelled" }
        end
      end
    end
  end
  return #out == 1 and out[1] or out
end

-- ---------------------------------------------------------------------------- no orphans
-- Handles outlive the script, so something has to notice work that finished while nobody was waiting
-- on it. `begin` settles them (one poll per open handle, no waiting) and `announce` reports each one
-- exactly once, on the next script in that scope. Nothing is ever replayed.

-- ===================================================================== native calls are pending work too
-- ESC STOPS WHAT THE TURN STARTED, whatever door started it (decision (a), 27/11). Until this, the pending
-- registry was opened only by the code-mode path, so a script's `bash` had a record and the reader's own
-- `bash` - the same command, the same process group, the same stop - had none: no `stopped: <command>` line,
-- and nothing in the store to say how the group ended. The row that caught it drives the NATIVE loop, which
-- calls lua/core/tools.lua directly, so its record was `null` where a script's was complete.
--
-- Two functions are the whole seam: `native_open` puts the call in the SAME index (one owner of "what this turn
-- started"), `native_settle` closes it - with the stop facts read from the operations layer, the same answer the
-- managed executor reads, never a value invented here.

local native_dir_ready = false

function M.native_open(scope, tool, params, detached)
  -- THE DIRECTORY FIRST. M.save writes one file per scope and a write into a directory that does not exist
  -- fails silently (measured 27/11: the row's homes had no codemode-pending/ at all, so every native stop wrote
  -- nothing and the store answered `null`). The empty prefix is how lua/core/approve.lua creates its own dir -
  -- one call, no new host function.
  -- THE DIRECTORY FIRST, by this tree's own way of making one: host.write_file does NOT create parents
  -- (measured 27/11: nothing ever appeared under ~/.wasm-agent/codemode-pending/), and mission.lua,
  -- font_setup.lua and feature_canary.lua all shell out to mkdir -p for exactly this. Once per process.
  if not native_dir_ready then
    native_dir_ready = true
    if host.exec then pcall(host.exec, 'mkdir -p ' .. string.format('%q', M.dir()), '', 20) end
  end
  local index = M.open(scope)
  local n = 0
  for _ in pairs(index.ops) do n = n + 1 end
  local id = tostring(params and params.id or (tostring(tool) .. "-native-" .. tostring(now_seconds()) .. "-" .. tostring(n + 1)))
  local record = {
    op = id, kind = tool, tool = tool, state = "running", started = now_seconds(), native = true,
    detached = detached == true,
    command = params and (params.command or params.code) or nil,
    node = params and params.node or nil, scope = scope,
  }
  index.ops[id] = record
  index.count = open_count(index)
  M.save(scope, index)
  return { scope = scope, id = id, started = record.started, command = M.identity_command(record.command), detached = record.detached }
end

-- CLOSED FROM THE UNWIND, not from the tool call (measured 27/11: a stop tears the tool call down and neither the
-- return nor an error handler inside it ever runs, so every record was left state=running with no stop). The one
-- place a live interpreter still exists after a stop is lua/core/agent.lua's run_body, where `run_cancelled` is
-- caught; it calls this with the sentence it also prints. Facts are asked of the operations layer here, off the
-- tool's path, so nothing the reader waits for pays for them.
function M.close_open_native(scope, dispatch, note, tool)
  local index = M.open(scope)
  local closed = 0
  local last_note, last_tool, last_id = nil, nil, nil
  local left = nil
  for _, record in pairs(index.ops or {}) do
    -- WORK LEFT RUNNING ON PURPOSE IS ANSWERED, NOT CLOSED (28/11). A call the turn started detached is not the
    -- stop's to kill, and the sentence has to say so instead of claiming a stop: when the stop tears the script
    -- down, the pending layer's own stop_work never runs, so this is the one place that can still write it.
    -- The record keeps state=running and gains the stop's own words; nothing is signalled for it and the record
    -- says that (`detached`, no signal).
    local is_detached_left = record ~= nil and record.detached == true and record.state == "running"
      and record.native ~= true
    if is_detached_left then
      -- THE WORK IS NAMED ONCE: `still running: sleep 30 (op <id>)`, and the op id only when the record never
      -- carried a command - never `still running: op op-<id>` (measured 28/11: that is what the reader got).
      -- AND THE COMMAND FROM THE NODE WHEN THE RECORD HAS NONE (28/11): the operations layer holds the command
      -- this call actually runs, so the sentence can name the work (`still running: sleep 30 (op ...)`) even
      -- when the record was registered without one. A failed read changes nothing: the op id still names it.
      local named = nil
      if type(record.command) == "string" and record.command ~= "" then named = M.identity_command(record.command)
      elseif dispatch ~= nil and type(record.op) == "string" then
        local ok_read, observed = pcall(snapshot, dispatch, record.op)
        if ok_read and type(observed) == "table" and type(observed.command) == "string"
            and observed.command ~= "" then named = M.identity_command(observed.command) end
      end
      local name = named or tostring(record.op)
      record.stop = { command = M.identity_command(record.command), after_s = now_seconds() - (record.started or now_seconds()),
        detached = true, confirmed = nil, signal = nil, survivors = nil,
        note = "still running: " .. tostring(name) .. " (op " .. tostring(record.op)
          .. "), left alone because it was started detached" }
      left = record.stop.note
      last_tool = record.tool
      last_id = record.op
      M.save(scope, index)
    end
    if record and record.native == true and record.state == "running" and (tool == nil or record.tool == tool) then
      -- NO ASKING INSIDE THE STOP (28/11). This called the operations layer once per open record to read the
      -- signal, and that is a socket round trip in the one path the reader is waiting on - the same wait the
      -- orchestrator's decision removed from the answer. The facts have their owner: the runner writes them beside
      -- the record at the kill (spec.stop_record), and a reader merges them on demand. The stop line needs the
      -- count and the id, and nothing else here may cost the reader a millisecond.
      local signal, facts = nil, nil
      record.stop = { command = M.identity_command(record.command), after_s = now_seconds() - (record.started or now_seconds()),
        detached = record.detached == true, note = note,
        confirmed = (record.detached == true) and nil or true,
        signal = (record.detached == true) and nil or signal,
        survivors = facts and facts.survivors or nil }
      record.state = (record.detached == true) and "running" or "cancelled"
      record.closed_by = "the stop closer"
      -- EACH CALL NAMED FOR ITSELF (28/11). One shared sentence for every record closed in this pass named the
      -- wrong work twice: a settled-looking `echo warm` record carried the `sleep 30` sentence, and the count said
      -- "stopped 2" for one command. Each closed record now says its own tool and its own id.
      if record.detached == true then
        record.stop.note = 'still running: ' .. tostring(M.identity_command(record.command)) .. ' (op ' .. tostring(record.op) .. ')'
      else
        record.stop.note = 'stopped: ' .. tostring(M.identity_command(record.command))
      end
      closed = closed + 1
      last_note = record.stop.note
      last_tool = record.tool
      last_id = record.op
    end
  end
  if closed > 0 then M.save(scope, index) end
  -- THE SENTENCE GOES BACK WITH THE COUNT: the caller (the tool loop, which still holds dispatch_ctx) puts it on the
  -- run so the reader's line can say what the stop stopped. Format decided 27/11: a count and the record's id -
  -- "stopped 1: bash; record <id>" - never the facts, which are read from the record on demand.
  -- WHAT IS STILL RUNNING COMES FIRST (28/11): work the turn started detached did not go with the stop, and a
  -- reader told only "stopped 1: bash" would look for it. Both facts fit one line, the stopped count with its
  -- record id and the detached work with its op.
  local stopped_said = closed > 0
    and ('stopped ' .. tostring(closed) .. ': ' .. tostring(last_tool or 'call')
      .. '; record ' .. tostring(last_id or '?')) or nil
  if left ~= nil and stopped_said ~= nil then return closed, left .. '; ' .. stopped_said end
  if stopped_said ~= nil then return closed, stopped_said end
  if left ~= nil then return 0, left end
  return 0, nil
end

function M.native_settle(handle, dispatch, outcome)
  if type(handle) ~= "table" or handle.id == nil then return nil end
  local index = M.open(handle.scope)
  local record = index.ops[handle.id]
  if type(record) ~= "table" then return nil end
  outcome = type(outcome) == "table" and outcome or {}
  local after = tonumber(outcome.after_s) or (now_seconds() - (record.started or now_seconds()))
  local stopped = outcome.stopped == true or outcome.cancelled == true or outcome.stop ~= nil
  local id = outcome.operation_id or outcome.op or (outcome.timing and outcome.timing.operation_id) or nil
  if id ~= nil then record.op = tostring(id) end
  record.detached = outcome.detached == true or record.detached == true
  if stopped then
    -- WHAT THE NODE SAW, not what we hoped: snapshot() is the operations layer's own answer for this op.
    -- NEVER WAIT FOR FACTS INSIDE THE ANSWER (orchestrator decision, 27/11). The supervisor finishes the kill
    -- after the runner has answered, so the signal and the survivors are not knowable here without spending the
    -- reader's prompt budget: asking and waiting inside the stop made the prompt late (measured: 20/9 with the
    -- wait, against 22/7 without). The record is written at once with what IS known, and the facts are read on
    -- demand from the record - which is what `snapshot` below fills the moment the node reports them.
    local observed = (id ~= nil and dispatch ~= nil) and snapshot(dispatch, tostring(id)) or nil
    local facts = type(observed) == "table" and type(observed.stop) == "table" and observed.stop or nil
    local survivors = facts and facts.survivors or outcome.survivors
    local signal = facts and facts.signal or outcome.signal
    local grace = facts and facts.grace_ms or outcome.grace_ms
    -- THE ANSWER NAMES THE WORK AND POINTS AT THE RECORD, it does not carry the record: "stopped 1: bash;
    -- record <id>". One line that fits any budget, and the facts (signal, survivors, how long the group
    -- survived) are read from the store by whoever wants them.
    local head
    if record.detached then
      head = "still running: " .. tostring(M.identity_command(record.command)) .. " (op " .. tostring(record.op)
        .. "), left alone because it was started detached"
      signal = nil   -- nothing was signalled for it; saying otherwise is the lie the row checks for
    else
      head = "stopped 1: " .. tostring(record.tool or record.kind or "call") .. "; record " .. tostring(handle.id)
    end
    local note = head
    if not record.detached and signal == "TERM" then
      note = head .. " (nothing survived the " .. tostring(grace or M.STOP_CONFIRM_MS) .. " ms grace)"
    elseif not record.detached and signal == "KILL" then
      note = head .. " (it did not end on the stop, so its group was killed after the "
        .. tostring(grace or M.STOP_CONFIRM_MS) .. " ms grace)"
    end
    record.stop = { command = M.identity_command(record.command), after_s = after, detached = record.detached == true,
      note = note, confirmed = (record.detached and nil) or true, signal = signal, survivors = survivors }
    record.state = record.detached and "running" or "cancelled"
    M.save(handle.scope, index)
    return note
  end
  record.state = outcome.error ~= nil and "failed" or "settled"
  -- WHO WROTE THIS (28/11, one instrumented run): the record now says which path closed it, so "did the call settle
  -- itself or did the stop close it" is read off the disk instead of guessed from the source. `settled_at` is set
  -- here and nowhere else.
  record.settled_at = now_seconds()
  record.closed_by = "the call itself"
  M.save(handle.scope, index)
  return nil
end

function M.begin(dispatch, opts)
  local scope = opts.scope
  local index = M.open(scope)
  if index.count == 0 then return index end
  local changed = false
  for _, record in pairs(index.ops) do
    if open_record(record) and (record.state == "running" or record.state == "unknown") then
      local executor = executor_of(record)
      local state, reason = executor and executor_poll(executor, dispatch, opts, record, 0) or nil, nil
      if not executor then
        record.state = "unknown"
        record.error = "no_executor"
        changed = true
      elseif state and state.settled == true then
        settle(executor, dispatch, opts, scope, index, record, state)
        changed = true
      elseif state then
        record.state = "running"
        record.progress = executor_progress(executor, dispatch, opts, record, state)
        record.reason = reason
        changed = true
      end
    end
  end
  if changed then M.save(scope, index) end
  return index
end

-- THE HANDLE A SCRIPT RECEIVED, KEPT FOR THE RUN'S ANSWER (items 2+1). A call answered pending carries its op,
-- node, command, start and the ONE call that waits for the end. codemode.lua keeps this view on the call.
function M.open_view(value)
  if type(value) ~= "table" or value.state ~= "pending" or type(value.op) ~= "string" then return nil end
  return { op = value.op, tool = value.tool, node = value.node, command = value.command,
    started_at = value.started_at, waited_s = value.waited_s, next = value.next }
end

-- Is this handle still open at the end of the script? A handle the script waited to the end is answered by its
-- result, not by a pending note.
function M.still_running(scope, op)
  local index = M.open(scope)
  local record = type(index) == "table" and type(index.ops) == "table" and index.ops[op] or nil
  return type(record) == "table" and (record.state == "running" or record.state == "unknown")
end

-- The pending handles this script returned and did NOT show: nothing in its printed output or its returned value
-- names the op. The measured failure was "remote 202" beside an empty console (42 of 54 pending answers in 7 days,
-- STEP 0 of this mission). Returns nil when every open handle is already visible.
function M.open_unseen(calls, result, scope)
  if type(calls) ~= "table" then return nil end
  local okj, shown = pcall(json.encode, { items = result.items, returned = result.returned, value = result.value })
  if not okj or type(shown) ~= "string" then shown = "" end
  local out = {}
  for _, call in ipairs(calls) do
    local open = call.pending
    if type(open) == "table" and not shown:find(open.op, 1, true) and M.still_running(scope, open.op) then
      out[#out + 1] = open
    end
  end
  if #out == 0 then return nil end
  return out
end

local function carried_already(record)
  local ok, carried = pcall(function() return dofile("lua/core/session_inbox.lua").was_carried(record.op) end)
  return ok and carried == true
end

function M.announce(scope)
  local index = M.open(scope)
  if index.count == 0 then return nil end
  local out, changed = {}, false
  for _, record in pairs(index.ops) do
    if record.state ~= "running" and record.state ~= "unknown" and record.reported == false then
      -- ONE NOTICE (R1). A turn boundary that already CARRIED this result (lua/core/session_inbox.lua) was the
      -- notice: the record is marked and nothing is said twice. Otherwise this script is the notice, and the
      -- inbox item is closed here - the same read mark every reader calls - so no boundary carries it.
      if carried_already(record) then
        record.reported = true
        changed = true
      else
        -- The value, not only its hash: an announced handle is read by a model that never called wait() on
        -- it, so the row must be the answer itself (the same flat shape), with the retained hash beside it
        -- for a later results.get(). A handle whose blob cannot be read is announced by name instead of
        -- silently answering an empty object.
        local value, why = M.retained(record.op, scope)
        local entry = M.flat_entry(record.op, record.tool, record.state, script_result(record, value),
          record.state ~= "done" and record.error or nil, record.result)
        -- Items 2+3: a settled result read in a LATER script names its own command and start, and says it is an
        -- EARLIER command's result. It is never an unlabelled answer to the script that happens to run next.
        local identity = M.identity(record)
        entry.command = identity.command
        entry.started_at = identity.started_at
        entry.node = identity.node
        entry.earlier_command = true
        if value == nil and why then entry.result_error = tostring(why) end
        out[#out + 1] = entry
        read_mark(record, "announced")
        changed = true
      end
    end
  end
  if changed then M.save(scope, index) end
  if #out == 0 then return nil end
  table.sort(out, function(a, b) return tostring(a.op) < tostring(b.op) end)
  return out
end

-- ---------------------------------------------------------------------------- waking the session
-- A handle settles when its work ends, and the script that started it is usually long gone by then. Until
-- 21/11 that answer reached the model only if it happened to run another script in the same scope
-- (announce); now the node WAKES the session instead (docs/CODEMODE.md, "A settled handle wakes the
-- session"). This function is the settle half, and it is a read: poll every open handle of one scope
-- with NO wait, and hand each one that just settled to on_settled - exactly once, because the record is
-- marked the moment the wake is scheduled durably.
--
-- on_settled(record, value) returns true when the wake exists; the record is then marked woke_at AND
-- reported, so a later script's pending_settled does not say the same thing a second time. A false or a
-- raised callback leaves the record alone, and the next sweep tries again: an unscheduled wake is not a
-- lost answer, it is a retry.
-- Does a failed status say the operation's record is gone for good? The node names it operation_not_found since
-- 29/11; a node built before that answered the raw OS text, which is matched so a running node is healed too.
function M.record_gone(why)
  local text = tostring(why or "")
  return text:find("operation_not_found", 1, true) ~= nil
    or text:find("No such file or directory (os error 2)", 1, true) ~= nil
    -- a malformed id (a record keyed "op", seen on the live node) can never become a valid one
    or text == "invalid_operation_id"
end

function M.wake_settled(dispatch, opts, scope, on_settled)
  local index = M.open(scope)
  if index.count == 0 then return 0, index end
  local woken, changed = 0, false
  for _, record in pairs(index.ops) do
    if open_record(record) and record.woke_at == nil
      and (record.state == "running" or record.state == "unknown") then
      local executor = executor_of(record)
      if executor then
        local state, why = executor_poll(executor, dispatch, opts, record, 0)
        if state == nil and M.record_gone(why) then
          -- THE NODE HAS NO RECORD OF IT ANY MORE (29/11): the handle can never settle, and it was polled on every
          -- 2 s tick for days (34 such handles on the live node, the oldest eleven days). It is CLOSED as failed with
          -- the node's own reason, and left unreported, so the next script in that session is told (M.announce); no
          -- wake is scheduled - an outcome nobody can know is not worth a turn in a conversation that moved on.
          record.state = "failed"
          record.reason = "operation_record_gone: " .. tostring(why)
          record.settled_at = now_seconds()
          record.reported = false
          changed = true
        elseif type(state) == "table" and state.settled == true then
          settle(executor, dispatch, opts, scope, index, record, state)
          changed = true
          local value = record.result and select(1, M.retained(record.op, scope)) or nil
          -- The wake row is a settled answer a model reads too, so it is the same shape as wait(op)
          -- and a direct call (script_result above), never the whole operation record.
          value = script_result(record, value)
          local called, scheduled = pcall(on_settled or function() return false end, record, value)
          if called and scheduled then
            -- SCHEDULING IS NOT DELIVERY (G blocker, Fable 24/11). This used to set both `woke_at` and
            -- `reported`, and `reported` is what silences the in-turn notice (M.announce below). So a wake
            -- that was scheduled and then never delivered - measured on the live node: eight settle wakes
            -- refused `run_resource_refused ... resource_busy` because the session's own turn held the run
            -- claim - took the news away from both routes at once, and the model heard nothing unless it
            -- polled. `woke_at` alone gives exactly-once SCHEDULING (the same sweep, a restart and a second
            -- process all read it), and `reported` now flips only when a path actually reaches the model:
            -- the in-turn announce below, or the wake's own delivered turn.
            record.woke_at = now_seconds()
            woken = woken + 1
          end
        end
      end
    end
  end
  if changed or woken > 0 then M.save(scope, index) end
  return woken, index
end

-- The handles a scope still holds, oldest first, as the wake row lists them: what is still running after
-- a wake, with how long it has been running. A read.
function M.open_handles(scope, index)
  index = index or M.open(scope)
  local now, out = now_seconds(), {}
  for _, record in pairs(index.ops or {}) do
    if open_record(record) and (record.state == "running" or record.state == "unknown") then
      out[#out + 1] = { op = record.op, tool = record.tool, state = record.state,
        age_s = math.max(0, math.floor(now - (tonumber(record.started_at) or now))),
        reason = record.reason, progress = record.progress }
    end
  end
  table.sort(out, function(a, b) return tostring(a.op) < tostring(b.op) end)
  return out
end
-- in one place.
-- `searchTools("select:wait")` (and pending, cancel) answer these: the shape a script should expect,
-- in one place.
M.WAIT_HELP = {
  name = "wait",
  description = "Resume one pending call, or a batch of up to 20, that answered {state:\"pending\", op}. With no wait_s it WAITS until the call settles - one wait, one result, no poll loop - and answers one entry per op in the order asked, in the SAME shape a direct call answers: a settled op answers the call's own fields at the top level (stdout, code, ok, ...) with op, tool and state:\"done\" beside them; a failed one the same with state:\"failed\" and reason. A command that exited non-zero throws exactly as the direct call does (code, stdout, stderr; an expected no such as grep exiting 1 returns; nothrow:true on the call or the wait returns it). It answers results, not handles - there is no result key to reach through. It dispatches nothing and never re-runs an effect, so it batches with anything. wait_s:N is a bounded look instead (wait_s:0 a poll, capped at 300) and a still-running op answers {state:\"pending\", op, tool, waited_s, progress}. A blocking wait ends early only when the run is stopped, when the work cannot be asked (an unreachable peer: the entry says why and stays pending), or when the op shows NO progress for " .. tostring(math.floor(M.PENDING_ANSWER_LIMIT * M.MAX_WAIT_S / 60)) .. " minutes (codemode_wait_never_settles; the handle survives). until:\"any\" stops waiting at the first op that settled and still answers every op, finished or not, so a step can drop the finished, add new calls and wait again.",
  code = "const build = await tools.bash({command:'bash scripts/fast.sh', wait_s:0});\nconst first = await read(build.op, {offset:0});\nconst done = await wait(build.op);\nreturn {code: done.code, head: first.content.slice(0, 200)};",
}

-- `read(op, {offset, limit, stream})`: the one stream view of a handle. Described under `read_op`, the name it
-- also answers as `tools.read_op(...)`: `read` is the file tool's name in the catalogue, and a discovery entry
-- under it would answer for the wrong thing.
M.READ_HELP = {
  name = "read_op",
  description = "read(op, {offset, limit, stream}) - also tools.read_op(op, {...}) - reads one page of a command's output from a byte cursor, while it runs or after: {op, operation_id, stream, offset, next_offset, content, available_bytes, text_lossy} and content_base64 when text_lossy is true. stream is stdout (default) or stderr, offset defaults to 0, and limit (at most 24576 bytes, one page) defaults to what operation read reads. Follow next_offset to read on. A handle started on a peer is read on that peer and the page names its node. It dispatches nothing with an effect.",
  code = "const h = await tools.bash({command:'make all', wait_s:0});\nlet page = await read(h.op);\nwhile (page.next_offset < page.available_bytes) page = await read(h.op, {offset: page.next_offset});\nreturn page.content.slice(-400);",
}

M.PENDING_HELP = {
  name = "pending",
  description = "The pending calls this session still holds, oldest first: {ok, ops:[{op, tool, state, kind, age_s, progress}], count, limit, shown, truncated}. It dispatches nothing and never re-runs an effect. Use it in a later step or turn instead of remembering handles - then wait(ops) resumes them, or wait(ops, {until:\"any\"}) answers which finished while the rest stay pending.",
  code = "const open = (await pending()).ops.map(o => o.op);\nconst entries = await wait(open, {until:'any'});\nreturn {open: open.length, done: entries.filter(e => e.state !== 'pending').map(e => e.op)};",
}

M.CANCEL_HELP = {
  name = "cancel",
  description = "Stop one pending call, or up to 20, by its op handle. Answers {op, cancelled:true, state:\"cancelled\"} when the work was stopped, {op, cancelled:false, error:\"finished\"} when it had finished first, and {op, cancelled:false, error:\"not_cancellable\", why:…} when the effect cannot be stopped - a sent message stays sent, a landed deploy stays landed. A cancelled call is never re-run.",
  code = "const started = await tools.bash({command:'sleep 300', wait_s:0});\nconst stopped = await cancel(started.op);\nreturn {op: started.op, cancelled: stopped.cancelled};",
}

package.loaded['codemode_pending']=M
return M
