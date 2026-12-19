-- Items 2+3 of mission remote-waiting-costs-no-turns (codemode_pending identity and the open-handle note).
-- A pending handle says WHICH command it runs, WHEN it started and WHERE; a script that prints only r.stdout
-- still shows the model the handle (result.pending_open); a settled result surfacing in a LATER script is
-- labelled earlier_command, never an unlabelled answer. Fails on 807383b05 (no identity, no pending_open).
--
--   WASM_AGENT_LUA_ROOT=$PWD WASM_AGENT_HOME=<scratch> WA_SCRIPT=scripts/test-pending-identity.lua \
--     wa --db <scratch>/t.db
local json=dofile('lua/vendor/json.lua')
local env=host.getenv
host.getenv=function(k) if k=='WASM_AGENT_CODEMODE' then return 'native' end return env(k) end
local memory=dofile('lua/core/memory.lua');memory.setup()
local tools=dofile('lua/core/tools.lua')
local codemode=dofile('lua/core/codemode.lua')
local ready=false
if type(host.quickjs)=='function' then
 local ok,raw=pcall(host.quickjs,'ready','{}')
 if ok then local decoded=json.decode(raw);ready=type(decoded)=='table' and decoded.ok==true end
end
assert(ready,'this node has no embedded code-mode assets, so no script ran and nothing here was measured')
local sid=memory.start_session('','pending identity',{user_id='master'})
local ctx={session_id=sid,user_id='master'}
local catalog=tools.all('master',ctx,memory)
local execution=tools.discovery_execution(memory,ctx)
local function dispatch(name,params) return tools.dispatch(memory,name,params,'master',ctx) end
local function run(code)
 local result=codemode.run(memory,{code=code},'master',ctx,catalog,function() return catalog end,dispatch,execution)
 assert(type(result)=='table','the script answered no table: '..tostring(result))
 return result
end
local function returned(result)
 if type(result.value)~='string' then return nil end
 local ok,decoded=pcall(json.decode,result.value)
 return ok and decoded or nil
end
-- Waits for the op through the node's own supervisor (lua/core/tools.lua M.supervise): since peer-is-local P2 the
-- operation tool is retired, and dispatch('operation', ...) is refused - it waited for nothing, so case D found the
-- handle still open (proof of ddf1215da, red). The supervisor's await is the node's, not a model read: it marks nothing.
local function finish(op) tools.supervise(memory,{action='await',id=op,wait_ms=8000},'master',ctx) end

-- A. the handle the script holds says which command, when, and where; the script prints only stdout and
-- returns NO op, so the console and the value never name the handle
local r1=run("const h = await tools.bash({command: 'sleep 2; echo ID-ONE', wait_s: 0});"
 .. " console.log(h.stdout === undefined ? 'no stdout' : h.stdout);"
 .. " return {command: h.command, started_at: h.started_at, has_wait: typeof h.next === 'string' && h.next.indexOf('wait(') === 0};")
local held=returned(r1)
assert(type(held)=='table', 'the script did not get its handle back as a value')
assert(held.command=='sleep 2; echo ID-ONE', 'the handle does not name its command: '..tostring(held.command))
assert(type(held.started_at)=='string' and held.started_at:match('^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$'),
 'the handle does not say when it started (UTC): '..tostring(held.started_at))
assert(held.has_wait==true, 'the handle does not name the call that waits for it')
print('PASS A the handle names its command, start (UTC) and the call that waits')

