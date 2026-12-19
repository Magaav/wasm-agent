-- A direct code-mode call must not boot a wrapper script before the caller's script.
local unsafe = dofile('scripts/lib/test-home-guard.lua').reason({
  home = os.getenv('WASM_AGENT_HOME'), scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR'),
  root = os.getenv('WA_ROW_SCRATCH_ROOT'),
})
if unsafe then error('run-once needs a scratch ledger: ' .. unsafe) end
local tools = dofile('lua/core/tools.lua')
local direct_only = dofile('lua/core/codemode.lua').DIRECT_ONLY
local policy = dofile('lua/core/codemode_policy.lua')
local json = dofile('lua/vendor/json.lua')
local checks, failed, skipped = 0, 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print('FAIL ' .. label) end
end

local memory = dofile('lua/core/memory.lua')
local pinned = policy.pin(memory, 'master', {})
local startups = {}
local quickjs, seam = host.quickjs, host.codemode
local function observe(channel, session, call, ...)
  local entry = { channel = channel, session = session }
  startups[#startups + 1] = entry
  entry.reply = call(...)
  return entry.reply
end
if pinned.enabled then
  memory.setup()
  -- Catalogue discovery stays local; the guest only does arithmetic.
  memory.meta_set('federation.catalog.v2', json.encode({ at = host.now(), peers = {} }))
  host.quickjs = function(op, raw)
    if op == 'start' then return observe('start', nil, quickjs, op, raw) end
    return quickjs(op, raw)
  end
  if seam then
    host.codemode = function(raw)
      local req = json.decode(raw)
      if req.op == 'open' then return observe('open', req.session, seam, raw) end
      return seam(raw)
    end
  end
else
  skipped = skipped + 1
  print('SKIP guest execution: ' .. tostring(pinned.unavailable or 'code mode disabled'))
end

-- The public receipts acknowledge a guest session; a request alone does not prove a start.
local function acknowledged(entry)
  local reply = entry.reply
  if type(reply) == 'string' then reply = json.decode(reply) end
  if type(reply) ~= 'table' or reply.ok ~= true then return false end
  if entry.channel == 'start' then
    return os.getenv('WA_CODEMODE_COMPONENT') ~= '1' and type(reply.id) == 'string' and reply.id ~= ''
  end
  return type(entry.session) == 'string' and entry.session ~= '' and entry.session == reply.session
    and not reply.aborted and not reply.sandbox_failure
end

local ctx = { codemode = true, tool_call_id = 'call_probe', codemode_policy = { enabled = true } }
for _, name in ipairs({'run', 'codemode'}) do
  local reason = direct_only[name]
  check(type(reason) == 'string' and reason:find('%S'), name .. ' has a direct-only reason')
  ctx.tool_call_name = name
  local direct = tools.fence_wraps(name, ctx) == false
  if pinned.enabled then
    startups = {}
    local called, result = pcall(tools.dispatch, memory, name, { code = 'return 1+1' }, 'master',
      { tool_call_id = ctx.tool_call_id, tool_call_name = name, codemode_policy = pinned })
    if not called then host.quickjs, host.codemode = quickjs, seam; error(result, 0) end
    local started = #startups == 1 and acknowledged(startups[1])
    check(direct and result.ok == true and result.value == '2' and started,
      ('%s: expected direct return 2 and one startup; attempts=%d acknowledged=%s value=%s'):format(
        name, #startups, tostring(started), tostring(result.error or result.value)))
  else
    check(direct, name .. ' is not wrapped by the fence')
  end
end
host.quickjs, host.codemode = quickjs, seam

local connector = 'mcp_whatsapp_search'
if policy.enforced(ctx) then
  ctx.tool_call_name = 'run'
  check(tools.fence_wraps('whatsapp_search', ctx) == true
    and policy.connector(connector) and tools.fence_wraps(connector, ctx) == true,
    'a current connector is still eligible for wrapping')
else
  skipped = skipped + 1
  print('SKIP the connector half: the policy does not report code mode enforced for this context')
end
ctx.codemode_nested, ctx.tool_call_name = true, 'run'
check(tools.fence_wraps('run', ctx) == false and tools.fence_wraps(connector, ctx) == false,
  'nested calls are not wrapped, even for a connector')

print(string.format('%d checks, %d failed, %d skipped', checks, failed, skipped))
if failed > 0 then os.exit(1) end
