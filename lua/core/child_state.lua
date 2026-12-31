-- A SUBAGENT IS A SESSION (subagent redesign, phase 1): its lifecycle state lives on its session row.
--
-- WHY (measured): a child's state lived only in the in-memory task table of the process that started it.
-- A child the CLI (`wa`) started was `unknown_subagent` to `wa serve` - status, list and lookup were empty
-- although its record.json sat on disk - so the completion outbox in serve could not settle it, the row stayed
-- `watching` and the parent was woken hours late or never; a runtime that had recovered the record answered
-- `unknown` and kept the parent's slot for ever; and an await followed by the outbox's own tick told the parent
-- twice.
--
-- NOW: the runtime writes every transition onto the child's session row (rust/wa-capabilities/src/subagents/
-- session_row.rs), and this module READS it, so any process sees any child:
--   * `view`/`list`/`lookup` answer from the row when the runtime of THIS process does not hold the task;
--   * `reap` settles `lost` a queued/running row whose lease expired while its host process is gone - with the
--     reason, freeing the slot, owed one delivery like any settlement; `unknown` is never a model-facing state;
--   * `claim_delivery` is the ONE compare-and-set on `delivered_at`: await, result and the completion notice all
--     go through it, so a settlement reaches its parent once;
--   * `renew` is called by the child at each step boundary (lua/core/agent.lua), not on every tool call;
--   * `backfill` fills the rows of children that existed before this, once, from their record.json.
local json = dofile('lua/vendor/json.lua')
local sql_answer = dofile('lua/core/sql_answer.lua')
local sqlite_busy = dofile('lua/core/sqlite_busy.lua')

local M = {}
-- A SQL NULL parameter: the vendor encoder writes this typed empty table as `null` (a Lua nil would end the array).
local NULL = setmetatable({}, { __json_empty = 'null' })
M.NULL = NULL
M.SETTLED = { completed = true, failed = true, cancelled = true, lost = true }
M.LIVE = { queued = true, running = true }
-- How long past its own timeout a run may take to write its settlement before its row is declared lost.
M.GRACE_S = 300
M.BACKFILL_KEY = 'child_state_backfill:v1'

local function sql(method, statement, params)
  return sqlite_busy.retry(method == 'sql_exec' and 'child state write' or 'child state read', function()
    local value, why = sql_answer.run(method, statement, params)
    if not value then error(tostring(why), 0) end
    return value
  end)
end
local function query(s, p) return sql('sql_query', s, p) end
local function exec(s, p) return sql('sql_exec', s, p) end
local function now() return tonumber(host.now()) or os.time() end

-- Who this process's runtime is (pid, boot, record root), asked once per interpreter.
local identity
function M.runtime()
  if identity then return identity end
  local ok, raw = pcall(host.subagent, 'capacity', '{}')
  local value = ok and json.decode(raw) or {}
  identity = { pid = tonumber(value.pid) or 0, boot = tostring(value.boot or ''), root = tostring(value.root or '') }
  -- THIS PROCESS IMAGE IS THE NEWEST ONE FOR ITS PID. A CLI that re-executes itself keeps its pid and starts a new
  -- runtime boot; a reader cannot tell that from the operating system, so the runtime says so here, once per
  -- interpreter that asks, and `reap` treats an older boot of a live pid as gone.
  if identity.pid > 0 and identity.boot ~= '' then
    pcall(exec, "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value "
      .. "WHERE excluded.value>meta.value", { 'child_host:' .. identity.pid, identity.boot })
  end
  return identity
end

-- The newest runtime boot known for a pid: the boots its rows were written under and the one it registered.
-- A boot is "<pid>-<ms>", so for one pid the later boot is the larger string of equal length; compared by its ms.
local function boot_ms(boot) return tonumber(tostring(boot or ''):match('^%d+%-(%d+)$')) end
function M.newest_boot(pid)
  local best, best_ms = nil, -1
  local function consider(boot)
    local ms = boot_ms(boot)
    if ms and ms > best_ms then best, best_ms = boot, ms end
  end
  for _, r in ipairs(query("SELECT DISTINCT host_boot FROM sessions WHERE kind='child' AND host_pid=?", { pid })) do consider(r.host_boot) end
  local registered = query('SELECT value FROM meta WHERE key=?', { 'child_host:' .. tostring(pid) })[1]
  if registered then consider(registered.value) end
  return best
end
-- Tests inject a runtime identity (and drop it) without a native capacity call.
function M.set_runtime(value) identity = value end

