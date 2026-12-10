-- Mode permission is deterministic; delegation decisions belong to coordinator inference.
-- The declared-tool surface is what `mode-on declares subagent and route_task` is about; CodeAct is
-- the default since 17/11 (lua/core/raw_code.lua, M.DEFAULT), which declares nothing.
-- THE ROW NAMES ITS SURFACE: the declared-tool cases below run against codemode, and the variants at the
-- end run against nil - the node's DEFAULT surface (CodeAct, raw_code M.DEFAULT = only). A pin that
-- covered the whole file made the default surface untested by the very row that added it (review of
-- 18/11, item 3).
local raw_surface='codemode'
do local real=host.getenv; host.getenv=function(k) if k=='WASM_AGENT_RAW_CODE' then return nil end return real(k) end end
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local mode=dofile('lua/core/orchestration_mode.lua')
local sid=memory.start_session('','chat',{user_id='master'})
local ctx={role='master',user_id='master',session_id=sid}
local checks=0;local function check(v,label)assert(v,label);checks=checks+1 end
check(not mode.read(sid).enabled,'default off')
local on=mode.control({mode_action='toggle',revision=0},ctx)
check(on.ok and on.orchestration.enabled and on.orchestration.revision==1,'explicit toggle on')
check(mode.control({mode_action='toggle',revision=0},ctx).error=='orchestration_mode_conflict','stale toggle cannot double flip')
check(mode.read(sid).enabled,'CAS conflict retains state')
check(mode.control({mode_action='toggle',revision=1},{role='guest',user_id='master',session_id=sid}).error=='orchestration_operator_only','guest refusal')
check(mode.control({mode_action='get'},{role='master',user_id='other',session_id=sid}).error=='forbidden_parent_session','owner refusal')
check(mode.control({mode_action='get'},{role='master',user_id='master',session_id=sid,subagent={}}).error=='orchestration_operator_only','child refusal')
local off=mode.control({mode_action='toggle',revision=1},ctx)
check(off.ok and not off.orchestration.enabled,'toggle off retains false')
check(not dofile('lua/core/orchestration_mode.lua').read(sid).enabled,'persists across module reload')
check(mode.is_task('human task') and not mode.is_task('[Sentinel notice]\ninstalled') and not mode.is_task('[Child completion notice] reported'),'notice classification retained')
mode.control({mode_action='set',revision=2,enabled=true},ctx)
local native=dofile;local started=0
dofile=function(path)if path=='lua/core/subagents.lua' then return {control=function()started=started+1;error('must reason before native dispatch')end} end return native(path)end
local parent={session_id=sid,run_id='request-one',role='master',user='master',node='',model='fixture'}
for _,text in ipairs({'implement exact task','go','are you working?','[Sentinel notice] update','[Child completion notice] reported'}) do
 check(mode.route(parent,text,{{path='image.png'}})==nil,'no pre-inference delegation: '..text)
