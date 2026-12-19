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
--   5. the deploy verdict (absorbed from the retired onSubagentReturn hook, operator decision 13/12/2026) is
--      measured once at settlement and stored in the packet, and the hook's three "must not lie" rules hold on
--      this path: an unreadable/malformed shipped manifest, no merge base with origin/main, and uncommitted state
--      that cannot be measured are each "cannot be computed"; uncommitted shipped changes count, and each
--      settle is exactly one delivery.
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
  -- The checkout facts of the deploy-verdict children (section 5) name a REAL git worktree built below; every
  -- other session reads the real module, so sections 1-4 are unchanged.
  if p=='lua/core/workspaces.lua' then
    local real=original(p)
    return setmetatable({review_facts=function(mem,sid)
      if VERDICT_FACTS and VERDICT_FACTS[sid] then return VERDICT_FACTS[sid] end
      return real.review_facts(mem,sid)
    end},{__index=real})
  end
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

-- 5. the deploy verdict: measured ONCE at settlement, stored in the packet, never a lie -------------------
-- The outbox absorbed the retired onSubagentReturn hook's rule (lua/core/deploy_verdict.lua). Each child below
-- settles through the real tick against a real git checkout, and is delivered exactly once.
local paths=dofile('lua/core/paths.lua')
local verdicts=dofile('lua/core/deploy_verdict.lua')
local function sh(cmd,cwd)
  local raw=host.exec(cmd,cwd or '',120)
  local r=json.decode(raw)
  assert(tonumber(r.code)==0,cmd..' exited '..tostring(r.code)..': '..tostring(r.stderr or r.stdout))
  return (tostring(r.stdout or ''):gsub('%s+$',''))
end
local function qq(v) return "'"..tostring(v):gsub("'","'\\''").."'" end
local base_dir=paths.data()..'/deploy-verdict'
sh('mkdir -p '..qq(base_dir))
local MANIFEST=json.encode({schema=1,directories={'core/'},files={'install.sh'},globs={'lib-*'}})
-- One repository per main: `manifest` is the text its main carries at scripts/deploy-shipped.json (nil: none).
local function repo(name,manifest)
  local src=base_dir..'/'..name
  sh('git init -q '..qq(src))
  sh('git init -q --bare '..qq(src..'.git'))
  for _,c in ipairs({'config user.name verdict-fixture','config user.email verdict@invalid','config core.autocrlf false'}) do sh('git '..c,src) end
  host.write_file(src..'/install.sh','v1\n')
  host.write_file(src..'/notes.md','v1\n')
  if manifest then sh('mkdir -p scripts',src);host.write_file(src..'/scripts/deploy-shipped.json',manifest) end
  sh('git add -A',src);sh('git commit -q -m base',src);sh('git branch -M main',src)
  sh('git remote add origin '..qq(src..'.git'),src);sh('git push -q -u origin main',src);sh('git fetch -q origin',src)
  return src
end
local good=repo('good',MANIFEST)
local function branch(name,from)
  local dir=base_dir..'/wt-'..name
  sh('git worktree add -q -b '..qq('change/'..name)..' '..qq(dir)..' origin/main',from or good)
  return dir
end
_G.VERDICT_FACTS={}
local function settle_child(id,worktree)
  local head=sh('git rev-parse HEAD',worktree)
  VERDICT_FACTS['sess-'..id]={managed=true,worktree=worktree,head=head,recorded_branch='change/'..id}
  child(id,{state='completed',result=json.encode({reply='done',truncated=false,events=1}),settled_at=now})
  completions.watch(id,ctx)
  completions.tick(api)
  local got=q('SELECT packet FROM child_completions WHERE target_id=?',{id})[1]
  check(per_child[id]==1,id..': one settle, exactly one delivery')
  local packet=json.decode(tostring(got and got.packet or '{}'))
  check(type(packet.deploy)=='table',id..': the packet carries the verdict measured at settlement')
  return packet.deploy
