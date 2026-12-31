-- Approved reads only. Every process remains under the existing operation supervisor.
local json=dofile('lua/vendor/json.lua')
local paths=dofile('lua/core/paths.lua')
local platform=dofile('lua/core/platform.lua')
local M={};local pool={}
local function decode(raw)local ok,value=pcall(json.decode,tostring(raw or ''));return ok and type(value)=='table' and value or nil end
local function failure(err,extra)local r=extra or {};r.ok=false;r.error=err;r.outcome=r.outcome or 'not_submitted';r.tool_call_issued=r.tool_call_issued==true;return r end
-- WHAT COUNTS AS DECIDED. The durable reservation below exists so a read that may have been issued is
-- never replayed; it must therefore be released by an ANSWER, not only by a happy one. The first
-- version accepted a result only when it carried `result_json` and a matching schema hash, so an
-- answer the MCP server itself gave as a refusal - `-32002 IMAP account 'default' is not configured`
-- (10/11) - was rewritten to `outcome=unknown`, the reservation stayed, and every later call to that
-- connector answered `mcp_connection_uncertain` for good. Nothing was in doubt: the call was issued
-- and the server answered it. An unreadable or unverifiable answer is still `unknown`.
function M.accepted(result,schema_hash)
 if type(result)~='table' then return false,'unreadable' end
 if result.outcome=='not_submitted' and result.tool_call_issued==false then return true,'not_submitted' end
 if result.tool_call_issued==true and type(result.ok)=='boolean' then
  if type(result.result_json)=='string' and result.schema_hash==schema_hash then return true,'verified' end
  if result.ok==false and type(result.error)=='string' and result.error:match('^mcp_rpc_error:') then return true,'server_error' end
 end
 return false,'unsettled'
end
-- For writes a transport or RPC error alone is not a tool result.
function M.write_answered(result,schema_hash)
 local accepted,kind=M.accepted(result,schema_hash)
 if not accepted then return false end
 if kind=='not_submitted' then return true end
 if kind~='verified' or not schema_hash or not result.evidence then return false end
 local reply=decode(result.result_json)
 return reply~=nil and (result.ok or reply.isError==true)
end
-- Settling a reservation that was left behind is done from its evidence, never by replaying it.
--
-- A marker outlives the process that wrote it, so a session that died after issuing a read leaves that
-- connector answering `mcp_connection_uncertain` for ever - measured on this node: session db57bc92 was
-- killed at 18:14 while the `google` connector was mid-repair, and nothing could release the reservation
-- afterwards. What happened is still on disk: the request written before submission (`<id>.json`) and,
-- when the server answered, the retained answer beside it (`<id>.json.result.json`).
--
-- `M.reconcilable` names the only evidence that may settle a marker WITHOUT trusting an artifact that
-- nothing verified: an answer the server itself returned as a refusal (`mcp_rpc_error:`), and a
-- submission that was never issued (`not_submitted`). A complete result whose sha256 only the lost reply
-- could have confirmed is deliberately NOT enough - that reservation stays, and
-- `scripts/test-mcp-recovery.lua` owns the line (`same-VM no replay`).
function M.reconcilable(answer,schema_hash)
 local ok,why=M.accepted(answer,schema_hash)
 if not ok then return false,why end
 if why=='server_error' or why=='not_submitted' then return true,why end
 return false,'needs_the_lost_reply'
end
-- WHAT "PROVABLY NOT SUBMITTED" MEANS (mission connector-supervisor, item 2). `host.http` answers
-- `{error=<text>}` when the exchange did not complete, and the texts below are the CONNECT-PHASE ones: they
-- happen before a byte of the request is written. MEASURED on omarchy (scratch home, a POST to a port whose
-- child was killed): `{"error":"io: Connection refused (os error 111)"}`. A timeout, a reset after the request
-- was written, or a lost reply are NOT in this list - any of those may have delivered the call, so their
-- reservation keeps holding and they are never replayed.
local NOT_SUBMITTED = { 'connection refused', 'actively refused', 'failed to lookup', 'no route to host',
 'network is unreachable', 'connection attempt failed' }
function M.not_submitted(error_text)
 local text = tostring(error_text or ''):lower()
 if text == '' then return false end
 for _, phrase in ipairs(NOT_SUBMITTED) do if text:find(phrase, 1, true) then return true end end
 return false