end
check(started==0,'mode permission never dispatches before coordinator reasoning')
dofile=native
local agent=dofile('lua/core/agent.lua')
local prompt=agent.system_prompt('master','','',{},'full',{orchestration_enabled=true})
check(prompt:find('assess the request using this conversation',1,true),'coordinator has contextual decision instruction')
check(prompt:find('Resolve short continuations such as "go" from context',1,true),'short continuation resolved by coordinator')
check(prompt:find('Answer questions, status requests and quick exchanges here',1,true),'questions remain coordinator work')
check(not prompt:find('ordinary tasks are routed by the harness',1,true),'obsolete no-reasoning policy absent')
check(prompt:find('Route the turn before any effect',1,true),'route-before-effect rule present')
check(prompt:find('orchestration_route_required',1,true) and prompt:find('orchestration_delegate_required',1,true),'both refusals named in coordinator instructions')
check(prompt:find('`route_task` and `subagent` are declared from the start',1,true),'first-class tools named in coordinator instructions')
local off_prompt=agent.system_prompt('master','','',{},'full',{})
check(not off_prompt:find('Route the turn before any effect',1,true) and off_prompt:find('No subagents and no external inference agents',1,true),'mode-off prompt carries only the direct workflow')
local on_count=select(2,prompt:gsub('Route the turn before any effect',''))
check(on_count==1,'mode-on rules stated exactly once')
check(prompt:find('Read-only assessment',1,true),'read-only assessment stays with the coordinator')
local subagents=dofile('lua/core/subagents.lua')
local profile=subagents.resolve(mode.PROFILE,{role='master'})
check(profile and profile.allowed.integrate and not profile.allowed.subagent and not profile.allowed.client and not profile.allowed.remote,'worker exact tool contract')
check(profile.instructions:find('NEVER call Sentinel',1,true) and profile.instructions:find('report',1,true),'coordinator/worker installation split')
check(profile.limits.timeout_seconds==0 and not profile.limits.max_tokens,'no production coding caps added')
local other=memory.start_session('','chat',{user_id='master'})
check(subagents.start({profile=mode.PROFILE,prompt='must refuse'},{role='master',user_id='master',session_id=other}).error=='orchestration_mode_not_enabled','mode-off profile guard unchanged')
memory.meta_set('orchestration-mode:'..other,'broken')
check(not pcall(mode.read,other),'corrupt mode fails instead of guessed off')
-- The floor is a routing decision, not blind deferral. Mode is still on for `sid`, no route is
-- recorded and no child exists, so the coordinator may assess here but not run the work itself.
local tools=dofile('lua/core/tools.lua')
-- TMPDIR before the cwd: Linux sets neither TEMP nor TMP, and '.' left one file per run in the repository root.
local scratch=host.getenv('TEMP') or host.getenv('TMP') or host.getenv('TMPDIR') or (package.config:sub(1,1)=='/' and '/tmp') or '.'
local function slot() return scratch:gsub('[/\\]+$','')..'/wa-orchestration-floor-'..host.uuid()..'.txt' end
check(mode.admission(sid)==nil and mode.routing(sid)==nil,'no route and no child before any decision')
local target=slot()
local refused=tools.dispatch(memory,'write',{path=target,content='coordinator work'},'master',ctx)
check(refused.error=='orchestration_route_required' and refused.effect=='none' and refused.not_started==true,'direct write refused before a route')
check(type(refused.note)=='string' and refused.note:find('route_task',1,true) and refused.note:find('orchestration-worker',1,true),'refusal names the three routes and the handoff')
check(refused.handoff and refused.handoff.tool=='subagent' and refused.handoff.arguments.profile==mode.PROFILE,'refusal carries the authored-handoff shape')
local written_ok,written=pcall(host.read_file,target)
check(not written_ok or written==nil,'refused write created no file')
-- The fields are the ones `edit` DECLARES (the old start_line/end_line shape is not an argument of this
-- tool, and since 25/11 an undeclared name is refused before anything else runs - which would have hidden
-- the orchestration gate this row is about).
check(tools.dispatch(memory,'edit',{path=target,old_string='x',new_string='y'},'master',ctx).error=='orchestration_route_required','direct edit refused before a route')
check(tools.dispatch(memory,'write',{path=slot(),content='x'},'master',ctx).error=='orchestration_route_required','a second write refused before a route')
check(tools.dispatch(memory,'bash',{command='touch '..slot()},'master',ctx).error=='orchestration_route_required','mutating bash refused before a route')
check(tools.dispatch(memory,'operation',{action='start',command='touch '..slot()},'master',ctx).error=='orchestration_route_required','operation start refused before a route')
check(tools.dispatch(memory,'integrate',{},'master',ctx).error=='orchestration_route_required','integrate refused before a route')
-- Talk route: a question reads with no route and no child.
local assessment=tools.dispatch(memory,'read',{path='lua/core/orchestration_mode.lua'},'master',ctx)
check(assessment.error~='orchestration_route_required' and type(assessment.content)=='string','read-only assessment needs no route')
check(tools.dispatch(memory,'bash',{command='git status --porcelain'},'master',ctx).error~='orchestration_route_required','read-only shell needs no route')
check(tools.dispatch(memory,'bash',{command='git status > out.txt'},'master',ctx).error=='orchestration_route_required','redirection is an effect, not a read')
check(tools.dispatch(memory,'bash',{command='git commit -m x'},'master',ctx).error=='orchestration_route_required','mutating git is an effect, not a read')
check(mode.routing(sid)==nil and mode.admission(sid)==nil,'refusals neither route nor start a child')
-- Short direct task: the coordinator records direct and does the short work here.
check(mode.record_route({route='later',task='x'},ctx).error=='route_direct_or_delegate_required','only direct or delegate is a route')
check(mode.record_route({route='direct'},ctx).error=='route_task_required','a route requires the task in the coordinator own words')
local short=mode.record_route({route='direct',task='fix one typo in the readme',reason='short one-step change'},ctx)
check(short.ok and short.route=='direct' and short.started_child==false and short.effect=='none','direct route recorded and starts nothing')
local direct_target=slot()
local acted=tools.dispatch(memory,'write',{path=direct_target,content='short direct work'},'master',ctx)
check(acted.error~='orchestration_route_required' and (acted.applied==true or acted.ok==true),'short direct work allowed after route direct')
if host.read_file and pcall(host.read_file,direct_target) then os.remove(direct_target) end
-- Concrete implementation: routed delegate, the coordinator may not do it itself.
check(mode.record_route({route='delegate',task='implement the connector patch with tests',reason='multi-step change'},ctx).ok,'delegate route recorded')
local blocked=tools.dispatch(memory,'write',{path=slot(),content='should not happen'},'master',ctx)
check(blocked.error=='orchestration_delegate_required' and blocked.effect=='none','delegate route refuses the coordinator implementation')
check(blocked.handoff and blocked.handoff.tool=='subagent' and blocked.note:find('orchestration-worker',1,true),'delegate refusal names the handoff')
check(mode.admission(sid)==nil,'a route never starts a child by itself')
-- The child runs under its own profile, never under the coordinator floor.
local child_ctx={role='master',user_id='master',session_id=sid,run_id=ctx.run_id,subagent={allowed={write=true},profile='explore'}}
check(tools.dispatch(memory,'write',{path=slot(),content='child work'},'master',child_ctx).error~='orchestration_delegate_required','a child dispatch is not gated by the parent floor')
-- Admission is recorded only from an admission receipt, and it lifts the floor for the turn.
check(mode.record_admission(ctx,{subagent_id='fixture-child',session_id='child:fixture',profile=mode.PROFILE})==true,'admission recorded for the turn')
check(mode.admission(sid) and mode.admission(sid).subagent_id=='fixture-child','admission record retained')
local after=slot()
local followup=tools.dispatch(memory,'write',{path=after,content='coordinator work after delegation'},'master',ctx)
check(followup.error~='orchestration_delegate_required' and followup.error~='orchestration_route_required','admission lifts the floor')
check(followup.applied==true or followup.ok==true,'coordinator can act after the child is admitted')
if host.read_file and pcall(host.read_file,after) then os.remove(after) end
-- A new user turn re-arms the floor: the route belongs to the turn that recorded it.
memory.append_turn(sid,{role='user',content='next request after the report'})
check(tools.dispatch(memory,'write',{path=slot(),content='next'},'master',ctx).error=='orchestration_route_required','a new user turn re-arms the decision')
-- First-class surface: both mode tools are declared from the start in mode-on, nowhere else.
local function declared(session_id)
  local names={}
  for _,item in ipairs((tools.envelope('master',{role='master',user_id='master',session_id=session_id}))) do names[item['function'].name]=true end
  return names
