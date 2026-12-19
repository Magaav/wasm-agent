-- BUG E (Phase 6 round): an orchestration-worker could not land. `integrate` and `session_worktree` are
-- direct-only inside a script (lua/core/codemode.lua DIRECT_ONLY: codemode_target_not_available), and the
-- child's native surface declared `run` alone - agent.subagent_tool_list handed native_surface the ARRAY
-- core_names(), which a name lookup reads as empty. The child now declares run + the direct-only tools its
-- profile allows. A coordinator's own catalogue is unchanged: integrate stays the task owner's tool.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local checks=0;local function check(v,label) assert(v,label);checks=checks+1 end
local sub=dofile('lua/core/subagents.lua');local agent=dofile('lua/core/agent.lua')
local tools=dofile('lua/core/tools.lua');local codemode=dofile('lua/core/codemode.lua')
local sid=memory.start_session('','worker tools',{user_id='master'})
local function names(list) local set,arr={},{} for _,i in ipairs(list) do local n=i['function'].name;set[n]=true;arr[#arr+1]=n end table.sort(arr) return set,table.concat(arr,',') end

local worker=assert(sub.resolve('orchestration-worker',{role='master',user_id='master',session_id=sid}))
local set,text=names(agent.subagent_tool_list(worker,'master',{session_id=sid,user_id='master'}))
check(set.run,'the worker keeps the one door: '..text)
if text=='run' then error('the worker declared run alone - integrate and session_worktree unreachable') end
check(set.integrate,'integrate is declared beside run for the worker: '..text)
check(set.session_worktree,'session_worktree is declared beside run for the worker: '..text)
check(not set.write and not set.bash and not set.subagent,'every other tool stays inside the script: '..text)
check(codemode.DIRECT_ONLY.integrate and codemode.DIRECT_ONLY.session_worktree,'the script fence is unchanged (operator decision 11/11)')

-- A profile that does not allow them does not get them.
local explore=assert(sub.resolve('explore',{role='master',user_id='master',session_id=sid}))
local eset,etext=names(agent.subagent_tool_list(explore,'master',{session_id=sid,user_id='master'}))
check(not eset.integrate and not eset.session_worktree,'explore gains neither: '..etext)

-- Reachable: the worker's direct call reaches integrate's own guard (no workspace here), not the script fence.
local ctx={role='master',user_id='master',session_id=sid,run_id='worker-run',subagent=worker}
local landed=tools.dispatch(memory,'integrate',{},'master',ctx)
check(landed.error=='session_workspace_unavailable' and landed.effect=='none','integrate is callable by the worker and answers its own guard: '..json.encode(landed):sub(1,200))
local status=tools.dispatch(memory,'session_worktree',{action='status'},'master',ctx)
check(type(status)=='table' and not tostring(status.error or ''):find('codemode_target_not_available',1,true)
  and not tostring(status.error or ''):find('capability_not_in_profile',1,true),'session_worktree status answers for the worker: '..json.encode(status):sub(1,200))

-- The coordinator: landing follows the `may_land` lock (step 4), and a master session's own catalogue never
-- carries it for a plain call that holds no lock - so integrate is not in the master's declared list.
local mset,mtext=names(tools.envelope('master',{role='master',user_id='master',session_id=sid}))
check(not mset.integrate,'the coordinator is not offered integrate: '..mtext)
check(tools.dispatch(memory,'integrate',{},'master',{role='master',user_id='master',session_id=sid}).error=='landing_requires_may_land','and calling it anyway is the may_land refusal, not a profile rule')
print('worker direct tools ok ('..checks..' checks)')
