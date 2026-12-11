-- ONE SETTLEMENT, ONE DELIVERY, ONE COPY OF THE FACT (subagent redesign step 8).
--
-- WHY THIS ROW EXISTS. Step 8 deletes every duplicate of a child's state, and the one duplicate a parent
-- can MEASURE is a second delivery: a settlement the coordinator hears about twice is the bug phase 1 was
-- measured with ("duplicate completion notice after await", GOAL "Bugs found"). The delivery is one
-- compare-and-set on the session row (`delivered_at` / `delivered_via`, lua/core/child_state.lua) and every
-- channel - the outbox notice, `await`, `result` - goes through it, so the row proves the property at the
-- seam where a second path would show up:
--
--   1. the outbox notice claims the delivery ONCE and enqueues exactly one wake, however many ticks run;
--   2. a settlement the parent already received from `await` owes no second notice - the outbox records
--      the skip and enqueues nothing;
--   3. after a delivery, every later channel answers `delivery_claimed=false` and the FIRST channel's name
--      stays on the row: the fact is one row, not one per reader;
--   4. no second copy of the settlement is written anywhere else: the routing gate's admission marker
--      ('orchestration-admitted:<session>', written by every admission before step 8) is gone with the
--      gate, and the module no longer exposes the reader that made it look authoritative.
--
-- (4) is what makes this row FAIL on the tree before step 8: the old orchestrator wrote that marker on
-- every start and exported `record_admission` / `admission` / `delegated` / `same_turn` with it.
-- Hermetic: a scratch home and database come from the runner; nothing here starts a process, a model or a
-- node.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local checks=0
local function check(v,label) assert(v,label);checks=checks+1 end
local function q(s,p) return json.decode(host.sql_query(s,json.encode(p or {}))) end
local function x(s,p) return json.decode(host.sql_exec(s,json.encode(p or {}))) end

-- The outbox's authority reads, stubbed the way the outbox's own rows stub them: a master user on the master
-- node, so the tick's own guards answer "yes" and the delivery logic below is what the row measures.
local original=dofile
dofile=function(p)
  if p=='lua/core/users.lua' then return {find=function() return {role='master'} end,is_master=function(role) return role=='master' end} end
  if p=='lua/core/nodes.lua' then return {is_master=function() return true end} end
  return original(p)
end
local completions=original('lua/core/completions.lua');dofile=original
local subagents=dofile('lua/core/subagents.lua')
local mode=dofile('lua/core/orchestration_mode.lua')
local enqueues=0
local per_child={}
host.enqueue_completion=function(raw)
  local a=json.decode(raw);enqueues=enqueues+1;per_child[a.id]=(per_child[a.id] or 0)+1
  return json.encode({accepted=true,run_id=enqueues})
end

local parent=memory.start_session('','parent',{user_id='master'})
local ctx={user_id='master',role='master',session_id=parent}
local now=host.now()
local function child(id,fields)
  local sid='sess-'..id
  x("INSERT INTO sessions(id,route_id,objective,parent_session_id,started_at,user_id,kind,child_id,profile,state) VALUES(?,'subagent','subagent',?,?,'master','child',?,'explore','queued')",
    {sid,parent,now,id})
  local sets,params={},{}
  for k,v in pairs(fields) do sets[#sets+1]=k..'=?';params[#params+1]=v end
  if #sets>0 then params[#params+1]=sid;x('UPDATE sessions SET '..table.concat(sets,',')..' WHERE id=?',params) end
  return sid
end
local function row(id) return q("SELECT * FROM sessions WHERE child_id=?",{id})[1] end
local function outbox(id) return q("SELECT state,detail FROM child_completions WHERE target_id=?",{id})[1] end

-- 1. the notice claims once, however many ticks run ---------------------------------------------------------
child('n-1',{state='completed',result=json.encode({reply='the whole reply',truncated=false,events=1}),settled_at=now})
completions.watch('n-1',ctx)
local api={control=function(a) return {subagent_id=a.id,state='completed',settled=true,session_id='sess-'..a.id,profile='explore'} end}
completions.tick(api)
check(per_child['n-1']==1,'the notice enqueues exactly one wake')
check(row('n-1').delivered_via=='notice','and it claims the one delivery as the notice')
for _=1,3 do completions.tick(api) end
check(per_child['n-1']==1,'three more ticks enqueue nothing: a settlement is delivered once')
check(tostring(outbox('n-1').state)=='delivering' or tostring(outbox('n-1').state)~='ready','the outbox row left the ready state exactly once: '..tostring(outbox('n-1').state))

-- 2. a settlement the parent already received from `await` owes no notice --------------------------------
child('a-1',{state='completed',result=json.encode({reply='awaited'}),settled_at=now})
completions.watch('a-1',ctx)
local awaited=subagents.control({action='await',id='a-1',wait_ms=1000},ctx)
check(awaited.state=='completed' and awaited.delivery_claimed==true and awaited.delivered_via=='await','await claims the delivery first')
completions.tick(subagents);completions.tick(subagents)
check(per_child['a-1']==nil,'no notice after an await: the settlement arrived exactly once')
local skipped=outbox('a-1')
check(skipped and tostring(skipped.state)=='skipped' and tostring(skipped.detail):find('await',1,true),'the outbox row names the delivery that already happened: '..json.encode(skipped or {}))

-- 3. the fact is ONE row: every later channel answers the first one's name ---------------------------------
local again=subagents.control({action='result',id='a-1'},ctx)
check(again.delivery_claimed==false and again.delivered_via=='await','a later result never claims a second delivery')
local second={}
local ok_read=pcall(function() second=completions.status('a-1','master') end)
check(ok_read and tostring(second.state)=='skipped','the outbox reads the same one fact ('..json.encode(second or {})..')')
check(row('a-1').delivered_via=='await','the session row keeps the first channel and only that one')

-- 4. no second copy: the routing gate's marker is gone, and nothing writes it -----------------------------
check(memory.meta_get('orchestration-admitted:'..parent)==nil,'no admission marker is written for a session')
check(mode.record_admission==nil and mode.admission==nil,'the marker writer and reader are gone with the routing gate')
check(mode.delegated==nil,'delegated() is gone: the lock (may_spawn) and the mode are the rules now')
check(mode.routing~=nil and mode.record_route~=nil,'route_task keeps its telemetry for its one release window')

print('settlement once ok ('..checks..' checks)')

