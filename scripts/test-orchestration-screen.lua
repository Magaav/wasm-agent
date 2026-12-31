-- The /orchestration screen and the node's own default (Victor, 08/12): every node starts with top-level
-- orchestration ON and a limit of one running child per session; the operator changes either on that node's
-- screen. The default is written into a NEW top-level session by its front door (wa chat, /new) - never into
-- a session that exists, a child, a peer's call, or one an internal caller starts with memory.start_session.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local mode=dofile('lua/core/orchestration_mode.lua')
local cli=dofile('lua/core/orchestration_cli.lua')
local tool_policy=dofile('lua/core/tool_policy.lua')
local checks=0;local function check(v,label) assert(v,label);checks=checks+1 end
local operator={role='master',user_id='master'}

-- The bootstrap: on, one child at a time, and the spawn reads the same number.
local boot=mode.node_default()
check(boot.enabled==true and boot.limit==1 and boot.source=='bootstrap','a node starts on, limit 1: '..json.encode(boot))
check(tool_policy.limit('subagent')==1,'the spawn reads the node limit')
-- A node with no saved value may be started off by its environment; the screen's saved value wins later.
do
  local real=host.getenv
  host.getenv=function(k) if k=='WASM_AGENT_ORCHESTRATION_DEFAULT' then return 'off' end return real(k) end
  local env_default=mode.node_default()
  host.getenv=real
  check(env_default.enabled==false and env_default.source=='environment','WASM_AGENT_ORCHESTRATION_DEFAULT=off starts a node off: '..json.encode(env_default))
end

-- memory.start_session alone never applies it: tests, wakes and peers keep what they had.
local plain=memory.start_session('','chat',{user_id='master'})
check(mode.read(plain).enabled==false,'a session an internal caller starts is not switched on')

-- A new top-level session through its front door takes the default as its own setting.
local commands=dofile('lua/core/commands.lua')
local fresh=commands.new_session({user='master'})
local fresh_state=mode.read(fresh)
check(fresh_state.enabled==true and fresh_state.source=='node_default','/new takes the node default: '..json.encode(fresh_state))
-- ...and never twice, never over a setting the session already has.
mode.control({mode_action='set',revision=fresh_state.revision,enabled=false},{role='master',user_id='master',session_id=fresh})
check(mode.apply_default(fresh,operator)==nil and mode.read(fresh).enabled==false,'an existing setting is never overwritten')
-- A child and a peer's call never take it.
local child_sid=memory.start_session('','chat',{user_id='master'})
check(mode.apply_default(child_sid,{role='master',user_id='master',subagent={}})==nil,'a child never takes the default')
check(mode.apply_default(child_sid,{role='master',user_id='master',remote=true})==nil,'a peer call never takes it')
check(mode.read(child_sid).enabled==false,'and stays off')

-- Only the operator at this node changes it.
check(mode.set_node_default({enabled=false},{role='guest',user_id='x'}).error=='orchestration_operator_only','a guest is refused')
check(mode.set_node_default({enabled=false},{role='master',user_id='master',remote=true}).error=='orchestration_operator_only','a peer is refused')
check(mode.set_node_default({enabled=false},{role='master',user_id='master',subagent={}}).error=='orchestration_operator_only','a child is refused')
check(tostring(mode.set_node_default({limit=0},operator).error):find('orchestration_limit_out_of_range',1,true)==1,'limit 0 is refused')
check(tostring(mode.set_node_default({limit=1.5},operator).error):find('orchestration_limit_out_of_range',1,true)==1,'a fractional limit is refused')
check(mode.node_default().source=='bootstrap','and nothing was written by a refusal')

