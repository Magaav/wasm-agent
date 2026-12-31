-- One fact per tool, per role: may this tool run inside a code-mode script, and on what terms
-- (mission harness-tool-policy, phase 4: `subagent` first). The fence (lua/core/codemode.lua), the
-- envelope (lua/core/envelope.lua), the dispatcher (lua/core/tools.lua) and the spawn
-- (lua/core/subagents.lua) all read THIS table; none keeps a list of its own for a tool named here.
--
-- Why a module and not a table inside tools.lua: `dofile` re-runs a chunk, so a table tools.lua set at
-- runtime would be invisible to the envelope and prompt_cache copies that load on their own. A data
-- module every reader loads is the one owner (laws 17-19); its rows are the shape a plugin manifest
-- carries, so they move unchanged when the tool becomes a plugin (law 10).
--
-- `script`: 'yes' | 'last' | 'no'.
--   'last' - callable inside a script; once it has made its effect, the PARENT's own effects later in
--            the same script are refused by name with effect:none. Reads still run.
--   'no'   - refused inside a script, by name, with `why`.
-- A tool with no row keeps the `DIRECT_ONLY` rule in lua/core/codemode.lua until phase 6 retires it.
local M = {}

M.FACTS = {
  subagent = {
    -- A top-level session (not a child, not a peer).
    top = {
      script = 'last',
      -- Children RUNNING at once for one session. A start from a script and a direct start draw on the
      -- same slots; a child in state `unknown` keeps its slot until `reconcile` settles it. Landing 3
      -- moves the number to the node's own setting (the /orchestration screen); until then it is here.
      limit = 1,
      serialized = true,
      why = 'one delegation decision per script: after a start the child owns the work, so this script makes no further effect of its own',
    },
    worker = {
      script = 'no',
      why = 'one delegation decision belongs to the coordinator',
    },
    -- Actions that only read a child that already exists: never limited, never "last".
    reads = { status = true, list = true, lookup_session = true, result = true, await = true,
      profiles = true, steering_status = true, session = true, events = true },
    -- The actions that make a delegation decision: they take a slot and end the script's own effects.
    spawns = { start = true },
  },
}

-- spawn(prompt, locks) is the model surface of the SAME capability (subagent redesign step 4): one start,
-- one slot, one "last effect in a script" rule, so the two names cannot drift into two policies. The one
-- difference is the worker row: a child's native surface is `run` alone, so a child whose locks hold
-- may_spawn must be able to spawn FROM a script - and only from one, once, as its last effect. A child
-- without may_spawn never reaches here: the dispatch fence answers `may_spawn_not_held` first.
M.FACTS.spawn = {
  top = M.FACTS.subagent.top,
  worker = {
    script = 'last',
    serialized = true,
    why = 'a child that holds may_spawn makes one delegation decision per script, and the spawn ends that script effects',
  },
  reads = M.FACTS.subagent.reads,
  spawns = M.FACTS.subagent.spawns,
}

local function role_of(ctx)
  if type(ctx) == 'table' and ctx.subagent then return 'worker' end
  return 'top'
end

-- The row that applies to this caller, or nil for a tool this table does not govern.
-- A local child can report up and inspect its own or a deeper layer. The
-- control facade checks the durable owner, target and action independently.
function M.supervision(ctx)
  local child=ctx and ctx.subagent
  local depth=child and tonumber(child.depth)
  return depth and depth>=1 and depth%1==0 and ctx.role=='master' and not child.remote
    and not ctx.remote and not ctx.peer_call and not ctx.peer and child.id=='orchestration-worker'
end

function M.row(name, ctx)
  local fact = M.FACTS[name]
  if not fact then return nil end
  if name=='subagent' and M.supervision(ctx) then return M.FACTS.spawn.worker end
  return fact[role_of(ctx)]
end

-- The top-level `script` value, or nil (used where there is no caller yet: the envelope's lists).
function M.top_script(name)
  local fact = M.FACTS[name]
  return fact and fact.top and fact.top.script or nil
end

-- Why this caller may not run `name` inside a script, or nil when it may.
function M.fence(name, ctx)
  local row = M.row(name, ctx)
  if not row or row.script ~= 'no' then return nil end
  if role_of(ctx) == 'worker' then
    return tostring(name) .. ' is not granted to workers: ' .. row.why
  end
  return tostring(name) .. ' does not run inside a script: ' .. row.why
end

-- 'read' or 'effect' for one call of a governed tool; nil for a tool this table does not govern.
function M.kind(name, args)
  local fact = M.FACTS[name]
  if not fact then return nil end
  local action = tostring(type(args) == 'table' and args.action or 'start')
  if fact.reads and fact.reads[action] then return 'read' end
  return 'effect'
end

-- True when this call, once it succeeded, is the last effect its script may make.
function M.ends_effects(name, args, ctx)
  local row = M.row(name, ctx)
  if not row or row.script ~= 'last' then return false end
  local fact = M.FACTS[name]
  local action = tostring(type(args) == 'table' and args.action or 'start')
  return fact.spawns ~= nil and fact.spawns[action] == true
end

-- How many children one session may have running at once. For `subagent` the number is the NODE's own
-- setting (the /orchestration screen, lua/core/orchestration_mode.lua node_default), whose bootstrap value
-- is `top.limit` above: one number, one owner, read by the spawn and drawn by the screen.
function M.limit(name)
  local fact = M.FACTS[name]
  if not fact or not fact.top then return nil end
  if name == 'subagent' then
    local loaded, mode = pcall(dofile, 'lua/core/orchestration_mode.lua')
    if loaded and type(mode) == 'table' and type(mode.node_default) == 'function' then
      local read, default = pcall(mode.node_default)
      if read and type(default) == 'table' and tonumber(default.limit) then return tonumber(default.limit) end
    end
  end
  return tonumber(fact.top.limit)
end

function M.why(name, ctx)
  local row = M.row(name, ctx)
  return row and row.why or nil
end

return M
