-- Test the rendered operator guide, not a tool dispatch or a project instruction.
local memory = dofile('lua/core/memory.lua'); memory.setup()
local agent = dofile('lua/core/agent.lua')
local checks = 0
local function check(value, label)
  assert(value, label)
  checks = checks + 1
end

local function prompt(role, enabled)
  return agent.system_prompt(role, nil, nil, nil, 'progressive', {orchestration_enabled=enabled})
end
local tag = '<orchestration>(.-)</orchestration>'
local guide = assert(prompt('master', true):match(tag), 'missing operator guide')
check(guide == prompt('master', false):match(tag), 'the guide stays stable across mode changes')
check(not prompt('guest', true):match(tag), 'no operator guide for guests')
local child = agent.subagent_system_prompt({role='master', subagent={may_spawn=true}},
  dofile('lua/core/tools.lua').all_for({spawn=true, subagent=true}, 'master'))
check(not child:match(tag) and not child:find('lifecycle:"independent"', 1, true),
  'even a delegating child gets no independent coordinator instructions')

-- Pin the distinct handles, grants and delivery rules at the point the model sees them.
for _, text in ipairs({
  'sibling:true', 'supervised child', 'subagent_id',
  'local master with orchestration on', 'tools.spawn({lifecycle:"independent",profile:"coordinator",scope:',
  'idempotency_key,locks:{may_spawn:true,mcp:[]}', 'report_on:["blocked","decision","failed","completed"]',
  'session_id: a durable ownership receipt, not delivery', 'isolated leaf workers',
  'No arbitrary shell, builds, landing or recursion', 'exact authorized MCP tool names',
  'Same-owner peers', 'tools.session_send({session_id,text,delivery,idempotency_key})', 'kind (progress, decision, blocked, failed or completed) instead of delivery',
  'wake, quiet or steer', 'report_on selects', 'progress stays quiet',
  'tools.inbox({action:"list",unread:true})', 'tools.subscribe({delivery:"inbox",event,timeout_seconds})',
  'not authorization', 'verified landing owner', 'idle instead of polling',
}) do
  check(guide:find(text, 1, true), 'missing from operator guide: ' .. text)
end
print('coordinator envelope ok (' .. checks .. ' checks)')
