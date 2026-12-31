-- Actual admission, ledger and completion watch; no executor or inference.
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local api = dofile('lua/core/subagent.lua')
local authority = dofile('lua/core/authority.lua')
local function caller(id)
  return {user_id='master',role='master',session_id=id or memory.start_session('', 'chat', {user_id='master'})}
end
local parent = caller()
local tasks, specs = {}, {}
host.subagent = function(action, raw)
  local a = json.decode(raw)
  if action=='start' then
    specs[#specs+1] = a
    tasks[a.id] = {subagent_id=a.id, session_id=a.session_id, parent_session_id=a.parent_session_id,
      profile=a.profile, state='running', settled=false}
    return json.encode(tasks[a.id])
  elseif action=='continue' then
    assert(a.session==parent.session_id and a.idempotency_key=='next' and a.text=='again')
    local old = tasks[a.id]; assert(old.settled)
    return json.encode({session_id=old.session_id,subagent_id=a.new_id,parent_session_id=a.session})
  elseif action=='list' then return '{"subagents":[]}'
  elseif action=='status' or action=='result' then
    assert(a.session==parent.session_id and a.owner_user=='master')
    return json.encode(assert(tasks[a.id]))
  end
  error('unexpected native verb: '..action)
end
local request = {action='start',sibling=true,prompt='read only',profile='explore'}
local function blocked(ctx, req)
  local result = api.control(req or request,ctx)
  assert(result.error and result.not_started and result.effect=='none',json.encode(result))
end
for k,v in pairs({remote=true,peer=true,placement={},role='guest',user_id='other',subagent={may_spawn=true}}) do
  local c = caller(parent.session_id); c[k]=v; blocked(c)
end
blocked(caller('missing'))
blocked(caller(memory.start_session('', 'remote', {user_id='master'})))
blocked({session_id=parent.session_id})
blocked(parent,{action='start',sibling='true',prompt='x'})
blocked(parent,{action='start',sibling=true,session_id='peer',prompt='x'})
blocked(parent,{action='start',sibling=true,idempotency_key='peer',prompt='x'})
assert(#specs==0)
local r = api.control(request,parent)
assert(r.sibling and r.subagent_id and r.session_id:match('^sibling:'),json.encode(r))
local row = memory.session(r.session_id)
assert(row.parent_session_id==parent.session_id and not authority.top_level_master_record(row))
blocked(caller(row.id))
assert(#specs==1 and not specs[1].may_spawn and not specs[1].may_land)
assert(dofile('lua/core/completions.lua').status(r.subagent_id,'master').state=='watching')
assert(api.control({action='status',id=r.subagent_id},parent).state=='running')
local t = tasks[r.subagent_id]; t.state='completed'; t.settled=true; t.result={reply='done'}
assert(api.control({action='result',id=r.subagent_id},parent).result.reply=='done')
local before=memory.message_count(row.id)
memory.append_turn(row.id,{role='assistant',content='done'})
local resumed=api.control({action='message',id=r.subagent_id,text='again',idempotency_key='next'},parent)
assert(resumed.session_id==row.id and resumed.subagent_id~=r.subagent_id)
assert(memory.message_count(row.id)==before+1 and memory.message_count(parent.session_id)==0)
assert(dofile('lua/core/completions.lua').status(resumed.subagent_id,'master').state=='watching')
request.sibling=nil
local ordinary=api.control(request,parent)
assert(not ordinary.sibling and not ordinary.session_id:match('^sibling:'))
assert(json.encode(specs[1].allowed_tools)==json.encode(specs[2].allowed_tools))
print('supervised sibling ok (mock executor)')
