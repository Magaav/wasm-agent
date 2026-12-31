-- spawn(prompt, locks): THE MODEL SURFACE, and a lock only ever NARROWS (subagent redesign step 4).
--
-- What this row is for, in the order the model meets it:
--   (a) a lock that widens is REFUSED BY NAME - which lock widened, and what the caller actually holds;
--   (b) a profile is a SAVED LOCK PRESET and an explicit `locks` NARROWS it (and a lock naming something
--       the preset does not save is refused, never silently dropped);
--   (c) may_land is a LOCK, held or not held, granted only by a holder - and landing follows it, not a
--       profile id (integrate.lua);
--   (d) may_spawn is what lets a child start a session, and the depth cap still bounds it;
--   (e) a `paths` lock is enforced for write and edit, and for bash by containment (step 6: a mount
--       namespace, so the refusal names the boundary bash now has instead of one it does not).
--   (f) code mode is a LOCK too (step 8): a child holds `run` and the four primitives it calls, or it does
--       not - the profile id decides nothing. The row names an operator's OWN preset beside the builtin one,
--       because that is the only case the old id branch could ever answer for.
--
-- The native child runtime is FAKED here (host.subagent): the child spec the admission would have carried is
-- captured, so the row proves the policy and the surface, not a child's own work and not this tree's Rust.
local json = dofile('lua/vendor/json.lua')
local env = host.getenv
host.getenv = function(key) if key == 'WASM_AGENT_CODEMODE' then return nil end return env(key) end
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local subagents = dofile('lua/core/subagents.lua')
local orchestration = dofile('lua/core/orchestration_mode.lua')
local integrate = dofile('lua/core/integrate.lua')

local checks = 0
local function check(value, label) if not value then error('FAIL: ' .. label, 2) end checks = checks + 1 end
local function show(value) return json.encode(value == nil and 'nil' or value):sub(1, 400) end

-- The surface itself must exist before anything below can be measured on it.
check(type(subagents.narrow) == 'function', 'subagents.narrow is the lock check of spawn(prompt, locks)')
check(type(subagents.holds) == 'function', 'subagents.holds is what a caller may give away')
check(type(subagents.preset) == 'function', 'a profile resolves to a saved lock preset')

