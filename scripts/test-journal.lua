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
local incidents = call({})
assert(incidents.view == 'incidents' and incidents.sources.wasi == 'unknown')
assert(incidents.truncated and #incidents.incidents == 5 and incidents.incidents[1].at == 6)
assert(incidents.incidents[1].summary == 'A resource claim is unresolved.')
assert(not json.encode(incidents):find('PRIVATE', 1, true))
assert(reads.resources == 1 and reads.runs == 0)
assert(json.encode(incidents) == json.encode(call({ view = 'incidents' })))
local runs = call({ view = 'runs' })
assert(runs.view == 'runs' and runs.status == 'available' and runs.events == 1)
assert(runs.state_changing_turns == 1 and runs.done_checks == 0)
assert(not json.encode(runs):find('PRIVATE', 1, true))
assert(reads.resources == 2 and reads.runs == 1)
unreadable = true
runs = call({ view = 'runs' })
assert(runs.status == 'unknown' and runs.events == nil)
assert(not json.encode(runs):find('PRIVATE', 1, true))
print('journal: dispatch, scope, projection, bounds, and unknown-source checks passed')
