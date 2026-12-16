-- THE SUBAGENT CAPABILITY'S ONE ENTRY POINT (subagent redesign step 6b, GOAL "Subagent is a capability,
-- so it is ONE module").
--
-- Everything about a child - spawn(prompt, locks), collect (status/await/result/list/lookup), cancel, resume,
-- the completion event, and every read or write of the child's own session row - is reached through THIS
-- file. No other module dofiles the implementation, the row store or `host.subagent`; the gate row
-- `scripts/test-subagent-single-module.lua` fails when one does.
--
-- THE PIECES BEHIND THE DOOR (one capability, three files, one surface):
--   * `lua/core/subagents.lua`  - the policy and the verbs: profiles as saved lock presets, narrowing,
--                                 admission, control actions, the child turn's front door (`wa_subagent_run`),
--                                 the node tick. It is an implementation detail of this module.
--   * `lua/core/child_state.lua` - the child's lifecycle ON ITS SESSION ROW (phase 1): state, result, error,
--                                 lease, the one `delivered_at` compare-and-set. Also internal.
--   * `rust/wa-capabilities/src/subagents.rs` + `subagents/session_row.rs` - the runtime behind
--                                 `host.subagent`: OS threads, capacity, the cancel flag, the deadline, the
--                                 durable record. Rust owns lifetime, Lua owns policy (docs/SUBAGENTS.md).
-- This file owns the SURFACE, and the rule that there is only one.
--
-- WHAT IT DELIBERATELY DOES NOT OWN (operator guards, and none of them is a lock a session may grant):
--   * deploy, install and restart (`lua/core/deploy_pause.lua`, `lua/core/wave_deploy.lua`, the installer) -
--     a child pauses at its own boundary; it never deploys;
--   * Sentinel (`wa-sentinel`) and `/update` - refused to every session, child or not;
--   * `integrate`'s landing - the door reports `may_land` on the child's own context; whether a landing is
--     allowed is `lua/core/integrate.lua`'s answer, not this module's;
--   * the node's capacity policy (`lua/core/tool_policy.lua`) and the orchestration mode
--     (`lua/core/orchestration_mode.lua`, permission for a TOP-LEVEL session to delegate at all).
-- It also does not own the completion outbox (`lua/core/completions.lua`) or the placement queue
-- (`lua/core/orchestrator.lua`): those are their own stores today (step 8 retires the duplicates), and they
-- REACH children only through this door.
--
-- ONE COPY PER INTERPRETER. The implementation is loaded once here, not re-`dofile`d per call: a second copy
-- keeps a second set of tick/backoff state, and two answers about one run is the class of bug this
-- consolidation exists to remove (measured in step 5: the turn and the runtime disagreeing about one child's
-- settlement). The runtime calls three globals on a fresh interpreter (`wa_subagents`, `wa_subagent_run`,
-- `wa_orchestrator_tick`); loading the implementation here is what publishes them, exactly as the
-- interpreter factory used to do by path (rust/wa-host/src/main.rs now loads THIS file).
--
-- AND ONE COPY MEANS LOADED ONCE (15/12, the placement leak). `dofile` re-executes the file it is given, and
-- this file's callers keep it in a module-local (`completions.lua`, `orchestrator.lua`, `agent.lua` ...)
-- that is itself re-created whenever its own module is re-run. Measured on the live node: every 2 s placement
-- tick ran `completions.tick` -> `dofile(this file)` -> `dofile(IMPLEMENTATION)`, which re-ran
-- `completions.lua` with an empty cache and published a new `wa_orchestrator_tick` - so the next tick did it
-- again. Each tick kept one more full copy alive: +3.2 MB of live Lua heap per tick after a full collect, wa
-- serve at 4.1 GB after 16 idle minutes and OOM-killed at ~20 GB. The capability is therefore kept on the
-- interpreter itself and every later `dofile` of this file answers that same table
-- (`scripts/test-subagent-loads-once.lua`).
if type(SUBAGENT_CAPABILITY) == 'table' then return SUBAGENT_CAPABILITY end

local json = dofile('lua/vendor/json.lua')

local IMPLEMENTATION = 'lua/core/subagents.lua'
local ROWS = 'lua/core/child_state.lua'
local OUTBOX = 'lua/core/completions.lua'

-- THE PATH IS A LITERAL on purpose: scripts/gen-refusal-codes.lua computes the refusal inventory from the
-- closure of LITERAL dofile edges, and a capability it cannot follow drops every refusal code raised behind
-- it out of the map (measured on this change: 49 codes lost, and test-refusal-contract went red).
local impl = dofile('lua/core/subagents.lua')
if type(impl) ~= 'table' then error('subagent implementation did not return a module', 0) end

local row_module
local function rows()
  row_module = row_module or dofile(ROWS)
  return row_module