end
-- A STDIO CHILD HAS A LIFE, AND IT IS ONE ROW. The pool above is a per-caller cache that dies with the
-- interpreter; a reader of /mcp asks about the CONNECTOR, so the life is kept against the connector's own
-- identity and outlives this process:
--   started     a read session was started and has not answered yet
--   healthy     the last answer this session gave verified
--   restarting  the session that was there ended, or the call was never submitted; a fresh one is started
--   stopped     cancelled and settled: nothing of it is left running (M.close writes this one)
-- One row per connector, rewritten in place, so the last transition and its age are what a reader sees.
local SESSION_KEY = 'mcp.session.v1:'
function M.session_id_of(input)
 local id = input and type(input.server) == 'table' and input.server.id
 if type(id) == 'string' and id ~= '' then return id end
 return host.sha256(json.encode(input and input.server or {})):sub(1, 16)
end
function M.session_state(id)
 local rows = decode(host.sql_query('SELECT value FROM meta WHERE key=?', json.encode({ SESSION_KEY .. tostring(id) })))
 local row = rows and rows[1] and decode(rows[1].value)
 return type(row) == 'table' and row or nil
end
function M.session_event(input, state, extra)
 local id = M.session_id_of(input)
 local previous = M.session_state(id) or {}
 -- `because` is carried forward: it names the reason of the most recent restart, which is what a reader
 -- asking "why did it restart" wants even after the fresh session has answered ('healthy').
 local row = { state = state, at = tostring(tonumber(host.now()) or 0), id = id,
  restarts = tonumber(previous.restarts) or 0, because = previous.because }
 if state == 'restarting' then row.restarts = row.restarts + 1 end
 for name, value in pairs(extra or {}) do if value ~= nil then row[name] = value end end
 host.sql_exec('INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)', json.encode({ SESSION_KEY .. id, json.encode(row) }))
 return row
end
local function request_id_of(request)
 local name=tostring(request or ''):gsub('\\\\','/'):match('([^/]+)%.json$')
 return name
end
-- The evidence for one reserved request, or nil and why it cannot settle it. Reads only: the call that
-- may have been issued is never sent again from here.
function M.answered(request,schema_hash)
 local want=request_id_of(request)
 if not want or want=='' then return nil,'no_request' end
 local answer=decode(host.read_file(request..'.result.json'))
 if not answer then return nil,'no_retained_answer' end
 -- The answer must BE the answer to this request. The request file carries its own id; the file name
 -- carries it too, and they disagreeing means this evidence belongs to something else.
 local sent=decode(host.read_file(request))
 if type(sent)=='table' and type(sent.request_id)=='string' and sent.request_id~=want then
  return nil,'evidence_not_this_request'
 end
 if type(answer.request_id)~='string' or answer.request_id~=want then return nil,'evidence_not_this_request' end
 local ok,why=M.reconcilable(answer,schema_hash)
 if not ok then return nil,why end
 return answer,why
end
-- Release one marker when its evidence decides it. Returns {released=true,reason=..} or
-- {released=false,reason=..}; a release that is not durable is reported as not released, because a marker
-- that survives a failed DELETE must keep refusing.
function M.reconcile(uncertain_key,request,schema_hash)
 local answer,why=M.answered(request,schema_hash)
 if not answer then return {released=false,reason=why} end
 local released=decode(host.sql_exec('DELETE FROM meta WHERE key=? AND value=?',json.encode({uncertain_key,request})))
 if not released or released.error or released.ok~=true or released.changes~=1 then
  return {released=false,reason='reconcile_not_durable'}
 end
 return {released=true,reason=why}
end
-- An uncertain READ expires (14/11). The reservation exists so a read that may have run is not replayed;
-- for an approved read there is nothing a replay can repeat, and a timeout leaves no evidence to settle it
-- with - so the connector answered mcp_connection_uncertain for the rest of the process (the email run).
-- After this many seconds the reservation is released with reason `read_expired` and a fresh session starts.
M.READ_UNCERTAIN_EXPIRY_S=120
-- ONE REFUSAL, ONE WARNING, WHICHEVER PATH PRODUCED IT (mission connector-supervisor, item 1). A call meets
-- mcp_connection_uncertain twice: from the marker an earlier call left behind (the check at the top of
-- invoke) and from the live slot below. MEASURED on omarchy: the first carried neither retry_after_s nor the
-- note, the second carried both - so a caller that reads the field learned the waiting rule only half the time.
function M.uncertain_note()
 return 'a read on this connector timed out or lost its answer; it is retried automatically after '
  ..M.READ_UNCERTAIN_EXPIRY_S..' s - do not sleep in the script, do other work or report it'
