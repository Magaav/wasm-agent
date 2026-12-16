-- Local subagents: the IMPLEMENTATION of the capability. Its one entry point is lua/core/subagent.lua.
--
-- A subagent is a supervised child task with its own fresh context, its own
-- session and bounded execution (docs/EXECUTION.md). Rust (`rust/wa-capabilities/src/subagents.rs`)
-- owns the OS thread, the durable record, capacity and the cancel flag; this file
-- owns everything an agent is allowed to decide: which profile, which exact
-- tools, which prompt, which budgets and how a caller's ownership is derived.
--
-- THE SURFACE IS NOT HERE (subagent redesign step 6b, GOAL "Subagent is a capability, so it is ONE module").
-- `lua/core/subagent.lua` is what every other module calls - spawn/start, collect, cancel, resume, the
-- completion event and the row reads - and it is what a fresh interpreter loads
-- (rust/wa-host/src/main.rs). This file is behind that door: no module outside the capability
-- (lua/core/subagent.lua, this file, lua/core/child_state.lua) may name it, and
-- `scripts/test-subagent-single-module.lua` fails when one does. The globals below stay global-facing
-- for the one caller that cannot be a Lua caller: the runtime calls `wa_subagents`, `wa_subagent_run` and
-- `wa_orchestrator_tick` by name on a fresh interpreter.
--
-- Inside the module, one public facade serves three callers: the model's `subagent` tool, the HTTP
-- control route (`wa_subagents(body, session)`), and a job delivery starting a
-- specialist child. All three pass a `ctx` that the *server* built; no owner,
-- depth or allowed-tool list is ever read from the request body.
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
local provider = dofile("lua/core/provider.lua")
local tools = dofile("lua/core/tools.lua")
local agentlib = dofile("lua/core/agent.lua")
local users = dofile("lua/core/users.lua")
local nodes = dofile("lua/core/nodes.lua")
local paths = dofile("lua/core/paths.lua")
local redact = dofile("lua/core/redact.lua")
local telemetry = dofile("lua/core/telemetry.lua")
local workspaces = dofile("lua/core/workspaces.lua")
local hooks = dofile("lua/core/hooks.lua")
local tool_policy = dofile("lua/core/tool_policy.lua")

local M = {}

-- Admission refusals that mean "come back later": the destination has room for the request in
-- principle and only its current load says no, so the coordinator may try again - and the child
-- session a refused attempt created stays for the retry to reuse (see `M.start`). Every other
-- refusal is the destination's answer about the request itself. `orchestrator.unadmitted` is the
-- other half of this rule (which of them permit moving to the next candidate), and
-- `scripts/test-placed-child-workspace.lua` pins the two together so they cannot drift apart.
M.RETRYABLE_ADMISSION = { node_full = true, queue_full = true, subagent_runtime_unavailable = true }

-- Tools that reach outside a sandbox conversation. Any profile that names one
-- must be explicitly operator-authorized; a built-in read-only profile never is.
local BROAD = {
  bash = true, shell = true, client = true, remote = true,
  write = true, edit = true, spell_save = true, spell_run = true, spell_export = true,
  resource = true, integrate = true, codemode = true,
  -- `run` is the code-mode door since 19c773a03 (27/11) and reaches every tool a script may call.
  run = true,
}

-- THE GRAPH'S OWN SENTENCE AND NAME, KEPT APART (docs/GRAPH.md, 23/11). The graph is OFF by default, and a
-- profile may only name a tool the caller's catalogue offers (`profile_exceeds_caller`): naming it on a node
-- that does not have it refuses every `explore` child over a tool the child simply does not need. Both are
-- added back, per call, when the switch says on - so a node that switches it on gets the delegating child it
-- had before, without a restart and without a second profile.
local GRAPH_TOOL = "graph"
local GRAPH_INSTRUCTIONS = " For a navigation question - where is X defined, who calls it, how does A reach B -"
  .. " call `graph` first; use `grep`/`read` for the lines behind the answer."

