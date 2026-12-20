local json = dofile('lua/vendor/json.lua')
local tools = dofile('lua/core/tools.lua')
local memory = dofile('lua/core/memory.lua')
local reads = { resources = 0, runs = 0 }
local unreadable = false
host.resource = function(action)
  assert(action == 'list')
  reads.resources = reads.resources + 1
  local claims = {}
  for i = 1, 6 do claims[i] = { key = 'PRIVATE_KEY', state = 'unknown', at = i } end
  return json.encode({ claims = claims })
end
host.operation = nil
host.sql_query = function(statement)
  assert(statement:find('FROM harness_events', 1, true))
  reads.runs = reads.runs + 1
  if unreadable then return json.encode({ error = 'PRIVATE_FAILURE' }) end
  return json.encode({ { session_id = 'PRIVATE_SESSION', payload = '{"changed_state":true}' } })
end
local function call(args, role)
  return tools.dispatch(memory, 'journal', args, role or 'master', {})
end
assert(not tools.has_effect('journal'))
assert(call({}, 'guest').error == 'forbidden_for_role:guest')
assert(call({ view = 'write' }).error == 'journal_unknown_view')
local extra = call({ unexpected = true }); assert(extra.error, json.encode(extra))
assert(reads.resources == 0 and reads.runs == 0)
local sample
host.runtime_info = function() return json.encode({whatsapp_media_journal=sample}) end
host.service = function() return '[{"name":"wa-whatsapp","state":"running"}]' end
local incidents = call({})
assert(incidents.view == 'incidents' and incidents.sources.wasi == 'unknown')
assert(not incidents.truncated and #incidents.incidents == 0)
sample = 'warning'
incidents = call({})
assert(incidents.sources.wasi == 'available' and #incidents.incidents == 1)
assert(incidents.incidents[1].kind == 'whatsapp_media_storage_stalled')
assert(not json.encode(incidents):find('PRIVATE', 1, true))
assert(reads.resources == 0 and reads.runs == 0)
assert(json.encode(incidents) == json.encode(call({ view = 'incidents' })))
sample = 'no_open_incident'
assert(#call({}).incidents == 0 and call({}).sources.wasi == 'available')
local journal = dofile('lua/core/journal.lua')
sample = nil
journal.owner = function() return 'fixture-owner' end
local calls = 0
local scope = {remote_call = function(node, name, args)
  assert(node == 'fixture-owner' and name == 'journal' and args.view == 'incidents')
  calls = calls + 1
  return {view='incidents', sources={wasi='available'}, whatsapp_media_journal='warning', extra='PRIVATE'}
end}
local remote = journal.read({}, scope)
assert(calls == 1 and remote.incidents[1].node == 'fixture-owner' and not json.encode(remote):find('PRIVATE'))
scope.peer_call = true
assert(journal.read({}, scope).sources.wasi == 'unknown' and calls == 1)
assert(journal.read({view='runs'}, scope).error and reads.runs == 0)
assert(not journal.peer_sample('other', function() error('unreachable') end))
assert(not journal.peer_sample('other', function() return { error='refused' } end))
local runs = call({ view = 'runs' })
assert(runs.view == 'runs' and runs.status == 'available' and runs.events == 1)
assert(runs.state_changing_turns == 1 and runs.done_checks == 0)
assert(not json.encode(runs):find('PRIVATE', 1, true))
assert(reads.resources == 0 and reads.runs == 1)
unreadable = true
runs = call({ view = 'runs' })
assert(runs.status == 'unknown' and runs.events == nil)
assert(not json.encode(runs):find('PRIVATE', 1, true))
print('journal: dispatch, scope, projection, bounds, and unknown-source checks passed')