-- The operating system's own answer to the question below, for a runtime that does not implement it. `kill -0`
-- reads a process without signalling it, and host.exec answers a JSON string whose `code` is 0 only when the
-- process is there - the same fact session_row.rs reads from /proc. nil when the command cannot be run at all.
local function os_alive(pid)
  local ok, raw = pcall(host.exec, 'kill -0 ' .. tostring(pid) .. ' 2>/dev/null', '', 20)
  if not ok then return nil end
  if type(raw) == 'string' then
    local decoded_ok, decoded = pcall(json.decode, raw)
    raw = decoded_ok and decoded or nil
  end
  local code = type(raw) == 'table' and tonumber(raw.code) or nil
  if code == nil then return nil end
  return code == 0
end

-- The process that leased a row: alive (true), gone (false) or "cannot tell" (nil, read as alive).
--
-- MEASURED (step 3, on this branch rebased onto main's P6): run under an installed `wa` older than this checkout's
-- rust, `subagents control "alive"` answered `unknown_subagent_action` for EVERY pid, so the reading process could
-- not ask the question at all - and `l-1`, whose host was gone, was counted live and held its parent's slot for
-- ever. That is defect F again, not by the judging rule (that pid was its own, reaped and not reused: `ps -p` had
-- nothing) but by a runtime that does not KNOW the question being read as one that cannot ANSWER it. A runtime
-- that never implemented `alive` is answered by the operating system instead, so an unknown never keeps a slot.
function M.host_alive(pid)
  pid = tonumber(pid) or 0
  if pid <= 0 then return false end
  local ok, raw = pcall(host.subagent, 'alive', json.encode({ pid = pid }))
  if ok and type(raw) == 'string' then
    local decoded_ok, decoded = pcall(json.decode, raw)
    local value = decoded_ok and type(decoded) == 'table' and decoded or nil
    if value then
      if value.alive == true then return true end
      if value.alive == false then return false end
      if value.error == nil then return nil end -- asked, and this platform has no answer: read as alive
    end
  end
  return os_alive(pid)
end

function M.row(child_id)
  if type(child_id) ~= 'string' or child_id == '' then return nil end
  return query("SELECT * FROM sessions WHERE kind='child' AND child_id=? LIMIT 1", { child_id })[1]
end
function M.row_by_session(session_id)
  if type(session_id) ~= 'string' or session_id == '' then return nil end
  return query("SELECT * FROM sessions WHERE id=? AND kind='child'", { session_id })[1]
end

-- A DIRECT child of `parent` named by its child id or session id, or by the worktree it was bound to (the newest one
-- when several were): how a replacement child finds the predecessor it continues (subagents.lua, predecessor_of).
function M.own_child(parent, owner, name, tree)
  name, tree = tostring(name or ''), tostring(tree or '')
  if name == '' and tree == '' then return nil end
  return query("SELECT * FROM sessions WHERE kind='child' AND parent_session_id=? AND user_id=? AND "
    .. "((?<>'' AND (child_id=? OR id=?)) OR (?<>'' AND worktree=?)) ORDER BY started_at DESC LIMIT 1",
    { tostring(parent or ''), tostring(owner or ''), name, name, name, tree, tree })[1]
end

-- Every session of `owner` bound to `tree` (any kind: a child, an operator session), newest first - who would share
-- the checkout with a child started on it (subagents.lua, adoptable_tree). A trailing separator names the same tree.
function M.tree_sessions(owner, tree)
  tree = tostring(tree or ''):gsub('[/\\]+$', '')
  if tree == '' then return {} end
  return query("SELECT * FROM sessions WHERE user_id=? AND (worktree=? OR worktree=?) ORDER BY started_at DESC",
    { tostring(owner or ''), tree, tree .. '/' })
end

-- The same rule the runtime applies (`in_session_tree`): the owner, then the parent chain up to the caller. A
-- caller that names no session keeps the user scope.
function M.in_tree(row, owner, caller)
  if not row or tostring(row.user_id or '') ~= tostring(owner or '') then return false end
  caller = tostring(caller or '')
  if caller == '' then return true end
  local cursor = tostring(row.parent_session_id or '')
  for _ = 1, 64 do
    if cursor == '' then return false end
    if cursor == caller then return true end
    local parent = query('SELECT parent_session_id,user_id FROM sessions WHERE id=?', { cursor })[1]
    if not parent or tostring(parent.user_id or '') ~= tostring(owner) then return false end
    cursor = tostring(parent.parent_session_id or '')
  end
  return false
end

local function decode(text)
  if text == nil or text == '' then return nil end
  local ok, value = pcall(json.decode, text)
  if ok then return value end
  return nil
end

-- The durable record the runtime wrote, for the fields the row does not carry (accounting, model, prompt).
function M.record(child_id)
  local root = M.runtime().root
  if root == '' or type(child_id) ~= 'string' or child_id == '' or child_id:find('[/\\]') or child_id:find('%.%.') then return nil end
  local text = host.read_file(root .. '/' .. child_id .. '/record.json')
  return decode(text)
end

-- A queued/running row whose lease expired while its host process is gone settles `lost`, by name. A row this
-- process's runtime executes is never reaped here (its runtime writes its settlement); a host that cannot be
-- probed counts as alive. The update is a compare-and-set on the state and the lease, so two readers reaping the
-- same row write it once. Answers the row as it now stands.
function M.reap(row, at)
  if not row or not M.LIVE[tostring(row.state or '')] then return row end
  at = at or now()
  local lease = tonumber(row.lease_until)
  local mine = M.runtime()
  local boot = tostring(row.host_boot or '')
  if boot ~= '' and boot == mine.boot then return row end
  local pid = tonumber(row.host_pid) or 0
  local why
  if pid > 0 and pid == mine.pid and boot ~= '' then
    -- The same pid under another boot: this process re-executed itself (a CLI restart keeps its pid), so the image
    -- that executed the child is gone whatever the lease says.
    why = string.format('its host process pid %d restarted (boot %s is not this boot %s)', pid, boot, mine.boot)
  elseif lease and lease >= at then
    return row
  else
    -- A run cannot outlive its own timeout: past it (and a grace for the settlement write) the row is lost even if
    -- a process with that pid is alive - a re-executed process keeps its pid and is not the run.
    local timeout = tonumber(row.timeout_s) or 0
    local began = tonumber(row.run_started_at) or tonumber(row.started_at)
    if timeout > 0 and began and at > began + timeout + M.GRACE_S then
      why = string.format('its run passed its %ds timeout by %.0fs without a settlement (host pid %d)', timeout,
        at - began - timeout, pid)
    elseif pid <= 0 or M.host_alive(pid) == false then
      why = string.format('its host process %s%s is gone', pid > 0 and ('pid ' .. pid) or '(none recorded)',
        boot ~= '' and (' (boot ' .. boot .. ')') or '')
    else
      -- The pid is alive; is it still the image that ran this child? A newer boot for the same pid means the
      -- process re-executed itself (measured: worker 63abd1f2, pid alive, record `accepted` under an older boot).
      local newest = boot ~= '' and boot_ms(boot) and M.newest_boot(pid) or nil
      if newest and newest ~= boot and boot_ms(newest) > boot_ms(boot) then
        why = string.format('its host process pid %d re-executed itself (boot %s was superseded by %s)', pid, boot, newest)
      else
        return row
      end
    end
  end
  local reason = 'lost: ' .. why .. '; its lease ' .. (lease and string.format('ran to %.0f', lease) or 'was never written')
    .. ' and the run reported no result - it may have stopped mid-step'
  -- Compare-and-set on the state: two readers reaping one row write it once, and a settled row is never touched.
  local changed = exec("UPDATE sessions SET state='lost', error=?, settled_at=?, lease_until=NULL, last_progress_at=? "
    .. "WHERE id=? AND child_id=? AND state IN ('queued','running')",
    { reason, at, at, row.id, row.child_id })
  return query('SELECT * FROM sessions WHERE id=?', { row.id })[1] or row, changed.changes == 1
end

-- Every expired lease in the ledger, reaped (the completion tick and the slot guard call this).
function M.reap_expired(at)
  at = at or now()
  local reaped = {}
  for _, row in ipairs(query("SELECT * FROM sessions WHERE kind='child' AND state IN ('queued','running') "
      .. "AND COALESCE(lease_until,0)<? LIMIT 64", { at })) do
    local _, changed = M.reap(row, at)
    if changed then reaped[#reaped + 1] = row.child_id end
  end
  return reaped
end

-- The terminal states, as one SQL list, so the turn's own writes carry the SAME guard the runtime's do
-- (rust/wa-capabilities/src/subagents/session_row.rs, SETTLED_SQL): a settled row is final.
local SETTLED_SQL = "('completed','failed','cancelled','lost')"

-- How long a written lease holds. One reading of the variable for the runtime's writes, the turn's claim and
-- the step-boundary renewal, so the three cannot disagree about how long a lease is.
function M.lease_seconds()
  local lease = tonumber(host.getenv('WASM_AGENT_CHILD_LEASE_S')) or 120
  if lease <= 0 then lease = 120 end
  return lease
end

-- The step-boundary heartbeat of a running child.
function M.renew(session_id, at)
  if type(session_id) ~= 'string' or session_id == '' then return false end
  at = at or now()
  local changed = exec("UPDATE sessions SET lease_until=?, last_progress_at=? WHERE id=? AND kind='child' AND state='running'",
    { at + M.lease_seconds(), at, session_id })
  return changed.changes == 1
end

-- THE TURN IS THE ROW'S (subagent redesign step 5). Until this, the input of a child's turn and its settlement
-- were the runtime's alone: the input was the receipt it wrote from its own record.json, and the settlement was
-- a write it made after its runner returned - so a dispatcher that was not that runtime could run neither, and
-- nothing a second process could read said what the child had been asked to do. The four below put both on the
-- session row, which is the one copy every process reads:
--   * set_spec/spec: what the child was asked to do and what it may do (prompt, context, profile, tool set,
--     limits, model, locks), written by the spawner before the runtime is asked to admit the child;
--   * claim: the turn's own claim on a live row - running, leased by THIS process image. Idempotent, because
--     the runtime leases the row too; what it adds is that a row says who is running it even when the runtime
--     that admitted the child is not the thing that runs the turn;
--   * settle: the terminal write, with the same compare-and-set the runtime uses, so whichever of the turn and
--     the runtime writes first wins and the two can never disagree about how a child ended.

-- The turn's durable input, as JSON text on the child's row. Answers true when the row was written.
function M.set_spec(session_id, spec)
  if type(session_id) ~= 'string' or session_id == '' or type(spec) ~= 'table' then return false end
  local changed = exec('UPDATE sessions SET child_spec=? WHERE id=?', { json.encode(spec), session_id })
  return changed.changes == 1
end

-- The turn's durable input, decoded. nil for a row that carries none (a child admitted before the column
-- existed, or by a process whose Lua predates it): the caller then falls back to the runtime's receipt.
function M.spec(row)
  if type(row) ~= 'table' then return nil end
  local value = decode(row.child_spec)
  return type(value) == 'table' and value or nil
end

-- Layer is the original admission depth, not the length of a mutable supervision chain.
function M.visible(row, ctx)
  if ctx.layer == nil then return M.in_tree(row, ctx.user_id, ctx.session_id) end
  if not row or row.user_id ~= ctx.user_id then return false end
  if ctx.layer == 0 then return true end
  local spec = M.spec(row)
  return spec and type(spec.depth)=='number' and spec.depth >= ctx.layer and not spec.remote
end

-- Only the routing edge moves. The original spec, locks, layer, lease, attempt and delivery
-- claim remain untouched. The caller holds the ledger transaction across validation and CAS.
function M.transfer(row, destination)
  local old = tostring(row.parent_session_id or '')
  if old == destination then return {ok=true, unchanged=true, parent_session_id=destination} end
  local changed = exec([[UPDATE sessions SET parent_session_id=? WHERE id=? AND child_id=? AND user_id=?
    AND coalesce(parent_session_id,'')=?]], {destination,row.id,row.child_id,row.user_id,old})
  if changed.changes ~= 1 then return {error='session_tail_changed',effect='none'} end
  exec([[UPDATE child_completions SET parent_session=? WHERE owner=? AND target_id=?
    AND parent_session=? AND state='watching']], {destination,row.user_id,row.child_id,old})
  return {ok=true, subagent_id=row.child_id, session_id=row.id, previous_parent_session_id=old,
    parent_session_id=destination, state=row.state}
end

-- The turn's claim: this process image runs this row now, and the row says so. Answers (row, claimed): a row
-- that is already settled is NOT claimed (`claimed` false, `why` says 'settled'), and its caller must not run
-- the turn - a settled row is final.
function M.claim(session_id, at, turn_id)
  if type(session_id) ~= 'string' or session_id == '' then return nil, false, 'no_session' end
  local row = M.row_by_session(session_id)
  if not row then return nil, false, 'no_child_row' end
  if M.SETTLED[tostring(row.state or '')] then return row, false, 'settled' end
  at = at or now()
  local me = M.runtime()
  local changed = exec("UPDATE sessions SET state='running', run_started_at=COALESCE(run_started_at,?), lease_until=?, "
    .. "last_progress_at=?, host_pid=?, host_boot=? WHERE id=? AND child_id=? AND kind='child' AND state NOT IN " .. SETTLED_SQL,
    { at, at + M.lease_seconds(), at, me.pid, me.boot, session_id, turn_id or row.child_id })
  local current = M.row_by_session(session_id) or row
  if changed.changes ~= 1 then
    return current, false, current.child_id ~= (turn_id or row.child_id) and 'superseded' or 'settled'
  end
  return current, true
end

-- The terminal write of the turn itself. `state` is the label the turn reported; the internal `unknown` a
-- runtime may hold is never a row state, so anything that is not terminal lands as 'failed' with its error,
-- exactly as session_row.rs decides it. Answers true when this write is the one that settled the row.
function M.settle(session_id, state, result, error, at, turn_id)
  if type(session_id) ~= 'string' or session_id == '' then return false end
  state = tostring(state or '')
  local label = M.SETTLED[state] and state or 'failed'
  at = at or now()
  local changed = exec("UPDATE sessions SET state=?, result=?, error=?, settled_at=?, lease_until=NULL, "
    .. "last_progress_at=? WHERE id=? AND kind='child' AND state NOT IN " .. SETTLED_SQL
    .. (turn_id and ' AND child_id=?' or ''),
    { label, result ~= nil and json.encode(result) or NULL, tostring(error or ''), at, at, session_id, turn_id })
  return changed.changes == 1
end

-- THE ONE DELIVERY. `via` is 'await', 'result' or 'notice'. Answers (claimed, row): claimed is true only for the
-- caller whose compare-and-set moved `delivered_at` from NULL; a settled row only.
function M.claim_delivery(child_id, via, at, parent)
  local changed = exec("UPDATE sessions SET delivered_at=?, delivered_via=? WHERE kind='child' AND child_id=? "
    .. "AND delivered_at IS NULL AND state IN ('completed','failed','cancelled','lost') "
    .. "AND (?='' OR parent_session_id=?)", { at or now(), via, child_id, parent or '', parent or '' })
  return changed.changes == 1, M.row(child_id)
end

-- The task view a caller already reads from the runtime, built from the row (and the record for what the row does
-- not carry). `source` says where it came from.
function M.view(row, include_result)
  local record = M.record(row.child_id) or {}
  local spec = type(record.spec) == 'table' and record.spec or {}
  local state = tostring(row.state or '')
  if state == '' then state = 'queued' end
  local settled = M.SETTLED[state] == true
  local view = {
    subagent_id = row.child_id, task_id = row.child_id, attempt_id = row.child_id, transport = 'native',
    state = state, settled = settled, session_id = row.id, profile = row.profile, depth = spec.depth or (M.spec(row) or {}).depth,
    owner_user = row.user_id, parent_session_id = row.parent_session_id,
    title = spec.title or row.title, model = spec.model, reasoning = spec.reasoning, run_origin = spec.run_origin,
    prompt = spec.prompt, after_id = spec.after_id, node_id = record.node_id or row.node_id,
    created_at = tonumber(row.started_at), started_at = tonumber(row.run_started_at),
    settled_at = tonumber(row.settled_at), timeout_seconds = tonumber(row.timeout_s) or 0,
    lease_until = tonumber(row.lease_until), last_progress_at = tonumber(row.last_progress_at),
    host_pid = tonumber(row.host_pid), delivered_at = tonumber(row.delivered_at),
    delivered_via = (row.delivered_via ~= '' and row.delivered_via) or nil,
    paused = state == 'paused', source = 'session_row',
  }
  if tostring(row.error or '') ~= '' then view.error = row.error end
  if type(record.accounting) == 'table' and type(record.accounting.usage) == 'table' then
    view.accounting = record.accounting
  else
    view.accounting = { usage = { available = false, reason = settled and 'no_child_report' or 'child_not_settled' } }
  end
  if include_result then view.result = M.result_of(row) end
  return view
end

-- The settled result: the row first, then the record the runtime wrote.
function M.result_of(row_or_id)
  local row = type(row_or_id) == 'table' and row_or_id or M.row(row_or_id)
  if row then
    local value = decode(row.result)
    if value ~= nil then return value end
  end
  local id = type(row_or_id) == 'table' and row_or_id.child_id or row_or_id
  local record = M.record(id)
  if record and record.result ~= nil then return record.result end
  return nil
end

-- Children of this caller from the row, reaped, as discovery views.
function M.list(owner, caller, layer)
  local rows = query("SELECT * FROM sessions WHERE kind='child' AND user_id=? AND child_id<>'' ORDER BY started_at DESC LIMIT 256",
    { tostring(owner or '') })
  local out = {}
  for _, row in ipairs(rows) do
    if M.visible(row, {user_id=owner, session_id=caller, layer=layer}) then out[#out + 1] = M.view((M.reap(row)), false) end
  end
  return out
end

-- Unsettled children of one parent session (the slot guard's count): reaped first, so a dead host frees its slot.
function M.live_children(parent_session)
  local ids = {}
  for _, row in ipairs(query("SELECT * FROM sessions WHERE kind='child' AND parent_session_id=? "
      .. "AND state IN ('queued','running','paused')", { tostring(parent_session or '') })) do
    local current = M.reap(row)
    if current and not M.SETTLED[tostring(current.state or '')] then ids[#ids + 1] = tostring(row.child_id) end
  end
  return ids
end

-- ONE-TIME BACKFILL from the runtime's records (children admitted before their rows carried state). For each child
-- session, its newest record decides: a settled record keeps its state (`unknown` becomes `lost`, with the reason),
-- a pause stays a pause, anything else becomes `running` with an expired lease and the record's pid, so the next reap
-- decides by whether that process is alive. A settlement whose completion row is not still waiting is marked
-- delivered ('backfill'), so the migration never floods a parent with old notices. Idempotent: a row already
-- written by the runtime (kind='child' with a child_id) is left alone.
function M.backfill(memory, opts)
  opts = opts or {}
  if not opts.force and memory.meta_get(M.BACKFILL_KEY) then return { skipped = 'done' } end
  local root = opts.root or M.runtime().root
  local listing = root ~= '' and json.decode(host.list_dir(root) or '{}') or {}
  local newest = {}
  for _, entry in ipairs(type(listing.entries) == 'table' and listing.entries or {}) do
    if entry.kind == 'dir' then
      local record = decode(host.read_file(root .. '/' .. entry.name .. '/record.json'))
      if type(record) == 'table' and record.id == entry.name and type(record.session_id) == 'string' and record.session_id ~= '' then
        local held = newest[record.session_id]
        if not held or (tonumber(record.created_at) or 0) > (tonumber(held.created_at) or 0) then newest[record.session_id] = record end
      end
    end
  end
  local filled, at = 0, now()
  for session_id, record in pairs(newest) do
    local row = query('SELECT id,kind,child_id FROM sessions WHERE id=?', { session_id })[1]
    if row and not (row.kind == 'child' and tostring(row.child_id or '') ~= '') then
      local state, err = tostring(record.state or ''), record.error
      local settled = record.settled == true
      local lease, pid = nil, tonumber(record.pid) or 0
      if settled then
        if not M.SETTLED[state] then
          err = 'lost: the runtime recorded this child as "' .. state .. '"' .. (err and (' (' .. tostring(err) .. ')') or '')
            .. ' and never a result (backfill)'
          state = 'lost'
        end
      elseif state == 'paused' then
        lease = nil
      else
        state, lease = 'running', 0
      end
      local waiting = query("SELECT 1 FROM child_completions WHERE target_id=? AND state IN ('watching','ready','dispatching') LIMIT 1",
        { record.id })[1]
      local delivered = (M.SETTLED[state] and not waiting) and (tonumber(record.settled_at) or at) or nil
      local result = record.result
      exec("UPDATE sessions SET kind='child', child_id=?, profile=?, state=?, result=?, error=?, run_started_at=?, "
        .. "settled_at=?, lease_until=?, timeout_s=?, host_pid=?, host_boot=?, delivered_at=?, delivered_via=?, "
        .. "parent_session_id=COALESCE(NULLIF(parent_session_id,''),NULLIF(?,'')) WHERE id=?",
        { record.id, tostring(record.profile or ''), state,
          result ~= nil and json.encode(result) or NULL,
          err and tostring(err) or '', tonumber(record.started_at) or NULL,
          settled and (tonumber(record.settled_at) or at) or NULL, lease or NULL,
          tonumber(record.timeout_seconds) or 0, pid, tostring(record.boot or ''),
          delivered or NULL, delivered and 'backfill' or '',
          tostring(record.parent_session_id or ''), session_id })
      filled = filled + 1
    end
  end
  if not opts.force then memory.meta_set(M.BACKFILL_KEY, json.encode({ at = at, filled = filled })) end
  return { filled = filled, sessions = (function() local n = 0 for _ in pairs(newest) do n = n + 1 end return n end)() }
end

return M
