-- A SUBAGENT IS A SESSION (subagent redesign, phase 1): its lifecycle state is on its session row, one truth every
-- process reads (lua/core/child_state.lua, rust/wa-capabilities/src/subagents/session_row.rs).
--
-- What this row proves, each against the defect it was measured on:
--   1. the migration: every lifecycle column exists with its default; a main session stays 'main';
--   2. report detection (D): a settled child whose `status` receipt carries no result is still `report=present`
--      when its session row holds the reply - the packet no longer says delivery_unreported for a full reply;
--   3. one delivery (C): an await that returns a settled child claims it, and the completion tick that follows
--      sends no second notice;
--   4. lost (E, F): a running row whose host process is gone settles `lost` with its reason, frees its slot,
--      and is delivered exactly once; a row whose host is alive stays running even with an expired lease; a run
--      past its own timeout is lost even when a process with its pid is alive (a re-executed CLI keeps its pid);
--   5. backfill: records in the shapes the runtime writes (completed, accepted-and-orphaned, unknown, paused, one
--      still owed a notice) fill their rows once, with no `unknown` and no `accepted` left on the model surface;
--   6. TWO PROCESSES (A, B): a child started by another `wa` process is seen by this one - status, list and
--      lookup_session read the same state - and when that process is killed mid-run the child is `lost`, its slot
--      is free, and the parent is told once. Needs WA_FAST_BIN (the binary under test); without it this part
--      prints SKIP by name.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local checks=0
local function check(v,label) assert(v,label);checks=checks+1 end
local function q(s,p) return json.decode(host.sql_query(s,json.encode(p or {}))) end
local function x(s,p) return json.decode(host.sql_exec(s,json.encode(p or {}))) end
local function sh(cmd,timeout)
  local raw=host.exec(cmd,'',timeout or 30)
  local ok,v=pcall(json.decode,raw)
  return ok and type(v)=='table' and v or {code=-1,stdout=''}
end

-- The node's tick runs as the master, on the master; the outbox's authority reads are stubbed like the outbox row.
local original=dofile
dofile=function(p)
  if p=='lua/core/users.lua' then return {find=function() return {role='master'} end,is_master=function(role) return role=='master' end} end
  if p=='lua/core/nodes.lua' then return {is_master=function() return true end} end
  return original(p)
end
local completions=original('lua/core/completions.lua');dofile=original
local subagents=dofile('lua/core/subagents.lua')
local cs=dofile('lua/core/child_state.lua')
local enqueues=0
local per_child={}
host.enqueue_completion=function(raw)
  local a=json.decode(raw);enqueues=enqueues+1;per_child[a.id]=(per_child[a.id] or 0)+1
  return json.encode({accepted=true,run_id=enqueues})
end

-- 1. migration ----------------------------------------------------------------------------------------------
local cols={}
for _,c in ipairs(q('PRAGMA table_info(sessions)')) do cols[c.name]=c end
for _,n in ipairs({'kind','child_id','profile','state','result','error','run_started_at','settled_at','lease_until',
    'last_progress_at','delivered_at','delivered_via','timeout_s','host_pid','host_boot','child_spec'}) do
  check(cols[n]~=nil,'the migration adds sessions.'..n)
end
check(cols.kind.dflt_value=="'main'",'kind defaults to main')
local plain=memory.start_session('','plain',{user_id='master'})
check(q('SELECT kind,state FROM sessions WHERE id=?',{plain})[1].kind=='main','a main session stays main')

