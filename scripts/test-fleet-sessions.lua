-- The reader's real Lua projection; replace only the signed peer-call boundary.
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({home=os.getenv('WASM_AGENT_HOME') or '',
  scratch=os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or ''})
assert(not reason, reason)
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua')
memory.setup()
local id = memory.start_session('here','chat',{user_id='master',title='current'})
local steering = dofile('lua/core/steering.lua')
steering.begin('master',id,'my-run')
local nodes = dofile('lua/core/nodes.lua')
local good, denied = string.rep('a',32), string.rep('b',32)
local peers = {
  {node_id=good,name='twin',online=true}, {node_id=denied,name='twin',online=true},
  {node_id=string.rep('c',32),name='away',online=false},
}
local calls = 0
nodes.peers = function() return peers end
nodes.remote_call = function(node, route, args, opts)
  calls = calls + 1
  assert(opts.node_id_only and route == 'session_watch')
  if node == denied then return {error='grant_denied'} end
  assert(node == good)
  if args.action == 'running' then
    return {ok=true,node_id=node,sessions={{id=id,title='peer\27[2J title\n/exit'}}}
  end
  assert(args.session_id == id)
  if not args.after then
    assert(args.tail and args.wait_ms == 0)
    return {ok=true,session_id=id,next_cursor=90,state={state='running'},events={
      {kind='prompt',text='hello'}, {kind='assistant',text='peer reply\27[2J'},
      {kind='tool',cursor=90,name='read',ok=true}, {kind='state',state='running'}}}
  end
  assert(args.after == 90 and args.wait_ms > 0)
  return {ok=true,session_id=id,next_cursor=91,done=true,state={state='ended'},events={{kind='assistant',text='last reply'}}}
end
local real = dofile
dofile = function(path) if path == 'lua/core/nodes.lua' then return nodes end; return real(path) end
local fleet = dofile('lua/core/fleet_sessions.lua')
local step = fleet.reader(id,'null')
local function next_page() return json.decode(step()) end
local page = next_page()
assert(page.fullscreen and page.options[1].target.local_node and #page.options == 1 and calls == 0)
page = next_page()
assert(page.title:find('4 nodes') and calls == 0)
page = next_page()
page = next_page()
assert(calls == 2 and page.title:find('2 running'))
local remote
for _, row in ipairs(page.options) do
  if row.target.node == good then remote = row
  elseif row.target.node == denied then assert(row.label:find('grant_denied') and not row.target.id)
  elseif not row.target.local_node then assert(row.label:find('offline')) end
end
assert(remote and not remote.target.local_node and remote.target.id == id)
assert(not remote.label:find('%c') and not remote.run)
step = fleet.reader(id,json.encode(remote.target))
page = next_page()
local lines = table.concat(page.lines,' ')
assert(page.watch and page.title:find('running') and lines:find('hello') and lines:find('peer reply') and lines:find('read'),lines)
assert(not lines:find('%c'))
page = next_page()
assert(page.title:find('ended') and table.concat(page.lines,' '):find('last reply') and not page.delay_ms)
assert(memory.message_count(id)==0 and calls==4)
nodes.remote_call = function() return {ok=true,session_id='elsewhere',events={{text='wrong'}},next_cursor=18,state={}} end
step = fleet.reader(id,json.encode(remote.target))
page = next_page()
assert(not page.lines and page.title:find('wrong session'))
nodes.remote_call = function() return {ok=true,node_id=string.rep('f',32),sessions={{id=id}}} end
step = fleet.reader(id,'null')
next_page(); next_page(); next_page(); page = next_page()
assert(page.title:find('1 running'))
for _, row in ipairs(page.options) do
  if row.target.node == good or row.target.node == denied then
    assert(not row.target.id and row.label:find('invalid watch reply'))
  end
end
step = fleet.reader(id,json.encode({node='bad\27[2J',id=id}))
assert(next_page().title:find('invalid target'))
nodes.is_master = function() return false end
step = fleet.reader(id,json.encode(remote.target))
assert(next_page().title:find('master required'))
step = fleet.reader(id,'null')
assert(next_page().title:find('master required') and calls==4)
dofile = real
steering.finish('master',id,'my-run','settled')
print('fleet sessions ok (local, signed-route fixture, offline, denied, duplicate ids, replay and cursor)')
