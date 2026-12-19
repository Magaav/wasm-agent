-- A CONNECTOR'S STDIO CHILD HAS A LIFE, AND KILLING IT COSTS ONE CALL (mission connector-supervisor).
--
-- Base c9b2d5f72, measured on omarchy with a scratch home and the fixture stdio peer: the first read after
-- `kill -9 <session child>` answered `mcp_session_unavailable` in 1 ms, and every read after it answered the
-- same thing - the pool kept the dead slot and nothing released it, so the connector stayed dead for ever.
-- A call whose answer was lost while the child was still alive held a durable reservation instead, and that
-- one answered `mcp_connection_uncertain` with `retry_after_s=120` until it expired.
--
-- This row is the acceptance Victor named: kill the child mid-chat, the next call works (one retry), and the
-- connector's own row says which state it went through. It runs a real probe, a real read session, real
-- operations and a real signal; nothing here is injected text or a stub answer.
local json=dofile('lua/vendor/json.lua');local memory=dofile('lua/core/memory.lua');memory.setup()
local session=dofile('lua/core/mcp_session.lua')
local mcp=dofile('lua/core/mcp.lua')
local root=assert(host.getenv('MCP_TEST_SOURCE'));local node=assert(host.getenv('WA_NODE'))
local posix=package.config:sub(1,1)=='/'
local checks=0
local function check(v,label)assert(v,label);checks=checks+1 end
local function eq(got,want,label)assert(got==want,(label or '')..': got '..tostring(got)..', want '..tostring(want));checks=checks+1 end
local function decode(raw)local ok,v=pcall(json.decode,tostring(raw or ''));return ok and type(v)=='table' and v or nil end
local function op(spec)local r=decode(host.operation('start',json.encode(spec)));if not r or not r.operation_id then return nil,r end
 return decode(host.operation('await',json.encode({id=r.operation_id,wait_for='settled',owner=r.owner}))),r end
local function out_of(settled)local text=settled and settled.stdout_path and host.read_file(settled.stdout_path) or '';return (tostring(text):gsub('%s+$',''))end

-- ---- what earns a retry, and what must not ---------------------------------------------------------
-- The texts are the ones measured (a refused connection) and the ones that must keep the reservation.
eq(session.not_submitted('io: Connection refused (os error 111)'),true,'a refused connection delivered nothing')
eq(session.not_submitted('No connection could be made because the target machine actively refused it'),true,
  'the Windows wording of the same refusal')
eq(session.not_submitted('io: failed to lookup address information: Name or service not known'),true,
  'a name that does not resolve was never submitted')
eq(session.not_submitted('io: timeout'),false,'a timeout may have delivered the call')
eq(session.not_submitted('io: Connection reset by peer'),false,'a reset after the write may have delivered it')
eq(session.not_submitted(nil),false,'no error text proves nothing')

-- ---- a real session: started, then healthy ---------------------------------------------------------
local server={id='supervisor',transport='stdio',program=node,args={root..'/scripts/fixtures/mcp-peer.mjs'},tools={echo='read'},timeout_seconds=5}
-- person=true: this fixture is the operator setting up its own connector (mcp.is_person grants 'read' only to a mark).
local ctx={user_id='master',role='master',session_id='supervisor-row',person=true}
local probe=mcp.invoke({action='probe',server=server},ctx)
check(probe.ok and probe.schema_hash,'real probe')
local input={action='call',server=server,tool='echo',arguments_json='{"value":"fixture"}',read_tools={'echo'},schema_hash=probe.schema_hash,persistent_read=true}
local first=mcp.invoke(input,ctx)
check(first.ok and first.result_json,'a read through a live session')
eq((session.session_state('supervisor') or {}).state,'healthy','the connector says the session is healthy')

-- ---- the child is killed between two calls: the next call still works ------------------------------
if posix then
 -- SCOPED TO THIS ROW'S OWN SESSION (its seed file names this scratch home): a gate that killed every
 -- mcp-session on the node would be a hazard on a node with connectors of its own, and a session left by
 -- an earlier crashed script would be read as this row's.
 local seed_dir=dofile('lua/core/paths.lua').data()..'/mcp/requests'
 local function children()return out_of((op({program='/bin/sh',args={'-c',"pgrep -af 'mcp-[s]ession.mjs' | grep -F '"..seed_dir.."' | tr '\\n' ' '"},cwd='/tmp',timeout_seconds=15,owner='test-supervisor'})))end
 local function kill_children()
  local before=children()
  local settled=op({program='/bin/sh',args={'-c',"kill -9 $(pgrep -af 'mcp-[s]ession.mjs' | grep -F '"..seed_dir.."' | cut -d' ' -f1) 2>/dev/null; for i in $(seq 1 100); do pgrep -af 'mcp-[s]ession.mjs' | grep -Fq '"..seed_dir.."' || exit 0; sleep 0.05; done; exit 1"},cwd='/tmp',timeout_seconds=20,owner='test-supervisor'})
  return before,(settled and tonumber(settled.code))
 end
 local pids,code=kill_children()
 check(pids~='','a session child was running before the kill')
 eq(code,0,'the kill left no session child behind')
 eq(children(),'','no session process survives the kill')
 local after=mcp.invoke(input,ctx)
 check(after.ok and after.result_json,'a read after the kill works, without waiting for an expiry')
 local state=session.session_state('supervisor') or {}
 eq(state.state,'healthy','the connector says which state it went through')
 check((tonumber(state.restarts) or 0)>=1,'the restart is counted')
 check(tostring(state.because)=='ended','and why: the session ended')
 -- ---- the child is killed INSIDE the call: the call was never submitted, so it is retried once ------
 local original=host.http;local armed=false
 host.http=function(method,url,headers,body)
  if armed then armed=false;local p,c=kill_children();check(p~='','a session child was running when the call was made') end
  return original(method,url,headers,body)
 end
 local before_restarts=tonumber((session.session_state('supervisor') or {}).restarts) or 0
 armed=true
 local retried=mcp.invoke(input,ctx)
 host.http=original
 check(retried.ok and retried.result_json,'a call whose session died under it is retried once, in place')
 local rows=json.decode(host.sql_query("SELECT key FROM meta WHERE key LIKE 'mcp.read_uncertain.v1:%' AND key NOT LIKE '%:at'",'[]'))
 eq(#rows,0,'a call that was never submitted leaves no reservation')
 local after_restarts=tonumber((session.session_state('supervisor') or {}).restarts) or 0
 eq(after_restarts,before_restarts+1,'one restart, and only one')
 local because=session.session_state('supervisor')
 eq(because.because,'not_submitted','the connector says the call was never submitted')
else
 print('mcp supervisor: kill rows skipped (no POSIX shell here)')
end

-- ---- a stop leaves nothing running, and says so ----------------------------------------------------
local closed=mcp.close_read_sessions()
for _,result in ipairs(closed)do
 if not result.unknown_request then check(result.settled and result.settled.settled,'the stopped session settled') end
end
if posix then
 local left=out_of((op({program='/bin/sh',args={'-c',"pgrep -af 'mcp-[s]ession.mjs' | grep -F '"..dofile('lua/core/paths.lua').data().."/mcp/requests' | tr '\\n' ' '"},cwd='/tmp',timeout_seconds=15,owner='test-supervisor'})))
 eq(left,'','no orphan process after a stop')
end
local stopped=session.session_state('supervisor') or {}
eq(stopped.state,'stopped','the connector says the session is stopped')
print('test-mcp-supervisor: '..checks..' checks passed')