local parent=memory.start_session('','parent',{user_id='master'})
local ctx={user_id='master',role='master',session_id=parent}
local now=host.now()
local function child(id,fields)
  local sid='sess-'..id
  x("INSERT INTO sessions(id,route_id,objective,parent_session_id,started_at,user_id,kind,child_id,profile,state) VALUES(?,'subagent','subagent',?,?,'master','child',?,'explore','queued')",
    {sid,fields.parent or parent,now,id})
  local sets,params={},{}
  for k,v in pairs(fields) do if k~='parent' then sets[#sets+1]=k..'=?';params[#params+1]=v end end
  if #sets>0 then params[#params+1]=sid;x('UPDATE sessions SET '..table.concat(sets,',')..' WHERE id=?',params) end
  return sid
end
local function row(id) return q("SELECT * FROM sessions WHERE child_id=?",{id})[1] end

-- 2. report detection (D) ---------------------------------------------------------------------------------
child('d-1',{state='completed',result=json.encode({reply='the whole reply',truncated=false,events=3}),settled_at=now})
completions.watch('d-1',ctx)
local status_api={control=function(a) return {subagent_id=a.id,state='completed',settled=true,session_id='sess-'..a.id,profile='explore'} end}
completions.tick(status_api)
local packet=json.decode(q("SELECT packet FROM child_completions WHERE target_id='d-1'")[1].packet)
check(packet.cause.report=='present','D: the report is read from the session row when the receipt carries none')
check(packet.cause.delivery=='reported' and packet.review.reason=='delivery_ready_to_evaluate','D: a full reply is not delivery_unreported')
check(enqueues==1 and row('d-1').delivered_via=='notice','D: the notice claimed the one delivery')

-- 3. await then tick: one delivery (C) --------------------------------------------------------------------
child('a-1',{state='completed',result=json.encode({reply='awaited'}),settled_at=now})
completions.watch('a-1',ctx)
local awaited=subagents.control({action='await',id='a-1',wait_ms=1000},ctx)
check(awaited.state=='completed' and awaited.result and awaited.result.reply=='awaited','await answers from the row: '..json.encode(awaited))
check(awaited.delivery_claimed==true and awaited.delivered_via=='await','await claims the delivery')
completions.tick(subagents);completions.tick(subagents)
local outbox=q("SELECT state,detail FROM child_completions WHERE target_id='a-1'")[1]
check(per_child['a-1']==nil,'C: no second notice after an await')
check(outbox.state=='skipped' and tostring(outbox.detail):find('await',1,true),'C: the outbox row says why: '..json.encode(outbox))
local again=subagents.control({action='result',id='a-1'},ctx)
check(again.delivery_claimed==false and again.delivered_via=='await','a second read never claims twice')

-- 4. lost, slot, timeout (E, F) --------------------------------------------------------------------------
local dead=tonumber((sh("sh -c 'echo $$'").stdout or ''):match('%d+'))
local live=tonumber((sh("sh -c 'sleep 60 >/dev/null 2>&1 & echo $!'").stdout or ''):match('%d+'))
check(dead and live,'test processes')
-- The dead host must be GONE and not merely short-lived: a pid the machine handed out again would read as alive
-- and look like a judging bug (step 3 measured the difference: `ps -p <dead>` had nothing).
check(sh('kill -0 '..dead).code~=0,'the fixture dead host pid '..dead..' is really gone')
check(sh('kill -0 '..live).code==0,'the fixture live host pid '..live..' is really there')
child('l-1',{state='running',host_pid=dead,host_boot='gone-boot',lease_until=now-5,run_started_at=now-10,timeout_s=600})
child('l-2',{state='running',host_pid=live,host_boot='other-boot',lease_until=now-5,run_started_at=now-10,timeout_s=600})
child('l-3',{state='running',host_pid=live,host_boot='other-boot',lease_until=now-5,run_started_at=now-2000,timeout_s=600})
child('l-4',{state='running',host_pid=dead,host_boot='gone-boot',lease_until=now+600,run_started_at=now-10,timeout_s=600})
child('l-5',{state='running',host_pid=live,host_boot=live..'-1000',lease_until=now-5,run_started_at=now-10,timeout_s=0})
child('l-6',{state='running',host_pid=live,host_boot=live..'-2000',lease_until=now+600,run_started_at=now-10,timeout_s=0})
local superseded=subagents.control({action='status',id='l-5'},ctx)
check(superseded.state=='lost' and tostring(superseded.error):find('re-executed',1,true),'E: a live pid under a newer boot is not the run: '..json.encode(superseded))
check(subagents.control({action='status',id='l-6'},ctx).state=='running','the newer boot of that pid keeps its child')
x("UPDATE sessions SET state='cancelled' WHERE child_id='l-6'")
local before=cs.live_children(parent)
local has={} for _,id in ipairs(before) do has[id]=true end
check(not has['l-1'] and has['l-2'] and not has['l-3'] and has['l-4'],'slots: dead host and overrun freed; live host and live lease held: '..json.encode(before))
local lost=subagents.control({action='status',id='l-1'},ctx)
check(lost.state=='lost' and lost.settled==true and tostring(lost.error):find('pid '..dead,1,true),'E: a dead host is lost with its reason: '..json.encode(lost))
check(tostring(row('l-3').error):find('timeout',1,true),'a run past its timeout is lost even with a live pid')
check(row('l-2').state=='running','a live host keeps its child running past its lease')
local listed=subagents.control({action='list'},ctx)
local seen={}
for _,t in ipairs(listed.subagents or {}) do seen[t.subagent_id]=t.state;check(t.state~='unknown','no unknown on the list') end
check(seen['l-1']=='lost' and seen['l-2']=='running' and seen['d-1']=='completed','list reads the rows: '..json.encode(seen))
local cancel=subagents.control({action='cancel',id='l-2'},ctx)
check(cancel.error=='subagent_runs_in_another_process','cancel of another process child says so by name')
local foreign=memory.start_session('','other',{user_id='master'})
check(subagents.control({action='status',id='l-1'},{user_id='master',role='master',session_id=foreign}).state=='lost',
  'another local top-level session of this operator reads the child row')
completions.watch('l-1',ctx)
completions.tick(subagents);completions.tick(subagents)
check(per_child['l-1']==1,'a lost child is delivered once')
sh('kill '..live..' 2>/dev/null')

-- 5. backfill from records in the runtime's shapes --------------------------------------------------------
-- The runner hands WA_TEST_ROOT (a directory outside the operator store); a bare run has none, and the row used
-- to ask for '/records-<uuid>' at the filesystem root and fill nothing. Its own scratch under TMPDIR is outside
-- the store too, so the row needs no environment and still cannot touch the operator's.
local test_root=host.getenv('WA_TEST_ROOT') or ''
if test_root=='' then test_root=(host.getenv('TMPDIR') or '/tmp')..'/wa-test-child-session-state-'..host.uuid() end
local root=test_root..'/records-'..host.uuid()
local function record(id,r)
  sh("mkdir -p '"..root..'/'..id.."'")
  r.id=id;r.session_id='bf-'..id;r.parent_session_id=parent;r.owner_user='master';r.profile=r.profile or 'orchestration-worker'
  host.write_file(root..'/'..id..'/record.json',json.encode(r))
  memory.start_session('subagent','subagent',{id='bf-'..id,user_id='master',parent_session_id=parent})
end
record('bf-done',{state='completed',settled=true,result={reply='finished',events=5},settled_at=now-50,created_at=now-100,pid=dead,boot='b1'})
record('bf-orphan',{state='accepted',settled=false,created_at=now-100,pid=dead,boot='b2',timeout_seconds=7200})
record('bf-unknown',{state='unknown',settled=true,created_at=now-100,pid=dead,boot='b3',error='persistence_error: disk'})
record('bf-paused',{state='paused',settled=false,created_at=now-100,pid=dead,boot='b4',resume={prompt='continue'}})
record('bf-owed',{state='failed',settled=true,error='provider_error',settled_at=now-40,created_at=now-100,pid=dead,boot='b5'})
x("INSERT INTO child_completions(child_id,target_id,owner,parent_session,state) VALUES('bf-owed','bf-owed','master',?,'watching')",{parent})
local filled=cs.backfill(memory,{root=root,force=true})
check(filled.filled==5,'backfill fills every record once: '..json.encode(filled))
check(cs.backfill(memory,{root=root,force=true}).filled==0,'backfill is idempotent')
check(row('bf-done').state=='completed' and row('bf-done').delivered_via=='backfill' and json.decode(row('bf-done').result).reply=='finished','a settled record keeps its result and is not re-announced')
check(row('bf-unknown').state=='lost' and tostring(row('bf-unknown').error):find('unknown',1,true),'an unknown record becomes lost with its reason')
check(row('bf-paused').state=='paused','a pause stays a pause')
check(row('bf-owed').delivered_at==nil,'a settlement still owed a notice is not marked delivered')
check(row('bf-orphan').state=='running','an unsettled record becomes running for the reaper to judge')
local orphan=subagents.control({action='status',id='bf-orphan'},ctx)
check(orphan.state=='lost' and tostring(orphan.error):find('is gone',1,true),'E: an orphaned accepted record reads lost with a reason')
for _,r in ipairs(q("SELECT state FROM sessions WHERE kind='child'")) do
  check(r.state~='unknown' and r.state~='accepted','no unknown or accepted state on a row: '..tostring(r.state))
end
-- Copies of REAL record.json files, when the caller hands a directory of them (never the operator's own root).
local copies=host.getenv('WA_CHILD_RECORDS_COPY')
if copies and copies~='' then
  for _,e in ipairs((json.decode(host.list_dir(copies) or '{}') or {}).entries or {}) do
    local r=json.decode(host.read_file(copies..'/'..e.name..'/record.json') or 'null')
    if type(r)=='table' and r.session_id then
      memory.start_session('subagent','subagent',{id=r.session_id,user_id=r.owner_user or 'master',parent_session_id=r.parent_session_id or ''})
    end
  end
  local real=cs.backfill(memory,{root=copies,force=true})
  check(real.filled>0,'real record copies fill rows: '..json.encode(real))
  cs.reap_expired(host.now())
  local states={}
  for _,r in ipairs(q("SELECT child_id,state,error FROM sessions WHERE kind='child' AND id NOT LIKE 'sess-%' AND id NOT LIKE 'bf-%'")) do
    check(r.state~='unknown' and r.state~='accepted' and r.state~='','real copy '..r.child_id..' has a lifecycle state: '..tostring(r.state))
    states[#states+1]=r.child_id:sub(1,8)..'='..r.state
  end
  print('real record copies: '..table.concat(states,' '))
end

-- 6. two processes ---------------------------------------------------------------------------------------
local bin=host.getenv('WA_FAST_BIN') or ''
local db=host.getenv('WASM_AGENT_DB') or ''
if bin=='' or db=='' then
  print('SKIP two-process part: no WA_FAST_BIN/WASM_AGENT_DB (the binary under test and this row ledger)')
else
  local dir=test_root..'/two-process-'..host.uuid()
  sh("mkdir -p '"..dir.."'")
  host.write_file(dir..'/a.lua',[[
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local sub=dofile('lua/core/subagents.lua')
local parent=memory.start_session('','parent-a',{user_id='master'})
local receipt=sub.control({action='start',profile='explore',prompt='say hi',idempotency_key='two-process'},{user_id='master',role='master',session_id=parent})
local own=sub.control({action='status',id=receipt.subagent_id},{user_id='master',role='master',session_id=parent})
host.write_file(host.getenv('A_OUT'),json.encode({parent=parent,receipt=receipt,own=own}))
local t0=host.now() while host.now()-t0<120 do host.sleep(200) end
]])
  local launched=sh("cd '"..(host.getenv('WASM_AGENT_LUA_ROOT') or '.').."'; A_OUT='"..dir.."/a.json' WA_SCRIPT='"..dir.."/a.lua' "
    .."WASM_AGENT_LLM_BASE_URL=http://127.0.0.1:9/fixture WASM_AGENT_LLM_API_KEY=test-only WASM_AGENT_CHILD_LEASE_S=1 "
    .."nohup '"..bin.."' --db '"..db.."' >'"..dir.."/a.log' 2>&1 & echo $!")
  local apid=tonumber((launched.stdout or ''):match('%d+'))
  check(apid,'process A launched: '..json.encode(launched))
  local a
  for _=1,150 do
    local text=host.read_file(dir..'/a.json')
    if text and text~='' then a=json.decode(text) break end
    host.sleep(200)
  end
  check(a and a.receipt and a.receipt.subagent_id,'process A started a child: '..tostring(host.read_file(dir..'/a.log')))
  local id=a.receipt.subagent_id
  local actx={user_id='master',role='master',session_id=a.parent}
  local seen_b
  for _=1,100 do
    seen_b=subagents.control({action='status',id=id},actx)
    if seen_b.state=='running' then break end
    host.sleep(100)
  end
  check(seen_b.state=='running' and seen_b.source=='session_row','B sees the child A runs: '..json.encode(seen_b))
  check(seen_b.session_id==a.receipt.session_id and seen_b.host_pid==apid,'B reads the same child session and its host')
  -- THE TURN'S INPUT IS READABLE FROM ANOTHER PROCESS TOO (step 5): A's admission wrote the spec onto the child's
  -- row before the runtime was asked, so B - which never saw A's runtime, its table or its record.json - can say
  -- what the child was asked to do and what tools it holds.
  do
    local spec_row=q("SELECT child_spec FROM sessions WHERE child_id=?",{id})[1]
    local spec=spec_row and spec_row.child_spec~='' and json.decode(spec_row.child_spec) or nil
    check(type(spec)=='table' and spec.prompt=='say hi' and type(spec.allowed_tools)=='table',
      'B reads the turn input A admitted from the child row: '..json.encode(spec))
  end
  check(a.own.state=='running' or a.own.state=='accepted','A sees its own child live')
  local listed_b=subagents.control({action='list'},actx)
  -- Same-operator supervisors see other branches too; the child must still
  -- be listed exactly once with the right parent, including across processes.
  local found=0
  for _,item in ipairs(listed_b.subagents) do
    if item.subagent_id==id and item.parent_session_id==a.parent then found=found+1 end
  end
  check(found==1,'B lists the child A runs exactly once: '..json.encode(listed_b))
  local looked=subagents.control({action='lookup_session',conversation_id=a.receipt.session_id},actx)
  check(looked.found==true and looked.task.subagent_id==id,'B finds the child session A runs')
  host.sleep(1500)
  check(subagents.control({action='status',id=id},actx).state=='running','an expired lease with a live host stays running')
  check(#cs.live_children(a.parent)==1,'the live child holds its parent slot in B')
  sh('kill -9 '..apid)
  for _=1,50 do if sh('kill -0 '..apid..' 2>/dev/null').code~=0 then break end host.sleep(100) end
  local after=subagents.control({action='status',id=id},actx)
  check(after.state=='lost' and tostring(after.error):find('pid '..apid,1,true),'killed mid-run: lost, by name: '..json.encode(after))
  check(#cs.live_children(a.parent)==0,'the lost child frees its slot')
  completions.tick(subagents);completions.tick(subagents)
  check(per_child[id]==1,'the lost child is delivered once')
  local late=subagents.control({action='await',id=id,wait_ms=100},actx)
  check(late.state=='lost' and late.delivery_claimed==false and late.delivered_via=='notice','a later await does not claim a second delivery')
end
-- 7. THE CHILD'S TURN IS ITS ROW'S (subagent redesign step 5) -----------------------------------------------
-- Two things were the runtime's alone before this: the INPUT of a child's turn (a receipt built from the record.json
-- the Rust Manager wrote) and its SETTLEMENT (a write the runtime made after its runner returned). Both are on the
-- child's session row now, so the turn can be rebuilt by any process from the row and settles itself. Measured here
-- with NO runtime in the loop and no model: the child's provider is a dead port and the spec's own token budget
-- stops the turn in a fraction of a second, so what is proved is the path, not a model call.
local provider_fixture=original('scripts/lib/test-provider.lua')
provider_fixture.refuse_vault('test-child-session-state')
host.getenv=provider_fixture.getenv({WASM_AGENT_LLM_API_KEY='test-only',WASM_AGENT_LLM_BASE_URL='http://127.0.0.1:9/fixture'})
-- a. the spawner puts the turn's input on the session row BEFORE it asks the runtime to admit the child
local asked
local real_subagent=host.subagent
host.subagent=function(action,payload)
  if action=='start' then asked=json.decode(payload); return json.encode({error='subagent_runtime_unavailable'}) end
  if action=='resolve' then return json.encode({found=false}) end
  return real_subagent(action,payload)
end
-- A parent of its own: the sections above leave live children on `parent`, and the slot guard refuses a start
-- before admission when a session is full (that refusal is its own rule, tested in section 4).
local spec_parent=memory.start_session('','spec-parent',{user_id='master'})
local spawn_result=subagents.control({action='start',profile='explore',prompt='SPEC-MARKER: do the thing',idempotency_key='spec-on-row'},
  {user_id='master',role='master',session_id=spec_parent})
host.subagent=real_subagent
check(asked~=nil and spawn_result.error=='subagent_runtime_unavailable',
  'the runtime was asked to admit, and refused (no child ran): asked='..tostring(asked~=nil)..' answer='..json.encode(spawn_result))
local shell=q("SELECT id,child_id,child_spec FROM sessions WHERE id='child:spec-on-row'")[1]
local shell_spec=shell and shell.child_spec~='' and json.decode(shell.child_spec) or nil
check(type(shell_spec)=='table' and shell_spec.prompt=='SPEC-MARKER: do the thing',
  'the turn input is on the session row before admission: '..json.encode(shell and {id=shell.id,spec=shell.child_spec}))
check(type(shell_spec)=='table' and type(shell_spec.allowed_tools)=='table' and #shell_spec.allowed_tools>0,
  'the spec carries the tool set the child was admitted with: '..#(shell_spec and shell_spec.allowed_tools or {}))
check(asked~=nil and shell~=nil and asked.session_id==shell.id,'the runtime was asked for the session the spec is on')
-- b. the turn runs from the row, given nothing but a pointer
local turn_id,turn_sid=host.uuid(),host.uuid()
memory.start_session('subagent','subagent',{id=turn_sid,user_id='master',parent_session_id=parent})
x("UPDATE sessions SET kind='child', child_id=?, profile='explore', state='queued', timeout_s=5 WHERE id=?",{turn_id,turn_sid})
check(cs.set_spec(turn_sid,{subagent_id=turn_id,id=turn_id,session_id=turn_sid,profile='explore',
  prompt='ROW-ONLY-PROMPT-MARKER: say hi',context='',instructions='',allowed_tools={},
  limits={timeout_seconds=5,max_tokens=512,max_output_bytes=4096},model='deepseek-v4.1-flash',provider='opencode-go',
  role='master',owner_user='master',node_id='',parent_session_id=parent,depth=1,raw_mode='native',raw_decided=true,locks={}}),
  'the turn input is written on the child row')
local turn_writes={}
local real_sql_exec=host.sql_exec
host.sql_exec=function(statement,params) turn_writes[#turn_writes+1]=statement; return real_sql_exec(statement,params) end
local answer=json.decode(wa_subagent_run(json.encode({subagent_id=turn_id,session_id=turn_sid})))
host.sql_exec=real_sql_exec
local claimed_self,settled_self=false,false
for _,statement in ipairs(turn_writes) do
  if statement:find('run_started_at=COALESCE',1,true) and statement:find('lease_until',1,true) then claimed_self=true end
  if statement:find('settled_at=?',1,true) and statement:find('state NOT IN',1,true) then settled_self=true end
end
check(claimed_self,'the turn claimed the row itself (running + lease + this process) before it ran')
check(settled_self,'the turn settled the row with the guarded write, the same compare-and-set the runtime uses')
check(answer.settled_by=='child_turn','the turn says it settled its own row: '..tostring(answer.state))
local first=q("SELECT content FROM messages WHERE session_id=? AND role='user' ORDER BY seq LIMIT 1",{turn_sid})[1]
check(first and first.content=='ROW-ONLY-PROMPT-MARKER: say hi','the prompt the child answered came from the row, not from a receipt: '
  ..json.encode(first))
local settled=row(turn_id)
check(cs.SETTLED[tostring(settled.state)] and settled.state==answer.state,'the row carries the state the turn reported: '..tostring(settled.state))
check(tonumber(settled.settled_at)~=nil and settled.lease_until==nil,'a settled row holds no lease and has its settled_at')
check(tostring(settled.error)==tostring(answer.error or ''),'the row carries the error the turn reported')
check(tonumber(settled.host_pid)==tonumber(cs.runtime().pid),'the row says this process holds it')
check(host.read_file(tostring(cs.runtime().root)..'/'..turn_id..'/record.json')==nil,
  'no record.json was written: the turn neither needed the runtime record nor created one')
local again_row,again_claimed=cs.claim(turn_sid)
check(again_row~=nil and again_claimed==false,'a settled row cannot be claimed again')
local ran_again=json.decode(wa_subagent_run(json.encode({subagent_id=turn_id,session_id=turn_sid})))
check(ran_again.not_run==true and #q("SELECT 1 FROM messages WHERE session_id=?",{turn_sid})==2,
  'a second dispatch of a settled child runs no turn: '..tostring(ran_again.state))

-- A message has a new task id, but shares the original session and grant. A
-- second message can already own the session row while the first one runs.
local mid,tail=host.uuid(),host.uuid()
x("UPDATE sessions SET child_id=?, state='queued', settled_at=NULL, result=NULL, error='' WHERE id=?",{tail,turn_sid})
local function follow(id,after,text)
  return json.decode(wa_subagent_run(json.encode({subagent_id=id,id=id,session_id=turn_sid,
    state='running',after_id=after,prompt=text,context='',allowed_tools={'bash'}})))
end
local function last_user()
  return q("SELECT content FROM messages WHERE session_id=? AND role='user' ORDER BY seq DESC LIMIT 1",{turn_sid})[1].content
end
local _,owned,why=cs.claim(turn_sid,nil,mid)
check(not owned and why=='superseded','a late claim cannot take a successor row')
check(not cs.settle(turn_sid,'failed',nil,'late',nil,mid),'a late settlement cannot overwrite a successor')
follow(mid,turn_id,'FIRST-FOLLOWUP')
check(last_user()=='FIRST-FOLLOWUP','queued follow-up uses its own text, not the initial prompt')
check(row(tail).state=='queued','a predecessor must not claim or settle the tail')
follow(tail,mid,'SECOND-FOLLOWUP')
check(last_user()=='SECOND-FOLLOWUP','latest follow-up uses exactly the message text')
check(cs.SETTLED[row(tail).state],'the last turn settled its own row')
check(#cs.spec(row(tail)).allowed_tools==0,'message does not replace admitted grants')

print('test-child-session-state: '..checks..' checks')
