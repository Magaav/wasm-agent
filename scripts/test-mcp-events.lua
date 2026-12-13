-- The connector registry's one change event, and the chat's re-read on it (mission connector-token-via-vault, 3c).
-- What it pins:
--   1. mcp_events.poll takes a baseline, then answers ONE event per move of the registry's revision, naming the
--      connectors whose row a reader would see change - and nothing else (a second poll is quiet).
--   2. the event is names only: {kind, names, at}; a value or a definition never rides it, and a name that is not an
--      id is dropped by mcp_events.changed, the one door.
--   3. a listener hears it (where console-stream will publish it).
--   4. tick() makes the chat's own local_views forget and rebuild /mcp when, and only when, the registry moved.
--   5. chat.lua runs it on the idle tick (cli_restart.CHECK_SECONDS).
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason_refused = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason_refused then error('this test refuses to run (' .. reason_refused .. ')') end
local json = dofile('lua/vendor/json.lua')
assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok)
local memory = dofile('lua/core/memory.lua'); memory.setup()
local mcp = dofile('lua/core/mcp.lua')
local events = dofile('lua/core/mcp_events.lua')
events.forget()
local checks, failed = 0, 0
local function check(ok, label) checks = checks + 1; if not ok then failed = failed + 1; print('FAIL ' .. label) end end

local function put(id, extra)
  local definition = { id = id, transport = 'http', url = 'https://' .. id .. '.example/mcp', headers = { Authorization = 'ROW_EVENTS_SECRET_VAR' }, tools = { x = 'write' } }
  for k, v in pairs(extra or {}) do definition[k] = v end
  return mcp.control({ action = 'put', definition = definition, expected_revision = mcp.inventory().revision }, { user_id = 'master', role = 'master' })
end
local heard = {}
events.listen(function(event) heard[#heard + 1] = event end)

check(events.poll() == nil, 'the first poll takes the baseline and says nothing')
local first = put('alpha')
check(first.ok == true, 'a connector is written: ' .. json.encode(first):sub(1, 200))
local moved = events.poll()
check(type(moved) == 'table' and moved.kind == 'registry' and #moved.names == 1 and moved.names[1] == 'alpha',
  'a move of the registry is one event naming the connector: ' .. json.encode(moved))
check(events.poll() == nil, 'and a second poll is quiet')
put('beta')
local second = events.poll()
check(second and #second.names == 1 and second.names[1] == 'beta', 'only the row that changed is named: ' .. json.encode(second))

local keys = {}
for key in pairs(second or {}) do keys[#keys + 1] = key end
table.sort(keys)
check(table.concat(keys, ',') == 'at,kind,names', 'the event is names only: ' .. table.concat(keys, ','))
check(not json.encode(second or {}):find('ROW_EVENTS_SECRET_VAR', 1, true) and not json.encode(second or {}):find('example', 1, true),
  'nothing of a definition rides it: ' .. json.encode(second))
local direct = events.changed('registry', { 'gamma', 'a value with spaces', 42, ('x'):rep(200) })
check(#direct.names == 1 and direct.names[1] == 'gamma', 'the one door drops anything that is not an id: ' .. json.encode(direct))
check(#heard == 3 and heard[1].names[1] == 'alpha', 'a listener hears every event: ' .. #heard)

-- the chat's tick, against a stand-in for the chat's own local_views
local forgot, refreshed = {}, 0
local views = { forget = function(name) forgot[#forgot + 1] = name end, refresh = function() refreshed = refreshed + 1; return 1 end }
check(events.tick(views, {}) == nil and #forgot == 0 and refreshed == 0, 'nothing moved: /mcp is not rebuilt')
put('delta')
local ticked = events.tick(views, {})
check(ticked and ticked.names[1] == 'delta' and forgot[1] == '/mcp' and refreshed == 1, 'the registry moved: the chat forgets /mcp and rebuilds it now: ' .. json.encode(forgot))

-- chat.lua runs it on the idle tick
local source = host.read_file('lua/core/chat.lua') or ''
check(source:find('reload.require("lua/core/mcp_events.lua").tick(local_views', 1, true) ~= nil and source:find('watch_mcp_if_due()\n', 1, true) ~= nil
  and source:find('if now - mcp_watched < cli_restart.CHECK_SECONDS then return end', 1, true) ~= nil,
  'chat.lua runs the watcher on the idle tick, every CHECK_SECONDS')

if failed > 0 then print(string.format('mcp-events FAILED %d of %d checks', failed, checks)); os.exit(1) end
print(string.format('mcp-events ok (%d checks)', checks))