end
local function expired(uncertain_key)
 local at=decode(host.sql_query('SELECT value FROM meta WHERE key=?',json.encode({uncertain_key..':at'})))
 local t=at and not at.error and at[1] and tonumber(at[1].value)
 if not t then return false end
 return ((tonumber(host.now()) or 0)-t)>M.READ_UNCERTAIN_EXPIRY_S
end
local function release_expired(uncertain_key)
 local done=decode(host.sql_exec('DELETE FROM meta WHERE key=? OR key=?',json.encode({uncertain_key,uncertain_key..':at'})))
 return done and not done.error and done.ok==true
end
function M.invoke(input,ctx,directory)
 ctx=ctx or {};if not input.read_tools or #input.read_tools==0 then return failure('mcp_read_scope_required') end
 local owner=tostring(ctx.user_id or '')..'\0'..tostring(ctx.session_id or '')..'\0'..tostring(ctx.role or '')
 local refs={};for _,field in ipairs({'env','headers'})do for name,variable in pairs(input.server[field] or {})do refs[field..':'..name]=host.sha256(tostring(host.getenv(variable) or '<missing>')) end end
 local key=host.sha256(owner..json.encode(input.server)..json.encode(refs)..json.encode(input.read_tools)..tostring(input.schema_hash or ''))
 local uncertain_key='mcp.read_uncertain.v1:'..key
 local saved=decode(host.sql_query('SELECT value FROM meta WHERE key=?',json.encode({uncertain_key})))
 if not saved or saved.error then return failure('mcp_session_store_unreadable') end
 -- A marker left behind by an earlier process is settled from its evidence before this one refuses, and a
 -- marker that no retained evidence decides keeps refusing exactly as before.
 local reconciled
 if saved[1] then
  local settled=M.reconcile(uncertain_key,saved[1].value,input.schema_hash)
  if not settled.released and expired(uncertain_key) and release_expired(uncertain_key) then
   settled={released=true,reason='read_expired'};pool[key]=nil
  end
  if not settled.released then
   return failure('mcp_connection_uncertain',{request=saved[1].value,reason=settled.reason,
    retry_after_s=M.READ_UNCERTAIN_EXPIRY_S,note=M.uncertain_note()})
  end
  reconciled={request=saved[1].value,reason=settled.reason}
 end
 local function hold(slot,request)
  slot.unknown=request
  host.sql_exec('INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)',json.encode({uncertain_key..':at',tostring(tonumber(host.now()) or 0)}))
  local r=decode(host.sql_exec('INSERT OR IGNORE INTO meta(key,value) VALUES(?,?)',json.encode({uncertain_key,request})))
  if not r or r.error or r.ok~=true then error('mcp_uncertainty_not_durable: '..request) end
  local claim=decode(host.sql_query('SELECT value FROM meta WHERE key=?',json.encode({uncertain_key})))
  if not claim or claim.error or not claim[1] or claim[1].value~=request then error('mcp_uncertainty_claim_conflict: '..request) end
 end
 local slot=pool[key];local request_dir=paths.data()..'/mcp/requests'
 -- ONE EXIT FOR A PEER CALL (24/11, mission federated-connector-read). A call that arrives from another node
 -- runs in an interpreter this node does not keep: the relay lane builds one per request and drops it
 -- (rust/wa-rendezvous/src/binding_runtime.rs, `lua_serve`), so nothing will ever reuse the read session and
 -- nothing closes it - the node keeps the operation `accepted` until the child's own idle timer fires.
 -- MEASURED: ~30 s in which the node reports itself busy after ONE failed federated read (`/health`'s
 -- `operations` non-empty, which is exactly what the sentinel reads for "the node is busy: a run, a subagent
 -- or an operation is in flight"), and a successful one pays the same window for a session nobody will ask
 -- for again. A node's OWN turn keeps its session for reuse - that is what the pool is for - so this closes
 -- on `ctx.peer_call` and on nothing else, with the owner the start receipt answered.
 --
 -- DEFINED HERE, BEFORE THE START, ON PURPOSE: every return after `host.operation('start')` must go through
 -- it, including the ready-wait timeout inside the block below - a session that never becomes ready is
 -- exactly the case an exit placed after that block would leak (Fable, 25/11).
 local function done(value)
  if ctx.peer_call then
   local live=pool[key]
   if live then
    pcall(host.operation,'cancel',json.encode({id=live.operation_id,owner=live.owner}))
    pool[key]=nil
   end
  end
  return value
 end
 if not slot then
  local id=host.uuid();local seed_file=request_dir..'/'..id..'.seed.json';local ready_file=seed_file..'.ready.json'
  -- Before the seed is written: the server's env must reference the vault names the kernel injects.
  local vault_env;input.server,vault_env=dofile('lua/core/mcp.lua').vault_launch(input.server)
  -- The approval this launch was decided on (docs/VAULT.md): a read session starts the same runtime, so
  -- it carries the same digest the kernel re-checks from the bytes on disk before it reads a value.
  local vault_approval=input.vault_approval
  if vault_env and not vault_approval then vault_approval=dofile('lua/core/mcp.lua').vault_manifest(input.server,directory) end
  local seed={server=input.server,read_tools=input.read_tools,token=host.uuid()..host.uuid(),ready_file=ready_file,request_dir=request_dir,credential_hashes=refs,idle_ms=30000}
  if not host.write_file(seed_file,json.encode(seed)) then return failure('mcp_seed_not_written') end
  -- The runtime is the one mcp.lua resolves (it sets M.node_program); never a guess at `node` on PATH.
  if not M.node_program then return failure('mcp_node_runtime_unresolved') end
  -- A READ SESSION IS A WORKLOAD, NOT A CONTROL CALL (session isolation, item 4 round 4).
 --
 -- Round 3 marked this start `control=true`, and it lives for 3600 s: the two reserved slots exist so the
 -- node can still ask a SHORT question while every workload slot is busy, so a connector's read session
 -- parked in one of them for an hour left the "cancel the runaway" path with nothing to run in. It is an
 -- ordinary workload now - its own owner, its own share, the workload ceiling - and `CONTROL_MAX_SECONDS`
 -- in the runtime refuses any long start that asks for the reserve.
 --
 -- It names no session on purpose (a read is not a conversation's work), so its share is counted against
 -- its OWNER - 'mcp-read-session' for a sessionless caller - instead of against nobody, which is how these
 -- starts used to bypass the share entirely.
 -- ONE OWNER NAME FOR THIS READ SESSION (session isolation, item 7 round 2): a sessionless caller is not
 -- node-wide any more, so every later observe of this operation names the same owner that started it.
 local slot_owner=ctx.session_id or 'mcp-read-session'
 local start=decode(host.operation('start',json.encode({program=M.node_program(),args={directory..'/mcp-session.mjs','--seed-file',seed_file},cwd=ctx.cwd or platform.cwd(),timeout_seconds=3600,owner=slot_owner,vault_env=vault_env,vault_approval=vault_approval})))
  if not start or start.error or not start.operation_id then return failure('mcp_session_not_started',{detail=start}) end
  -- THE OWNER THE NODE RECORDED, NOT THE ONE THIS PROCESS ASKED FOR (24/11). When the call arrives
 -- through the relay (a `relay:<rid>` runtime owner) or from a child task, the thread's own owner decides
 -- what the operation records, and the start receipt answers it. Naming the name we ASKED for here is what
 -- made every federated connector read fail its own first wait with `operation_not_yours`.
  slot={operation_id=start.operation_id,seed_file=seed_file,ready_file=ready_file,token=seed.token,
   owner=start.owner or slot_owner,server=input.server};pool[key]=slot
  M.session_event(input,'started',{operation_id=start.operation_id})
  for _=1,math.min(36000,20+math.ceil((input.server.timeout_seconds or 30)*10)) do
   local raw=host.read_file(ready_file);if raw then slot.ready=decode(raw);break end
   local state=decode(host.operation('wait',json.encode({id=slot.operation_id,wait_ms=100,owner=slot.owner})))
   if state and (state.settled or state.error) then
    -- A STARTUP THAT FAILED LEAVES NOTHING RUNNING (24/11): a refusal here used to park the session on the
    -- node with nobody able to collect it (measured: its row stayed accepted/unsettled after the call
    -- answered). `done` cancels under the owner the start receipt answered, on a peer call.
    return done(failure('mcp_session_startup_failed',{operation_id=slot.operation_id,detail=state}))
   end
  end
  -- THE SERVER NEVER BECAME READY: the one return between the start and the rest of the function, and the
  -- reason `done` is defined above the block. A session that never writes its ready file is still a running
  -- operation, and a peer call must not leave it there either.
  if not slot.ready or slot.ready.token~=slot.token or not tostring(slot.ready.url):match('^http://127%.0%.0%.1:%d+$') then return done(failure('mcp_session_not_ready',{operation_id=slot.operation_id})) end
 end
 if slot.unknown then
  if expired(uncertain_key) and release_expired(uncertain_key) then pool[key]=nil;return done(M.invoke(input,ctx,directory)) end
  return done(failure('mcp_connection_uncertain',{operation_id=slot.operation_id,request=slot.unknown,
   retry_after_s=M.READ_UNCERTAIN_EXPIRY_S,note=M.uncertain_note()}))
 end
 if not slot.ready then return done(failure('mcp_session_not_ready',{operation_id=slot.operation_id})) end
 -- A SESSION THAT ENDED IS REPLACED INSIDE THE SAME CALL (mission connector-supervisor, items 1 and 3).
 -- The child is killed mid-chat, so its operation settles WITHOUT the clean idle exit this rule used to
 -- require - and the old rule then kept the dead slot and answered `mcp_session_unavailable` on every later
 -- call. MEASURED on omarchy (scratch home, fixture stdio peer, base c9b2d5f72): the first read after
 -- `kill -9 <session child>` answered mcp_session_unavailable in 1 ms, and so did every call after it - not
 -- for 120 s, for ever, because nothing ever released the slot. Any settled session is dropped now, and one
 -- fresh one is started for THIS call; a second one is not replaced again, so a connector that cannot stay up
 -- answers under its own name instead of looping.
 local state=decode(host.operation('status',json.encode({id=slot.operation_id,owner=slot.owner})))
 if state and state.settled then
  pool[key]=nil
  if ctx.rebuilt_session then return done(failure('mcp_session_unavailable',{operation_id=slot.operation_id,detail=state})) end
  M.session_event(input,'restarting',{operation_id=slot.operation_id,because=state.ok==true and 'idle' or 'ended'})
  local again={};for k,v in pairs(ctx)do again[k]=v end;again.rebuilt_session=true
  return done(M.invoke(input,again,directory))
 end
 if not state or state.error then return done(failure('mcp_session_unavailable',{operation_id=slot.operation_id,detail=state})) end
 if type(slot.ready.metadata)~='table' or type(slot.ready.metadata.schema_hash)~='string' then return done(failure('mcp_session_metadata_unverified',{operation_id=slot.operation_id})) end
 -- Fixed built-in facades pin the first connected catalogue too; generic connectors already carry approval hashes.
 input.schema_hash=input.schema_hash or slot.ready.metadata.schema_hash
 local id=host.uuid();local request=request_dir..'/'..id..'.json';input.request_id=id;input.result_file=request..'.result.json'
 if not host.write_file(request,json.encode(input)) then return done(failure('mcp_request_not_written')) end
 -- Reserve uncertainty BEFORE HTTP submission. A native crash cannot erase a possibly issued read.
 hold(slot,request)
 local ok,raw=pcall(host.http,'POST',slot.ready.url..'/call',json.encode({['Content-Type']='application/json',['x-wa-mcp-token']=slot.token}),json.encode(input))
 local response=ok and decode(raw);local answer=response and decode(response.body)
 if not response or tonumber(response.status)~=200 or not answer or answer.request_id~=id then
  -- A CALL THAT WAS NEVER SUBMITTED IS RETRIED ONCE, IN PLACE (mission connector-supervisor, item 2). A
  -- connection the far end refused delivered nothing, so the reservation this call took before submitting is
  -- not a reservation: it is released, the session that could not answer is dropped, one fresh session is
  -- started, and this same call is written and sent again - once. Nothing was issued, so this is not a replay;
  -- an answer that may have been delivered (a timeout, a lost reply) keeps its reservation and still refuses.
  if M.not_submitted(response and response.error) and not ctx.retried_not_submitted then
   local released=decode(host.sql_exec('DELETE FROM meta WHERE (key=? AND value=?) OR key=?',json.encode({uncertain_key,request,uncertain_key..':at'})))
   if not released or released.error or released.ok~=true or released.changes~=2 then error('mcp_uncertainty_release_unverified: '..request) end
   slot.unknown=nil;pool[key]=nil
   pcall(host.operation,'cancel',json.encode({id=slot.operation_id,owner=slot.owner}))
   M.session_event(input,'restarting',{operation_id=slot.operation_id,because='not_submitted'})
   local again={};for k,v in pairs(ctx)do again[k]=v end;again.retried_not_submitted=true
   return done(M.invoke(input,again,directory))
  end
  hold(slot,request);return done(failure('mcp_session_reply_unverified',{operation_id=slot.operation_id,request=request,detail=answer,tool_call_issued=true,outcome='unknown'}))
 end
 local retained=host.read_file(input.result_file)
 if type(answer.result_path)~='string' or type(answer.result_bytes)~='number' or type(answer.result_sha256)~='string' or answer.result_path:gsub('\\','/'):gsub('^//%?/','')~=input.result_file:gsub('\\','/'):gsub('^//%?/','') or not retained or #retained~=answer.result_bytes or host.sha256(retained)~=answer.result_sha256 then
  hold(slot,request);return done(failure('mcp_result_artifact_unverified',{operation_id=slot.operation_id,request=request,tool_call_issued=true,outcome='unknown'}))
 end
 local result=decode(retained);if not result or result.request_id~=id then hold(slot,request);return done(failure('mcp_session_result_unreadable',{outcome='unknown',tool_call_issued=true,request=request})) end
 result.operation_id=slot.operation_id;result.request=request;result.evidence={path=input.result_file,sha256=answer.result_sha256,bytes=answer.result_bytes}
 local decided=M.accepted(result,input.schema_hash)
 if not decided then
  result.ok=false;result.error='mcp_result_settlement_unverified';result.outcome='unknown';result.tool_call_issued=true
 elseif result.outcome=='unknown' then
  -- The answer is on disk and it verifies, so it is decided: name what it was instead of hedging.
  result.outcome=result.ok and 'settled' or 'error'
 end
 if result.outcome~='unknown' then
  -- THE RESERVATION IS TWO ROWS (28/11): the hold writes `uncertain_key` AND `uncertain_key..':at'`, and a
  -- release that deleted only the first left the timestamp behind for the life of the database - the gate row
  -- `test-mcp-recovery` caught it as `verified result releases durable reservation` (1 !== 0), and an expired()
  -- check would then read a stamp that belongs to no reservation at all. One statement, both rows, same value
  -- match on the reservation itself.
  local released=decode(host.sql_exec('DELETE FROM meta WHERE (key=? AND value=?) OR key=?',json.encode({uncertain_key,request,uncertain_key..':at'})))
  if not released or released.error or released.ok~=true or released.changes~=2 then error('mcp_uncertainty_release_unverified: '..request) end
  slot.unknown=nil
  M.session_event(input,'healthy',{operation_id=slot.operation_id})
 end
 -- A settled marker is named in the answer that follows it: the reader learns that an earlier reservation was
 -- reconciled from its evidence, not that a read was silently repeated.
 if reconciled then result.reconciled=reconciled end
 return done(result)
end
function M.close()
 local results={}
 for key,slot in pairs(pool)do
  local cancelled=decode(host.operation('cancel',json.encode({id=slot.operation_id,owner=slot.owner})))
  local settled=decode(host.operation('await',json.encode({id=slot.operation_id,wait_for='settled',owner=slot.owner})))
  results[#results+1]={operation_id=slot.operation_id,cancel=cancelled,settled=settled,unknown_request=slot.unknown}
  if settled and settled.settled and not slot.unknown then
   pool[key]=nil
   -- STOPPED IS A FACT ABOUT THE PROCESS, NOT AN INTENTION (item 3): it is written only once the operation the
   -- child ran has settled, so "stopped" never describes a child that is still running.
   M.session_event({server=slot.server},'stopped',{operation_id=slot.operation_id})
  end
 end
 return results
end
return M