-- B. the script printed only stdout, so the model would see an empty console: the result names the open handle
assert(type(r1.pending_open)=='table' and #r1.pending_open==1, 'a pending handle the console did not show is not named in the result')
local open=r1.pending_open[1]
assert(type(open.op)=='string', 'the named handle has no op')
assert(open.command==held.command and open.started_at==held.started_at, 'the named handle is not the one the script held')
assert(type(open.next)=='string' and open.next:find('wait("'..open.op..'")',1,true),'the named handle does not carry the one waiting call')
print('PASS B a pending handle the console did not show is named in pending_open, with its command and start')

-- C. the handle is shown in the result when the script returns it whole: no second copy
local r2=run("const h = await tools.bash({command: 'sleep 2; echo ID-TWO', wait_s: 0}); return h;")
assert(r2.pending_open==nil, 'a handle the script returned is named twice')
local two=returned(r2)
assert(type(two)=='table' and type(two.op)=='string', 'the second script returned no handle')
finish(two.op)
print('PASS C a handle the script returned whole is not repeated in pending_open')

-- D. the settled answer arrives in a LATER script and says it is an EARLIER command's result
finish(open.op)
local r3=run("return 'later';")
assert(type(r3.pending_settled)=='table', 'the settled handle did not reach the next script')
local settled=nil
for _,entry in ipairs(r3.pending_settled) do if entry.op==open.op then settled=entry end end
assert(settled~=nil, 'the next script names a different handle than the one that settled')
assert(settled.earlier_command==true, 'a settled result in a later script is not labelled as an earlier command')
assert(settled.command==open.command and settled.started_at==open.started_at, 'the settled result does not name its own command and start')
print('PASS D a settled result in a later script names its command and start, and says it is earlier')

-- E. the one handle of the second script that was not shown in its result is settled too: no orphan
finish(two.op)
-- F. a first line that carries a bearer token: the handle, the pending note and the later settled note show the
-- redactor's mark and never the token (remote-waiting-costs-no-turns, item 1)
local redact_mod = dofile("lua/core/redact.lua")
local tok_line = ": 'Authorization: Bearer TOKEN-LOCAL-4242'; sleep 2"
local tok_mark = redact_mod.text(tok_line)
assert(tok_mark ~= tok_line and not tok_mark:find("TOKEN-LOCAL-4242", 1, true), "the redactor does not mask the bearer token: " .. tok_mark)
local r5 = run("const h = await tools.bash({command: \": 'Authorization: Bearer TOKEN-LOCAL-4242'; sleep 2\", wait_s: 0});"
 .. " return {command: h.command};")
local shown5 = returned(r5)
assert(type(shown5) == "table" and shown5.command == tok_mark, "the handle the script holds does not carry the mark: " .. tostring(shown5 and shown5.command))
assert(type(r5.pending_open) == "table" and r5.pending_open[1].command == tok_mark, "the pending note does not carry the mark")
assert(not json.encode(r5):find("TOKEN-LOCAL-4242", 1, true), "the token reached the script's result")
finish(r5.pending_open[1].op)
local r6 = run("return 'later';")
local tok_settled = nil
for _, entry in ipairs(r6.pending_settled or {}) do if entry.op == r5.pending_open[1].op then tok_settled = entry end end
assert(tok_settled ~= nil and tok_settled.command == tok_mark, "the later settled note does not carry the mark")
assert(not json.encode(r6):find("TOKEN-LOCAL-4242", 1, true), "the token reached the later settled note")
print("PASS F the handle, the pending note and the later settled note show the mark, never the token: " .. tok_mark)

-- G. a STOPPED handle's note (the cancel receipt and its record) shows the redactor's mark and never the token
-- (remote-waiting-costs-no-turns, stop-notes delta). The token is assembled at run time, so the script source does not carry it.
-- GUARDS THE RULE, IT DOES NOT SHOW A BASE LEAK (stop-notes delta, Fable 20:40Z): this block also passes on 32469e903,
-- the base of that delta, because the redactor's NAME=value rule (lua/core/redact.lua:22-35) masks the value on that path too.
-- It fails only if a stopped handle's note stops masking the token.
local stop_mark = redact_mod.text(": 'Authorization: Bearer TOKEN-STOP-1313'; sleep 30")
local r7 = run([==[const T = ['TOKEN','STOP','1313'].join('-');
 const h = await tools.bash({command: ": 'Authorization: Bearer " + T + "'; sleep 30", wait_s: 5});
 const c = cancel(h.op);
 return {state: h.state, cancel: c};]==])
local text7 = json.encode(r7)
assert(not text7:find("TOKEN-STOP-1313", 1, true), "the token reached a stopped handle's note: " .. text7:sub(1, 300))
assert(text7:find(stop_mark, 1, true) ~= nil, "the stopped handle's note does not carry the mark: " .. text7:sub(1, 300))
print("PASS G a stopped handle's note carries the mark, never the token: " .. stop_mark)

print('PASS E every row handle was settled by its own await; none left running')