-- The admission is FAKED so the child spec can be read back: no child process, no model call.
local specs = {}
local children = {}
host.subagent = function(action, payload)
  local args = json.decode(payload or '{}')
  if action == 'start' then
    specs[#specs + 1] = args
    local id = 'child-' .. #specs
    local row = { subagent_id = id, task_id = id, session_id = args.session_id,
      parent_session_id = args.parent_session_id, state = 'running', settled = false, profile = args.profile,
      -- The runtime's record carries the spec the child was admitted with, which is how a grant reaches the
      -- parent again through status (section (g) below reads build/steer off it).
      build = args.build, steer = args.steer }
    children[id] = row
    return json.encode(row)
  elseif action == 'status' then
    local row = children[tostring(args.id or '')]
    if not row then return json.encode({ error = 'unknown_subagent' }) end
    return json.encode(row)
  elseif action == 'list' then
    return json.encode({ subagents = {}, count = 0 })
  elseif action == 'resolve' then
    return json.encode({ found = false })
  end
  return json.encode({ error = 'fixture_unhandled:' .. tostring(action) })
end

local function session(title)
  local sid = memory.start_session('', title, { user_id = 'master' })
  local ctx = { session_id = sid, user_id = 'master', role = 'master' }
  local on = orchestration.control({ mode_action = 'set', enabled = true, revision = 0 }, ctx)
  assert(on.ok, 'orchestration on for the fixture session: ' .. show(on))
  return sid, ctx
end

-- ============================================================ (a) A LOCK THAT WIDENS IS REFUSED BY NAME
local sid, ctx = session('locks widening')
local locks, refused = subagents.narrow({ tools = { 'nonesuch_tool_xyz' } }, ctx)
check(locks == nil and type(refused) == 'table' and refused.error == 'spawn_lock_widens',
  'a tool this session does not hold is a widening: ' .. show(refused))
check(refused.lock == 'tools', 'the refusal names WHICH lock widened: ' .. tostring(refused.lock))
check(tostring(refused.message):find('nonesuch_tool_xyz', 1, true) ~= nil,
  'and names what widened: ' .. tostring(refused.message))
check(tostring(refused.holds):find('read', 1, true) ~= nil and tostring(refused.message):find('it holds ', 1, true) ~= nil,
  'and what the caller actually holds: ' .. tostring(refused.message))
check(refused.effect == 'none' and refused.not_started == true, 'and nothing started: ' .. show(refused))

-- The same rule with a REAL tool from a REAL catalogue: what a master holds and a guest does not.
local function catalogue(role)
  local set = {}
  for _, item in ipairs(tools.catalog(role)) do set[item['function'].name] = true end
  return set
end
local master_tools, guest_tools = catalogue('master'), catalogue('guest')
local withheld
for _, name in ipairs({ 'write', 'edit', 'bash', 'client', 'remote', 'integrate', 'spawn' }) do
  if master_tools[name] and not guest_tools[name] then withheld = name break end
end
check(withheld ~= nil, 'the fixture finds a tool a master holds and a guest does not')
local guest_locks, guest_refused = subagents.narrow({ tools = { withheld } }, { role = 'guest', user_id = 'guest1', session_id = '' })
check(guest_locks == nil and guest_refused.error == 'spawn_lock_widens' and guest_refused.lock == 'tools',
  'a guest session cannot grant `' .. tostring(withheld) .. '`, which it does not hold: ' .. show(guest_refused))

-- An unknown lock kind is refused, not ignored: no lock names deploy, Sentinel or /update (GOAL Decisions 2).
local _, unknown = subagents.narrow({ deploy = true }, ctx)
check(unknown.error == 'spawn_locks_invalid' and tostring(unknown.field):find('deploy', 1, true) ~= nil,
  'an unknown lock kind is refused by name (deploy is an operator guard, never a lock): ' .. show(unknown))

-- ============================================================ (b) A PRESET IS NARROWED, NEVER WIDENED
local before = #specs
local narrow_spawn = tools.dispatch(memory, 'spawn',
  { prompt = 'read the tree', profile = 'explore', locks = { tools = { 'read' } } }, 'master', ctx)
check(type(narrow_spawn) == 'table' and narrow_spawn.error == nil, 'spawn accepts a lock that narrows: ' .. show(narrow_spawn))
check(#specs == before + 1, 'and admitted exactly one child')
local spec = specs[#specs]
check(spec.profile == 'explore', 'the child was admitted on the explore preset: ' .. tostring(spec.profile))
check(type(spec.allowed_tools) == 'table' and #spec.allowed_tools == 1 and spec.allowed_tools[1] == 'read',
  'the explicit tools lock narrows the preset to exactly read: ' .. show(spec.allowed_tools))

local outside = tools.dispatch(memory, 'spawn',
  { prompt = 'write it', profile = 'explore', locks = { tools = { 'write' } } }, 'master', ctx)
check(outside.error == 'spawn_lock_exceeds_preset',
  'a lock naming a tool the preset does not save is refused, not dropped: ' .. show(outside))
local before_wide = #specs
local widened = tools.dispatch(memory, 'spawn',
  { prompt = 'x', profile = 'explore', locks = { tools = { 'nonesuch_tool_xyz' } } }, 'master', ctx)
check(widened.error == 'spawn_lock_widens' and widened.lock == 'tools',
  'the surface refuses a widening by the lock name: ' .. show(widened))
check(#specs == before_wide, 'and started no child for it')

-- ============================================================ (c) may_land: HELD vs NOT HELD
local child_ctx = { session_id = sid, user_id = 'master', role = 'master',
  subagent = { id = 'explore', allowed = { read = true }, allowed_tools = { 'read' }, depth = 1,
    limits = { timeout_seconds = 60, max_tokens = 1000 } } }
local _, land_refused = subagents.narrow({ may_land = true }, child_ctx)
check(land_refused.error == 'spawn_lock_widens' and land_refused.lock == 'may_land',
  'a child that holds no may_land cannot grant it: ' .. show(land_refused))
local operator_locks = subagents.narrow({ may_land = true, may_spawn = false }, ctx)
check(operator_locks and operator_locks.may_land == true and operator_locks.may_spawn == false,
  'the operator session holds may_land and can grant it (and may refuse may_spawn): ' .. show(operator_locks))

-- A PRESET IS DATA: the worker preset saves may_land, and it is worth nothing to a caller that does not hold it.
local worker = assert(subagents.resolve('orchestration-worker', ctx))
local worker_preset = subagents.preset(worker, subagents.holds(ctx))
check(worker_preset.may_land == true, 'the orchestration-worker preset saves may_land: ' .. show(worker_preset.may_land))
local worker_for_child = subagents.preset(worker, subagents.holds(child_ctx))
check(worker_for_child.may_land == false,
  'and grants nothing to a caller that does not hold it (data, not authority): ' .. show(worker_for_child.may_land))
check(subagents.preset(worker, subagents.holds(child_ctx)).may_spawn == false,
  'no preset grants may_spawn to a caller that does not hold it')

-- Through the surface: the parent grants, the child's spec carries it, and an explicit false takes it back.
local granted = tools.dispatch(memory, 'spawn', { prompt = 'land it', locks = { may_land = true } }, 'master', ctx)
check(type(granted) == 'table' and granted.error == nil, 'spawn grants may_land to a child: ' .. show(granted))
check(specs[#specs].may_land == true, 'the child spec carries may_land: ' .. show(specs[#specs].may_land))
local plain = tools.dispatch(memory, 'spawn', { prompt = 'read only' }, 'master', ctx)
check(type(plain) == 'table' and plain.error == nil, 'spawn with no locks still works: ' .. show(plain))
check(specs[#specs].may_land == nil and specs[#specs].may_spawn == nil,
  'and grants nothing it was not asked for: ' .. show(specs[#specs].may_land))

-- ONE OWNER FOR LANDING: integrate answers the lock, not the profile id.
local no_lock = integrate.run(memory, { user_id = 'master', session_id = sid, run_id = 'land-fixture',
  subagent = { id = 'orchestration-worker' } })
check(no_lock.error == 'landing_requires_may_land' and no_lock.effect == 'none',
  'a child running the worker profile without the lock cannot land: ' .. show(no_lock))
local held = integrate.run(memory, { user_id = 'master', session_id = sid, run_id = 'land-fixture',
  subagent = { id = 'explore', may_land = true } })
check(held.error ~= 'landing_requires_may_land',
  'a child holding may_land passes the landing guard whatever its profile: ' .. show(held))

-- ============================================================ (d) may_spawn: THE ONE NESTING PERMISSION
local function child(may_spawn, depth_cap)
  local sub = { id = 'explore', allowed = { read = true, spawn = may_spawn == true }, allowed_tools = { 'read' },
    depth = 1, limits = { timeout_seconds = 60, max_tokens = 50000 }, may_spawn = may_spawn }
  if depth_cap ~= nil then sub.depth_cap = depth_cap end
  return { session_id = sid, user_id = 'master', role = 'master', subagent = sub }
end
local nested = subagents.start({ prompt = 'x' }, child(false))
check(nested.error == 'may_spawn_not_held', 'a child without may_spawn cannot start a session: ' .. show(nested))
-- DEPTH LAYERS (Victor 31/12): a child that holds may_spawn starts a grandchild by default; the call sets
-- how many nested layers its tree may use (default 2, max 5), and a child can only narrow what it was given.
local spawning = subagents.start({ prompt = 'x', profile = 'explore' }, child(true))
check(spawning.subagent_id ~= nil, 'a child that holds may_spawn starts a grandchild by default: ' .. show(spawning))
check(specs[#specs].depth == 2 and specs[#specs].depth_cap == 2,
  'the grandchild spec carries the caller level (2) and the default cap of 2 layers: ' .. show(specs[#specs].depth_cap))
local one_layer = subagents.start({ prompt = 'x', profile = 'explore', depth = 1 }, child(true))
check(one_layer.subagent_id ~= nil and specs[#specs].depth_cap == 1,
  'depth=1 grants no layer below the child: ' .. show(specs[#specs].depth_cap))
local capped_five = subagents.start({ prompt = 'x', profile = 'explore', depth = 9 }, child(true))
check(capped_five.subagent_id ~= nil and specs[#specs].depth_cap == 5,
  'depth is capped at the node maximum of 5 layers: ' .. show(specs[#specs].depth_cap))
local narrowed = subagents.start({ prompt = 'x', profile = 'explore', depth = 5 }, child(true, 2))
check(narrowed.subagent_id ~= nil and specs[#specs].depth_cap == 2,
  'a child can only narrow the depth cap it was granted: ' .. show(specs[#specs].depth_cap))
local bad_depth = subagents.start({ prompt = 'x', profile = 'explore', depth = 0 }, child(true))
check(bad_depth.error == 'depth_invalid', 'depth 0 is refused by name: ' .. show(bad_depth))
local function level_session(level, cap)
  local sub = { id = 'explore', allowed = { read = true, spawn = true }, allowed_tools = { 'read' },
    depth = level - 1, limits = { timeout_seconds = 60, max_tokens = 50000 }, may_spawn = true }
  if cap ~= nil then sub.depth_cap = cap end
  return { session_id = sid, user_id = 'master', role = 'master', subagent = sub }
end
local third = subagents.start({ prompt = 'x', profile = 'explore' }, level_session(3, 2))
check(third.error == 'depth_exceeded', 'level 3 is refused by the default 2-layer cap: ' .. show(third))
local fifth = subagents.start({ prompt = 'x', profile = 'explore' }, level_session(5, 5))
check(fifth.subagent_id ~= nil, 'level 5 may spawn under a 5-layer cap: ' .. show(fifth))
local sixth = subagents.start({ prompt = 'x', profile = 'explore' }, level_session(6, 5))
check(sixth.error == 'depth_exceeded', 'level 6 is refused by the 5-layer cap: ' .. show(sixth))
-- The node ceiling is one env value: WASM_AGENT_SUBAGENT_MAX_DEPTH=1 restores the old one-layer default.
local wrapped_env = host.getenv
host.getenv = function(key)
  if key == 'WASM_AGENT_SUBAGENT_MAX_DEPTH' then return '1' end
  return wrapped_env(key)
end
local old_default = subagents.start({ prompt = 'x', profile = 'explore' }, ctx)
check(old_default.subagent_id ~= nil and specs[#specs].depth_cap == 1,
  'the env ceiling 1 caps the default depth at 1 layer: ' .. show(specs[#specs].depth_cap))
local old_refused = subagents.start({ prompt = 'x', profile = 'explore' }, child(true))
check(old_refused.error == 'depth_exceeded', 'and with the env ceiling at 1 a child cannot spawn: ' .. show(old_refused))
host.getenv = wrapped_env

-- A SPAWNING CHILD CANNOT HAND OUT A PRESET IT DOES NOT HOLD (the clamp, through the surface): the worker
-- preset saves bash, write, edit and may_land, and a read-only child must pass none of them on. The child
-- holds read and may_spawn, so the grandchild gets read plus the spawn door the lock opens, and nothing else.
local nested_worker = subagents.start({ prompt = 'x', profile = 'orchestration-worker', locks = { may_spawn = true } }, child(true))
check(nested_worker.subagent_id ~= nil, 'a nested level starts under the 2-layer default: ' .. show(nested_worker))
local nw = specs[#specs]
local nw_allowed = {}
for _, name in ipairs(nw.allowed_tools or {}) do nw_allowed[name] = true end
check(nw_allowed.read and nw_allowed.spawn and not nw_allowed.bash and not nw_allowed.write and not nw_allowed.integrate,
  'and the worker preset grants it nothing it does not hold, plus spawn from the may_spawn lock: ' .. show(nw.allowed_tools))
check(nw.may_spawn == true, 'and the may_spawn lock travels in the spec: ' .. show(nw.may_spawn))
-- Without the may_spawn lock the child keeps no spawn door, even when the caller holds may_spawn.
local no_door = subagents.start({ prompt = 'x', profile = 'explore' }, child(true))
local nd_allowed = {}
for _, name in ipairs(specs[#specs].allowed_tools or {}) do nd_allowed[name] = true end
check(no_door.subagent_id ~= nil and not nd_allowed.spawn, 'a child not granted may_spawn gets no spawn tool: ' .. show(specs[#specs].allowed_tools))
-- The fixture carries depth 0 so the one more level this check needs is allowed by the cap: the clamp is
-- the policy an OPERATOR profile that does allow nesting meets on its first level down.
local before_grand = #specs
local nesting = { session_id = sid, user_id = 'master', role = 'master',
  subagent = { id = 'explore', allowed = { read = true, spawn = true }, allowed_tools = { 'read' }, depth = 0,
    limits = { timeout_seconds = 60, max_tokens = 50000 }, may_spawn = true } }
local grand = subagents.start({ prompt = 'read only', profile = 'orchestration-worker' }, nesting)
check(grand and grand.subagent_id ~= nil, 'a spawning child is admitted and its preset is clamped: ' .. show(grand))
local gspec = specs[#specs]
local gallowed = {}
for _, name in ipairs(gspec.allowed_tools or {}) do gallowed[name] = true end
check(not gallowed.bash and not gallowed.write and not gallowed.integrate,
  'and the worker preset grants it nothing it does not hold: ' .. show(gspec.allowed_tools))
check(gspec.may_land == nil and gspec.may_spawn == nil,
  'and no permission it does not hold travels with the preset: ' .. show(gspec.may_land))
check(#specs == before_grand + 1, 'exactly one grandchild was admitted')

-- THE TOOL FENCE NAMES THE SAME PERMISSION: a child that has the tool but not the lock is refused by name,
-- before the facade is reached at all (lua/core/tools.lua).
local with_tool = { session_id = sid, user_id = 'master', role = 'master',
  subagent = { id = 'explore', allowed = { read = true, spawn = true }, allowed_tools = { 'read', 'spawn' },
    depth = 1, limits = { timeout_seconds = 60, max_tokens = 50000 }, may_spawn = false } }
local fenced = tools.dispatch(memory, 'spawn', { prompt = 'x' }, 'master', with_tool)
check(fenced.error == 'may_spawn_not_held' and fenced.effect == 'none',
  'the tool fence names the permission the child lacks: ' .. show(fenced))
with_tool.subagent.may_spawn = true
local unfenced = tools.dispatch(memory, 'spawn', { prompt = 'x', profile = 'explore' }, 'master', with_tool)
check(unfenced.error ~= 'may_spawn_not_held' and unfenced.error ~= 'not_granted_to_workers: spawn is not granted',
  'and a child holding may_spawn is not fenced by name: ' .. show(unfenced))

-- ============================================================ (e) A paths LOCK IS ENFORCED FOR WRITE/EDIT
local locked = { session_id = sid, user_id = 'master', role = 'master',
  subagent = { id = 'explore', allowed = { read = true, write = true, edit = true, bash = true },
    allowed_tools = { 'read', 'write', 'edit', 'bash' }, paths = { '/tmp/wa-spawn-locks/root' } } }
local outside_write = tools.dispatch(memory, 'write', { path = '/tmp/wa-spawn-locks/elsewhere/x.txt', content = 'x' },
  'master', locked)
check(outside_write.error == 'path_lock_outside' and outside_write.effect == 'none',
  'a write outside the locked roots is refused: ' .. show(outside_write))
check(tostring(outside_write.fix):find('mount namespace', 1, true) ~= nil,
  'and the refusal names the boundary bash now has under the same lock (a mount namespace), not a promise: ' .. tostring(outside_write.fix))
local inside_write = tools.dispatch(memory, 'write',
  { path = '/tmp/wa-spawn-locks/root/ok.txt', content = 'x' }, 'master', locked)
check(inside_write.error ~= 'path_lock_outside', 'a write inside the locked roots is not refused by the lock: ' .. show(inside_write))
local unlocked_write = tools.dispatch(memory, 'write',
  { path = '/tmp/wa-spawn-locks/elsewhere/y.txt', content = 'x' }, 'master', ctx)
check(unlocked_write.error ~= 'path_lock_outside',
  'a session with no paths lock is not held to one: ' .. show(unlocked_write))


-- ============================================================ (f) CODE MODE IS A LOCK, NOT A PROFILE ID
-- The child below is an operator's OWN authorized preset: the one shape an id branch could answer for, because
-- every builtin but orchestration-worker lacks `bash` and `run` (explore and guest), so the primitives above it
-- already refuse them. The locks are what decide; the id is a name.
local policy = dofile('lua/core/codemode_policy.lua')
local function held(names)
  local allowed = {}
  for _, name in ipairs(names) do allowed[name] = true end
  return allowed
end
local function child_with(id, names)
  return { session_id = sid, user_id = 'master', role = 'master',
    subagent = { id = id, allowed = held(names), allowed_tools = names } }
end
local five = { 'read', 'write', 'edit', 'bash', 'run' }
check(policy.eligible(memory, 'master', child_with('orchestration-worker', five), 'native') == true,
  'the task owner holds the five primitives and gets code mode')
check(policy.eligible(memory, 'master', child_with('auditor', five), 'native') == true,
  'and a preset with any other NAME gets it too when its locks hold the same five: the lock is the rule')
check(policy.eligible(memory, 'master', child_with('auditor', { 'read', 'write', 'edit', 'run' }), 'native') == false,
  'a child missing one of the primitives (no bash) gets none of it, whatever it is called')
check(policy.eligible(memory, 'master', child_with('guarded', { 'read', 'write', 'edit', 'bash' }), 'native') == false,
  'and a child with no `run` does not either')

-- ============================================================ (g) THE LAW: build AND steer ARE LOCKS
-- docs/EVOLUTION-PLAN.md section 1: DEFAULT-DENY, PARENT-GRANTABLE, RECORDED. Both are false unless the
-- calling layer grants them, for the child it starts. A granted build buys the QUEUE for the node-wide
-- build lock, never a bypass of it; a refusal keeps its name, so an ungranted attempt is legible.
local held_operator = subagents.holds(ctx)
check(held_operator.build == true and held_operator.steer == true,
  'the operator session is the root of the chain and holds both law locks, which is what lets it grant them: ' .. show(held_operator))
local held_child = subagents.holds(child_ctx)
check(held_child.build == false and held_child.steer == false,
  'a child holds neither unless its own locks say so: ' .. show(held_child))
local _, build_widened = subagents.narrow({ build = true }, child_ctx)
check(build_widened.error == 'spawn_lock_widens' and build_widened.lock == 'build',
  'a child cannot grant itself the build lock: ' .. show(build_widened))
local _, steer_widened = subagents.narrow({ steer = true }, child_ctx)
check(steer_widened.error == 'spawn_lock_widens' and steer_widened.lock == 'steer',
  'nor the steer lock: ' .. show(steer_widened))
local law_locks = subagents.narrow({ build = true, steer = true }, ctx)
check(law_locks and law_locks.build == true and law_locks.steer == true,
  'the calling layer may grant both, for the child it starts: ' .. show(law_locks))
local _, unknown_law = subagents.narrow({ buildable = true }, ctx)
check(type(unknown_law) == 'table' and unknown_law.error == 'spawn_locks_invalid',
  'and an unknown key beside them is still refused, not ignored: ' .. show(unknown_law))

-- RECORDED: the grant is on the durable spec and in the receipt the parent gets back.
local law_child = tools.dispatch(memory, 'spawn', { prompt = 'build it', locks = { build = true } }, 'master', ctx)
check(type(law_child) == 'table' and law_child.error == nil, 'spawn grants build: ' .. show(law_child))
check(specs[#specs].build == true, 'the durable spec carries the grant: ' .. show(specs[#specs].build))
check(type(law_child.locks) == 'table' and law_child.locks.build == true and law_child.locks.steer == false,
  'and the receipt prints what the child actually holds: ' .. show(law_child.locks))
check(law_child.locks.may_land == false and law_child.locks.may_spawn == false,
  'the receipt is the EFFECTIVE set, not the request: ' .. show(law_child.locks))
local plain_child = tools.dispatch(memory, 'spawn', { prompt = 'read it' }, 'master', ctx)
check(specs[#specs].build == nil and specs[#specs].steer == nil,
  'nothing granted means nothing on the spec (the default is false): ' .. show(specs[#specs].build))
check(type(plain_child.locks) == 'table' and plain_child.locks.build == false and plain_child.locks.steer == false,
  'and the receipt says so plainly: ' .. show(plain_child.locks))

-- STEER: refused BY NAME for a child that was not granted it; a granted child is not refused by the lock.
local steer_refusal = subagents.control({ action = 'steer', id = law_child.subagent_id, text = 'change it',
  idempotency_key = 'steer-fixture-1' }, ctx)
check(type(steer_refusal) == 'table' and steer_refusal.error == 'steer_not_granted',
  'a child without the steer lock answers steer_not_granted: ' .. show(steer_refusal))
check(steer_refusal.effect == 'none', 'and nothing was queued: ' .. show(steer_refusal))
local steered_child = tools.dispatch(memory, 'spawn', { prompt = 'steer me', locks = { steer = true } }, 'master', ctx)
check(type(steered_child) == 'table' and steered_child.error == nil, 'spawn grants steer: ' .. show(steered_child))
local steer_answer = subagents.control({ action = 'steer', id = steered_child.subagent_id,
  text = 'change it', idempotency_key = 'steer-fixture-2' }, ctx)
check(type(steer_answer) == 'table' and steer_answer.error ~= 'steer_not_granted',
  'a granted steer is not refused by the lock; what happens next is the steering machinery own answer: ' .. show(steer_answer))

-- THE SHELL SIDE, measured on the node-wide build lock itself (scripts/lib/build-target.sh): the marker the
-- node stamps from the grant is what the lock reads, and a granted child still QUEUES behind another build.
-- The tree is found the one way a row can: the host's own root (WA_SCRIPT is consumed by the host before a
-- script sees it), then this chunk's own path.
local script = tostring(host.getenv('WASM_AGENT_LUA_ROOT') or '') .. '/scripts/test-spawn-locks.lua'
if host.read == nil and io.open(script, 'r') == nil then
  script = tostring((debug.getinfo(1, 'S') or {}).source or '')
end
local root = script:match('^(.*)/scripts/[^/]+$') or ''
check(root ~= '' and (io.open(root .. '/scripts/lib/build-target.sh', 'r') ~= nil),
  'the fixture locates the tree it is running from: ' .. script)
if root ~= '' then
  local refused_build = tools.dispatch(memory, 'bash',
    { command = '. ' .. root .. '/scripts/lib/build-target.sh; WASM_AGENT_BUILD_LOCK=refuse wa_build_host_lock true' },
    'master', ctx)
  local said = tostring(refused_build.stdout or '') .. tostring(refused_build.stderr or '')
  check(said:find('build_lock_not_granted', 1, true) ~= nil,
    'an ungranted child is refused BY NAME by the lock itself: ' .. said:sub(1, 300) .. ' | dispatch: ' .. show(refused_build))
  check(tonumber(refused_build.code) ~= nil and tonumber(refused_build.code) ~= 0,
    'and the build did not happen: ' .. show(refused_build.code))
  -- THE QUEUE HALF LIVES IN scripts/test-build-lock-grant.sh, WHICH RUNS IN THE SAME SUITE. The row's
  -- contained bash answers an EMPTY table for a command that backgrounds a holder (measured 12/12: the
  -- dispatch of the queue command returned {} while the refuse dispatch right above it answered in
  -- full), so the queue cannot be observed from here. It is not dropped: the check holds the lock from
  -- a real shell, asserts the wait is reported and that the granted child's command then runs.
end

print('spawn locks ok (' .. checks .. ' checks; child runtime faked, no model call)')