end
local on_names=declared(sid)
-- Since phase 4 (08/12) `subagent` is reached INSIDE the script (lua/core/tool_policy.lua, script='last'), so
-- mode-on declares only the routing decision beside `run`: the surface got smaller, not larger.
check(on_names.route_task and not on_names.subagent,'mode-on declares route_task from the start, and subagent is reached inside the script')
local plain=memory.start_session('','chat',{user_id='master'})
local off_names=declared(plain)
check(not off_names.subagent and not off_names.route_task,'mode-off declares neither mode tool')
local child_names={}
for _,item in ipairs(tools.all_for({read=true,write=true},'master',{session_id=sid,subagent={allowed={read=true,write=true}}},memory)) do child_names[item['function'].name]=true end
check(not child_names.subagent and not child_names.route_task,'children never see subagent or route_task')
-- Direct mode is unchanged: no floor at all with the mode off.
local direct=memory.start_session('','chat',{user_id='master'})
local direct_ctx={role='master',user_id='master',session_id=direct,run_id='direct-run'}
local direct_write=slot()
local direct_result=tools.dispatch(memory,'write',{path=direct_write,content='direct work'},'master',direct_ctx)
check(direct_result.error~='orchestration_route_required' and direct_result.error~='orchestration_delegate_required' and (direct_result.applied==true or direct_result.ok==true),'direct mode unchanged')
check(tools.dispatch(memory,'route_task',{route='direct',task='x'},'master',direct_ctx).error=='orchestration_mode_not_enabled','route_task refuses without the mode')
check(tools.dispatch(memory,'route_task',{route='direct',task='x'},'master',{session_id=sid,subagent={allowed={route_task=true}}}).error=='orchestration_operator_only','a child cannot record a route')
if host.read_file and pcall(host.read_file,direct_write) then os.remove(direct_write) end
-- ---- THE DEFAULT SURFACE: the same mode, on the surface the node actually runs -------------------
-- ONE path (Victor 21/11): the surface is the native one - the run tool and the tools it can call -
-- and the coordinator's two mode tools must be reachable FROM it. If they were not, the mode would be
-- a prompt with no way to follow it, and every floor refusal's handoff.tool == 'subagent' would name a
-- tool the model cannot call.
raw_surface='native'
local codeact_declared={}
local codeact_set={}
for _,item in ipairs(tools.envelope('master',{role='master',user_id='master',session_id=sid})) do
  codeact_declared[#codeact_declared+1]=item['function'].name; codeact_set[item['function'].name]=true
end
check(codeact_set.run==true,'the one door is declared on the surface the node runs: '..table.concat(codeact_declared,','))
check(codeact_set.route_task==true,'and the mode tool route_task is declared beside it: '..table.concat(codeact_declared,','))
-- The floor's handoff names `subagent`, and since phase 4 (08/12) the model calls it INSIDE the run block it
-- already has (lua/core/tool_policy.lua) - so it is reachable without being declared beside `run`.
check(codeact_set.subagent==nil,'and subagent is not declared beside it, because a script reaches it: '..table.concat(codeact_declared,','))
local codeact_policy=dofile('lua/core/codemode_policy.lua')
local codeact=dofile('lua/core/codemode.lua')
local probe_sid=memory.start_session('','codeact-surface',{user_id='master'})
local probe_ctx={role='master',user_id='master',session_id=probe_sid}
codeact_policy.pin(memory,'master',probe_ctx)
if not codeact_policy.enforced(probe_ctx) then
  print('SKIP the CodeAct surface: code mode is not admitted on this node (codemode_policy.enforced is false), so no script can run')
else
  check(mode.control({mode_action='toggle',revision=0},probe_ctx).ok,'orchestration mode is on for the CodeAct session')
  local function script(body) return tools.dispatch(memory,'codemode',{code=body},'master',probe_ctx) end
  -- route_task: the decision the floor demands, made inside the one surface that exists.
  local routed=script('var r=await tools.route_task({route:"delegate",task:"implement the connector patch with tests"}); text(JSON.stringify(r)); return r.ok;')
  local attempt=routed.attempts and routed.attempts[1] or {}
  check(attempt.name=='route_task' and attempt.admitted==true,'route_task is callable from a run block on the default surface: '..json.encode(routed):sub(1,300))
  local row=routed.items and routed.items[1]
  local verdict=row and row.text and json.decode(row.text) or {}
  check(verdict.ok==true and verdict.route=='delegate','and it records the route there: '..tostring(row and row.text))
  local recorded=mode.routing(probe_sid)
  check(recorded and recorded.route=='delegate','the route the script made is the turn own route')
  -- subagent: one reviewable call, never a step inside a script (codemode.DIRECT_ONLY). What this asserts
  -- is that the refusal NAMES it and says what to do instead: a coordinator that hits "not a function"
  -- learns nothing, and the delegate handoff it was given names this exact tool.
  -- Since phase 4 (08/12) a top-level script REACHES the tool: a start with no prompt is answered by the
  -- tool's own first check (prompt_required) - admitted, dispatched, and no child and no model call.
  local spawned=script('var r=await tools.subagent({action:"start",profile:"orchestration-worker"}); return 1;')
  local spawn_attempt=spawned.attempts and spawned.attempts[1] or {}
  check(spawn_attempt.name=='subagent' and spawn_attempt.admitted==true,
    'subagent is dispatched from a script, not fenced: '..json.encode(spawned):sub(1,300))
  check(json.encode(spawned):find('prompt_required',1,true)~=nil,'and its own guard answers: '..json.encode(spawned):sub(1,300))
  check(codeact.DIRECT_ONLY.subagent==nil,'and no name list fences it any more')
  -- The direct call the refusal points at reaches the tool itself on this surface (its own guard answers),
  -- which is what makes the handoff actionable when nothing is declared.
  local off_sid=memory.start_session('','codeact-direct',{user_id='master'})
  local off_ctx={role='master',user_id='master',session_id=off_sid,tool_call_id='call-1',tool_call_name='subagent'}
  local reached=tools.dispatch(memory,'subagent',{action='start',profile=mode.PROFILE,prompt='x'},'master',off_ctx)
  check(reached.items==nil and reached.attempts==nil,'the direct call is dispatched to the tool, not wrapped in a script: '..json.encode(reached):sub(1,200))
  check(reached.error=='orchestration_mode_not_enabled','and its own guard answers on this surface: '..json.encode(reached):sub(1,200))
end
-- THE DEADLOCK GUARD (08/12): turning orchestration on for a session that cannot reach `subagent` is refused by
-- name, before the mode is written - mode-on refuses every effect until a child exists, so that session could
-- do nothing at all. Measured first on a code-mode session whose policy fact fences `subagent` in scripts.
do
  local guard_sid=memory.start_session('','guard',{user_id='master'})
  local guard_ctx={role='master',user_id='master',session_id=guard_sid}
  local reached=mode.reaches_subagent(guard_ctx)
  check(reached==true,'a master session reaches subagent')
  local native_dofile=dofile
  dofile=function(path)
    local value=native_dofile(path)
    if path=='lua/core/tool_policy.lua' then
      value.FACTS.subagent.top={script='no',why='fixture: delegation fenced'}
    end
    return value
  end
  local policy_mod=native_dofile('lua/core/codemode_policy.lua')
  local code_on=policy_mod.pin(memory,'master',{role='master',user_id='master',session_id=guard_sid}).enabled
  local refused=mode.control({mode_action='set',revision=0,enabled=true},guard_ctx)
  dofile=native_dofile
  if code_on then
    check(tostring(refused.error):find('orchestration_needs_subagent:',1,true)==1 and refused.missing=='subagent'
      and refused.effect=='none','turning it on without a reachable subagent is refused by name: '..json.encode(refused):sub(1,300))
    check(not mode.read(guard_sid).enabled,'and the mode was not written')
  else
    -- No code mode in this home: orchestration declares subagent beside the tools, so it IS reachable.
    check(refused.ok==true,'without code mode the fact does not apply and the toggle runs: '..json.encode(refused):sub(1,300))
  end
  local fine=mode.control({mode_action='set',revision=mode.read(guard_sid).revision,enabled=true},guard_ctx)
  check(fine.ok==true and mode.read(guard_sid).enabled,'with subagent reachable, the toggle runs: '..json.encode(fine):sub(1,200))
end
-- READ-ONLY SHELL, TABLE (10/12): a quote-aware reader. A separator or `>` inside quotes is text; cd,
-- sed -n, find and git -C are reads; an in-place sed, a find that acts, a real redirect or a pipe into a
-- writer stays an effect. Each row is {command, expected}.
do
  local rows={
    {'cd lua/core && grep -n route orchestration_mode.lua',true},
    {'cd /tmp',true},
    {"sed -n '10,20p' lua/core/tools.lua",true},
    {'sed -n 5p file.lua',true},
    {"sed -n '/^function/,/^end/p' a.lua",true},
    {"sed -n -e '1p' -e '$p' a.lua",true},
    {"sed -n '$=' a.lua",true},
    {"sed -i 's/a/b/' a.lua",false},
    {"sed -ni '1p' a.lua",false},
    {"sed -n -i.bak '1p' a.lua",false},
    {"sed --in-place -n '1p' a.lua",false},
    {"sed -n '1w out.txt' a.lua",false},
    {"sed -n 's/a/b/w out.txt' a.lua",false},
    {"sed -n '1e touch x' a.lua",false},
    {"sed '1p' a.lua",false},
    {'sed -n -f script.sed a.lua',false},
    {'sed -n 1p *.lua',false},
    {"find . -name '*.lua' -type f",true},
    {'find lua -maxdepth 1 -newer x -print',true},
    {"find . -name '*.tmp' -delete",false},
    {"find . -exec rm {} ';'",false},
    {"find . -execdir rm {} +",false},
    {"find . -ok rm {} ';'",false},
    {'find . -fprint out.txt',false},
    {'find . -fprintf out.txt %p',false},
    {'find . -fls out.txt',false},
    {'find . $ACT',false},
    {'nl -ba lua/core/agent.lua',true},
    {'git log --oneline -3',true},
    {'git --no-pager diff --stat',true},
    {'git status --porcelain',true},
    {'git -C /home/victor/wasm-agent log --oneline -3',false},
    {'git -C repo -C sub status --porcelain',false},
    {'git --no-pager -C repo diff --stat',false},
    {'cd /tmp/other && git status',false},
    {'cd /tmp/other; git log',false},
    {'git --git-dir=/tmp/x/.git log',false},
    {'git grep -O foo',false},
    {'git grep -Ovim foo',false},
    {'git grep --open-files-in-pager=sh foo',false},
    {'git grep --open foo',false},
    {'git diff --ext',false},
    {'git log --out=x.txt',false},
    {'git log $FLAGS',false},
    {'git -C repo commit -m x',false},
    {'git -C repo push',false},
    {'git -c core.pager=sh log',false},
    {'git log --output=out.txt',false},
    {'git diff --ext-diff',false},
    {'GIT_EXTERNAL_DIFF=./x git diff',false},
    {'LD_PRELOAD=x.so ls',false},
    {'LANG=C ls',true},
    {'grep -n "a|b" file',true},
    {"grep -n 'x > y' file",true},
    {"echo 'a; rm -rf /'",true},
    {'grep -rn foo . 2>/dev/null | head -5',true},
    {'ls 2>&1 | sort | uniq -c',true},
    {'ls>/dev/null',true},
    {'ls &>/dev/null',true},
    {'git status > out.txt',false},
    {'ls >> log.txt',false},
    {'ls 2>err.txt',false},
    {'ls >/dev/nullx',false},
    {'cat < /etc/passwd',false},
    {'cat <<EOF',false},
    {'ls | tee out.txt',false},
    {'ls | sh',false},
    {'cat x | xargs rm',false},
    {'echo $(rm x)',false},
    {'echo "$(rm x)"',false},
    {'echo `rm x`',false},
    {'(rm x)',false},
    {"echo 'unterminated",false},
    {'echo "unterminated',false},
    {'sort -o out.txt in.txt',false},
    {'uniq in.txt out.txt',false},
    {'$CMD x',false},
    {'ls; rm x',false},
    {'ls && touch x',false},
    {'ls\nrm x',false},
    {'cargo --version',true},
    {'cargo build',false},
    -- environment prefixes: an allowlist (locale, time zone, terminal), every other name refused
    {'PATH=/tmp/evil rg foo',false},
    {'PATH=.:$PATH ls',false},
    {'IFS=x ls',false},
    {'RIPGREP_CONFIG_PATH=./rgrc rg foo',false},
    {'XDG_CONFIG_PATH=x ls',false},
    {'PERL5OPT=-Mevil ls',false},
    {'PYTHONSTARTUP=x.py python3 --version',false},
    {'PYTHONPATH=. python3 --version',false},
    {'NODE_OPTIONS=--require=./x.js node --version',false},
    {'BASH_ENV=x ls',false},
    {'PAGER=sh git log',false},
    {'LC_ALL=C sort file',true},
    {'LC_ALL=C LANG=C grep -n x file',true},
    {'TZ=UTC date',true},
    {'NO_COLOR=1 TERM=dumb COLUMNS=80 ls',true},
    -- rg: preprocessors, decompressors, hostname program
    {'rg --pre ./x foo',false},
    {'rg --pre=./x foo',false},
    {"rg --pre-glob '*.pdf' --pre x foo",false},
    {'rg -z foo',false},
    {'rg -iz foo',false},
    {'rg --search-zip foo',false},
    {'rg --hostname-bin=./x foo',false},
    {'rg $OPTS foo',false},
    {'rg -n --pretty foo .',true},
    {"rg -n 'a|b' -g '*.lua' lua",true},
    -- sort: compressor program and output file, abbreviations included
    {'sort --compress-program=sh file',false},
    {'sort --compress-p=sh file',false},
    {'sort --output=out.txt file',false},
    {'sort --out=out.txt file',false},
    {'sort -nro out.txt file',false},
    {'sort -n -k2 file',true},
    -- uniq: a dynamic word may expand into an output operand
    {'uniq $ARGS',false},
    {'uniq -c in.txt',true},
    -- file: compile writes magic.mgc, -z/-Z may fork decompressors
    {'file -C -m magic',false},
    {'file --compile -m magic',false},
    {'file -z x.gz',false},
    {'file -Z x.gz',false},
    {'file -b x.lua',true},
    -- date: setting the clock
    {"date -s '2020-01-01'",false},
    {'date --set=2020-01-01',false},
    {"date +%s",true},
    {"date -u -d '1 day ago'",true},
    -- toolchain shims read the target tree's config (rust-toolchain.toml path=)
    {'cd /tmp/other && cargo --version',false},
    -- verbs with no program-running flag stay reads
    {"jq -r '.a' x.json",true},
    {'diff -u a b',true},
    {'du -sh .',true},
    {'tail -n 5 file',true},
    {'column -t file',true},
  }
  for _,row in ipairs(rows) do
    local got=mode.read_only_command(row[1])
    check(got==row[2],'read_only_command('..row[1]..') is '..tostring(row[2])..', got '..tostring(got))
  end
end
-- THE REFUSAL NAMES ITS REAL CAUSE (10/12): both codes end in `_required`, and without their own entries
-- the shape tier read them as a missing argument ("write needs `route`"). The cause is the turn's route.
do
  local refusal=dofile('lua/core/refusal.lua')
  for _,kind in ipairs({'route','delegate'}) do
    local raised=mode.refusal('write',kind)
    local out=refusal.finalize(raised,{tool='write'})
    check(refusal.tier(raised.error)=='code','orchestration refusal '..raised.error..' is described from its own site')
    check(not tostring(out.message):find('needs `',1,true) and not tostring(out.fix):find('send `route`',1,true)
      and not tostring(out.fix):find('send `delegate`',1,true),'no argument named for '..raised.error..': '..tostring(out.message)..' / '..tostring(out.fix))
    check(tostring(out.message):find(kind=='route' and 'no routing decision' or 'routed delegate',1,true),
      raised.error..' states the turn state: '..tostring(out.message))
  end
end
print('orchestration mode ok ('..checks..' checks, 0 skipped; no inference)')
