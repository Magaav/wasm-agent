-- BUG F: `operation start` with no timeout_seconds ran under the runner's kind default (300 s for a command)
-- and the long timeout_notice that said so was cut in the model's view. The schema now states the default,
-- and the receipt carries one short, untruncated line.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local checks=0;local function check(v,label) assert(v,label);checks=checks+1 end
local tools=dofile('lua/core/tools.lua')
local params=tools.parameters('operation','master')
local desc=tostring(((params or {}).properties or {}).timeout_seconds and params.properties.timeout_seconds.description or '')
check(desc:find('defaults to 300s for a command',1,true),'the schema states the default: '..desc)

local sid=memory.start_session('','op timeout',{user_id='master'})
local ctx={role='master',user_id='master',session_id=sid}
local started=tools.dispatch(memory,'operation',{action='start',command='true'},'master',ctx)
check(started.error==nil,'the start ran: '..json.encode(started):sub(1,300))
check(started.timeout_source=='default' and tonumber(started.timeout_ms)==300000,'the runner applied its 300 s command default: '..tostring(started.timeout_ms))
check(started.timeout=='timeout 300s (default); pass timeout_seconds for longer work','the receipt says so in one short line: '..tostring(started.timeout))
local explicit=tools.dispatch(memory,'operation',{action='start',command='true',timeout_seconds=7},'master',ctx)
check(explicit.error==nil and explicit.timeout_source=='caller' and explicit.timeout==nil,'a caller value is not re-announced: '..json.encode(explicit):sub(1,200))
for _,id in ipairs({started.operation_id,explicit.operation_id}) do
  if id then tools.dispatch(memory,'operation',{action='wait',id=id,wait_ms=5000},'master',ctx) end
end
-- Other kinds say which default applied.
local built=tools.timeout_line({timeout_source='default',timeout_kind='build',timeout_ms=5400000})
check(built.timeout=='timeout 5400s (build default); pass timeout_seconds for longer work','a build names its default: '..tostring(built.timeout))
check(tools.timeout_line({timeout_source='caller',timeout_ms=1000}).timeout==nil,'no line for a caller value')
print('operation default timeout ok ('..checks..' checks)')