-- Built-in profiles. `explore` is the default and is read-only; `guest` is the
-- only profile a guest may start. The explicit mode reserves its task owner below.
-- Other broad profiles are a file under
-- `<config>/subagent-profiles/` that an operator put there, and it must say
-- `"operator_authorized": true`.
local BUILTIN = {
  explore = {
    schema_version = 1,
    id = "explore",
    builtin = true,
    -- The graph's sentence (and its words in the description) are added in M.profiles() together with the tool, when
    -- the switch is on. Written here as well, an explore child on a node with the graph off was told to call a tool it
    -- did not hold, and with it on the sentence was there twice (15/12).
    description = "Read-only investigation: search, read and diagnose. Cannot write or run a shell.",
    instructions = "Investigate the task read-only and report what you found with exact file paths and line references."
      .. " Do not modify anything.",
    -- `graph` is read-only in effect: query/explain/path/caps/stats only read the index, and
    -- `index` rebuilds the node's own local graph.db. It reaches no external state, so a
    -- read-only investigator may use it. Without it, a child delegated code exploration is
    -- blind to the navigation capability the parent already has.
    allowed_tools = { "read", "grep", "ls", "diagnose" },
    resources = {},
    limits = { max_depth = 0, timeout_seconds = 600, max_output_bytes = 65536 },
  },
  ['orchestration-worker'] = {
    schema_version=1,id='orchestration-worker',builtin=true,operator_authorized=true,
    description='Explicit orchestration-mode task owner: implement, focused self-review, integrate and report. No nested workers or Sentinel.',
    -- THE ONE BRIEF a task owner runs with (factory-boring item 35: the old text said "integrate ... push ... verify
    -- remote" while lane policy and the build lock let a child do neither). agent.lua no longer adds a second paragraph.
    instructions='Own the assigned task in your allocated worktree (session_worktree status names it). Read the project docs and relevant skills, implement with write/edit, self-review honestly and run focused checks. Commit locally with Agent provenance and hand off: do not push, and do not land unless the task explicitly says to land (then integrate is the only way) - the landing lane owns pushes. No build lock: never take it, never run a full build, suite or release gate. Run one check at a time: a Lua row is WASM_AGENT_LUA_ROOT=<worktree> WA_SCRIPT=scripts/test-<name>.lua wa --db <scratch db>; named rows through the fast path are WA_FAST_ALONE=1 WA_FAST_ROWS=<file> bash scripts/fast.sh (checks: WA_FAST_CHECKS=<file>); Rust is cargo test --manifest-path rust/Cargo.toml -p <crate> with a target dir inside your worktree, deleted after. Do not edit canonical files, bypass hooks or force push; never invent verification. If a conflict cannot be resolved safely, report the exact blocker and preserve the work. NEVER call Sentinel, /update, deploy/install/restart scripts or write installed UI/assets/configuration. Do not spawn children; no polling loop. Report what you committed, what you checked and what you could not; the coordinator lands, installs and follows up.',
    allowed_tools={'skill','capabilities','recall','memories','session','search_messages','read','grep','ls','diagnose','write','edit','bash','operation','session_worktree','tool_result','integrate','run'},
    resources={},limits={max_depth=0,timeout_seconds=0,max_output_bytes=131072,max_prompt_bytes=262144},
    -- THE LANDING PRESET (subagent redesign step 4, GOAL "Decisions" 5). This used to be a rule in
    -- integrate.lua: "only the orchestration-worker profile may land". It is a LOCK now - may_land, granted
    -- by a parent that holds it - and this preset is what the operator's own session hands to the task
    -- owner it approves. A parent that does not hold may_land cannot grant it through this preset (M.preset
    -- clamps it), and an explicit `locks = {may_land = false}` takes it away.
    may_land=true,
  },
  guest = {
    schema_version = 1,
    id = "guest",
    builtin = true,
    description = "A guest's own memory only. Cannot read files, run commands or reach the network.",
    instructions = "Answer from the memory tools only. If the answer is not stored, say so plainly; do not guess.",
    allowed_tools = { "remember", "recall", "memories", "skill", "capabilities" },
    resources = {},
    limits = { max_depth = 0, timeout_seconds = 300, max_output_bytes = 32768, max_tokens = 100000 },
  },
}

-- Disabling optional APIs must not make the shipped ordinary profiles unusable.
-- (The `WASM_AGENT_BATCH_TOOLS` rollback knob went with the `*_many` tools: a profile that named one
-- simply does not have it, and `profile_batch_requires_primitive` has nothing left to check.)

local function profile_dir()
  return paths.config() .. "/subagent-profiles"
end

local function split_list(value)
  local out = {}
  for part in tostring(value or ""):gmatch("[^,]+") do
    part = part:gsub("^%s+", ""):gsub("%s+$", "")
    if part ~= "" then out[#out + 1] = part end
  end
  return out
end

-- Read every approved profile file. A malformed or misnamed file is reported,
-- never silently ignored: a profile that does not load is a capability that
-- looks absent for no reason.
local function file_profiles()
  local out, errors = {}, {}
  local dir = profile_dir()
  if host.list_dir then
    local ok, raw = pcall(host.list_dir, dir)
    if ok and raw then
      local listed = json.decode(raw)
      for _, entry in ipairs((listed or {}).entries or {}) do
        local name = tostring(entry.name or "")
        if entry.kind == "file" and name:match("%.json$") then
          local path = dir .. "/" .. name
          local text = host.read_file and host.read_file(path)
          local decoded_ok, decoded = false, nil
          if text and text ~= "" then decoded_ok, decoded = pcall(json.decode, text) end
          local stem = name:gsub("%.json$", "")
          if not decoded_ok or type(decoded) ~= "table" then
            errors[#errors + 1] = { path = path, error = "invalid_json" }
          elseif decoded.schema_version ~= 1 then
            errors[#errors + 1] = { path = path, error = "unsupported_schema_version" }
          elseif tostring(decoded.id or "") ~= stem then
            errors[#errors + 1] = { path = path, error = "id_must_match_filename", id = tostring(decoded.id or "") }
          else
            decoded.file = path
            out[stem] = decoded
          end
        end
      end
    end
  end
  return out, errors
end

-- All profiles the caller may see: built-ins plus approved files. File profiles
-- override a built-in with the same id only when they are authorized.
function M.profiles()
  local profiles = {}
  local graph = false
  local asked, on = pcall(function() return dofile('lua/core/features.lua').on(GRAPH_TOOL) end)
  if asked and on == true then graph = true end
  for id, profile in pairs(BUILTIN) do
    if graph then
      -- The switch is live, so the copy is made per call: the built-in table is shared by every caller and a
      -- mutation here would follow a node that changed its mind back the other way.
      local copy = {}
      for key, value in pairs(profile) do copy[key] = value end
      local allowed = {}
      for _, name in ipairs(profile.allowed_tools or {}) do allowed[#allowed + 1] = name end
      if id == 'explore' or id == 'orchestration-worker' then allowed[#allowed + 1] = GRAPH_TOOL end
      copy.allowed_tools = allowed
      if id == 'explore' then
        copy.instructions = tostring(profile.instructions) .. GRAPH_INSTRUCTIONS
        copy.description = "Read-only investigation: search, read, navigate the code graph and diagnose. Cannot write or run a shell."
      end
      profiles[id] = copy
    else
      profiles[id] = profile
    end
  end
  local files, errors = file_profiles()
  for id, profile in pairs(files) do
    if id~='orchestration-worker' then profiles[id] = profile end -- Reserved operator opt-in contract cannot be weakened by a file override.
  end
  return profiles, errors
end

-- What a profile says about evaluating its own settlement, for the completion outbox. `coordinator`
-- (the default) means a settled child is evidence its caller has to judge, so its completion wakes
-- that session. `self_reported` means the run recorded its own decision durably, so a *successful*
-- completion has nothing left to judge and waking a model for it is paying for noise. A failure or a
-- run whose evidence was lost is never covered by this: it still wakes its coordinator.
--
-- A profile file an operator wrote may say `"settlement": "self_reported"` for itself. An
-- unrecognised or unreadable value is read as `coordinator`, because the conservative direction is to wake.
local SELF_REPORTED_SETTLEMENT = "self_reported"
function M.settlement(profile_id)
  local id = tostring(profile_id or "")
  if id == "" then return "coordinator" end
  local ok, profiles = pcall(M.profiles)
  local profile = ok and type(profiles) == "table" and profiles[id] or nil
  if type(profile) == "table" and tostring(profile.settlement or "") == SELF_REPORTED_SETTLEMENT then
    return SELF_REPORTED_SETTLEMENT
  end
  return "coordinator"
end

local function as_set(value)
  -- Accepts either a list of names or a name->true map, because a caller may pass
  -- a ceiling in either shape; `ipairs` alone silently emptied the map case.
  local set = {}
  if type(value) ~= "table" then return set end
  for key, entry in pairs(value) do
    if type(key) == "number" then
      set[tostring(entry)] = true
    else
      set[tostring(key)] = true
    end
  end
  return set
end

local function check_profile(profile, path)
  local problems = {}
  -- An empty `allowed_tools` is allowed: it means reasoning-only, with no tools
  -- at all. A missing table is still refused, because that is a profile that
  -- forgot the field rather than one that chose to have none.
  if type(profile.allowed_tools) ~= "table" then
    problems[#problems + 1] = "allowed_tools_required"
  else
    local seen = {}
    for _, name in ipairs(profile.allowed_tools) do
      if type(name) ~= "string" or name == "" then
        problems[#problems + 1] = "allowed_tools_must_be_strings"
      elseif seen[name] then
        problems[#problems + 1] = "duplicate_tool:" .. name
      end
      seen[name] = true
    end
  end
  if profile.limits ~= nil and type(profile.limits) ~= "table" then
    problems[#problems + 1] = "limits_must_be_an_object"
  end
  return problems
end

-- Resolve a profile for a specific caller: validate it, reject anything that
-- reaches beyond the caller's own authority, and never let a profile grant the
-- `subagent` tool (a child does not spawn children).
function M.resolve(id, ctx)
  ctx = ctx or {}
  local profiles, errors = M.profiles()
  local profile = profiles[tostring(id or "explore")]
  if tostring(id)=='orchestration-worker' and (ctx.remote or not users.is_master(ctx.role)) then
    return nil,'orchestration_operator_only'
  end
  if not profile then
    local available = {}
    for key in pairs(profiles) do available[#available + 1] = key end
    table.sort(available)
    return nil, "unknown_profile:" .. tostring(id), { available = available }
  end
  local problems = check_profile(profile)
  if #problems > 0 then return nil, "invalid_profile:" .. table.concat(problems, ",") end

  local ceiling = ctx.ceiling
  if ceiling == nil then
    -- No server-built ceiling was supplied (a direct policy call): derive it from
    -- the role's *catalog* - what the principal may execute or delegate, which is
    -- wider than what its prompt shows. An explicitly empty ceiling is NOT re-derived
    -- - "this principal has no tools" must mean none, not the role default.
    ceiling = {}
    for _, item in ipairs(tools.catalog(ctx.role or "master")) do
      local name = item["function"] and item["function"].name
      if name then ceiling[name] = true end
    end
  end
  ceiling = as_set(ceiling)
  local allowed_list, allowed_set = {}, {}
  for _, name in ipairs(profile.allowed_tools) do
    name = tostring(name)
    if name == "subagent" then return nil, "subagent_recursion_forbidden" end
    -- `spawn` is a CAPABILITY and travels with the permission, exactly as it does in a lock: a preset that
    -- names the tool without may_spawn would hand a child a door it has no right to open.
    if name == "spawn" and profile.may_spawn ~= true then return nil, "profile_spawn_requires_may_spawn" end
    if not ceiling[name] then return nil, "profile_exceeds_caller:" .. name end
    if (BROAD[name] or name=='mcp' or name:sub(1,4)=='mcp_') and profile.operator_authorized ~= true then
      return nil, "profile_not_authorized:" .. name
    end
    if not allowed_set[name] then
      allowed_set[name] = true
      allowed_list[#allowed_list + 1] = name
    end
  end

  local limits = profile.limits or {}
  local exclusive
  if type(profile.resources)=="table" then exclusive=profile.resources.exclusive end
  if exclusive~=nil then
    if type(exclusive)~="table" or #exclusive>63 then return nil,"invalid_exclusive_resources" end
    for key,value in pairs(exclusive) do
      if type(key)~="number" or key%1~=0 or key<1 or key>#exclusive or type(value)~="string" or value=="" or #value>500 then
        return nil,"invalid_exclusive_resources"
      end
    end
  end
  local depth = tonumber(ctx.depth) or 1
  local max_depth = tonumber(host.getenv("WASM_AGENT_SUBAGENT_MAX_DEPTH")) or 1
  if depth > max_depth then return nil, "depth_exceeded" end
  if depth > 1 and (tonumber(limits.max_depth) or 0) < depth then
    return nil, "profile_depth_exceeded"
  end

  -- Pass every declared limit through so a specialist profile's own budget
  -- names survive to the child;
  -- clamp only the fields this runtime owns. A malformed, negative or NaN budget
  -- on a field this runtime enforces is refused, not silently coerced.
  for _, key in ipairs({ "max_depth", "timeout_seconds", "max_output_bytes", "max_tokens",
      "max_cost_usd", "max_children", "max_prompt_bytes" }) do
    local raw_value = limits[key]
    if raw_value ~= nil and (type(raw_value) ~= "number" or raw_value ~= raw_value) then
      return nil, "invalid_limit:" .. key
    end
  end
  local resolved_limits = {}
  for key, value in pairs(limits) do resolved_limits[key] = value end
  resolved_limits.max_depth = math.min(tonumber(limits.max_depth) or 0, max_depth)
  resolved_limits.timeout_seconds = tonumber(limits.timeout_seconds) or 600
  resolved_limits.max_output_bytes = tonumber(limits.max_output_bytes) or 65536
  resolved_limits.max_tokens = tonumber(limits.max_tokens)
  resolved_limits.max_cost_usd = tonumber(limits.max_cost_usd)
  resolved_limits.max_children = tonumber(limits.max_children)
  resolved_limits.max_prompt_bytes = tonumber(limits.max_prompt_bytes) or 262144
  for _, key in ipairs({ "max_depth", "timeout_seconds", "max_output_bytes", "max_tokens",
      "max_cost_usd", "max_children", "max_prompt_bytes" }) do
    local value = resolved_limits[key]
    if value ~= nil and (type(value) ~= "number" or value ~= value or value < 0) then
      return nil, "invalid_limit:" .. key
    end
  end

  return {
    id = profile.id,
    description = profile.description or "",
    instructions = tostring(profile.instructions or ""),
    allowed_tools = allowed_list,
    allowed = allowed_set,
    resources = profile.resources or {},
    limits = resolved_limits,
    model = profile.model,
    reasoning = profile.reasoning,
    provider = profile.provider,
    approved_models = profile.approved_models,
    operator_authorized = profile.operator_authorized == true,
    builtin = profile.builtin == true,
    file = profile.file,
    -- The permission half of the lock set this profile is (M.preset reads them, and M.preset clamps them
    -- against what the caller holds: a preset is data, never authority).
    may_land = profile.may_land == true,
    may_spawn = profile.may_spawn == true,
    paths = profile.paths,
    nodes = profile.nodes,
  }
end

-- The caller's authorized tool names, from its catalog - authority, not prompt visibility.
-- A tool hidden from the parent's prompt is still delegable, so this must read the catalog.
local function ceiling_for(role)
  local set = {}
  for _, item in ipairs(tools.catalog(role or "master")) do
    local name = item["function"] and item["function"].name
    if name then set[name] = true end
  end
  return set
end


-- ================================================================================================
-- LOCKS. THE MODEL SURFACE IS spawn(prompt, locks) (subagent redesign step 4, GOAL.md "Model" 2).
--
-- A parent chooses its child's locks out of six kinds - `tools`, `paths`, `nodes`, `budget`
-- (time_seconds/tokens/model), `may_land`, `may_spawn` - and a lock can only NARROW what the parent
-- holds: nothing in this file derives a child's authority from the request, and a request that tries to
-- widen is refused by name, with what the parent actually holds. That refusal is the point: delegation
-- is only safer than doing the work itself if the parent cannot hand out more than it has.
--
-- WHAT NO LOCK GRANTS (GOAL "Decisions" 2): deploy, Sentinel and /update are operator guards. No lock
-- kind names them, and an unknown key is refused rather than ignored, so a future lock cannot quietly
-- become a route to one of them.
--
-- A PROFILE IS A SAVED LOCK PRESET (M.preset): data, not authority. The preset is still resolved through
-- M.resolve - clamped to the caller's catalogue, its authorization and its depth - and it is clamped
-- again here against M.holds (a preset that says may_land = true grants nothing to a caller that does not
-- hold may_land). An explicit `locks` argument narrows the preset further, and a lock naming a tool the
-- preset does not save is refused by name rather than dropped: a child that asked for `write` and got no
-- write is the same lie as one that was told it may write.
--
-- ENFORCEMENT IS NOT UNIFORM, AND SAYS SO (GOAL "Decisions" 3, as amended by step 6): `tools`, `budget`,
-- `may_land` and `may_spawn` are enforced at admission and in the child's own tool dispatch. `paths` is
-- enforced for write and edit by name (lua/core/tools.lua), and ENFORCED for `bash` by containment
-- (lua/core/bash_containment.lua): a child with a paths lock runs its shell in a mount namespace whose only
-- writable places are the locked roots, so a write outside them fails inside the command. That boundary is
-- on writes only - the rest of the node stays readable, since read is a `tools` lock's business - and a node
-- that cannot start it refuses the command by name (`bash_path_lock_unavailable`) instead of running it
-- unconfined. A session with no paths lock pays nothing and its shell is exactly what it always was.
-- `nodes` narrows the destinations a placement may choose from; it never chooses one.
-- THE LAW (docs/EVOLUTION-PLAN.md section 1): DEFAULT-DENY, PARENT-GRANTABLE, RECORDED. Every restriction
-- starts as a default the layer ABOVE may lift for the layer BELOW - operator over master, master over
-- session, session over subagent - one step, never sideways, never for itself. `build` and `steer` are that
-- law's two additions beside the six kinds that were already here, and both are false unless granted:
--   * `build` buys the right to QUEUE for the node-wide build lock, never a bypass of it. The lock still
--     serialises heat; a child that was not granted it is refused BY NAME by the lock itself
--     (`build_lock_not_granted`, scripts/lib/build-target.sh) instead of queueing on a permission nobody
--     gave it. The grant reaches the child's shell as WASM_AGENT_BUILD_LOCK=queue (refuse without it),
--     stamped by the node beside the provenance (rust/wa-capabilities/src/operations.rs).
--   * `steer` buys the right for the parent to steer the child mid-run; without it the refusal is
--     `steer_not_granted`, named here rather than left as a mystery.
local LOCK_KINDS = { tools = true, paths = true, nodes = true, budget = true, may_land = true, may_spawn = true,
  build = true, steer = true }
M.LOCK_KINDS = LOCK_KINDS
M.LOCK_ORDER = { 'tools', 'paths', 'nodes', 'budget', 'may_land', 'may_spawn', 'build', 'steer' }
local BUDGET_KINDS = { time_seconds = true, tokens = true, model = true }

local function names_of(names, limit)
  local list = {}
  for name in pairs(names or {}) do list[#list + 1] = tostring(name) end
  table.sort(list)
  if #list == 0 then return 'nothing' end
  limit = limit or 12
  local kept = {}
  for index = 1, math.min(#list, limit) do kept[#kept + 1] = list[index] end
  local text = table.concat(kept, ', ')
  if #list > limit then text = text .. ' and ' .. (#list - limit) .. ' more' end
  return text
end
local function set_of_list(list)
  local set = {}
  for _, entry in ipairs(type(list) == 'table' and list or {}) do set[tostring(entry)] = true end
  return set
end
-- The names in a lock, in either shape a caller may send (a list, or a name->true map).
local function lock_names(value)
  if type(value) ~= 'table' then return nil end
  local list = {}
  for key, entry in pairs(value) do
    if type(key) == 'number' then list[#list + 1] = tostring(entry)
    elseif entry == true then list[#list + 1] = tostring(key) end
  end
  table.sort(list)
  return list
end
-- ONE path containment rule for the lock: same path, or under it.
local function within_path(root, path)
  local function normalized(value)
    local text = tostring(value or ''):gsub('\\\\', '/')
    local drive = ''
    local found = text:match('^(%a:)/')
    if found then drive = found:upper() .. ':'; text = text:sub(3) end
    local parts = {}
    for part in text:gmatch('[^/]+') do
      if part == '..' then
        if #parts > 0 then table.remove(parts) end
      elseif part ~= '.' then parts[#parts + 1] = part end
    end
    local joined = drive .. '/' .. table.concat(parts, '/')
    if #joined > 1 then joined = joined:gsub('/+$', '') end
    return joined
  end
  local base = normalized(root)
  local candidate = normalized(path)
  local ok, platform = pcall(dofile, 'lua/core/platform.lua')
  if ok and platform.os() == 'windows' then base, candidate = base:lower(), candidate:lower() end
  return candidate == base or candidate:sub(1, #base + 1) == base .. '/'
end
local function widening(lock, entry, holds_text)
  local message = 'locks.' .. lock .. ' widens: ' .. entry .. ' is not held by this session (it holds '
    .. holds_text .. '); a lock may only narrow.'
  return { error = 'spawn_lock_widens', effect = 'none', not_started = true, lock = lock,
    widened = entry, holds = holds_text, message = message, note = message,
    fix = 'drop ' .. entry .. ' from locks.' .. lock .. ', or spawn from a session that holds it.' }
end
local function permission_widening(kind)
  local message = 'locks.' .. kind .. ' widens: only a session that holds ' .. kind
    .. ' may grant it, and this session does not hold ' .. kind .. '.'
  return { error = 'spawn_lock_widens', effect = 'none', not_started = true, lock = kind,
    widened = 'true', holds = 'false', message = message, note = message,
    fix = 'spawn without locks.' .. kind .. ' (it is false unless granted), or ask the session that holds it.' }
end
local function exceeds_preset(lock, entry, preset_id, preset_names)
  local message = 'locks.' .. lock .. ' names ' .. entry .. ', which the preset `' .. tostring(preset_id)
    .. '` does not save (it saves ' .. (preset_names or 'nothing') .. '); an explicit lock narrows a preset, never widens it.'
  return { error = 'spawn_lock_exceeds_preset', effect = 'none', not_started = true, lock = lock,
    refused = entry, preset = tostring(preset_id), message = message, note = message,
    fix = 'choose a preset that saves ' .. entry .. ', or drop it from locks.' .. lock .. '.' }
end
local function invalid_lock(field, expected)
  local message = 'locks.' .. tostring(field) .. ' is not valid: send ' .. tostring(expected) .. '.'
  return { error = 'spawn_locks_invalid', effect = 'none', not_started = true, field = 'locks.' .. tostring(field),
    message = message, note = message,
    fix = 'send locks as an object whose keys are some of ' .. table.concat(M.LOCK_ORDER, ', ') .. '.' }
end

-- THE NODES THIS CALLER CAN REACH: its own node and the peers its roster shows. A lock can only name a
-- destination out of that set, and placement then picks among the locks, never outside them.
local function nodes_held(ctx)
  local child = type(ctx.subagent) == 'table' and ctx.subagent or nil
  if child and type(child.nodes) == 'table' then return set_of_list(child.nodes) end
  local set = {}
  local own = tostring(ctx.node_id or '')
  if own ~= '' then set[own] = true end
  local identity_ok, identity = pcall(nodes.identity)
  if identity_ok and type(identity) == 'table' and tostring(identity.node_id or '') ~= '' then
    set[tostring(identity.node_id)] = true
  end
  local name_ok, local_name = pcall(nodes.node_name)
  if name_ok and type(local_name) == 'string' and local_name ~= '' then set[local_name] = true end
  local listed_ok, listed = pcall(nodes.list, { cached = true })
  if listed_ok then
    for _, row in ipairs(type(listed) == 'table' and listed or {}) do
      if type(row) == 'table' then
        if tostring(row.node_id or '') ~= '' then set[tostring(row.node_id)] = true end
        if tostring(row.name or '') ~= '' then set[tostring(row.name)] = true end
      end
    end
  end
  return set
end

-- THE BUDGET THIS CALLER ITSELF MAY SPEND, and the models it may run on. `nil` is "no bound here", so
-- any positive number narrows it; a bound the caller does have is a ceiling for the child.
local function budget_held(ctx)
  local child = type(ctx.subagent) == 'table' and ctx.subagent or nil
  local limits = (child and type(child.limits) == 'table') and child.limits or {}
  local time = tonumber(limits.timeout_seconds)
  local tokens = tonumber(limits.max_tokens)
  local models = {}
  local own = tostring(ctx.model or '')
  if own ~= '' then models[own] = true end
  for _, name in ipairs(split_list(host.getenv('WASM_AGENT_SUBAGENT_MODELS'))) do models[name] = true end
  if child then
    for _, name in ipairs(type(child.approved_models) == 'table' and child.approved_models or {}) do
      models[tostring(name)] = true
    end
    local profile = type(child.profile) == 'table' and child.profile or {}
    for _, name in ipairs(type(profile.approved_models) == 'table' and profile.approved_models or {}) do
      models[tostring(name)] = true
    end
  end
  return { time_seconds = (time and time > 0) and time or nil,
    tokens = (tokens and tokens > 0) and tokens or nil, models = models }
end

-- WHAT THIS CALLER HOLDS, in the six lock kinds. The one read of "what may I give away".
function M.holds(ctx)
  ctx = ctx or {}
  local child = type(ctx.subagent) == 'table' and ctx.subagent or nil
  local held = {}
  -- tools: a child holds exactly the set its own profile was resolved to. Its `role` is still the
  -- parent's (a child runs as `master`), so reading the role catalogue here would hand a child the shell
  -- its profile never granted - the reason this branch comes first.
  if child then
    held.tools = {}
    for name in pairs(type(child.allowed) == 'table' and child.allowed or {}) do held.tools[tostring(name)] = true end
    for _, name in ipairs(type(child.allowed_tools) == 'table' and child.allowed_tools or {}) do
      held.tools[tostring(name)] = true
    end
  else
    held.tools = as_set(ctx.ceiling ~= nil and ctx.ceiling or ceiling_for(ctx.role or 'master'))
  end
  -- paths: nil is "no path lock" - the caller writes wherever its own tools reach - so any list narrows it.
  -- It is the one lock that also changes HOW a command runs: a child holding it gets a contained shell
  -- (lua/core/bash_containment.lua), so this list is both a policy fact and the writable set inside it.
  held.paths = (child and type(child.paths) == 'table' and #child.paths > 0) and child.paths or nil
  held.nodes = nodes_held(ctx)
  held.budget = budget_held(ctx)
  -- may_land / may_spawn: a child holds them only when its own locks say so. The root of the chain is the
  -- OPERATOR's own session - a local master session, not a peer, not a child - which holds both; every
  -- other holder got them from a parent that held them (GOAL "Decisions" 1 and 5).
  if child then
    held.may_land = child.may_land == true
    held.may_spawn = child.may_spawn == true
    -- build / steer (docs/EVOLUTION-PLAN.md section 1): held only when THIS child's own locks say so, so a
    -- child cannot widen itself and a sibling cannot widen a sibling. A granted build buys the QUEUE, not
    -- the lock; a granted steer buys the parent's right to steer this child mid-run.
    held.build = child.build == true
    held.steer = child.steer == true
  else
    -- The root of the chain is the operator's own session: it holds every lock, which is what lets it grant
    -- one to the child it starts. A peer's call holds none of them (remote is not the operator).
    local operator = not ctx.remote and users.is_master(ctx.role or 'master')
    held.may_land = operator
    held.may_spawn = operator
    held.build = operator
    held.steer = operator
  end
  return held
end

-- THE LOCK SET A PROFILE ID RESOLVES TO (a saved preset). Clamped against what the caller holds, so a
-- preset that declares a permission cannot grant what the caller lacks: data, never authority.
function M.preset(profile, held)
  profile = profile or {}
  held = held or M.holds({})
  local limits = profile.limits or {}
  local time = tonumber(limits.timeout_seconds)
  local tokens = tonumber(limits.max_tokens)
  return {
    id = tostring(profile.id or ''),
    tools = set_of_list(profile.allowed_tools),
    tools_list = profile.allowed_tools or {},
    paths = profile.paths,
    nodes = profile.nodes,
    budget = { time_seconds = (time and time > 0) and time or nil,
      tokens = (tokens and tokens > 0) and tokens or nil,
      model = profile.model },
    may_land = profile.may_land == true and held.may_land == true,
    may_spawn = profile.may_spawn == true and held.may_spawn == true,
    -- The two law locks are never saved by a preset: a profile is a saved shape of the six, and building on
    -- the node or being steered mid-run is granted per child by the layer above, not carried in data.
    build = profile.build == true and held.build == true,
    steer = profile.steer == true and held.steer == true,
  }
end

-- MAY THIS CALLER GRANT THIS LOCK REQUEST? Returns the narrowed lock set, or a refusal that names the
-- lock that widened and what the caller actually holds. `preset` is the profile's saved lock set, when a
-- profile was named: an explicit lock narrows the preset and may not reach outside it.
function M.narrow(request, ctx, preset)
  if request == nil then return {} end
  if type(request) ~= 'table' then return nil, invalid_lock('', 'an object with some of ' .. table.concat(M.LOCK_ORDER, ', ')) end
  for key in pairs(request) do
    if not LOCK_KINDS[tostring(key)] then return nil, invalid_lock(tostring(key), 'one of ' .. table.concat(M.LOCK_ORDER, ', ')) end
  end
  local held = M.holds(ctx)
  local locks = {}
  if request.tools ~= nil then
    local list = lock_names(request.tools)
    if not list or #list == 0 then return nil, invalid_lock('tools', 'a non-empty list of tool names') end
    local widened, outside = {}, {}
    for _, name in ipairs(list) do
      if not held.tools[name] then widened[#widened + 1] = name
      elseif name == 'subagent' then outside[#outside + 1] = name
      elseif name == 'spawn' and request.may_spawn ~= true then outside[#outside + 1] = name
      elseif preset and not preset.tools[name] then outside[#outside + 1] = name end
    end
    if #widened > 0 then return nil, widening('tools', table.concat(widened, ', '), names_of(held.tools)) end
    if #outside > 0 then
      local named = {}
      for _, name in ipairs(outside) do named[#named + 1] = "'" .. name .. "'" end
      if preset then return nil, exceeds_preset('tools', table.concat(named, ', '), preset.id, names_of(preset.tools)) end
      return nil, exceeds_preset('tools', table.concat(named, ', '), '(none)', 'nothing')
    end
    locks.tools = list
  end
  if request.paths ~= nil then
    local list = lock_names(request.paths)
    if not list or #list == 0 then return nil, invalid_lock('paths', 'a non-empty list of absolute path roots') end
    for _, entry in ipairs(list) do
      if entry == '' or entry:sub(1, 1) ~= '/' then
        return nil, invalid_lock('paths', 'absolute path roots (a relative one would resolve to the child own workspace)')
      end
    end
    if held.paths then
      local widened = {}
      for _, entry in ipairs(list) do
        local inside = false
        for _, root in ipairs(held.paths) do if within_path(root, entry) then inside = true break end end
        if not inside then widened[#widened + 1] = entry end
      end
      if #widened > 0 then return nil, widening('paths', table.concat(widened, ', '), table.concat(held.paths, ', ')) end
    end
    if preset and type(preset.paths) == 'table' and #preset.paths > 0 then
      local outside = {}
      for _, entry in ipairs(list) do
        local inside = false
        for _, root in ipairs(preset.paths) do if within_path(root, entry) then inside = true break end end
        if not inside then outside[#outside + 1] = entry end
      end
      if #outside > 0 then
        return nil, exceeds_preset('paths', table.concat(outside, ', '), preset.id, table.concat(preset.paths, ', '))
      end
    end
    locks.paths = list
  end
  if request.nodes ~= nil then
    local list = lock_names(request.nodes)
    if not list or #list == 0 then return nil, invalid_lock('nodes', 'a non-empty list of node names or ids') end
    local widened = {}
    for _, entry in ipairs(list) do if not held.nodes[entry] then widened[#widened + 1] = entry end end
    if #widened > 0 then return nil, widening('nodes', table.concat(widened, ', '), names_of(held.nodes)) end
    locks.nodes = list
  end
  if request.budget ~= nil then
    local budget = request.budget
    if type(budget) ~= 'table' then return nil, invalid_lock('budget', 'an object with time_seconds, tokens or model') end
    for key in pairs(budget) do
      if not BUDGET_KINDS[tostring(key)] then return nil, invalid_lock('budget.' .. tostring(key), 'time_seconds, tokens or model') end
    end
    local narrowed = {}
    if budget.time_seconds ~= nil then
      local value = tonumber(budget.time_seconds)
      if not value or value ~= value or value <= 0 then return nil, invalid_lock('budget.time_seconds', 'a positive number of seconds') end
      local cap = held.budget.time_seconds
      if cap and value > cap then return nil, widening('budget.time_seconds', math.floor(value) .. 's', math.floor(cap) .. 's') end
      narrowed.time_seconds = math.floor(value)
    end
    if budget.tokens ~= nil then
      local value = tonumber(budget.tokens)
      if not value or value ~= value or value <= 0 then return nil, invalid_lock('budget.tokens', 'a positive token count') end
      local cap = held.budget.tokens
      if cap and value > cap then return nil, widening('budget.tokens', math.floor(value) .. ' tokens', math.floor(cap) .. ' tokens') end
      narrowed.tokens = math.floor(value)
    end
    if budget.model ~= nil then
      local model = tostring(budget.model)
      if model == '' then return nil, invalid_lock('budget.model', 'a model name you may run') end
      if not held.budget.models[model] then return nil, widening('budget.model', model, names_of(held.budget.models)) end
      if preset and preset.budget.model and preset.budget.model ~= model then
        return nil, exceeds_preset('budget.model', model, preset.id, 'the model ' .. tostring(preset.budget.model))
      end
      narrowed.model = model
    end
    locks.budget = narrowed
  end
  for _, kind in ipairs({ 'may_land', 'may_spawn', 'build', 'steer' }) do
    if request[kind] ~= nil then
      if type(request[kind]) ~= 'boolean' then return nil, invalid_lock(kind, 'true or false') end
      if request[kind] == true and not held[kind] then return nil, permission_widening(kind) end
      locks[kind] = request[kind] == true
    end
  end
  return locks
end

-- One value of a lock set: the explicit lock when it names the kind, else the preset's saved value.
function M.locked(locks, preset, kind)
  if type(locks) == 'table' and locks[kind] ~= nil then return locks[kind] end
  return type(preset) == 'table' and preset[kind] == true
end

local function approved_model(profile, requested, caller_model)
  if not requested or requested == "" then return true, nil end
  if requested == caller_model then return true, nil end
  for _, name in ipairs(profile.approved_models or {}) do
    if name == requested then return true, nil end
  end
  for _, name in ipairs(split_list(host.getenv("WASM_AGENT_SUBAGENT_MODELS"))) do
    if name == requested then return true, nil end
  end
  return false, "model_not_approved:" .. tostring(requested)
end

local function approved_reasoning(model, requested)
  if not requested or requested == "" or requested == "provider" then return true, nil end
  local reasoning = provider.reasoning(model)
  -- A model with no reasoning levels ignores the field; an explicit level for it
  -- is a request the provider cannot honour, so it is refused rather than dropped.
  if not reasoning.supported then return false, "reasoning_not_supported:" .. tostring(requested) end
  for _, level in ipairs(reasoning.levels or {}) do
    if level == requested then return true, nil end
  end
  return false, "reasoning_not_approved:" .. tostring(requested)
end

-- The profile of a route a child may be placed on: the active one, or another route this node has a
-- credential for. A child on its own route is its own SESSION's selection (lua/core/state.lua), so
-- neither the caller's session nor the node default moves - which is what the old refusal protected.
local function route_profile(route)
  local active = provider.active()
  if route == nil or route == "" or route == active.id then return active end
  for _, item in ipairs(provider.providers and provider.providers() or {}) do
    if item.id == route and (item.base_url or "") ~= "" and (item.api_key or "") ~= "" then return item end
  end
  return nil
end

-- Resolve omissions before placement serializes the request. This is also the
-- local admission rule; placement must never turn parent inheritance into an override.
function M.selection(args, ctx, profile)
  local caller_model = ctx.model
  if caller_model == nil or caller_model == "" then caller_model = provider.settings().model end
  local function choose(value, default, fallback)
    if value == nil or value == "" then value = default end
    if value == nil or value == "" then value = fallback end
    return value
  end
  local model = choose(args.model, profile.model, caller_model)
  local ok, problem = approved_model(profile, model, caller_model)
  if not ok then return nil, problem end
  local route = choose(args.provider, profile.provider, provider.active().id)
  -- Providers are configured routes, not delegable capabilities: a route with no credential here is
  -- refused, and nothing is substituted. The node's own route is never changed to satisfy a child.
  local placed_on = route_profile(route)
  if not placed_on then return nil, "provider_route_unavailable:" .. tostring(route) end
  problem = provider.unservable(model, placed_on)
  if problem then return nil, problem end
  local reasoning = choose(args.reasoning, profile.reasoning, ctx.reasoning)
  ok, problem = approved_reasoning(model, reasoning)
  if not ok then return nil, problem end
  return {model=model, reasoning=reasoning, provider=route}
end

local function derive_ctx(ctx)
  ctx = ctx or {}
  local role = tostring(ctx.role or "master")
  -- A child caller is detected by the profile snapshot the agent carries, never
  -- by anything the request said; depth therefore cannot be spoofed upward.
  local depth = 1
  if ctx.subagent then
    depth = (tonumber(ctx.subagent.depth) or 1) + 1
  end
  return {
    user_id = tostring(ctx.user_id or "master"),
    role = role,
    session_id = tostring(ctx.session_id or ""),
    run_id = tostring(ctx.run_id or ""),
    node_id = tostring(ctx.node_id or ""),
    subagent = ctx.subagent,
    depth = depth,
    ceiling = ctx.ceiling or ceiling_for(role),
    -- The caller's *actual* model/reasoning, so inheritance means the model that
    -- run is using and not merely whatever is configured globally.
    model = ctx.model,
    reasoning = ctx.reasoning,
    remote = ctx.remote,
    run_origin = (json.decode(host.runtime_info()) or {}).run_origin,
    placement = ctx.placement,
  }
end

local function truthy_limits(profile)
  -- Copy every declared limit: the child loop enforces the generic budgets, and a
  -- specialist profile may read its own. A dropped field is a budget that silently does not apply.
  local limits = {}
  for key, value in pairs(profile.limits or {}) do limits[key] = value end
  return limits
end

-- Bound a caller-supplied text or table. A table is JSON-encoded (never
-- `tostring`, which yields "table: 0x..."), and both shapes are clipped inside
-- the profile's prompt budget with an explicit marker.
local function bounded_text(value, maximum)
  maximum = tonumber(maximum) or 262144
  local text
  if value == nil then
    text = ""
  elseif type(value) == "table" then
    local ok, encoded = pcall(json.encode, value)
    text = ok and encoded or "{}"
  else
    text = tostring(value)
  end
  if #text > maximum then
    local marker = "\n[truncated: input exceeded the profile's prompt budget]"
    text = text:sub(1, math.max(0, maximum - #marker)) .. marker
  end
  return text
end

-- Start one child. Ownership, depth and the allowed set are derived here; the
-- caller supplies only the task, an optional profile, and approved overrides.
-- THE SESSION'S SLOTS (lua/core/tool_policy.lua, `subagent.top.limit`): how many children one top-level
-- session may have running at once. A start from a script and a direct start draw on the same count, and
-- a child counts until it is settled - one in state `unknown` keeps its slot, because it may be running.
-- A reservation holds a slot from the guard to the admission, so two starts racing between the read and
-- host.subagent("start") cannot both pass; one older than SLOT_RESERVE_S is a start that died mid-way.
local SLOT_RESERVE_S = 120
local function slot_key(sid) return 'subagent-slots:' .. sid end
local function slot_reservations(sid, now)
  local ok, value = pcall(json.decode, memory.meta_get(slot_key(sid)) or '[]')
  local held = {}
  -- Each reservation is {id, at}: released by its id, because a clock reading does not survive a JSON round
  -- trip digit for digit (measured: an exact-match release left the slot held).
  for _, entry in ipairs(ok and type(value) == 'table' and value or {}) do
    if type(entry) == 'table' and type(entry.id) == 'string' and type(entry.at) == 'number'
        and now - entry.at < SLOT_RESERVE_S then held[#held + 1] = entry end
  end
  return held
end
-- THE CHILD'S STATE IS ON ITS SESSION ROW (subagent redesign phase 1, lua/core/child_state.lua). Loaded lazily: the
-- control facade is the reader, and a caller that never asks about a child never pays for it.
local child_state_module
local function child_state()
  child_state_module = child_state_module or dofile('lua/core/child_state.lua')
  return child_state_module
end
M.child_state = child_state

-- The session's live children: the ones this process's runtime executes, and - from the session rows - the ones
-- another process executes (a CLI child is a slot of its parent in `wa serve` too). A row is reaped before it is
-- counted, so a child whose host process is gone frees its slot as `lost`; the runtime's own `unknown` (a record
-- another boot left) holds no slot by itself - only its row can say it is still running somewhere.
local function running_children(ctx, sid)
  local listed = json.decode(host.subagent("list", json.encode({ owner_user = ctx.user_id, session = sid })))
  local ids, known = {}, {}
  for _, task in ipairs(type(listed) == 'table' and type(listed.subagents) == 'table' and listed.subagents or {}) do
    local id = tostring(task.subagent_id or task.task_id or '?')
    if task.state ~= 'unknown' then known[id] = true end
    if task.settled ~= true and tostring(task.parent_session_id or '') == sid then
      -- A SETTLED ROW FREES THE SLOT even when this runtime's map still reads the task unsettled (14/12: the guard
      -- counted children whose cancel never took effect in the map). The session row is the one truth.
      local rok, row = pcall(child_state().row, id)
      if not (rok and row and child_state().SETTLED[tostring(row.state or '')]) then ids[#ids + 1] = id end
    end
  end
  local ok, rows = pcall(function() return child_state().live_children(sid) end)
  if ok then
    for _, id in ipairs(rows) do
      if not known[id] then ids[#ids + 1] = id end
    end
  else
    pcall(host.log, 'subagent slots: session rows unreadable: ' .. tostring(rows))
  end
  return ids
end

-- WHO A CALL MAY REACH (session-control B, Victor 16/12: "a top-level session should have complete control of any
-- subagent from other sessions ... it can freely send message to it, read its doings. if it wants to own it, it can").
-- A TOP-LEVEL caller - a session of a master user on the master node, not a child run and not a peer - reads, awaits,
-- messages and steers ANY child of its user on this node; the runtime is told so with `scope:"node"`
-- (rust/wa-capabilities/src/subagents.rs `reach`, which never widens a child's own thread). A child keeps its
-- descendants-only scope, and a caller that names no session keeps the user scope it always had. Reports, the one
-- delivery and `cancel` stay with the child's own tree (`owns`); `adopt` is how another session takes them.
local function top_level(ctx)
  return type(ctx) == 'table' and not ctx.subagent and not ctx.remote and tostring(ctx.session_id or '') ~= ''
    and users.is_master(ctx.role) and nodes.is_master()
end
-- The caller a session-row read is scoped to: '' (every child of the user) for a top-level caller.
local function reach(ctx) if top_level(ctx) then return '' end return ctx.session_id end
-- One runtime call's identity: the owner, the session asking and, for a top-level caller, its node-wide reach.
local function native(ctx, fields)
  local call = { owner_user = ctx.user_id, session = ctx.session_id }
  if top_level(ctx) then call.scope = 'node' end
  for key, value in pairs(fields or {}) do call[key] = value end
  return call
end
-- WHO THE PARENT IS has one owner: the child's session row (child_state.reparent is its one compare-and-set). A
-- runtime that did not make the adoption - `wa subagent adopt` runs in the CLI, the child in `wa serve` - still names the
-- old parent; the first read of the child here brings it in step, so its next turn, its watch and its await follow
-- the row. Answers the row (nil for a child that has none: a placed or peer task, or a fixture).
local function follow_row(view, ctx)
  if type(view) ~= 'table' or not view.subagent_id or tostring(view.session_id or '') == '' then return nil end
  local ok, row = pcall(function() return child_state().row_by_session(tostring(view.session_id)) end)
  if not ok or type(row) ~= 'table' then return nil end
  local parent = tostring(row.parent_session_id or '')
  if parent ~= '' and parent ~= tostring(view.parent_session_id or '') then
    pcall(host.subagent, 'reparent', json.encode({ owner_user = ctx.user_id, id = view.subagent_id, parent_session_id = parent }))
    view.parent_session_id = parent
  end
  return row
end
-- Is the caller this child's parent, or an ancestor of it - the tree its report, its delivery and its cancel belong to?
local function owns(view, ctx)
  local sid = tostring(ctx.session_id or '')
  if sid == '' or type(view) ~= 'table' then return true end
  if tostring(view.parent_session_id or '') == sid then return true end
  local ok, row = pcall(function() return child_state().row_by_session(tostring(view.session_id or '')) end)
  return ok and row ~= nil and child_state().in_tree(row, ctx.user_id, sid) == true
end
-- A NOTE IN ANOTHER SESSION, without a turn (lua/core/session_inbox.lua `note`, branch change/session-note, A1 of this
-- batch). Until A1 is on main the module has no `note`, and this is the one place that asks; it answers nil then.
local function inbox_note(session_id, text, by, label)
  if tostring(session_id or '') == '' then return nil end
  local ok, inbox = pcall(dofile, 'lua/core/session_inbox.lua')
  if not ok or type(inbox) ~= 'table' then return nil end
  if inbox.note then
    local wrote, receipt = pcall(inbox.note, session_id, text, { by = by, label = label })
    if wrote then return receipt or true end
  end
  return nil
end
-- The ONE note a write by a session that is not the child's parent leaves that parent.
local function note_parent(receipt, ctx, verb)
  return inbox_note(receipt.parent_session_id, string.format('session %s %s your child %s', tostring(ctx.session_id),
    verb, tostring(receipt.subagent_id)), ctx.session_id, 'Child')
end
local ADOPTED_NOTE = 'Another session adopted this child while you waited: its report goes to that session only. This is not a failure; nothing was cancelled or replayed.'

-- WHAT THE ROW SAYS when this process's runtime does not hold the task (another process started it) or holds only a
-- record another boot left (`unknown`, never a model-facing state). Status/result/await/cancel answer from the row;
-- an await or a result that returns a SETTLED child claims its delivery (the one compare-and-set on
-- `delivered_at`), so the completion outbox does not tell the parent a second time.
local function claim(view, via)
  if type(view) ~= 'table' or view.settled ~= true or not view.subagent_id then return view end
  local ok, claimed, row = pcall(function() return child_state().claim_delivery(view.subagent_id, via) end)
  if ok and row then
    view.delivered_at = tonumber(row.delivered_at)
    view.delivered_via = row.delivered_via ~= '' and row.delivered_via or nil
    view.delivery_claimed = claimed == true
  end
  return view
end
local function never_unknown(view)
  if type(view) == 'table' and view.state == 'unknown' then
    view.state = 'lost'
    view.settled = true
    view.error = view.error or 'lost: this runtime holds only a record another boot left unsettled, and no session row says it is still running'
  end
  return view
end
local function from_row(action, id, result, ctx, wait_ms)
  local foreign = type(result) ~= 'table' or result.error == 'unknown_subagent' or result.state == 'unknown'
  if not foreign then
    local sid = tostring(ctx.session_id or '')
    local said_mine = sid ~= '' and tostring(result.parent_session_id or '') == sid
    follow_row(result, ctx)
    -- The runtime said "yours" and the row says another session adopted it: the wait answers adopted, nothing claimed.
    if action == 'await' and said_mine and tostring(result.parent_session_id or '') ~= sid and result.state ~= 'adopted' then
      result.state, result.by, result.note, result.result = 'adopted', result.parent_session_id, ADOPTED_NOTE, nil
      return result
    end
    -- A reader outside the child's tree (free access) never claims the delivery: the report stays its parent's.
    if (action == 'await' or action == 'result') and owns(result, ctx) then return claim(result, action) end
    return result
  end
  local cs = child_state()
  local ok, row = pcall(cs.row, tostring(id or ''))
  if not ok or not row or not cs.in_tree(row, ctx.user_id, reach(ctx)) then return never_unknown(result) end
  row = cs.reap(row)
  if action == 'events' then return result end
  if action == 'await' then
    local started = tonumber(host.now()) or 0
    local limit = math.min(tonumber(wait_ms) or 60000, 600000) / 1000
    local sid = tostring(ctx.session_id or '')
    local was_parent = sid ~= '' and tostring(row.parent_session_id or '') == sid
    while not cs.SETTLED[tostring(row.state or '')] and row.state ~= 'paused' do
      -- An adoption while the parent waits answers now (the runtime's own await does the same).
      if was_parent and tostring(row.parent_session_id or '') ~= sid then
        local view = cs.view(row, false)
        view.state, view.by, view.note = 'adopted', row.parent_session_id, ADOPTED_NOTE
        return view
      end
      local cancelled = false
      if host.run_cancelled then
        local cok, raw = pcall(host.run_cancelled)
        cancelled = cok and type(raw) == 'string' and (json.decode(raw) or {}).cancelled == true
      end
      local elapsed = (tonumber(host.now()) or 0) - started
      if cancelled or elapsed >= limit then
        local view = cs.view(row, false)
        view.waited_ms = math.floor(elapsed * 1000)
        view.deferred, view.bounded = true, true
        if cancelled then
          view.outcome, view.error = 'still_running', 'await_interrupted'
          view.note = 'The wait was interrupted by this run\'s cancellation; the child runs in another process and was not cancelled. Do not start it again.'
        else
          view.wait_ms = math.floor(limit * 1000)
          view.note = 'Still running (in another process) after the bounded wait. This is a deferred receipt, not failure and never permission to start it again; collect it later with status/result or from the completion notice.'
        end
        return view
      end
      pcall(host.sleep, 250)
      row = cs.reap(cs.row(tostring(id)) or row)
    end
  end
  if action == 'cancel' and not cs.SETTLED[tostring(row.state or '')] then
    return { error = 'subagent_runs_in_another_process', effect = 'none', subagent_id = row.child_id,
      session_id = row.id, state = row.state, host_pid = tonumber(row.host_pid),
      note = 'This child is executed by another process (pid ' .. tostring(row.host_pid) .. '); only that process can cancel it.' }
  end
  local view = cs.view(row, action ~= 'status' and action ~= 'cancel')
  if (action == 'await' or action == 'result') and owns(view, ctx) then claim(view, action) end
  return view
end
M.from_row = from_row

-- The runtime's list, with every child the session rows know and this process's runtime does not.
local function merge_list(listed, ctx)
  if type(listed) ~= 'table' or type(listed.subagents) ~= 'table' then return listed end
  local cs = child_state()
  local seen, out = {}, {}
  for _, task in ipairs(listed.subagents) do
    local id = tostring(task.subagent_id or '')
    if task.state == 'unknown' then
      local ok, row = pcall(cs.row, id)
      if ok and row and cs.in_tree(row, ctx.user_id, reach(ctx)) then task = cs.view((cs.reap(row)), false) else task = never_unknown(task) end
    end
    seen[id] = true
    out[#out + 1] = task
  end
  local ok, rows = pcall(cs.list, ctx.user_id, reach(ctx))
  if ok then
    for _, view in ipairs(rows) do
      if not seen[tostring(view.subagent_id)] then out[#out + 1] = view end
    end
  end
  table.sort(out, function(a, b) return (tonumber(a.created_at) or 0) > (tonumber(b.created_at) or 0) end)
  listed.subagents, listed.count = out, #out
  return listed
end
-- nil when a slot is free (and, with `reserve`, the reservation's stamp); the refusal when none is.
function M.slot_guard(ctx, reserve)
  -- A child that may spawn counts against ITS OWN session's slots (decision 1's cap on a blow-up); a child
  -- that may not spawn never reaches here, and a remote or placed caller was never counted.
  if (ctx.subagent and ctx.subagent.may_spawn ~= true) or ctx.remote then return nil end
  local sid = tostring(ctx.session_id or '')
  if sid == '' then return nil end
  local limit = tool_policy.limit('subagent')
  if not limit then return nil end
  local now = tonumber(host.now()) or 0
  local ids = running_children(ctx, sid)
  local held = slot_reservations(sid, now)
  if #ids + #held >= limit then
    for _ = 1, #held do ids[#ids + 1] = 'a start being admitted' end
    return { error = 'subagent_session_limit: this session may run ' .. limit .. ' child at a time and '
        .. (#ids) .. ' is running (' .. table.concat(ids, ', ') .. '); await, cancel or reconcile it first',
      effect = 'none', not_started = true, limit = limit, running = ids }
  end
  if reserve then
    local id = host.uuid()
    held[#held + 1] = { id = id, at = now }
    memory.meta_set(slot_key(sid), json.encode(held))
    return nil, id
  end
  return nil
end
function M.slot_release(ctx, id)
  local sid = tostring(ctx.session_id or '')
  if sid == '' or not id then return end
  pcall(memory.transaction, function()
    local held = slot_reservations(sid, tonumber(host.now()) or 0)
    for index, entry in ipairs(held) do
      if entry.id == id then table.remove(held, index) break end
    end
    memory.meta_set(slot_key(sid), json.encode(held))
  end)
end

-- THE PREDECESSOR A REPLACEMENT CHILD CONTINUES (factory-boring item 33). `continue_from` names it by subagent id or
-- child session id, `worktree` by the tree it was bound to; either way it must be THIS session's own child, settled
-- (a running one still writes there), and no live sibling may hold the same tree - two writers in one checkout is the
-- conflict a worktree exists to prevent. Read before any shell is written, so a refusal leaves nothing behind.
--
-- A TREE THAT IS NOT THE DIRECT PREDECESSOR'S (15/12: three children were told in their prompt to work in an existing
-- worktree, were bound to a fresh one, and fell back to bash or committed on the wrong branch). `worktree=<path>` alone
-- also adopts a tree some other session of the same user was bound to, under one rule: EVERY session bound to it is
-- settled (a child settled, any other session ended). The newest one that still holds it allocated is the binding
-- inherited; a live holder, or a tree no session was bound to, is refused naming that rule.
local function holder_live(cs, row)
  if tostring(row.kind or '') == 'child' then
    local current = cs.reap(row) or row
    local state = tostring(current.state or '')
    return not cs.SETTLED[state], state ~= '' and state or 'unsettled'
  end
  local ended = tonumber(row.ended_at or 0) or 0
  return ended <= 0, ended > 0 and 'ended' or 'open'
end
local function live_holder(cs, ctx, tree, except)
  for _, held in ipairs(cs.tree_sessions(ctx.user_id, tree)) do
    if tostring(held.id) ~= tostring(except or '') then
      local live, state = holder_live(cs, held)
      if live then return held, state end
    end
  end
end
local function adoptable_tree(cs, ctx, tree)
  local holders = cs.tree_sessions(ctx.user_id, tree)
  if #holders == 0 then
    return nil, { error = 'continue_from_unknown', effect = 'none', not_started = true, detail = 'no session of yours was bound to '
      .. tree .. ': worktree= takes the tree of a settled child of this session, or of a settled session no live session holds'
      .. ' (a checkout no wa session was bound to cannot be adopted; start the child without worktree= instead)' }
  end
  local owner
  for _, held in ipairs(holders) do
    local live, state = holder_live(cs, held)
    if live then
      return nil, { error = 'continue_from_worktree_in_use', effect = 'none', not_started = true, detail = 'the live session '
        .. tostring(held.child_id ~= nil and held.child_id ~= '' and held.child_id or held.id) .. ' (' .. tostring(held.id) .. ', ' .. state
        .. ') is bound to ' .. tree .. '; worktree= adopts a tree only when every session bound to it is settled - two writers never share one tree' }
    end
    if not owner and tostring(held.workspace_state or '') == 'allocated' then owner = held end
  end
  if not owner then
    return nil, { error = 'continue_from_no_worktree', effect = 'none', not_started = true, detail = 'every session bound to ' .. tree
      .. ' is settled, but none still holds it allocated (released or failed); start the child without worktree= instead' }
  end
  return owner
end

local function predecessor_of(args, ctx)
  local named = tostring(args.continue_from or '')
  local tree = tostring(args.worktree or ''):gsub('[/\\]+$', '')
  local cs = child_state()
  local row = cs.own_child(ctx.session_id, ctx.user_id, named, tree)
  if not row and named == '' and tree ~= '' then return adoptable_tree(cs, ctx, tree) end
  if not row then
    return nil, { error = 'continue_from_unknown', effect = 'none', not_started = true, detail = 'no child of this session matches continue_from/worktree' }
  end
  row = cs.reap(row) or row
  if not cs.SETTLED[tostring(row.state or '')] then
    return nil, { error = 'continue_from_running', effect = 'none', not_started = true, detail = 'the predecessor ' .. tostring(row.child_id) .. ' is ' .. tostring(row.state)
      .. '; await or cancel it first - two children never write one worktree' }
  end
  local bound = tostring(row.worktree or '')
  if bound == '' then return nil, { error = 'continue_from_no_worktree', effect = 'none', not_started = true, detail = 'the predecessor holds no worktree to continue in' } end
  for _, id in ipairs(cs.live_children(tostring(ctx.session_id or ''))) do
    local live = cs.row(id)
    if live and tostring(live.worktree or '') == bound then
      return nil, { error = 'continue_from_worktree_in_use', effect = 'none', not_started = true, detail = 'the live child ' .. id .. ' is already bound to ' .. bound }
    end
  end
  local other, other_state = live_holder(cs, ctx, bound, row.id)
  if other then
    return nil, { error = 'continue_from_worktree_in_use', effect = 'none', not_started = true, detail = 'the live session ' .. tostring(other.id)
      .. ' (' .. tostring(other_state) .. ') is already bound to ' .. bound }
  end
  return row
end
M.predecessor_of = predecessor_of

function M.start(args, ctx)
  args = args or {}
  ctx = derive_ctx(ctx)
  -- NESTING IS A LOCK (GOAL "Decisions" 1). A child may start a session only when its own locks hold
  -- may_spawn, granted by a parent that held it; the depth cap M.resolve applies still bounds how far the
  -- chain goes, so a granted may_spawn buys one more level and never an unbounded tree.
  if ctx.subagent and ctx.subagent.may_spawn ~= true then
    local message = 'this session is a child and its locks do not hold may_spawn, so it may not start another session.'
    return { error = "may_spawn_not_held", effect = "none", not_started = true, message = message, note = message,
      fix = 'do the work in this session; only a parent that holds may_spawn can grant it, in the child locks.' }
  end
  if not ctx.subagent and not ctx.remote and not ctx.placement and args.profile~='orchestration-worker' then
    local fleet = dofile("lua/core/orchestrator.lua")
    if fleet.enabled(ctx.user_id) then return fleet.enqueue(args, ctx) end
  end
  local raw_prompt = tostring(args.prompt or "")
  if raw_prompt == "" then return { error = "prompt_required" } end
  local profile_id = tostring(args.profile or "explore")
  if profile_id=='orchestration-worker' and (ctx.remote or not dofile('lua/core/orchestration_mode.lua').read(ctx.session_id).enabled) then
    return {error='orchestration_mode_not_enabled',not_started=true}
  end
  local profile, refusal, detail = M.resolve(profile_id, ctx)
  if not profile then
    local out = { error = refusal }
    if detail then for key, value in pairs(detail) do out[key] = value end end
    return out
  end

  -- THE LOCKS (spawn(prompt, locks)). The profile is the PRESET - a resolved profile is what that id is
  -- worth to THIS caller - and the explicit locks may only narrow it. A request that widens what the caller
  -- holds, or names something the preset does not save, is refused here, before a child session exists.
  local held = M.holds(ctx)
  local preset = M.preset(profile, held)
  local locks, lock_refusal = M.narrow(args.locks, ctx, preset)
  if not locks then return lock_refusal end
  -- THE CHILD'S AUTHORITY IS THE INTERSECTION, NEVER THE UNION: what this caller holds, AND what an explicit
  -- `tools` lock names (a name outside the preset was refused above, so a lock cannot empty the set either).
  -- For a top-level session `held.tools` is the catalogue M.resolve checked the profile against, so this is a
  -- no-op; for a SPAWNING CHILD it is the clamp that stops it handing out a preset (a shell, a landing) it
  -- does not have itself - a preset is data, and nothing a profile saves outlives what the caller holds.
  do
    local locked = locks.tools and set_of_list(locks.tools) or nil
    local kept_tools, kept_set = {}, {}
    for _, name in ipairs(profile.allowed_tools) do
      if held.tools[name] and (locked == nil or locked[name]) then
        kept_tools[#kept_tools + 1] = name
        kept_set[name] = true
      end
    end
    profile.allowed_tools, profile.allowed = kept_tools, kept_set
  end
  -- may_land / may_spawn: the lock's own value, else the preset's (already clamped against the caller).
  local may_land = M.locked(locks, preset, 'may_land')
  local may_spawn = M.locked(locks, preset, 'may_spawn')
  -- The law's two locks (docs/EVOLUTION-PLAN.md section 1): false unless this parent granted them here.
  local build = M.locked(locks, preset, 'build')
  local steer = M.locked(locks, preset, 'steer')
  -- `spawn` travels with may_spawn: a child that may not spawn keeps no door to it, even when the preset
  -- or the lock named the tool.
  if not may_spawn then
    local kept_tools, kept_set = {}, {}
    for _, name in ipairs(profile.allowed_tools) do
      if name ~= 'spawn' then kept_tools[#kept_tools + 1] = name; kept_set[name] = true end
    end
    profile.allowed_tools, profile.allowed = kept_tools, kept_set
  end
  -- A budget lock can only come DOWN from the preset's own numbers, and a model lock is the model the child
  -- runs on: M.selection below still applies its approved-model rule to that same name.
  if locks.budget then
    local limits_now = profile.limits or {}
    if locks.budget.time_seconds then
      local own = tonumber(limits_now.timeout_seconds)
      if not own or own <= 0 or locks.budget.time_seconds <= own then limits_now.timeout_seconds = locks.budget.time_seconds end
    end
    if locks.budget.tokens then
      local own = tonumber(limits_now.max_tokens)
      if not own or own <= 0 or locks.budget.tokens <= own then limits_now.max_tokens = locks.budget.tokens end
    end
    if locks.budget.model then
      local with_model = {}
      for key, value in pairs(args) do with_model[key] = value end
      with_model.model = locks.budget.model
      args = with_model
    end
    profile.limits = limits_now
  end

  local selected, selection_error = M.selection(args, ctx, profile)
  if not selected then return { error = selection_error } end
  local effective_model = selected.model
  -- Policy says whether this model may be delegated; the provider says whether this route can
  -- run it at all, and that has to be asked before a session and a worktree exist for a pair
  -- that cannot run. The request path refuses the same pair at the first call, but by then the
  -- child has a session, a workspace and a thread to retire - which is how `task-worker`'s
  -- `gpt-6-luna` died on the opencode-go route in 0.67s with zero tool calls. Same predicate,
  -- earlier place, so there is one rule and two gates rather than two rules.
  local unservable = provider.unservable(effective_model, route_profile(selected.provider))
  if unservable then return { error = unservable, model = effective_model } end
  local reasoning = selected.reasoning
  local limits = truthy_limits(profile)
  -- Bound the task and its context before a child session or a native thread is
  -- created, so an oversized payload is refused rather than queued.
  local prompt = bounded_text(raw_prompt, limits.max_prompt_bytes)
  local context = bounded_text(args.context, limits.max_prompt_bytes)
  -- A dollar cap is only meaningful when the model's rates are known. Fail
  -- closed: an unpriceable model cannot promise a dollar bound.
  if limits.max_cost_usd and not provider.rates(effective_model) then
    return { error = "cost_budget_requires_rates", model = effective_model }
  end

  local idempotency = tostring(args.idempotency_key or "")
  if idempotency == "" and args.delivery_id and tostring(args.delivery_id) ~= "" then
    idempotency = "delivery:" .. tostring(args.delivery_id)
  end
  if idempotency ~= "" then
    local existing = json.decode(host.subagent("resolve", json.encode({
      owner_user = ctx.user_id, idempotency_key = idempotency })))
    if type(existing) == "table" and existing.subagent_id then
      existing.deduplicated = true
      dofile('lua/core/completions.lua').watch(existing.subagent_id,{user_id=ctx.user_id,role=ctx.role,remote=ctx.remote,session_id=existing.parent_session_id})
      return existing
    end
  end
  -- The session's slots, read before anything is written: a full session is refused without a shell.
  do
    local full = M.slot_guard(ctx, false)
    if full then return full end
  end

  local initial_text = prompt
  if context ~= "" then initial_text = initial_text .. "\n\nContext:\n" .. context end
  -- ONE path (Victor 21/11): a child acts through the same door as its parent - the run tool - so the
  -- estimate is made for that door and the spec carries it.
  local parent_mode = 'native'
  local parent_decided = true
  local estimated = agentlib.subagent_initial_tokens({
    id = profile.id, allowed = profile.allowed, allowed_tools = profile.allowed_tools,
    instructions = profile.instructions, limits = limits,
    raw_mode = parent_mode, raw_decided = parent_decided,
  }, ctx.role, initial_text)
  if limits.max_tokens and estimated >= limits.max_tokens then
    return { error = "subagent_token_budget: initial prompt exceeds max_tokens before admission",
      estimated_prompt_tokens = estimated, max_tokens = limits.max_tokens, model = effective_model,
      note = "No child session or provider call was started; choose a larger approved budget or shorten the task/context." }
  end

  -- A destination that cannot fork a workspace refuses *before* it creates the child's session.
  -- Measured: an empty, already-ended session row per refused attempt, one every ~2.5s, because the
  -- attempt ended after the shell existed - the shell outlived the attempt on the node that refused
  -- it. The preflight is the same decision `ensure` makes, taken where nothing has been written yet.
  local needs_workspace = workspaces.requires_write_tools(profile.allowed_tools)
  local predecessor
  if tostring(args.continue_from or '') ~= '' or tostring(args.worktree or '') ~= '' then
    if not needs_workspace then
      return { error = 'continue_from_needs_write_tools', effect = 'none', not_started = true,
        detail = 'only a child whose profile can write is bound to a worktree; this one reads where it runs' }
    end
    local found, refusal = predecessor_of(args, ctx)
    if not found then return refusal end
    predecessor = found
  end
  if needs_workspace and not predecessor then
    local source, source_refusal = workspaces.preflight_source(memory, ctx.session_id, ctx.user_id, ctx.node_id)
    if not source then
      return { error = workspaces.refusal_code(source_refusal), detail = source_refusal, not_started = true }
    end
  end
  local session_id
  -- One shell per *request*, not one per attempt. The coordinator retries a dispatch with the same
  -- idempotency key, and the runtime's own dedupe cannot help before admission: `resolve` answers
  -- `found:false` for a key nothing was admitted for, so a destination that refuses at admission
  -- (a full node, a runtime that is not up) would write a fresh child session and a fresh worktree on
  -- every retry - measured: one empty, already-ended shell per attempt, ~840 in forty minutes, and a
  -- git worktree to go with each. The derived id makes the next attempt find the shell the first one
  -- wrote and reuse its checkout, so a retry has the same effect as the attempt before it.
  local shell_id = idempotency ~= "" and ("child:" .. idempotency) or nil
  local shell = shell_id and memory.session(shell_id) or nil
  if shell then
    -- A key is a name, not a capability: a reused shell must belong to the same caller, node and
    -- parent, or the request is refused rather than run in someone else's thread.
    if tostring(shell.user_id or "") ~= ctx.user_id or tostring(shell.node_id or "") ~= ctx.node_id
        or tostring(shell.parent_session_id or "") ~= tostring(ctx.session_id or "") then
      return { error = "idempotency_key_conflict", not_started = true,
        detail = "this idempotency key names a child session of another caller, node or parent" }
    end
    if shell.ended_at then
      -- A refusal that ended the request retired this session, so there is no live thread here to
      -- run in: reopening it would be a child running under a session that says it is over.
      return { error = "idempotency_key_retired", not_started = true,
        detail = "the child session this key names was ended by a refusal; send the task under a new key" }
    end
    session_id = shell_id
  else
    session_id = memory.start_session(ctx.node_id, "subagent", {
      id = shell_id,
      user_id = ctx.user_id,
      node_id = ctx.node_id,
      title = tostring(args.title or prompt):gsub('%s+',' '):sub(1,100),
      parent_session_id = ctx.session_id,
      workspace_required = needs_workspace,
    })
  end
  -- A CHILD OF A DEV SESSION IS DEV and is told the same block (docs/EVOLUTION-PLAN.md section 3). It rides
  -- the child's OWN transcript as one appended row, and nothing here writes this node's default: the default
  -- is the operator's act on this node (section 1's law - one step down, never sideways).
  pcall(function()
    dofile('lua/core/dev_mode.lua').child(session_id, ctx.session_id, { role = ctx.role, user_id = ctx.user_id })
  end)
  local workspace
  if predecessor then
    workspace, detail = workspaces.inherit(memory, session_id, predecessor.id)
  elseif needs_workspace then
    workspace, detail = workspaces.ensure(memory, session_id, ctx.session_id,
      {orchestration_owner = may_land == true and dofile('lua/core/orchestration_mode.lua').read(ctx.session_id).enabled})
  end
  if needs_workspace then
    if not workspace then
      pcall(memory.finish_session, session_id)
      -- The refusal keeps its own code (and its sentence in `detail`) so a coordinator can act on
      -- the reason instead of on "allocation failed": `workspace_source_dirty` and
      -- `workspace_destination_source_missing` call for different next steps.
      return { error = workspaces.refusal_code(detail), detail = detail, session_id = session_id,
        not_started = true, workspace = memory.session_workspace(session_id) }
    end
  end
  local spec = {
    -- Generated here, never taken from the caller: the id is a path component and
    -- a caller-supplied one would be a traversal and a collision with an existing
    -- child. The acceptance contract accepts `subagent_id` as an *output* only.
    id = host.uuid(),
    session_id = session_id,
    profile = profile.id,
    prompt = prompt,
    title = tostring(args.title or prompt):gsub('%s+',' '):sub(1,100),
    context = context,
    instructions = profile.instructions,
    allowed_tools = profile.allowed_tools,
    limits = limits,
    model = effective_model,
    reasoning = reasoning,
    provider = selected.provider,
    owner_user = ctx.user_id,
    parent_session_id = ctx.session_id,
    -- Derived from the authenticated context, not from the body: a caller cannot
    -- name the run a child is filed under.
    parent_run_id = ctx.run_id,
    run_origin = ctx.run_origin,
    node_id = ctx.node_id,
    event_node_id = (nodes.identity() or {}).node_id,
    role = ctx.role,
    depth = ctx.depth,
    timeout_seconds = limits.timeout_seconds,
    idempotency_key = idempotency,
    resources = profile.resources,
    -- The parent's recorded raw-code mode (rel review r3, item 1). It rides the durable spec, so the
    -- child reads the door its parent froze rather than whatever the node's switch says when the
    -- child's own interpreter starts.
    raw_mode = parent_mode, raw_decided = parent_decided,
    admission_limit = ctx.placement and ctx.placement.max_tasks,
    -- THE CHILD'S LOCKS travel on the durable spec, so the child reads the set its parent granted rather
    -- than anything it can derive for itself (wa_subagent_run below puts them on its own ctx).
    may_land = may_land == true or nil,
    may_spawn = may_spawn == true or nil,
    -- The grant rides the durable spec, so the child's own shell reads what its parent wrote rather than
    -- anything it could derive for itself, and the runtime parses it into the shell's environment.
    build = build == true or nil,
    steer = steer == true or nil,
    paths = locks.paths or preset.paths or nil,
    nodes = locks.nodes or preset.nodes or nil,
    locks = locks,
  }
  -- THE TURN'S INPUT GOES ON THE ROW BEFORE THE RUNTIME IS ASKED (subagent redesign step 5). What the child
  -- is asked to do and what it may do - the prompt, the context, the resolved profile and its tool set, the
  -- limits, the model and the locks - used to live only in the runtime's own record.json, written by the Rust
  -- Manager, so a process that was not that runtime could see a child's state (phase 1 put its lifecycle on the
  -- row) and never its task. `lua/core/child_state.lua`'s set_spec/spec/claim/settle put the input and the
  -- settlement there too, and `wa_subagent_run` below builds the turn from it.
  -- A failure here is said out loud and never fatal: the runtime's record still carries the spec, and the turn
  -- falls back to the receipt it is handed when the row has none.
  do
    local wrote_ok, wrote = pcall(child_state().set_spec, session_id, spec)
    if not wrote_ok then
      pcall(host.log, 'child spec not written on the session row: ' .. tostring(wrote))
    elseif wrote ~= true then
      pcall(host.log, 'child spec not written on the session row: no row ' .. tostring(session_id))
    end
  end
  -- THE GUARD AND THE CHILD ARE TWO UNITS, deliberately (21/11). They used to be one ledger
  -- transaction wrapped around host.subagent("start"), so a child-process admission happened while
  -- this node held the ledger write lock: the transaction could not commit until another process
  -- answered, so every other writer in the fleet - a turn appending its user message, serve, a
  -- sibling's housekeeping - waited on another process's work. Measured 21/11 on a scratch ledger:
  -- a write lock held by a second process moves a turn's first model call by exactly the hold
  -- (12 s hold -> run/start to model_call/start 12.19 s, the wait named [sql] BEGIN IMMEDIATE).
  -- The guard's read-modify-write is still atomic - that is the part that must not interleave -
  -- and the admission has its own native lock and its own idempotency key: a repeated start with
  -- the same key finds the existing child and answers "deduplicated", which is the case the
  -- two-in-one transaction was there to cover.
  local reserved
  local blocked = memory.transaction(function()
    local held = dofile('lua/core/wave_autoflush.lua').admission_guard(ctx)
    if held then return held end
    -- The authoritative slot check, atomic with its reservation (the early one above only spares a shell).
    local full, at = M.slot_guard(ctx, true)
    reserved = at
    return full
  end)
  if blocked then
    -- A slot refusal comes after the shell was written: a session this attempt created is retired, as an
    -- admission refusal retires it below; a reused shell stays with its key.
    if blocked.not_started and not shell then pcall(memory.finish_session, session_id) end
    return blocked
  end
  local started_ok, started = pcall(host.subagent, "start", json.encode(spec))
  -- Admitted or not, the reservation ends here: an admitted child now holds the slot itself.
  if reserved then M.slot_release(ctx, reserved) end
  if not started_ok then error(started, 0) end
  local receipt = json.decode(started)
  if type(receipt) ~= "table" then return { error = "subagent_runtime_error" } end
  if receipt.error then
    -- Admission failed. A refusal that means "come back later" keeps the shell: the coordinator
    -- retries the same key, and the retry must find this session and this checkout rather than
    -- write another pair. Every other refusal ends the request, and then the shell is retired - it
    -- said why in `workspace_error` and nothing will reuse it.
    if not M.RETRYABLE_ADMISSION[receipt.error] then pcall(memory.finish_session, session_id) end
    return receipt
  end
  if receipt.deduplicated then
    -- The key already owns a run. Only a session *this* attempt created is retired: with a reused
    -- shell it is the admitted run's own session, and closing it would end a live child's thread.
    if not shell then pcall(memory.finish_session, session_id) end
    dofile('lua/core/completions.lua').watch(receipt.subagent_id,{user_id=ctx.user_id,role=ctx.role,remote=ctx.remote,session_id=receipt.parent_session_id})
    return receipt
  end
  receipt.profile = profile.id
  -- THE GRANT IS PRINTED IN THE CHILD'S RECEIPT (docs/EVOLUTION-PLAN.md section 1): an effective lock set,
  -- not the request, so "who allowed this, and who allowed that" always has an answer afterwards.
  receipt.locks = {
    tools = profile.allowed_tools,
    paths = locks.paths or preset.paths,
    nodes = locks.nodes or preset.nodes,
    may_land = may_land == true, may_spawn = may_spawn == true,
    build = build == true, steer = steer == true,
  }
  -- `SubagentStart`: the child is admitted and about to run. A hook cannot change what the child is
  -- (its profile, tools and budget are already pinned by the admission) - it is told, and its
  -- `systemMessage` goes to the node log, because the child has no reader of its own.
  do
    local started = hooks.fire('SubagentStart', { subagent_id = receipt.subagent_id, profile = profile.id,
      session_id = receipt.session_id, parent_session_id = ctx.session_id, prompt_len = #prompt },
      { session_id = receipt.session_id, run_id = ctx.run_id, user_id = ctx.user_id, role = ctx.role,
        subagent = true, cwd = (memory.session_workspace and memory.session_workspace(receipt.session_id)) or nil })
    for _, text in ipairs(started.system_messages) do pcall(host.log, 'subagent start hook: ' .. tostring(text)) end
  end
  dofile('lua/core/completions.lua').watch(receipt.subagent_id,ctx)
  return receipt
end

local function mark_unadmitted(result)
  if type(result) == "table" and result.error and not result.subagent_id then result.not_started = true end
  return result
end

-- ADOPT (session-control B, Victor 16/12: "it can get other sessions' subagent and own it as its new parent so their
-- reports move to it, and a note is left in the old session"). One owner for the model action and `wa subagent adopt`.
-- The session row's compare-and-set decides who owns the child (child_state.reparent: two adopters racing, the first
-- write wins and the second is told the owner); the runtime's copy, the completion outbox and the two notes follow it.
-- The subtree moves with the child, because a grandchild names the child's session and that does not change.
local ADOPT_KEY = 'subagent-adopt:'
local function adopt(args, ctx)
  local id = tostring(args.id or args.subagent_id or '')
  if not top_level(ctx) then
    return { error = 'adopt_requires_top_level_session', effect = 'none', subagent_id = id ~= '' and id or nil,
      note = 'Only a top-level session (a master session on the master node, not a child) may adopt a child; nothing was moved.' }
  end
  if id == '' then return { error = 'subagent_id_required', effect = 'none' } end
  local key = tostring(args.idempotency_key or '')
  if key == '' then
    return { error = 'idempotency_key_required', effect = 'none', subagent_id = id,
      note = 'adopt requires a non-empty idempotency_key; nothing was moved.' }
  end
  local me = tostring(ctx.session_id)
  local meta = ADOPT_KEY .. tostring(ctx.user_id) .. ':' .. key
  local prior = memory.meta_get(meta)
  if prior then
    local decoded, receipt = pcall(json.decode, prior)
    if decoded and type(receipt) == 'table' then
      if receipt.subagent_id ~= id or receipt.parent_session_id ~= me then
        return { error = 'idempotency_conflict', effect = 'none', subagent_id = id }
      end
      receipt.deduplicated = true
      return receipt
    end
  end
  local view = from_row('status', id, json.decode(host.subagent('status', json.encode(native(ctx, { id = id })))), ctx)
  if type(view) ~= 'table' then return { error = 'subagent_runtime_error' } end
  if not view.subagent_id then return view end
  local cs = child_state()
  local row = cs.row_by_session(tostring(view.session_id or '')) or cs.row(id)
  if not row then
    return { error = 'subagent_row_missing', effect = 'none', subagent_id = id,
      note = 'This child has no session row to move (a placed or peer task); only a native child of this node can be adopted.' }
  end
  if tostring(row.id) == me then return { error = 'adopt_target_is_this_session', effect = 'none', subagent_id = id } end
  local from = tostring(row.parent_session_id or '')
  local function already()
    return { adopted = false, noop = true, effect = 'none', subagent_id = id, session_id = row.id, parent_session_id = me,
      note = 'This child is already yours; nothing changed.' }
  end
  if from == me then return already() end
  local won, now = cs.reparent(row.id, from, me)
  if not won then
    local owner = type(now) == 'table' and tostring(now.parent_session_id or '') or ''
    if owner == me then return already() end
    return { error = 'subagent_adopted_by_another', effect = 'none', subagent_id = id, owner = owner,
      note = 'Another session adopted this child first; its parent is now ' .. owner .. '. Nothing was moved.' }
  end
  -- The runtime's copy follows the row. `unknown_subagent` means another process executes the child: the row moved,
  -- and that is what every reader of another process's child already reads.
  local ran, raw = pcall(host.subagent, 'reparent', json.encode({ owner_user = ctx.user_id, id = id, parent_session_id = me }))
  local runtime = ran and json.decode(raw) or { error = tostring(raw) }
  local ids = { id }
  for _, other in ipairs(type(runtime) == 'table' and type(runtime.reparented) == 'table' and runtime.reparented or {}) do
    if other ~= id then ids[#ids + 1] = other end
  end
  -- A report not yet delivered now reaches the adopter only; a child nothing watched gets its watch here. A turn of
  -- this session that another process's runtime holds (a continuation queued in `wa serve` while the CLI adopts) is
  -- found by its durable record, which names its session.
  local outbox = dofile('lua/core/completions.lua')
  local listed = {}
  for _, known in ipairs(ids) do listed[known] = true end
  for _, pending in ipairs(outbox.pending(ctx.user_id, from)) do
    if not listed[pending] then
      local rok, record = pcall(cs.record, pending)
      if rok and type(record) == 'table' and record.session_id == row.id then ids[#ids + 1] = pending; listed[pending] = true end
    end
  end
  local repointed = outbox.repoint(ids, ctx.user_id, from, me)
  if repointed == 0 then
    local latest = tostring(row.child_id or '') ~= '' and tostring(row.child_id) or id
    outbox.watch(latest, ctx)
  end
  local reason = tostring(args.reason or ''):gsub('%s+', ' '):sub(1, 400)
  if reason == '' then reason = 'no reason given' end
  local old_note = inbox_note(from, string.format('child %s by %s: %s', id, me, reason), me, 'Adopted')
  local own_note = inbox_note(me, string.format('child %s from %s', id, from), me, 'Adopted')
  local receipt = { adopted = true, subagent_id = id, session_id = row.id, from = from, parent_session_id = me,
    completions_repointed = repointed, notes = { old_parent = old_note ~= nil, adopter = own_note ~= nil },
    runtime = type(runtime) == 'table' and (runtime.error and ('not moved here: ' .. tostring(runtime.error))
      or { reparented = runtime.reparented, record_errors = runtime.record_errors }) or nil,
    note = 'Adopted: its reports, and any completion not yet delivered, now reach this session only; its subtree moved with it.' }
  pcall(memory.meta_set, meta, json.encode(receipt))
  return receipt
end

-- The single control facade. `ctx` is server-built for every caller.
function M.control(args, ctx)
  args = args or {}
  local native_after
  if args.action=='events' then
    local value=args.after
    if value==nil then native_after=0
    elseif type(value)=='number' then native_after=value
    elseif type(value)=='string' and value:match('^%d+$') then native_after=tonumber(value)
    end
    if not native_after or native_after~=native_after or native_after<0 or
       native_after%1~=0 or native_after>9007199254740991 then
      return {error='invalid_native_event_cursor'}
    end
  end
  ctx = derive_ctx(ctx)
  local action = tostring(args.action or "list")
  if action=='orchestration_mode' then return dofile('lua/core/orchestration_mode.lua').control(args,ctx) end
  -- GIVING A PAUSED CHILD BACK (24/11). Owned by the NODE, never by a model or a client: the completion outbox calls
  -- it from the node's own tick, once nothing waits for a deploy (`lua/core/completions.lua`). The child's session is
  -- not the caller's - it is the run the runtime admitted - so the identity that reaches the host is the PARENT
  -- session that owns the child, checked again there (`in_session_tree`).
  if action=='resume' then
    if ctx.subagent then return { error = 'subagent_recursion_forbidden' } end
    return json.decode(host.subagent('resume', json.encode({
      owner_user = ctx.user_id, session = ctx.session_id, id = tostring(args.id or args.subagent_id or '') })))
  end
  if ctx.subagent then
    -- A child holds the control surface only far enough to SPAWN (its own lock says may_spawn) and to read
    -- the presets it may choose from. Everything else stays refused: every session on this node carries the
    -- operator's credential, so `list`/`cancel`/`session` from a child would reach its siblings.
    local asked = tostring(args.action or 'list')
    if ctx.subagent.may_spawn ~= true or (asked ~= 'start' and asked ~= 'spawn' and asked ~= 'profiles') then
      return { error = "subagent_recursion_forbidden" }
    end
  end
  if action == 'adopt' then return adopt(args, ctx) end

  if not ctx.remote then
    local fleet = dofile("lua/core/orchestrator.lua")
    local handled, result = fleet.control(args, ctx, M)
    if handled then return result end
  end

  if action == 'lookup_session' then
    local found = json.decode(host.subagent('lookup_session', json.encode(native(ctx, {
      conversation_id=tostring(args.conversation_id or '') }))))
    -- Another process's child is found on its session row.
    if type(found) == 'table' and not found.error and (found.found ~= true or (type(found.task) == 'table' and found.task.state == 'unknown')) then
      local cs = child_state()
      local ok, row = pcall(cs.row_by_session, tostring(args.conversation_id or ''))
      if ok and row and tostring(row.child_id or '') ~= '' and cs.in_tree(row, ctx.user_id, reach(ctx)) then
        return { found = true, task = cs.view((cs.reap(row)), false) }
      end
      if found.task then never_unknown(found.task) end
    end
    return found
  end

  if action=='steer_session' or (action=='steering_status' and not args.id and not args.subagent_id) then
    if ctx.remote then return {error='explicit_child_target_required'} end
    -- A top-level caller steers any session, a worker's included (session-control B); the steer grant is not asked.
    if action=='steer_session' and not top_level(ctx) then
      local target=json.decode(host.subagent('lookup_session',json.encode({owner_user=ctx.user_id,session=ctx.session_id,conversation_id=tostring(args.session_id or '')})))
      if target.found and target.task and target.task.profile=='orchestration-worker' then
        return {error='worker_followup_requires_report',effect='none',next='Steer the worker by its id (action=steer; it needs the steer lock), or message it after its terminal report.'}
      end
    end
    return dofile('lua/core/steering.lua').control(args,ctx)
  end
  if action == "session" or action == "message" or action=='steer' or action=='steering_status' then
    local target = tostring(args.id or args.subagent_id or "")
    local receipt = from_row('status', target, json.decode(host.subagent("status", json.encode(native(ctx, { id = target })))), ctx)
    -- A TOP-LEVEL SESSION ID is read by the same reader as the `session` tool (session-control B): a session is not a
    -- task, so the runtime does not know it, and the answer says which kind it read.
    if action == 'session' and top_level(ctx) and type(receipt) == 'table' and receipt.error == 'unknown_subagent' then
      local found = memory.session(target)
      if found and found.user_id == ctx.user_id and found.kind ~= 'child' and found.objective ~= 'subagent'
          and tostring(found.parent_session_id or '') == '' then
        local page = dofile('lua/core/session_view.lua').get(memory, target, args)
        if type(page) == 'table' then page.kind = 'session' end
        return page
      end
    end
    -- An owned task view carries its terminal failure in `error`. It is still
    -- inspectable/continuable; native lookup refusals have no task/session identity.
    if not receipt or (receipt.error and not (receipt.subagent_id and receipt.session_id)) then
      return receipt or { error = "subagent_runtime_error" }
    end
    local top, mine = top_level(ctx), owns(receipt, ctx)
    local live = receipt.settled ~= true and receipt.state ~= 'unknown'
    -- THE TASK OWNER'S REPORT CONTRACT: a running worker is not sent a NEXT TURN (message) before it reports. A requirement
    -- for the turn it is running is a steer (14/12: refusing that too forced three cancel+restart cycles); the steer
    -- grant below still decides whether this parent may steer it.
    if receipt.profile=='orchestration-worker' and (receipt.settled~=true or receipt.state=='unknown') and action=='message' and not top then
      return {error='worker_followup_requires_report',effect='none',subagent_id=receipt.subagent_id,
        next='steer it now (action=steer, needs the steer lock), or message it after its report'}
    end
    -- A TOP-LEVEL caller's message to a running child that is a worker, or that is not its own, is queued as a steer
    -- for the child's next step boundary (session-control B): no next turn is queued behind a run it does not own.
    local as_steer = action == 'message' and top and live and (receipt.profile == 'orchestration-worker' or not mine)
    if as_steer then action = 'steer' end
    if action=='steer' or action=='steering_status' then
      -- THE STEER GRANT (docs/EVOLUTION-PLAN.md section 1): a child is steered mid-run only when the parent
      -- that started it granted steer, and the refusal keeps its name. The grant is read from the child's
      -- durable spec (what its parent wrote), never from the request a caller is making now.
      if action=='steer' then
        -- A REQUEST THAT CANNOT BE RECORDED IS REFUSED BEFORE ANY LOCK IS CONSULTED: the key check
        -- comes first, so the grant never steals an answer the contract already owns
        -- (scripts/test-subagent-message-contract.lua asserts idempotency_key_required).
        if tostring(args.idempotency_key or '') == '' then
          return { error = 'idempotency_key_required', effect = 'none', subagent_id = receipt.subagent_id,
            message = 'steer requires a non-empty idempotency_key; nothing was queued.',
            note = 'steer requires a non-empty idempotency_key; nothing was queued.' }
        end
        -- A top-level caller is not asked for the grant (session-control B: complete control of any child).
        local granted = receipt.steer == true or top
        local cs_ok, cs = pcall(dofile, 'lua/core/child_state.lua')
        if cs_ok and type(cs) == 'table' then
          local row = cs.row(tostring(receipt.subagent_id or '')) or cs.row_by_session(tostring(receipt.session_id or ''))
          local spec = row and cs.spec(row) or nil
          -- THE SPEC CAN ONLY ADD TO A GRANT, NEVER TAKE IT BACK: the receipt is what the runtime
          -- returned for this child, and the spec is the durable record of what its parent wrote. A row
          -- that grants steer in its receipt (a fixture, or a runtime that answers the grant directly)
          -- must not be refused because the durable row has not caught up - the two are read as OR, so a
          -- grant from either side stands and only a child granted by neither is refused.
          if type(spec) == 'table' then
            granted = granted or spec.steer == true or (type(spec.locks) == 'table' and spec.locks.steer == true)
          end
        end
        if not granted then
          local message = 'this child was not granted the `steer` lock, so its parent may not steer it mid-run; nothing was queued.'
          return { error = 'steer_not_granted', effect = 'none', subagent_id = receipt.subagent_id,
            message = message, note = message,
            fix = 'start the child with locks={steer=true} (only a session that holds steer can grant it), or send it a turn with message after it reports.' }
        end
      end
      local request={}
      for k,v in pairs(args) do request[k]=v end
      request.session_id, request.action = receipt.session_id, action
      local answer = dofile('lua/core/steering.lua').control(request,ctx,receipt.subagent_id,receipt.settled or receipt.state=='unknown')
      if action == 'steer' and type(answer) == 'table' and not answer.error then
        if as_steer then
          answer.queued_as = 'steer'
          answer.note = 'The child is running, so this message was queued as a steer for its next step boundary.'
        end
        if not mine and not answer.deduplicated then note_parent(receipt, ctx, as_steer and 'messaged' or 'steered') end
      end
      return answer
    end
    if action == "session" then
      return dofile('lua/core/session_view.lua').get(memory,receipt.session_id,args,receipt)
    end
    if tostring(args.idempotency_key or "") == "" then return { error = "idempotency_key_required" } end
    for attempt = 1, 3 do
      -- Same split as the start above: the guard is its own write unit, and the child-process
      -- call after it is never made while this node holds the ledger write lock.
      local blocked = memory.transaction(function()
        return dofile('lua/core/wave_autoflush.lua').admission_guard({session_id=receipt.parent_session_id,user_id=ctx.user_id,role=ctx.role})
      end)
      local result = blocked or json.decode(host.subagent("continue", json.encode(native(ctx, {
          id = receipt.subagent_id, run_origin=ctx.run_origin, text = tostring(args.text or ""),
          new_id = host.uuid(), idempotency_key = tostring(args.idempotency_key) }))))
      if result.error ~= "session_tail_changed" then
        if result.subagent_id then
          -- The next turn's report goes to the child's CURRENT parent, whoever sent the message.
          local parent_ctx={user_id=ctx.user_id,role=ctx.role,remote=ctx.remote,session_id=receipt.parent_session_id}
          dofile('lua/core/completions.lua').watch(result.subagent_id,parent_ctx)
          if not mine and not result.deduplicated then note_parent(receipt, ctx, 'messaged') end
        end
        return result
      end
    end
    return { error = "session_tail_changed", retryable = true }
  end

  if action == "capacity" then
    return { resources = host.system_resources and json.decode(host.system_resources()) or {},
      runtime = json.decode(host.subagent("capacity", "{}")) }
  end

  if action == "resolve" then
    -- "Did you admit a run for this key?" - the question a coordinator has to ask before it may
    -- retry a delivery whose answer it never received. The runtime answers from its durable records,
    -- so `found:false` is proof that this destination never started the request, which is what makes
    -- a retry safe rather than a possible second child.
    local key = tostring(args.idempotency_key or "")
    if key == "" then return { error = "idempotency_key_required", not_started = true } end
    local answer = json.decode(host.subagent("resolve", json.encode({ owner_user = ctx.user_id, session = ctx.session_id, idempotency_key = key })))
    if type(answer) ~= "table" or answer.error then
      return { error = "resolve_unavailable", not_started = true, idempotency_key = key,
        detail = tostring(type(answer) == "table" and answer.error or "the runtime did not answer") }
    end
    return { idempotency_key = key, found = answer.found == true,
      unadmitted = answer.found ~= true, receipt = answer.found == true and answer or nil }
  end

  -- `spawn` is the model surface (spawn(prompt, locks)) and `start` is the same call under the older name;
  -- one implementation, one policy, so the two names cannot drift.
  if action == "start" or action == "spawn" then return mark_unadmitted(M.start(args, ctx)) end
  if action == "profiles" then
    local profiles, errors = M.profiles()
    local listed = {}
    for id, profile in pairs(profiles) do
      local resolved, refusal = M.resolve(id, ctx)
      if resolved then
        listed[#listed + 1] = {
          id = resolved.id, description = resolved.description,
          allowed_tools = resolved.allowed_tools, builtin = resolved.builtin,
          operator_authorized = resolved.operator_authorized,
          limits = resolved.limits, model = resolved.model, reasoning = resolved.reasoning,
          approved_models = resolved.approved_models or {},
          effective_models = {}, reasoning_choices = {},
          default_model = resolved.model or ctx.model or provider.settings().model,
          default_reasoning = resolved.reasoning or ctx.reasoning or 'provider',
          token_budget = resolved.limits.max_tokens == nil and 'unlimited' or 'explicit',
          cost_budget = resolved.limits.max_cost_usd == nil and 'unlimited' or 'explicit',
        }
        local item=listed[#listed]
        local candidates={ctx.model or provider.settings().model}
        for _,name in ipairs(resolved.approved_models or {}) do candidates[#candidates+1]=name end
        for _,name in ipairs(split_list(host.getenv('WASM_AGENT_SUBAGENT_MODELS'))) do candidates[#candidates+1]=name end
        local seen={}
        for _,name in ipairs(candidates) do
          if name and name~='' and not seen[name] then
            seen[name]=true;item.effective_models[#item.effective_models+1]=name
            local info=provider.reasoning(name)
            item.reasoning_choices[name]={supported=info.supported,levels=info.levels or {},provider_default_allowed=true}
          end
        end
      else
        listed[#listed + 1] = { id = id, available = false, reason = refusal }
      end
    end
    table.sort(listed, function(a, b) return tostring(a.id) < tostring(b.id) end)
    return { profiles = listed, errors = errors or {} }
  end

  -- `reconcile` ON A NATIVE CHILD (14/12: it answered unknown_subagent_action while the tool lists it). A dispatch row is
  -- reconciled by lua/core/orchestrator.lua above; a native child has no unobserved delivery to doubt, so reconciling it
  -- is reading its state again from the runtime AND its session row - a row whose host process is gone settles `lost`
  -- there (child_state.reap) and frees its slot. Nothing is retried, cancelled or started.
  if action == 'reconcile' then
    local id = tostring(args.id or args.subagent_id or '')
    if id == '' then return { error = 'subagent_id_required', effect = 'none' } end
    local view = from_row('status', id, json.decode(host.subagent('status', json.encode(native(ctx, { id = id })))), ctx)
    if type(view) ~= 'table' then return { error = 'subagent_runtime_error' } end
    if view.subagent_id then view.reconciled = 'native: state re-read from the runtime and the session row; nothing retried' end
    return view
  end

  -- WHICH SESSION is asking. Every session on this node carries the operator's credential, so the user
  -- cannot tell one session's children from another's: the session tree decides who may read, message,
  -- steer or cancel a child (session isolation, finding 4).
  -- A top-level caller reaches any child (session-control B), except to CANCEL one: that stays with the child's tree,
  -- and the refusal names the way to take it over.
  local call = native(ctx)
  -- `subagent_id`/`timeout_ms` are the agreed acceptance aliases for the same
  -- fields; a caller may use either name.
  local target = args.id or args.subagent_id
  if target then call.id = tostring(target) end
  if action == 'cancel' then
    call.scope = nil
    if call.id and top_level(ctx) then
      local seen = from_row('status', call.id, json.decode(host.subagent('status', json.encode(native(ctx, { id = call.id })))), ctx)
      -- A child with NO parent (started by no session, e.g. the HTTP route) has no other owner to take it from: a
      -- top-level caller cancels it as before. Only another session's child must be adopted first.
      if type(seen) == 'table' and seen.subagent_id and tostring(seen.parent_session_id or '') ~= ''
        and not owns(seen, ctx) then
        return { error = 'cancel_requires_adopt', effect = 'none', subagent_id = seen.subagent_id,
          parent_session_id = seen.parent_session_id,
          note = 'Only its parent cancels a child. Adopt it first (action=adopt), then cancel; nothing was cancelled.' }
      end
    end
  end
  if action=='events' then
    -- Preserve exact safe integer cursors across the JSON encoder's %.14g numbers.
    call.after=string.format('%.0f',native_after)
    call.archive=args.archive==true
    for _,key in ipairs({'session_id','attempt_id','node_id','event_node_id','event_epoch'}) do call[key]=args[key] end
  end
  if action == "await" then call.wait_ms = tonumber(args.wait_ms) or tonumber(args.timeout_ms) or 60000 end
  if action == "list" then
    local listed = merge_list(json.decode(host.subagent("list", json.encode(native(ctx)))), ctx)
    -- THIS SESSION'S SLOTS IN THE SAME ANSWER (14/12: reading them took a status per child): what the slot guard
    -- counts - running children and starts being admitted - against the limit, so "may I start one" is this read.
    local sid = tostring(ctx.session_id or '')
    if type(listed) == 'table' and not listed.error and sid ~= '' then
      local running = running_children(ctx, sid)
      local admitting = #slot_reservations(sid, tonumber(host.now()) or 0)
      local limit = tool_policy.limit('subagent')
      listed.slots = { used = #running + admitting, limit = limit, unlimited = limit == nil, running = running,
        admitting = admitting, free = limit and math.max(0, limit - #running - admitting) or nil }
    end
    return listed
  end
  local result = json.decode(host.subagent(action, json.encode(call)))
  if type(result) ~= "table" then return { error = "subagent_runtime_error" } end
  result = from_row(action, call.id, result, ctx, call.wait_ms)
  if result.subagent_id then result.completion=dofile('lua/core/completions.lua').status(result.subagent_id,ctx.user_id) end
  return result
end

-- What served a child and what it cost, as the durable ledger recorded it. A
-- settled receipt is the only view a caller has of a child that has already
-- finished, so "which model was wasteful" must be answerable from the receipt
-- and not by reconstructing the ledger by hand.
--
-- The provider's own numbers are the authority, and their absence stays absent:
-- `usage.available` is false with a `reason` when nothing was measured, never a
-- zero that reads like a measured free call. `telemetry.normalize` marks each
-- call known or unknown, so a run whose calls were only partly reported says so
-- (`partial`, `unmeasured_calls`) instead of presenting a subset as the total.
-- This block is control data for a caller: nothing here is written into a model
-- context, a transcript or a prompt.
local function run_accounting(session_id)
  local snapshot = telemetry.snapshot(session_id)
  local total = snapshot.total or {}
  local calls = tonumber(total.calls) or 0
  local unmeasured = tonumber(total.missing_usage) or 0
  -- The last call's own span carries the model the provider answered with - which
  -- is not always the one the receipt asked for - and the provider that served it.
  local last = snapshot.last or {}
  local account = {
    provider = type(last.provider) == "string" and last.provider ~= "" and last.provider or nil,
    model = type(last.model) == "string" and last.model ~= "" and last.model or nil,
  }
  if calls == 0 then
    account.usage = { available = false, reason = "no_model_call_measured", calls = 0,
      source = "harness_events" }
  elseif unmeasured >= calls then
    account.usage = { available = false, reason = "provider_reported_no_usage", calls = calls,
      unmeasured_calls = unmeasured, source = "harness_events" }
  else
    local prompt = tonumber(total.prompt) or 0
    local completion = tonumber(total.output) or 0
    local cache_known = total.cache_known == true
    local cost_known = total.cost_known == true
    account.usage = {
      available = unmeasured == 0,
      partial = unmeasured > 0,
      reason = unmeasured > 0 and "some_calls_unmeasured" or nil,
      source = "harness_events", calls = calls, unmeasured_calls = unmeasured,
      prompt = prompt, completion = completion,
      total_tokens = prompt + completion,
      -- A split, a cache figure and a price the provider did not report stay
      -- absent. Their place is taken by the `*_known` flag, so a reader sees
      -- "not reported" where they would otherwise read a measured zero.
      cache_known = cache_known,
      cache_read = cache_known and (tonumber(total.cacheRead) or 0) or nil,
      cache_write = cache_known and (tonumber(total.cacheWrite) or 0) or nil,
      cost_known = cost_known,
      cost_usd = cost_known and tonumber(total.cost) or nil,
    }
  end
  return account
end

-- The child entrypoint. Rust calls this on a fresh interpreter, on its own
-- thread, with the durable receipt. It never comes from the model and never
-- reads the parent transcript, the operator instruction file or the parent's
-- tool set.
function wa_subagent_run(receipt_json)
  local ok, receipt = pcall(json.decode, receipt_json or "")
  if not ok or type(receipt) ~= "table" then
    return json.encode({ state = "failed", error = "invalid_receipt" })
  end
  -- THE TURN IS THE ROW'S (subagent redesign step 5). The thing this function is handed is a POINTER - the
  -- child's id and its session id - and the input of the turn (prompt, context, profile, tool set, limits,
  -- model, locks) is read from the child's SESSION ROW, where the spawner wrote it before admission
  -- (`M.start` -> child_state.set_spec). The receipt the runtime builds from its own record.json stays the
  -- FALLBACK: a child admitted before this column existed, or by a process whose Lua predates it, still runs.
  -- When the row carries a spec, the row wins, because that is the copy every process can read.
  local cs_ok, cs = pcall(dofile, 'lua/core/child_state.lua')
  local row, from_row
  if cs_ok and type(cs) == 'table' then
    local found_ok, found = pcall(function()
      return cs.row_by_session(tostring(receipt.session_id or ''))
        or cs.row(tostring(receipt.subagent_id or receipt.id or ''))
    end)
    row = found_ok and found or nil
    from_row = row and cs.spec(row) or nil
  end
  if type(from_row) == 'table' then
    local merged = {}
    for key, value in pairs(from_row) do merged[key] = value end
    -- The ROW's identity is authoritative: the child id it was admitted under, and its session.
    merged.subagent_id = tostring((row.child_id ~= '' and row.child_id) or from_row.subagent_id or from_row.id or '')
    merged.session_id = tostring(row.id)
    merged.profile = tostring(row.profile ~= '' and row.profile or from_row.profile or 'explore')
    -- What the row does not carry yet: the runtime's continuation prompt for a child it is giving back (step 5's
    -- second slice moves the pause onto the row too).
    if type(receipt.resume) == 'table' then merged.resume = receipt.resume end
    receipt = merged
  end
  local row_id = row and tostring(row.id) or nil
  -- A SETTLED ROW IS FINAL. A turn asked to run a child whose row already carries a settlement does not run: it
  -- answers what the row says, so a duplicate or a late dispatch cannot spend a model turn or overwrite a result
  -- the parent may already have collected.
  if row and cs_ok and cs.SETTLED[tostring(row.state or '')] then
    local view = cs.view(row, true)
    view.not_run = true
    view.note = "this child's session row already carries a settlement, so the turn did not run; read the result"
    return json.encode(view)
  end
  -- THE TURN'S OWN CLAIM ON ITS ROW: running, leased by THIS process image, which is the same fact the runtime
  -- writes when it leases a child. The runtime usually leased the row first, so this is a no-op there; what it
  -- buys is that the row says who runs the turn even when the thing that runs it is not the runtime that
  -- admitted it - and that a dispatcher which only knows the child id can take the row and run.
  if row_id then
    local claimed_ok, claimed_row, claimed = pcall(cs.claim, row_id)
    if not claimed_ok then
      pcall(host.log, 'child turn could not claim its session row: ' .. tostring(claimed_row))
    elseif claimed ~= true then
      -- Settled in the instant since the read above: the row is final, so this turn must not run.
      local view = cs.view(claimed_row or row, true)
      view.not_run = true
      view.note = "the child's session row was settled before this turn could claim it; the turn did not run"
      return json.encode(view)
    end
  end
  -- Every outcome carries what served the run and what it cost, a failure
  -- included: a child that spent its budget and then died is exactly the run a
  -- caller has to account for.
  local function report(state, body)
    body.state = state
    body.accounting = run_accounting(receipt.session_id)
    -- THE TURN SETTLES ITS OWN ROW (step 5). Same terminal write the runtime makes when its runner returns, with
    -- the same compare-and-set (`child_state.settle`), so the row is settled before the runtime's own write and
    -- the runtime finds nothing to do: whichever writes first wins and the two cannot disagree. A PAUSE is not a
    -- settlement - a paused child stays live for the node to give back (the runtime writes `paused`).
    if row_id and state ~= 'paused' then
      local label = state
      if state ~= 'completed' then
        -- A cancel request wins the terminal label, exactly as the runtime decides it: a child cancelled while it
        -- was failing must not be reported as the provider's failure, which would blame it for the caller's call.
        -- MEASURED on a real child whose budget lock expired (step 5): `self` answers `cancelled` for a DEADLINE
        -- too (`cancelled = cancel_requested or deadline_exceeded`), so reading that field alone wrote `cancelled`
        -- on the row where the runtime settled `failed` - two processes, two answers about one run. The field the
        -- runtime itself settles by is `cancel_requested` (subagents.rs, settle_view), so that is the one read.
        local self_ok, raw_self = pcall(host.subagent, 'self', '{}')
        local self_state = self_ok and json.decode(raw_self) or nil
        if type(self_state) == 'table' and self_state.cancel_requested == true then label = 'cancelled' end
      end
      local settled_ok, settled = pcall(cs.settle, row_id, label, body.result, body.error)
      if settled_ok and settled then
        body.settled_by = 'child_turn'
      else
        pcall(host.log, 'child turn could not settle its session row: '
          .. tostring(settled_ok and 'the row was already settled' or settled))
      end
    end
    return json.encode(body)
  end
  local limits = receipt.limits or {}
  local profile = {
    id = tostring(receipt.profile or "explore"),
    allowed_tools = receipt.allowed_tools or {},
    instructions = tostring(receipt.instructions or ""),
    limits = limits,
    model = receipt.model,
    reasoning = receipt.reasoning,
    -- The resolved resource bindings (permitted conversation, action, account,
    -- destination). They are the child's trusted snapshot, resolved once at
    -- admission by an approved profile, and travel with the receipt so the child
    -- cannot be handed a different set than the one that was approved.
    resources = receipt.resources or {},
  }
  local allowed = as_set(profile.allowed_tools)
  local child_role = tostring(receipt.role or "master")
  local events = 0
  -- The approved profile is snapshotted here, immutably: a specialist tool must see the
  -- resources and limits the operator approved, not a re-derived or caller-supplied subset.
  local profile_snapshot = {
    schema_version = 1,
    id = profile.id,
    allowed_tools = profile.allowed_tools,
    instructions = profile.instructions,
    resources = profile.resources,
    limits = profile.limits,
    may_land = receipt.may_land == true,
    may_spawn = receipt.may_spawn == true,
    paths = receipt.paths,
    nodes = receipt.nodes,
  }
  local child_ok, child = pcall(agentlib.new, receipt.session_id, function(event)
    -- Events stay local: a child must never write into the parent's stream.
    events = events + 1
    host.stream(json.encode(event))
  end, child_role, tostring(receipt.owner_user or "master"), tostring(receipt.node_id or ""), {
    subagent = {
      id = profile.id, run_id = receipt.subagent_id, allowed = allowed, allowed_tools = profile.allowed_tools,
      -- The parent's recorded mode, read off the receipt (rel review r3, item 1).
      raw_mode = (type(receipt.raw_mode) == 'string' and receipt.raw_mode) or nil,
      raw_decided = receipt.raw_decided == true,
      instructions = profile.instructions, limits = limits,
      model = profile.model, reasoning = profile.reasoning,
      -- The child's session starts from its parent's selection, with the route and model it was
      -- admitted on laid over it, in ITS row only (provider.pin -> state.adopt).
      parent_session_id = receipt.parent_session_id,
      selection = (function()
        local route, values = tostring(receipt.provider or ""), {}
        if route == "" then return nil end
        values.provider = route
        if receipt.model and receipt.model ~= "" then values["model." .. route] = receipt.model end
        return values
      end)(),
      resources = profile.resources,
      profile = profile_snapshot,
      -- THE CHILD'S LOCKS, as its parent granted them: what it may land, whether it may spawn, where it may
      -- write. Read by integrate.lua (may_land), tools.lua (paths, and the spawn fence) and M.holds above
      -- (everything a grandchild may be given).
      may_land = receipt.may_land == true,
      may_spawn = receipt.may_spawn == true,
      -- The law's two locks (docs/EVOLUTION-PLAN.md section 1), read off the receipt its parent wrote: a
      -- grandchild may be granted them only because this child holds them (M.holds reads these two fields).
      build = receipt.build == true,
      steer = receipt.steer == true,
      paths = receipt.paths,
      nodes = receipt.nodes,
      locks = receipt.locks,
      depth = tonumber(receipt.depth) or 1,
    },
  })
  if not child_ok then
    return report("failed", { error = redact.text(tostring(child)), session_id = receipt.session_id })
  end
  local prompt = tostring(receipt.prompt or "")
  if tostring(receipt.context or "") ~= "" then
    prompt = prompt .. "\n\nContext:\n" .. tostring(receipt.context)
  end
  -- A CHILD THE RUNTIME IS GIVING BACK (24/11): this run paused at a step boundary for a node install and the swap
  -- is over. The continuation prompt says so - the same run, its own session's transcript, re-establish the real
  -- state first - instead of the original task text, which would read as a fresh start (lua/core/deploy_pause.lua,
  -- `child_resume_prompt`).
  local resume = receipt.resume
  if type(resume) == "table" and type(resume.prompt) == "string" and resume.prompt ~= "" then
    prompt = resume.prompt
  end
  local ran, reply = pcall(child.run, child, prompt, {})
  if not ran then
    return report("failed", { error = redact.text(tostring(reply)), session_id = receipt.session_id })
  end
  -- A PAUSED CHILD IS NOT A CHILD THAT ANSWERED (24/11). `deploy_pause.child_boundary` ended this run at its own
  -- step because the node is waiting for, or installing, a build. The reply is that sentence, not a result: report
  -- `paused` with the resume prompt and NO `reply`, so the runtime keeps the run resumable and the parent's
  -- `await` answers "paused" instead of accepting the pause sentence as the work.
  if child.deploy_pause then
    return report("paused", {
      note = redact.text(tostring(reply or "")),
      resume = { prompt = tostring(child.deploy_pause_resume or prompt),
        since = tonumber(child.deploy_pause.since), source = child.deploy_pause.source or "install" },
      session_id = receipt.session_id,
    })
  end
  reply = tostring(reply or "")
  local truncated = false
  if limits.max_output_bytes and #reply > limits.max_output_bytes then
    -- The marker counts against the cap: the stored reply must not exceed the
    -- budget it was given.
    local marker = "\n[truncated at the child's output budget]"
    reply = reply:sub(1, math.max(0, limits.max_output_bytes - #marker)) .. marker
    truncated = true
  end
  -- The child's own `usage_total` is not the authority here: it counts what this
  -- interpreter accumulated and says nothing about what the provider reported.
  -- The ledger does, so the receipt carries that instead.
  return report("completed", {
    result = {
      reply = reply,
      session_id = receipt.session_id,
      truncated = truncated,
      events = events,
    },
  })
end

-- HTTP/Lua control entrypoint for `POST /subagents` (and a GET control route).
-- The owner is resolved from the authenticated session, exactly as the model
-- tool resolves it from `ctx`; the request body can never name an owner, a
-- depth or a tool list.
function wa_subagents(body, session)
  local decoded = {}
  if body and body ~= "" then
    local ok, value = pcall(json.decode, body)
    if ok and type(value) == "table" then decoded = value end
  end
  local user = users.current(session)
  local role = user.role
  if not nodes.is_master() then role = "guest" end
  -- The conversation a child is filed under may be named in the body, but it must
  -- belong to the caller: a session link is not a way to attach a child to someone
  -- else's thread. Everything else (owner, depth, allowed tools) is derived, never
  -- read from the body.
  local parent = tostring(decoded.thread or "")
  local requested = tostring(decoded.parent_session_id or "")
  if requested ~= "" then parent=requested end
  if parent ~= "" then
    local existing = memory.session(parent)
    if not existing and decoded.action=='orchestration_mode' and users.is_master(role) then
      memory.start_session('', 'chat',{id=parent,user_id=user.id,node_id='',title='chat'})
      existing=memory.session(parent)
    end
    if not existing or existing.user_id ~= user.id then return json.encode({error="forbidden_parent_session"}) end
  end
  local ctx = {
    user_id = user.id,
    role = role,
    session_id = parent,
    run_id = "",
    node_id = "",
  }
  -- The agent-control API is the ONE entry the HTTP surface uses for the verbs it defines
  -- (wit/agent-control): a caller driving this node over HTTP and a caller driving it from inside a
  -- session reach the same implementation, so a child cannot read "running" here and "done" there. Every
  -- other action keeps its native route unchanged, so nothing that worked before this moved.
  local control = dofile("lua/core/agent_control.lua")
  local action = tostring(decoded.action or "")
  -- An events call with no id is the SESSION's stream (agent-control); with an id it stays the native
  -- per-child journal page it always was, so no existing reader is touched.
  local session_events = action == "events" and (decoded.id == nil and decoded.subagent_id == nil)
  if action == "fork" or action == "spawn" or action == "collect" or action == "tree"
      or action == "resume_child" or session_events or action == "cancel" or action == "message_to_child" then
    local ok, result = pcall(function()
      if action == "fork" then return control.fork(decoded, ctx) end
      if action == "spawn" then return control.spawn(decoded, ctx) end
      if action == "collect" then return control.collect(decoded, ctx) end
      if action == "tree" then return control.list(decoded, ctx) end
      if session_events then return control.events(decoded, ctx) end
      if action == "cancel" then return control.cancel(decoded, ctx) end
      if action == "message_to_child" then return control.message(decoded, ctx) end
      return control.resume(decoded, ctx)
    end)
    if not ok then return json.encode({ error = redact.text(tostring(result)) }) end
    return json.encode(result)
  end
  local ok, result = pcall(M.control, decoded, ctx)
  if not ok then
    return json.encode({ error = redact.text(tostring(result)) })
  end
  return json.encode(result)
end

local completions=dofile('lua/core/completions.lua')
-- One entry per phase that met a lock: `{streak, until_ms}` (see `phase` below).
local PHASE_BACKOFF = {}
local PHASE_BACKOFF_BASE_MS = 2000
local PHASE_BACKOFF_MAX_MS = 16000
local sqlite_busy=dofile('lua/core/sqlite_busy.lua')
-- One phase of the tick. A phase that meets a LOCK is deferred: the next tick is two seconds away, so
-- losing this one is free, and raising would fail the call for weather (`[placement] lua/core/
-- completions.lua:28: database is locked`, measured 2026-11-12 in serve.log). Any other failure keeps
-- failing loudly - a bug must not become a quiet line.
local function phase(name,fn)
  -- A PHASE THAT MEETS A LOCK BACKS OFF, IT DOES NOT RE-TRY IN A LOOP (r7c, Fable 24/11). The node's own
  -- placement thread calls this tick every two seconds; when the database is busy a phase that keeps asking is
  -- CPU spent on a question hit already has an answer to, and MEASURED on the live node that thread ran at ~49 %
  -- of a core for 29 minutes. The backoff is per phase, doubles from one skip to eight, and resets on the first
  -- phase that succeeds - so a busy minute costs a handful of attempts instead of hundreds, and a healthy node is
  -- untouched (the branch is only entered when a lock was actually seen).
  local now_ms = tonumber(host.now and host.now())
  local skip_until = PHASE_BACKOFF[name] and PHASE_BACKOFF[name].until_ms or 0
  if now_ms and now_ms < skip_until then return end
  local ok,problem=pcall(fn)
  if ok then
    if PHASE_BACKOFF[name] then PHASE_BACKOFF[name] = nil end
    return
  end
  local text=tostring(problem)
  if not sqlite_busy.is_busy(text) then error(problem,0) end
  local streak = (PHASE_BACKOFF[name] and PHASE_BACKOFF[name].streak or 0) + 1
  local wait_ms = math.min(PHASE_BACKOFF_MAX_MS, PHASE_BACKOFF_BASE_MS * 2 ^ (streak - 1))
  PHASE_BACKOFF[name] = { streak = streak, until_ms = (now_ms or 0) + wait_ms }
  if host.log then pcall(host.log,'tick '..name..' deferred: '..text..' (skip '..wait_ms..' ms)') end
end
-- The last self-loop tick: when it ran and what it said if it raised (read by /health's wake facts).
local SELFLOOP_TICK_AT, SELFLOOP_TICK_ERROR, SELFLOOP_TICK_LOGGED = 0, "", ""
function M.selfloop_tick_state() return { at = SELFLOOP_TICK_AT, error = SELFLOOP_TICK_ERROR } end

-- The one rule the tick's caller follows, pure enough to drive from a row: a raise is logged BY NAME, once per
-- distinct error, and a clean tick clears the memo so a returning error is logged again.
function M.record_tick(called, failure)
  SELFLOOP_TICK_AT = os.time()
  if called then
    SELFLOOP_TICK_ERROR, SELFLOOP_TICK_LOGGED = "", ""
    SELFLOOP_TICK_OKS = (SELFLOOP_TICK_OKS or 0) + 1
    return
  end
  local reason = tostring(failure):gsub("^.*:%d+: ", ""):sub(1, 200)
  SELFLOOP_TICK_ERROR = reason
  if reason ~= SELFLOOP_TICK_LOGGED then
    SELFLOOP_TICK_LOGGED = reason
    if type(host) == "table" and type(host.log) == "function" then
      pcall(host.log, "selfloop_tick_failed: " .. reason)
    end
  end
end

function wa_orchestrator_tick()
  phase('orchestrator',function() dofile("lua/core/orchestrator.lua").tick(M) end)
  phase('completions',function() completions.tick(M) end)
  -- The model's own wakes (docs/SELF-LOOP.md): due rows are handed to the same run scheduler, so a
  -- session no browser is watching still keeps a promise it made to itself. Eligibility and state are
  -- in Lua; this tick only gives the loop a heartbeat that outlives a single interpreter turn.
  -- A pending handle that settled with nobody waiting wakes its session (21/11): one status read per
  -- open handle, and one durable one-shot wake per settle, which the self-loop tick right below then
  -- dispatches. This is the half that works with ONLY the node serving - no terminal, no reader
  -- (lua/core/handle_wake.lua).
  phase('handle-wake',function() dofile('lua/core/handle_wake.lua').sweep() end)
  -- THE TICK NEVER DIES SILENTLY (Fable 24/11, from the live stall). MEASURED: this was a bare `pcall`, so when
  -- the tick raised - "no such column: run_id", on a ledger created before r8a3 - nothing anywhere said so: the
  -- node answered /health, looked alive, and dispatched nothing for 2.5 hours. The rule lives in M.record_tick so a
  -- row can drive it with the same code the tick runs (a fixture that just breaks the schema can be healed by
  -- setup()'s own upgrade before the tick ever runs).
  local called, failure = pcall(dofile('lua/core/selfloop.lua').tick)
  M.record_tick(called, failure)
  -- The tick's own result, handed to the facts: it is how the node says which due rows it is deliberately NOT
  -- dispatching (a build waits or installs), so a landing node is not reported as a stalled one.
  local tick_result = called and type(failure) == "table" and failure or nil
  -- AND THE NODE SAYS WHAT ITS OWN WAKE STATE IS (Fable 24/11, from the live stall). This entry is what the
  -- placement thread calls every two seconds; its answer is stored by the serving layer and published as
  -- /health's `wakes` (rust/wa-capabilities/src/serve.rs), so a dead tick is visible from outside with no
  -- interpreter and no paid turn. The facts are read AFTER M.record_tick has recorded the outcome, so the
  -- raise that stops a dispatch is in the same answer that reports it - and a tick that raised still reports.
  -- ONE instance of the scheduler serves both halves of this answer: the one that is handed this tick's
  -- outcome is the one asked for the facts. (`dofile` runs the file again, so the table it answers from is
  -- not the one a second load would return - handing the outcome to a DIFFERENT copy would report `unknown`.)
  local scheduler = dofile('lua/core/selfloop.lua')
  if type(scheduler.set_tick_state_source) == "function" then scheduler.set_tick_state_source(M.selfloop_tick_state) end
  local facts_ok, facts = pcall(function() return scheduler.wake_facts({ tick_out = tick_result }) end)
  if not facts_ok then
    return json.encode({ wakes = { known = false, reason = "wake_facts_failed",
      error = tostring(facts):sub(1, 200) } })
  end
  facts.known = true
  return json.encode({ wakes = facts })
end

-- THE NODE'S ENTRY, ALSO BY NAME ON THE MODULE (r8c iii): the node calls the global, and a row that wants to
-- exercise it had no reachable handle - so the same function object is exported here.
M.orchestrator_tick = wa_orchestrator_tick

return M
