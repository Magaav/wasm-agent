-- wave_autoflush is reachable through the dispatcher again. Its dispatch line went with the *_many retirement
-- (d044891dc, 13/11) by accident - the same hunk took `integrate` (BUG E, restored in 8ebfb7032) - so every
-- direct call answered plugin_not_found:wave_autoflush while the schema, the catalogue entry and the module
-- (lua/core/wave_autoflush.lua M.control) all stayed. This row asks the dispatcher, not the module: the module's
-- own rows (scripts/test-wave-autoflush*.lua) call control() directly and could not see the missing line.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local tools=dofile('lua/core/tools.lua')
local checks=0;local function check(v,label) assert(v,label);checks=checks+1 end
local sid=memory.start_session('','wave dispatch',{user_id='master'})
local ctx={role='master',user_id='master',session_id=sid}

local function text(v) return json.encode(v):sub(1,300) end
-- The dispatcher stamps the HTTP-ish status on every answer; everything else is the module's.
local function body(v) local c={} for k,x in pairs(v) do if k~='status' then c[k]=x end end return json.encode(c) end
local answer=tools.dispatch(memory,'wave_autoflush',{action='status'},'master',ctx)
check(type(answer)=='table','the dispatcher answers a table: '..tostring(answer))
local err=tostring(answer.error or '')
check(not err:find('plugin_not_found',1,true),'wave_autoflush reaches its module, not plugin_not_found: '..text(answer))
-- What the module itself answers for the same call: the dispatcher must hand it over unchanged.
local direct=dofile('lua/core/wave_autoflush.lua').control({action='status'},ctx)
check(body(answer)==body(direct),'the dispatcher answers what control() answers: '..text(answer)..' vs '..text(direct))

-- An invalid action is the module's own refusal (lua/core/wave_autoflush.lua: wave_action_invalid), which only a
-- call that reached control() can produce.
local bad=tools.dispatch(memory,'wave_autoflush',{action='nonsense'},'master',ctx)
check(tostring(bad.error or ''):find('wave_action_invalid',1,true),'an invalid action is the module refusal, not plugin_not_found: '..text(bad))
print('wave autoflush dispatch ok ('..checks..' checks): '..text(answer))
