-- Real registry and terminal control, with a recording host and no external effects.
local json=dofile('lua/vendor/json.lua')
dofile('lua/core/memory.lua').setup()
local mcp=dofile('lua/core/mcp.lua')
local cli=dofile('lua/core/mcp_cli.lua')
local id='lanetest'
local def={id=id,transport='stdio',program='fixture',args={},tools={a='write',b='write',c='write',other='write',lookup='read'}}
local tools={}
for name in pairs(def.tools) do tools[#tools+1]={name=name,input_schema_json='{}'} end
local registry={schema=1,revision=4,servers={[id]={enabled=true,revision=1,definition=def,probe={ok=true,schema_hash='s',tools=tools}}}}
assert(json.decode(host.sql_exec('INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)',json.encode({mcp.KEY,json.encode(registry)}))).ok)
local issued,claims,busy=0,{},false
local original=host.resource
host.resource=function(action,raw)
  local args=json.decode(raw)
  claims[#claims+1]={action,args.keys[1]}
  if busy then return json.encode({ok=false,error='resource_busy'}) end
  return json.encode({ok=true})
end
mcp.invoke=function() issued=issued+1;return {ok=true} end
local ctx={user_id='u',session_id='s',run_id='r'}
local function call(name) return mcp.call(mcp.namespace(id,name),{},ctx) end
local function configure(spec,confirm)
  return cli.run(id..' lanes '..spec,{ctx={role='master'},print=function()end,io={ask=function()return confirm and 'lanes '..id or '' end}})
end
assert(mcp.control({action='lanes',id=id,expected_revision=4,lanes={a='1'}},{role='master',model=true}).error=='mcp_lanes_need_operator')
assert(configure('a=1',false).error=='mcp_lanes_cancelled')
assert(configure('lookup=1',true).error=='invalid_mcp_lane')
assert(configure('a=1 a=2',true).error)
call('a');assert(claims[1][1]=='claim' and claims[1][2]=='mcp:'..id)
assert(configure('a=1 b=2 c=1',true).ok)
call('a');call('b');call('c');call('other');call('lookup')
assert(#claims==5 and issued==6 and ctx.resource_effect_generation==5)
assert(claims[2][1]=='mcp_lane' and claims[2][2]:match(':1$') and claims[2][2]==claims[4][2])
assert(claims[3][2]:match(':2$') and claims[5][2]=='mcp:'..id)
busy=true;assert(call('b').error=='resource_busy' and issued==6)
busy=false;assert(configure('a=1',true).ok);call('a');assert(claims[7][2]~=claims[2][2])
assert(configure('off',true).ok);call('a');assert(claims[8][2]=='mcp:'..id)
host.resource=original
print('test-mcp-lanes: passed')