end
local function outbox() return dofile(OUTBOX) end

local M = {}

-- Which files are this capability. The gate row names the same list; it does not import it, because a
-- check that asks the code under test what to check is not a check.
M.FILES = { 'lua/core/subagent.lua', IMPLEMENTATION, ROWS }

--------------------------------------------------------------------------- spawn(prompt, locks)
-- The model surface (tools.lua `spawn`): one call, one policy, the start under its newer name.
function M.spawn(args, ctx)
  local request = {}
  for key, value in pairs(args or {}) do request[key] = value end
  request.action = request.action or 'spawn'
  return M.control(request, ctx)
end
-- A job delivery, a placement or a caller that already derived its own request: the same start, by the
-- verb the implementation has always answered (`M.start` derives the caller's ownership itself).
function M.start(args, ctx) return impl.start(args, ctx) end

--------------------------------------------------------------------------- the dispatcher
-- The one facade for the model tool, POST /subagents, the CLI, jobs, placement and a peer. `ctx` is built
-- by the server; no owner, depth or allowed-tool list is read from the request.
function M.control(args, ctx) return impl.control(args, ctx) end

--------------------------------------------------------------------------- collect
-- status/await/result/list/lookup, named, so a caller says what it wants instead of spelling an action
-- string: each is `control` with its action, and nothing else - the ownership check, the row merge and the
-- one delivery claim stay in the one place they already are.
local function collect(action)
  return function(args, ctx)
    local request = {}
    for key, value in pairs(args or {}) do request[key] = value end
    request.action = request.action or action
    return M.control(request, ctx)
  end
end
M.status = collect('status')
M.await = collect('await')                      -- one bounded wait; a deferred view is not a failure
M.result = collect('result')
M.list = collect('list')
M.lookup_session = collect('lookup_session')
M.events = collect('events')
M.profiles = collect('profiles')                -- the presets a caller may choose from
M.capacity = collect('capacity')

--------------------------------------------------------------------------- cancel, resume, message, steer
-- Cancelling is a REQUEST until the row settles; a child another process executes is refused by name
-- (`subagent_runs_in_another_process`), never reported cancelled. Resuming gives a paused run back to the
-- same task and session. There is no `pause` verb here on purpose: a child pauses at its own step boundary
-- when the node is about to be replaced (`lua/core/deploy_pause.lua`, `M.child_boundary`), and the node hands
-- it back; no caller may pause another session's child.
M.cancel = collect('cancel')
M.resume = collect('resume')
M.message = collect('message')
M.steer = collect('steer')
-- Another session's child becomes the caller's (session-control B): reports, completions and the subtree move.
M.adopt = collect('adopt')

-- `wa subagent adopt <id> [--reason <text>] [--session <id>] [--key <k>] [--json]`: the same `adopt`, from a shell. The
-- adopter is a SESSION - the one named, else the wa session this shell runs inside (WASM_AGENT_SESSION_ID) - because
-- a report needs a session to reach. The default key is derived from the child and the adopter, so a retried command
-- answers the first receipt instead of moving anything twice.
local CLI_USAGE = 'usage: wa subagent adopt <id> [--reason <text>] [--session <adopter>] [--key <k>] [--json]'
function M.cli(argv)
  argv = argv or {}
  local verb, id, opts, index = argv[1], nil, {}, 2
  while argv[index] do
    local word = tostring(argv[index])
    if word == '--json' then opts.json = true; index = index + 1
    elseif word == '--reason' or word == '--session' or word == '--key' then opts[word:sub(3)] = argv[index + 1]; index = index + 2
    elseif not id and word:sub(1, 2) ~= '--' then id = word; index = index + 1
    else print('subagent: unknown argument ' .. word); print(CLI_USAGE); return 2 end
  end
  if verb ~= 'adopt' or not id then print(CLI_USAGE); return 2 end
  local session = tostring(opts.session or host.getenv('WASM_AGENT_SESSION_ID') or '')
  if session == '' then
    print('subagent: adopter_session_required - name the session that adopts it (--session <id>), or run this inside a wa session')
    return 2
  end
  local answer = M.adopt({ id = id, reason = opts.reason, idempotency_key = opts.key or ('cli:' .. id .. ':' .. session) },
    { user_id = 'master', role = 'master', session_id = session })
  if opts.json then print(json.encode(answer)) return (answer.error and 1 or 0) end
  if answer.error then
    print('subagent: ' .. tostring(answer.error) .. (answer.owner and (' (owner ' .. tostring(answer.owner) .. ')') or '')
      .. (answer.note and (' - ' .. tostring(answer.note)) or ''))
    return 1
  end
  if answer.noop then print('subagent: ' .. id .. ' is already a child of ' .. session .. '; nothing changed') return 0 end
  print(string.format('adopted %s from %s; its reports now reach %s only (%d undelivered completion(s) re-pointed)%s',
    id, tostring(answer.from), session, tonumber(answer.completions_repointed) or 0,
    answer.deduplicated and ' [same key: first receipt]' or ''))
  return 0
end

--------------------------------------------------------------------------- the completion event
-- The outbox (lua/core/completions.lua) watches a child from the moment it is admitted, and a settled child
-- is announced to its parent exactly once. Both halves are the capability's: a caller that starts or
-- continues a child does not need to know the outbox exists.
function M.watch(id, ctx, occurrence)
  if id == nil or tostring(id) == '' then return nil end
  return outbox().watch(id, ctx, occurrence)
end
function M.completion(id, owner) return outbox().status(id, owner) end

--------------------------------------------------------------------------- the runtime's own verb
-- `host.subagent(action, args)` as it stands - NO row merge and NO delivery claim. For a caller that needs
-- the runtime's record itself: the wave's bulk owner-scoped snapshot (`list`), a receipt read that must not
-- consume the delivery notice (`result`), the child's own `self` view. Every one of them is owner-scoped by
-- the runtime; this is the only route to it outside the module. Answers nil when the answer is not JSON.
function M.runtime(action, args)
  local ok, raw = pcall(host.subagent, action, json.encode(args or {}))
  if not ok or type(raw) ~= 'string' then return nil end
  local decoded, value = pcall(json.decode, raw)
  if not decoded or type(value) ~= 'table' then return nil end
  return value
end
-- The child's own thread: {cancelled, cancel_requested, deadline_exceeded}. Read at each step boundary by
-- `lua/core/agent.lua`; an interpreter that is not a child gets an empty answer, never a refusal.
function M.self_state()
  local view = M.runtime('self', {})
  return view or {}
end

--------------------------------------------------------------------------- the row: reads
-- The child's lifecycle lives on its session row (lua/core/child_state.lua). These are the reads and the
-- one delivery compare-and-set; a caller that used to `dofile` the row store asks here instead.
function M.row(id) return rows().row(id) end
function M.row_by_session(session_id) return rows().row_by_session(session_id) end
function M.view(row, with_result) return rows().view(row, with_result) end
function M.reap(row) return rows().reap(row) end
function M.reap_expired() return rows().reap_expired() end
function M.live_children(session_id) return rows().live_children(session_id) end
function M.in_tree(row, user_id, session_id) return rows().in_tree(row, user_id, session_id) end
function M.result_of(id) return rows().result_of(id) end

-- The one compare-and-set on `delivered_at`: await, result and the completion notice all go through it, so
-- a settlement reaches its parent once.
function M.claim_delivery(id, via) return rows().claim_delivery(id, via) end

--------------------------------------------------------------------------- the row: the child's own writes
-- The turn claims its row, renews its lease at each step boundary and settles itself; whoever writes first
-- wins, so the turn and the runtime cannot disagree about one run (step 5).
function M.claim(id) return rows().claim(id) end
function M.renew_lease(session_id) return rows().renew(session_id) end
function M.settle(id, state, result, error) return rows().settle(id, state, result, error) end
function M.set_spec(id, spec) return rows().set_spec(id, spec) end
function M.spec(row) return rows().spec(row) end
function M.backfill(memory) return rows().backfill(memory) end

--------------------------------------------------------------------------- policy: profiles as saved lock presets
function M.narrow(request, ctx, preset) return impl.narrow(request, ctx, preset) end
function M.preset(profile, held) return impl.preset(profile, held) end
function M.holds(ctx) return impl.holds(ctx) end
function M.locked(locks, preset, kind) return impl.locked(locks, preset, kind) end
function M.resolve_profile(id, ctx) return impl.resolve(id, ctx) end
function M.selection(args, ctx, profile) return impl.selection(args, ctx, profile) end
function M.settlement(profile_id) return impl.settlement(profile_id) end
M.RETRYABLE_ADMISSION = impl.RETRYABLE_ADMISSION
M.LOCK_KINDS = impl.LOCK_KINDS
M.LOCK_ORDER = impl.LOCK_ORDER

--------------------------------------------------------------------------- the session's slots and the node tick
-- A session's concurrent children are one count, held from the guard to the admission (`M.slot_guard`
-- reserves, `M.slot_release` frees) - the same count for a script's start and a direct one.
function M.slot_guard(ctx, reserve) return impl.slot_guard(ctx, reserve) end
function M.slot_release(ctx, id) return impl.slot_release(ctx, id) end
-- The node's placement tick and the tick state /health publishes. `M.orchestrator_tick` is the same
-- function object the runtime calls as the global `wa_orchestrator_tick`.
M.record_tick = impl.record_tick
M.selfloop_tick_state = impl.selfloop_tick_state
M.orchestrator_tick = impl.orchestrator_tick

SUBAGENT_CAPABILITY = M
return M