end
-- deploy required: a committed shipped path, named
local committed=branch('committed')
host.write_file(committed..'/install.sh','v2\n');host.write_file(committed..'/notes.md','v2\n')
sh('git commit -q -am change',committed)
local v=settle_child('v-committed',committed)
check(v.verdict=='deploy required' and v.shipped_count==1 and v.shipped[1]=='install.sh','a committed shipped change is "deploy required" with the path named: '..json.encode(v))
check(verdicts.line(v):find('install.sh',1,true),'the notice line names the shipped path: '..verdicts.line(v))
-- no install impact: only with the measurement (paths counted)
local docs=branch('docs')
host.write_file(docs..'/notes.md','v3\n');sh('git commit -q -am docs',docs)
v=settle_child('v-docs',docs)
check(v.verdict=='no install impact' and v.paths==1 and v.merge_base~=nil,'a docs-only change is "no install impact", from a measured merge base and path set: '..json.encode(v))
-- MUST NOT LIE 3: the uncommitted half counts - tip equals main, the worktree holds a shipped change
local dirty=branch('dirty')
host.write_file(dirty..'/install.sh','uncommitted\n');host.write_file(dirty..'/lib-new.sh','untracked\n')
v=settle_child('v-dirty',dirty)
check(v.verdict=='deploy required' and v.shipped_count==2,'uncommitted and untracked shipped paths are install impact although the tip equals main: '..json.encode(v))
-- MUST NOT LIE 3b: uncommitted state that cannot be measured is "cannot be computed"
local blind=branch('blind')
local gitdir=sh('git rev-parse --absolute-git-dir',blind)
host.write_file(gitdir..'/index','not an index')
v=settle_child('v-blind',blind)
check(v.verdict=='cannot be computed' and tostring(v.reason):find('uncommitted_unmeasured',1,true),'an unreadable worktree status is "cannot be computed", never clean: '..json.encode(v))
-- MUST NOT LIE 2: no merge base with origin/main is "cannot be computed" (no whole-tree fallback)
local orphan=branch('orphan')
sh('git checkout -q --orphan unrelated',orphan);sh('git rm -q -rf --cached .',orphan)
for _,f in ipairs({'install.sh','notes.md','scripts/deploy-shipped.json'}) do os.remove(orphan..'/'..f) end
host.write_file(orphan..'/notes.md','unrelated\n');sh('git add notes.md',orphan);sh('git commit -q -m unrelated',orphan)
v=settle_child('v-orphan',orphan)
check(v.verdict=='cannot be computed' and v.reason=='no_merge_base_with_origin_main','an unrelated history is "cannot be computed": '..json.encode(v))
-- MUST NOT LIE 1: a shipped set that cannot be read, or is malformed, is "cannot be computed"
local missing=repo('missing',nil)
local nomanifest=branch('nomanifest',missing)
host.write_file(nomanifest..'/install.sh','v2\n');sh('git commit -q -am change',nomanifest)
v=settle_child('v-nomanifest',nomanifest)
check(v.verdict=='cannot be computed' and tostring(v.reason):find('shipped_manifest_unreadable',1,true),'no shipped manifest is "cannot be computed", never "nothing is shipped": '..json.encode(v))
local bad=repo('bad','{"schema":1,"files":"install.sh"}')
local badmanifest=branch('badmanifest',bad)
host.write_file(badmanifest..'/install.sh','v2\n');sh('git commit -q -am change',badmanifest)
v=settle_child('v-badmanifest',badmanifest)
check(v.verdict=='cannot be computed' and tostring(v.reason):find('shipped_manifest_malformed',1,true),'a malformed shipped manifest is "cannot be computed": '..json.encode(v))
-- no checkout to measure, and a packet without a verdict, are never a clean result
check(verdicts.for_artifacts({managed=false}).verdict=='cannot be computed','a child with no managed worktree has no measurement')
check(verdicts.for_artifacts({available=false,reason='x'}).verdict=='cannot be computed','unreadable artifacts have no measurement')
check(verdicts.line(nil):sub(1,18)=='cannot be computed','a packet without a verdict prints "cannot be computed"')
-- the predicate against the tree's own declaration: shipped classes are claimed, controls are not
do
  local root=host.getenv('WASM_AGENT_LUA_ROOT') or ''
  local text=host.read_file((root~='' and root or '.')..'/scripts/deploy-shipped.json')
  check(text~=nil,'the tree carries scripts/deploy-shipped.json')
  local m=json.decode(text)
  for _,p in ipairs({'lua/core/completions.lua','rust/wa-sentinel/src/jobs.rs','jobs/on-stale.json','scripts/lib/shipped-set.mjs','scripts/deploy.sh','ui/app.js'}) do
    check(verdicts.ships(p,m),'the real manifest ships '..p)
  end
  for _,p in ipairs({'docs/JOBS.md','scripts/test-settlement-once.lua','scripts/lib/nested/probe.cjs','README.md','scripts/subagent-return-hook.mjs'}) do
    check(not verdicts.ships(p,m),'the real manifest does not ship '..p)
  end
end
-- the retired supersede marker is dead: nothing reads it, so it cannot swallow a notice
check(not host.read_file(paths.config()..'/sentinel/completion-wake-superseded'),'no supersede marker exists in this home')

print('settlement once ok ('..checks..' checks)')