-- The lines the screen's rows queue, typed: node off, limit 2, node on, session on/off.
local said={}
local function say(text) said[#said+1]=tostring(text) end
local ctx={role='master',user_id='master',session_id=plain}
local off=cli.run('node off',{print=say,ctx=ctx})
check(off.ok and mode.node_default().enabled==false and said[#said]:find('orchestration off',1,true),'node off: '..tostring(said[#said]))
local after_off=commands.new_session({user='master'})
check(mode.read(after_off).enabled==false,'a session started after `node off` is off')
local two=cli.run('limit 2',{print=say,ctx=ctx})
check(two.ok and mode.node_default().limit==2 and tool_policy.limit('subagent')==2,'limit 2 is the spawn\'s limit: '..tostring(said[#said]))
check(cli.run('limit nine',{print=say,ctx=ctx}).error~=nil and mode.node_default().limit==2,'a bad limit changes nothing: '..tostring(said[#said]))
check(cli.run('node on',{print=say,ctx=ctx}).ok and mode.node_default().enabled==true,'node on')
local on=cli.run('session on',{print=say,ctx=ctx})
check(on.ok and mode.read(plain).enabled==true,'session on: '..tostring(said[#said]))
check(cli.run('session off',{print=say,ctx=ctx}).ok and mode.read(plain).enabled==false,'session off')

-- The screen: what the node and this session are, and rows that queue exactly those lines.
local views=cli.views(ctx)
local root=views[1]
local text=table.concat(root.lines,'\n')
check(root.title=='Orchestration','the screen has its title')
check(text:find('This node: on for new top-level sessions, 2 children running at once per session',1,true),'it says the node default: '..text)
check(text:find('This session: off (set for this session)',1,true),'and this session: '..text)
local runs={}
for _,option in ipairs(root.options)do if option.run then runs[option.run]=true end end
check(runs['/orchestration node off'] and runs['/orchestration session on'],'its rows queue the typed lines: '..json.encode(root.options))
local limit_runs={}
for _,option in ipairs(views[2].options)do limit_runs[#limit_runs+1]=option.run end
check(limit_runs[1]=='/orchestration limit 1' and #limit_runs==4,'the limit page offers 1..4: '..json.encode(limit_runs))
-- Printed when there is no balloon (a pipe): the same pages as text.
local printed={}
cli.run('',{print=function(t) printed[#printed+1]=t end,ctx=ctx})
check(table.concat(printed,'\n'):find('Orchestration',1,true),'a pipe gets the screen as text')

-- Typed limits go beyond the quick picks. Existing settings and the new maximum reach the same gate.
for _,n in ipairs({6,8,12})do
  local result=cli.run('limit '..n,{print=say,ctx=ctx})
  check(result.ok and mode.node_default().limit==n and tool_policy.limit('subagent')==n,
    'limit '..n..' reaches the spawn gate: '..said[#said])
end
local saved=mode.node_default()
local refused=cli.run('limit 13',{print=say,ctx=ctx})
check(tostring(refused.error):find('orchestration_limit_out_of_range',1,true)==1 and refused.effect=='none'
  and said[#said]:find('from 1 to 12',1,true),'13 is refused with the supported range: '..said[#said])
check(mode.node_default().revision==saved.revision and tool_policy.limit('subagent')==12,'a refusal preserves the saved limit and revision')
check(mode.node_default().enabled and not mode.read(plain).enabled,'setting the limit changes neither node nor session permission')
local updated=cli.views(ctx)
check(table.concat(updated[1].lines,'\n'):find('12 children running at once per session',1,true),'the screen reads back 12')
check(table.concat(updated[2].lines,'\n'):find('sets up to 12',1,true),'the limit page advertises 12')

check(cli.run('sideways',{print=say,ctx=ctx}).error=='orchestration_usage' and said[#said]:find('usage: /orchestration',1,true)
  and said[#said]:find('limit <1-12>',1,true),'an unknown verb prints the usage')

-- The mid-run snapshot draws the same pages.
local local_views=dofile('lua/core/local_views.lua')
local named=false
for _,name in ipairs(local_views.names())do if name=='/orchestration' then named=true end end
check(named,'the screen is a local view, so a run in flight can draw it')

print('orchestration screen ok ('..checks..' checks)')
