-- `/mcp`: one list of this node's connectors and its peers', the exact names each gives the model, and a
-- toggle that goes through the path that owns the connector.
--
-- Hermetic on purpose, and in the fast path: nothing here spawns an MCP server or reaches a node. The
-- registry and the federation cache are seeded with the durable state a probe and a refresh leave behind
-- (`mcp.extensions.v1` and `federation.catalog.v2`), and the peer half runs the *peer's own* code
-- (`federation.serve`) through a stand-in transport, so both sides of a peer toggle are exercised without
-- a network. `scripts/test-mcp.lua` remains the one that proves a real stdio handshake.
local json = dofile('lua/vendor/json.lua')
assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok,
  'private registry table setup failed')
local memory = dofile('lua/core/memory.lua')
memory.setup()
local mcp = dofile('lua/core/mcp.lua')
local federation = dofile('lua/core/federation.lua')
local command = dofile('lua/core/mcp_command.lua')
local tools = dofile('lua/core/tools.lua')
local prompt_cache = dofile('lua/core/prompt_cache.lua')

local checks = 0
local function check(value, label) checks = checks + 1; if not value then error('MCP /mcp CHECK FAILED: ' .. label) end end
local function meta_set(key, value)
  assert(json.decode(host.sql_exec('INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)', json.encode({ key, value }))).ok,
    'meta write failed for ' .. key)
end
local function contains(haystack, needle) return tostring(haystack or ''):find(needle, 1, true) ~= nil end

-- ---------------------------------------------------------------- the state a probe leaves
local SCHEMA_READ_NEWEST = '{"type":"object","properties":{"conversation_id":{"type":"string"},"n":{"type":"integer"}},"required":["conversation_id"]}'
local SCHEMA_INSPECT = '{"type":"object","properties":{"conversation_id":{"type":"string"},"limit":{"type":"integer"}},"required":["conversation_id"]}'
local SCHEMA_LOOKUP = '{"type":"object","properties":{}}'
local SCHEMA_SEARCH = '{"type":"object","properties":{"conversation_id":{"type":"string"},"query":{"type":"string"}}}'
local registry = { schema = 1, revision = 7, servers = {
  native_reads = {
    enabled = false, revision = 1,
    definition = { id = 'native_reads', name = 'Native reads', transport = 'native',
      native = { read_newest = 'whatsapp_read', inspect_chat = 'whatsapp_read',
        read_snapshot = 'whatsapp_search', lookup_self = 'identity' },
      tools = { read_newest = 'read', inspect_chat = 'read', read_snapshot = 'read', lookup_self = 'read' } },
    probe = { ok = true, schema_hash = 'probe-hash-whatsapp', tools = {
      { name = 'read_newest', description = 'Read one WhatsApp chat newest-first', input_schema_json = SCHEMA_READ_NEWEST },
      { name = 'inspect_chat', description = 'Inspect one WhatsApp chat', input_schema_json = SCHEMA_INSPECT },
      { name = 'read_snapshot', description = 'Search the message index', input_schema_json = SCHEMA_SEARCH },
      { name = 'lookup_self', description = 'The paired account', input_schema_json = SCHEMA_LOOKUP },
    } },
  },
  broken = {
    enabled = false, revision = 1,
    definition = { id = 'broken', name = 'Broken connector', transport = 'stdio', program = 'missing', args = { 'x' }, tools = {} },
    probe = { ok = false, error = 'mcp_operation_failed' },
  },
} }
meta_set('mcp.extensions.v1', json.encode(registry))

-- A peer's answer, as `federation catalog` carries it: the flattened tools AND the connectors that export
-- them. The connector is enabled there and publishes one tool of the four it discovered. `revision` is the
-- peer's registry revision at the time of the answer, so this is written again after a local change moved
-- the seeded registry: a catalog is a snapshot, and the peer's own CAS is what refuses a stale one.
local peer_tool = mcp.namespace('native_reads', 'read_newest')
local function seed_peer_cache()
  local revision = mcp.inventory().revision
  local peer_connectors = { {
    key = 'native_reads', id = 'native_reads', name = 'Native reads', where = 'this node',
    scope = 'local', transport = 'native', state = 'enabled', enabled = true,
    tool_count = 1, approved = 4, discovered = 4, revision = revision,
    tools = { { name = peer_tool, tool = 'read_newest', description = 'MCP native_reads / read_newest: Read one chat',
      schema = SCHEMA_READ_NEWEST, approval = 'read', published = true } },
    policy = { tier = 'mcp', approval = 'each tool is approved locally as read or write' },
  } }
  meta_set('federation.catalog.v2', json.encode({ at = host.now(), peers = {
    ['peer-openclaw'] = { name = 'openclaw', node_id = 'peer-openclaw', at = host.now(),
      tools = { { name = peer_tool, description = '[on peer openclaw] Read one chat', effect = 'read',
        parameters = json.decode(SCHEMA_READ_NEWEST) } },
      connectors = peer_connectors },
  } }))
  return revision
end
seed_peer_cache()

local ctx = { role = 'master', user_id = 'master', session_id = 'mcp-command-fixture' }

-- ---------------------------------------------------------------- 1. the list, both sources
local view = command.list(ctx)
check(view.ok == true, 'list answers')
check(view.read_only == false, 'a master may change connectors')
check(view.counts.here == 2, 'two connectors registered on this node, found ' .. tostring(view.counts.here))
check(view.counts.from_peers == 1, 'one connector federated from a peer, found ' .. tostring(view.counts.from_peers))
-- ---------------------------------------------------------------- 1b. every service, one shape (13/11)
-- The operator's words: "WhatsApp is missing from /mcp while Gmail shows grouped under a node header.
-- Node becomes a column, not a group header." So: WhatsApp is a row like any other, every row carries
-- its type, its node, its state and a count, and no row is a heading over other rows.
local whatsapp = dofile('lua/core/whatsapp.lua')
local seen_whatsapp = command.find(view, 'whatsapp')
check(seen_whatsapp ~= nil, '/mcp lists WhatsApp: it is built in, not a connector, and it was the one service missing')
check(seen_whatsapp and seen_whatsapp.type == 'built-in', 'the WhatsApp row says it is built-in')
check(seen_whatsapp and seen_whatsapp.scope == 'built-in', 'and it is not offered as a registry connector')
check(seen_whatsapp and seen_whatsapp.state_label ~= nil,
  'a built-in service reports its own state word (' .. tostring(seen_whatsapp and seen_whatsapp.state_label) .. ')')
check(seen_whatsapp and type(seen_whatsapp.node_phrase) == 'string' and seen_whatsapp.node_phrase ~= '',
  'the WhatsApp row says where the account lives: ' .. tostring(seen_whatsapp and seen_whatsapp.node_phrase))
check(seen_whatsapp and type(seen_whatsapp.count_phrase) == 'string',
  'and what it carries: ' .. tostring(seen_whatsapp and seen_whatsapp.count_phrase))
check(view.counts.built_in == 1, 'the header counts the built-in service: ' .. tostring(view.counts.built_in))
check(view.counts.mcp == view.counts.connectors - 1,
  'and the MCP ones separately: ' .. tostring(view.counts.mcp) .. ' of ' .. tostring(view.counts.connectors))
-- THE LIST IS TWO GROUPS OF ROWS (24/11): a mark, a short name and a tool count - or the state in at most
-- two words when the connector is not healthy. The type, the node and the transport are on the connector's
-- own page, not in a row; what a row does NOT carry is asserted below, because leaving them out is the point.
local set = command.views(view)
local root = set.views[1]
check(root.title == 'MCP servers', 'the list is titled MCP servers: ' .. tostring(root.title))
check(root.numbered == false, 'the list is not a numbered menu')
check(tostring(root.lines[1]):match('^%d+ servers?$') ~= nil,
  'the line under the title counts servers: ' .. tostring(root.lines[1]))
local headings, rows = {}, {}
-- The folded rows open a page of their own ('On other nodes', 'Retired'); a server row opens a connector.
-- The two are told apart by what they open, so this test does not depend on a row's words to sort them.
-- A folded page carries its own kind (`page.fold`: 'peers:<node>', 'retired', 'other' - mission
-- peer-tools-say-where-they-live), because a fold is now one page PER NODE and its title is that node's
-- name: telling a fold from a connector's page by matching words stopped working, and a contract read as
-- data is what a renderer and a test can rely on.
local folded_page_index = {}
for index, page in ipairs(set.views) do
  if page.fold ~= nil then folded_page_index[index] = true end
end
for _, option in ipairs(root.options) do
  if option.heading then headings[#headings + 1] = option.heading end
  -- A row that STARTS a group carries the group's heading and is still a row of it.
  if option.page and not folded_page_index[option.page] then rows[#rows + 1] = option end
end
check(headings[1] == 'wasm-agent built-in MCPs' and headings[2] == 'User MCPs',
  'the two headings, in this order: ' .. table.concat(headings, ' | '))
-- One row per connector ON THIS NODE, and one folded row per thing that is not: the peer's connector is
-- behind the fold, never a second row beside the local one of the same name.
local here = 0
for _, entry in ipairs(view.connectors) do
  if entry.scope ~= 'peer' and entry.state ~= 'retired' then here = here + 1 end
end
check(#rows == here, 'one row per connector on this node: ' .. #rows .. ' row(s), ' .. here .. ' connector(s)')
local page_of_key = {}
for index, page in ipairs(set.views) do
  for _, entry in ipairs(view.connectors) do
    if page.title and page.title:sub(1, #entry.key + 3) == entry.key .. ' \u{b7}' then page_of_key[entry.key] = index end
  end
end
local opened = {}
for _, row in ipairs(rows) do opened[row.page] = true end
for _, entry in ipairs(view.connectors) do
  if entry.scope ~= 'peer' and entry.state ~= 'retired' then
    check(opened[page_of_key[entry.key]], 'the row of ' .. tostring(entry.key) .. ' opens its own page')
  end
end
-- The mark, the name and the count-or-state: the three things a row is allowed to say.
local function row_of(key)
  for _, row in ipairs(rows) do if row.page == page_of_key[key] then return row end end
  return nil
end
local whatsapp_row = row_of('whatsapp')
check(whatsapp_row ~= nil, 'WhatsApp has a row of its own')
check(whatsapp_row and whatsapp_row.label:sub(1, 2) == (command.state_label(seen_whatsapp) == 'connected'
  and '\u{2714} ' or '! '), 'the row carries the mark of its state: ' .. tostring(whatsapp_row and whatsapp_row.label))
check(whatsapp_row and (whatsapp_row.hint == 'no account' or whatsapp_row.hint:match('tool') ~= nil
  or whatsapp_row.hint == 'not reachable'), 'and the count or the state, never both: ' .. tostring(whatsapp_row and whatsapp_row.hint))
-- A word that says what is MISSING, not that something is unknown (Fable, 24/11): the built-in surface with no
-- node in the fleet holding the account says `no account` (the unit half - a registry connector never borrows
-- that word - is scripts/test-mcp-list.lua).
if tostring(command.state_label(seen_whatsapp)) == 'unknown' then
  check(whatsapp_row and whatsapp_row.hint == 'no account',
    'the built-in surface with no account node says what is missing: ' .. tostring(whatsapp_row and whatsapp_row.hint))
end
local broken_row = row_of('broken')
-- A failing connector says it in two words, and since mission mcp-creation-is-boring they are the REASON's
-- (`mcp.reason`): this probe answered `mcp_operation_failed` with no exit and no connection fault, so the row
-- says `failed` - "not reachable" is kept for a connection that really failed (scripts/test-mcp-creation-reason.lua).
check(broken_row ~= nil and broken_row.hint == 'failed',
  'a failing connector says it in two words: ' .. tostring(broken_row and broken_row.hint))
local native_row = row_of('native_reads')
check(native_row ~= nil and native_row.hint == 'disabled',
  'a disabled connector says so: ' .. tostring(native_row and native_row.hint))
-- What a row must NOT carry: the description, the transport, the whole sentence the old right column cut.
for _, row in ipairs(rows) do
  check(row.hint ~= nil and #row.hint <= 16, 'a row hints at most 16 characters: ' .. tostring(row.hint))
  check(not row.hint:find('\u{b7}', 1, true), 'no row is a chain of columns: ' .. row.hint)
end
-- The peer's connector is behind the fold, named "<connector> on <node>" on the page it opens.
-- and it is named after the NODE, with its state and what it holds (mission peer-tools-say-where-they-live,
-- item 2: a peer is "<peer>: <tool>", never "N hidden").
local peer_fold = nil
local labels = {}
for _, option in ipairs(root.options) do
  labels[#labels + 1] = tostring(option.label)
  if option.label == 'openclaw (online): Native reads 1 tool' then peer_fold = option end
end
check(peer_fold ~= nil, 'the peer is one folded row, named with its state and its tool count: ' .. table.concat(labels, ' | '))
local peer_page = peer_fold and set.views[peer_fold.page]
check(peer_page ~= nil and peer_page.options[1] and peer_page.options[1].label:find(' on openclaw', 1, true) ~= nil,
  'the folded page names the connector and the node: ' .. tostring(peer_page and peer_page.options[1] and peer_page.options[1].label))
-- Turning a built-in on or off is refused by name, with the reason - it has no registry row at all.
local refused = command.toggle(ctx, 'whatsapp', false)
check(refused.ok == false and refused.error == 'built_in_service', 'turning WhatsApp off from /mcp is refused by name')
check(tostring(refused.note or ''):find('built in', 1, true) ~= nil, 'and the refusal says why: ' .. tostring(refused.note))
local probed = command.probe(ctx, 'whatsapp')
check(probed.ok == false and probed.error == 'built_in_service', 'and there is nothing to probe on it')
-- A node that KNOWS where the account is (the deploy declares it, and the fleet carries that node): the
-- row reads exactly like the operator's example, and the count is the account node's own index.
local getenv = host.getenv
host.getenv = function(name)
  if name == 'WASM_AGENT_WHATSAPP_OWNER' then return 'openclaw' end
  return getenv(name)
end
whatsapp.reset_service_row()
local catalog_stub = function() return { peers = { ['peer-openclaw'] = { name = 'openclaw', node_id = 'peer-openclaw' } } } end
local remote_calls = 0
local remote_stub = function(node, name, args) remote_calls = remote_calls + 1; return { ok = true, served_by = node, index = { chats = 36 } } end
-- cache_only (the mid-run / turn-start snapshot) never asks the account node: with nothing read yet the
-- count is unknown (17/11: this remote read cost 1.9 s before every first model call).
local blind = command.list(ctx, { cache_only = true, owner_catalog = catalog_stub, remote_call = remote_stub })
local blind_row = command.find(blind, 'whatsapp')
check(remote_calls == 0 and blind_row and blind_row.count_phrase == 'chats unknown',
  'a cache_only list makes no remote call: ' .. tostring(remote_calls) .. ' ' .. tostring(blind_row and blind_row.count_phrase))
-- A full read asks once; a later cache_only list shows that count without asking again.
whatsapp.service_row({ owner_catalog = catalog_stub, remote_call = remote_stub })
check(remote_calls == 1, 'a full read asks the account node once')
local located = command.list(ctx, { cache_only = true, owner_catalog = catalog_stub, remote_call = remote_stub })
check(remote_calls == 1, 'and the cached row is reused, also after the module is loaded again')
host.getenv = getenv
whatsapp.reset_service_row()
local located_row = command.find(located, 'whatsapp')
check(located_row and located_row.node_phrase == 'account on openclaw',
  'the row says where the account lives: ' .. tostring(located_row and located_row.node_phrase))
check(located_row and located_row.state_label == 'connected', 'and that it answered the fleet catalog')
check(located_row and located_row.count_phrase == '36 chats',
  'and the account node\'s own chat count: ' .. tostring(located_row and located_row.count_phrase))
-- The rendered list: WhatsApp is ONE row under the built-in heading, and the count it carries is the
-- account node's own chat count - not a column chain (the node, the transport and the type are on the
-- connector's page, where a reader goes for them).
local located_text = command.text(located, 80)
local seen_whatsapp_rows = select(2, located_text:gsub('WhatsApp', ''))
check(seen_whatsapp_rows == 1, 'WhatsApp is one row in the list: ' .. seen_whatsapp_rows)
local located_detail = command.detail_text(command.find(located, 'whatsapp'), 80)
check(contains(located_detail, 'account on openclaw'),
  'and its page still says where the account lives: ' .. tostring(located_detail:match('[^\n]*account on[^\n]*')))
check(contains(located_detail, '36 chats'), 'and carries the account node\'s own count')

-- Over the client's 64-panel cap (17/11, work: 72 panels, refused whole): the per-tool pages go, every
-- Tools page still names its tools, and every link points inside the stack.
do
  local many = { connectors = {}, counts = {} }
  for c = 1, 6 do
    local tools = {}
    for t = 1, 12 do tools[t] = { name = 'c' .. c .. '_t' .. t, approval = 'read', published = true } end
    many.connectors[c] = { key = 'c' .. c, id = 'c' .. c, name = 'c' .. c, tools = tools, tool_count = 12,
      scope = 'local', origin = 'custom', where = 'this node', state = 'connected' }
  end
  local full = command.views(many)
  local capped = command.views(many, { max_pages = 64 })
  check(#full.views == 85 and #capped.views == 13, 'capped: list + 2 pages per connector: ' .. #full.views .. ' -> ' .. #capped.views)
  local tools_page = capped.views[3]
  check(tools_page and #tools_page.options == 13 and tools_page.options[1].label == 'c1_t1' and tools_page.options[1].page == nil,
    'the Tools page still names every tool, without a dead link')
  local inside = true
  for _, page in ipairs(capped.views) do for _, o in ipairs(page.options or {}) do if o.page and o.page > #capped.views then inside = false end end end
  check(inside, 'every link of the capped stack points inside it')
  check(#command.views(view, { max_pages = 64 }).views == #command.views(view).views, 'a stack under the cap is unchanged')
end

-- The rendered list, at 80 columns: two groups, one row per connector, and a count that is what the two
-- groups show (what is folded is counted on the folded row itself).
local rendered = command.text(view, 80)
check(root.lines[1] == string.format('%d servers', #rows),
  'the header counts the rows the two groups show: ' .. tostring(root.lines[1]) .. ' for ' .. #rows .. ' row(s)')
check(rendered:find('wasm-agent built-in MCPs', 1, true) ~= nil, 'and the built-in group is in it')
check(rendered:find('User MCPs', 1, true) ~= nil, 'and the group the operator added')

local native = command.find(view, 'native_reads')
check(native and native.where == 'this node' and native.scope == 'local', 'the local connector says where it runs')
check(native.transport == 'native', 'the local connector reports its transport')
check(native.state == 'disabled' and native.error == nil, 'a probed but disabled connector is disabled, not failing')
check(native.tool_count == 0, 'a disabled connector gives the model no tool')
check(native.approved == 4 and native.discovered == 4, 'approved and discovered counts are the registry\'s')
local broken = command.find(view, 'broken')
check(broken and broken.state == 'failing', 'a failed probe is failing, not merely disabled')
check(broken.error == 'mcp_operation_failed', 'the failure carries its last error')
local peer = command.find(view, 'openclaw:native_reads')
check(peer and peer.scope == 'peer' and peer.where == 'openclaw', 'the peer connector says which node runs it')
check(peer.transport == 'native', 'the peer connector reports its transport')
check(peer.state == 'enabled' and peer.tool_count == 1, 'the peer connector reports its state and tool count')

-- ---------------------------------------------------------------- 2. one connector, verbatim
local detail = command.inspect(ctx, 'native_reads')
check(detail.ok, 'a connector opens by its key')
local names = {}
for _, tool in ipairs(detail.connector.tools) do names[tool.name] = tool end
local verbatim = mcp.namespace('native_reads', 'read_newest')
check(names[verbatim] ~= nil, 'the detail lists the exact model-visible name ' .. verbatim)
check(verbatim:match('^mcp_native_reads_read_newest_%x+$') ~= nil,
  'the name is the registry\'s own namespace, underscores intact: ' .. verbatim)
check(names[verbatim].schema == SCHEMA_READ_NEWEST, 'the input schema is the exact probed JSON')
check(contains(names[verbatim].description, 'Read one WhatsApp chat newest-first'), 'the tool keeps its description')
check(names[verbatim].approval == 'read', 'the approval tier is the local one')
check(names[verbatim].published == false, 'a disabled connector publishes nothing')
check(detail.connector.policy and detail.connector.policy.tier == 'mcp', 'the policy tier is reported')
local peer_detail = command.inspect(ctx, 'openclaw:native_reads')
local peer_name = federation.spelling('openclaw', peer_tool)
check(peer_name == 'tools.at("openclaw").' .. peer_tool, 'a peer tool is named by the one spelling, tools.at("<peer>").<tool> (P3)')
check(peer_detail.connector.tools[1].name == peer_name, 'the detail lists the peer name verbatim')
check(peer_detail.connector.tools[1].schema == SCHEMA_READ_NEWEST, 'the peer schema travels unchanged')
check(peer_detail.connector.tools[1].published == true, 'a published peer tool is callable now')

-- The text the terminal prints: the list and the detail carry the same names.
local text = command.text(view)
check(contains(text, 'MCP servers') and contains(text, 'servers'),
  'the list is titled and counts what it lists: ' .. tostring(text:match('^[^\n]*\n\n([^\n]*)')))
check(contains(text, 'wasm-agent built-in MCPs') and contains(text, 'User MCPs'),
  'the two groups are named, in that order')
check(contains(text, 'not reachable') or contains(text, 'disabled'),
  'an unhealthy row says its state in two words a reader scans for')
-- The key moved off the row (the row is the operator's four columns) and onto the page it opens, which is
-- where a reader learns what to type: `/mcp <key>` still resolves, and a bare id does too (`M.find`).
check(contains(command.detail_text(command.find(view, 'openclaw:native_reads')), 'openclaw:native_reads'),
  'the connector\'s own page still prints the key to type')
check(command.find(view, 'native_reads') ~= nil, 'a bare id still resolves to its connector')
check(not contains(text, 'schema'), 'the list is one screen, not a wall of JSON')
-- The detail: the names verbatim, and the tool's input is its FIELDS, not the raw schema JSON - the
-- schema used to be pasted whole, which is what made `/mcp` unreadable at 80 columns.
local pages = command.views(view).views
local detail_text = command.detail_text(detail.connector)
check(contains(detail_text, verbatim), 'the detail text carries the verbatim name')
local seen_tool, seen_input = false, false
for _, page in ipairs(pages) do
  if page.title == verbatim then
    seen_tool = true
    for _, line in ipairs(page.lines) do
      -- Fields, or "none": never the schema JSON (no brace can appear on this line).
      if line:find('^input: ') and not line:find('[{}]') then seen_input = true end
    end
  end
end
check(seen_tool and seen_input, 'a tool page carries its fields, summarised from the schema')
check(not contains(table.concat((function()
  local all = {}
  for _, page in ipairs(pages) do for _, line in ipairs(page.lines) do all[#all + 1] = line end end
  return all
end)(), '\n'), SCHEMA_READ_NEWEST), 'no page pastes the raw schema')

-- ---------------------------------------------------------------- 3. toggle a local connector
local enabled = command.toggle(ctx, 'native_reads', true)
check(enabled.ok, 'enabling a probed connector succeeds: ' .. tostring(enabled.error))
check(enabled.enabled == true and enabled.where == 'this node', 'the answer says what changed')
check(#mcp.schemas() == 4, 'the four approved tools are in the catalogue now')
check(command.find(command.list(ctx), 'native_reads').tool_count == 4, 'the list counts them')
local disabled = command.toggle(ctx, 'native_reads', false)
check(disabled.ok and disabled.enabled == false, 'disabling it succeeds')
check(#mcp.schemas() == 0, 'and the catalogue is empty again')
check(command.toggle(ctx, 'nope', true).error == 'unknown_connector', 'an unknown key refuses')
check(command.toggle(ctx, 'broken', true).error == 'mcp_probe_required', 'a connector whose probe failed cannot be enabled')
local audit = json.decode(host.sql_query("SELECT count(*) AS n FROM harness_events WHERE kind='mcp_control'", '[]'))
check(audit[1] and tonumber(audit[1].n) >= 2, 'each change is recorded on the node that owns the registry')

-- ---------------------------------------------------------------- 4. toggle a peer connector, as master
command.toggle(ctx, 'native_reads', true) -- the peer's registry must hold something to turn off
seed_peer_cache() -- the peer's answer after that change: a catalog is a snapshot, not a live view
local served = {}
local function peer_transport(node_id, capability, payload)
  served[#served + 1] = { node_id = node_id, capability = capability }
  -- The peer's own code, with the caller a verified master - exactly what server.lua hands `federation`.
  return federation.serve(payload, { role = 'master', node_id = 'master-node' },
    function(name) return { ok = false, error = 'not_dispatchable_here', name = name } end)
end
local stale = command.toggle(ctx, 'openclaw:native_reads', false, {
  call = function(node_id, capability, payload)
    payload.control.expected_revision = 999
    return peer_transport(node_id, capability, payload)
  end })
check(stale.ok == false and stale.error == 'mcp_store_revision_changed', 'a stale revision refuses on the peer')
check(command.find(command.list(ctx), 'openclaw:native_reads').state == 'enabled', 'and nothing changed')
local peer_off = command.toggle(ctx, 'openclaw:native_reads', false, { call = peer_transport })
check(peer_off.ok, 'a master turns a peer connector off: ' .. tostring(peer_off.error))
check(peer_off.where == 'openclaw' and peer_off.enabled == false, 'the answer names the peer and the new state')
check(#served == 2 and served[2].capability == 'federation', 'the change went through the federation capability')
local function federated(name)
  for _, item in ipairs(federation.schemas()) do if item['function'].name == name then return true end end
  return false
end
local after = command.find(command.list(ctx), 'openclaw:native_reads')
check(after.state == 'disabled' and after.tool_count == 0, 'this node\'s view of the peer changed at once')
check(federated(peer_tool) == false, 'and the peer connector\'s tool left this node\'s catalogue')
check(command.toggle(ctx, 'openclaw:native_reads', true, { call = peer_transport }).ok, 'and back on again')
check(federated(peer_tool) == true, 'the peer tool is callable here again')

-- ---------------------------------------------------------------- 5. a guest, and a child
local guest_view = command.list({ role = 'guest' })
check(guest_view.read_only == true, 'a guest sees the list read-only')
check(guest_view.counts.connectors == command.list(ctx).counts.connectors, 'a guest sees the same connectors')
check(contains(command.text(guest_view), 'read-only'), 'and the list says so')
check(command.toggle({ role = 'guest' }, 'native_reads', false).error == 'forbidden', 'a guest cannot change one')
check(command.toggle({ role = 'master', subagent = {} }, 'native_reads', false).error
  == 'mcp_management_forbidden_for_subagent', 'a child cannot change one')

-- ---------------------------------------------------------------- 5b. a peer on an older build
-- A peer that answers with tools and no registry is grouped by its own descriptions, and nothing there can
-- be toggled: the group says so rather than offering a control the peer cannot honour.
meta_set('federation.catalog.v2', json.encode({ at = host.now(), peers = {
  ['peer-legacy'] = { name = 'legacy', node_id = 'peer-legacy', at = host.now(),
    tools = {
      { name = 'mcp_mail_read_messages_cafebabe', effect = 'read',
        description = 'MCP mail / read_messages: Read one mailbox' },
      { name = 'mcp_mail_send_message_deadbeef', effect = 'write',
        description = 'MCP mail / send_message: Send one message' },
      { name = 'index_read', effect = 'read', description = '[native] Read one index row newest-first' },
      { name = 'jobs_list', effect = 'read', description = 'List the node jobs' },
      -- A WhatsApp spelling of any kind - the retired second send path (14/11) and an older build's bare
      -- read - is not a tool this node can call, so it contributes no row and no tool count.
      { name = 'whatsapp_read', effect = 'read', description = '[native] Read one chat newest-first' },
      { name = 'whatsapp_operator', effect = 'write', description = 'Operator-directed WhatsApp text' },
    } },
  -- A peer that exports ONLY a retired WhatsApp name: it was the stray "(other exported tools) - 1 tool"
  -- row the operator pointed at on 14/11, and it must now show nothing at all.
  ['peer-zombie'] = { name = 'zombie', node_id = 'peer-zombie', at = host.now(),
    tools = { { name = 'whatsapp_operator', effect = 'write',
      description = 'Operator-directed WhatsApp text (docs/WHATSAPP-OPERATOR-MANAGEMENT.md): prepare -> approve' } } },
  -- A peer with no connectors and no exported tools: no row (requirement 3, /mcp).
  ['peer-empty'] = { name = 'empty', node_id = 'peer-empty', at = host.now(), tools = {}, connectors = {} },
} }))
local legacy = command.list(ctx)
local mail = command.find(legacy, 'legacy:mail')
check(mail ~= nil, "an older peer's tools are grouped into the connector its own descriptions name")
check(mail.tool_count == 2 and mail.state == 'enabled', 'with the tool count it exports')
check(mail.tools[1].name == federation.spelling('legacy', 'mcp_mail_read_messages_cafebabe'),
  'and the exact peer name per tool')
check(command.find(legacy, 'legacy:native') ~= nil, 'its native path is its own connector too')
check(command.find(legacy, 'legacy:*') ~= nil, 'and a tool matching neither keeps an other-tools group')
-- The WhatsApp spellings above are still on the peer and still contribute nothing: one tool in the
-- other-tools group, and no name anywhere in this peer's rows.
local other = command.find(legacy, 'legacy:*')
check(other.tool_count == 1 and other.tools[1].tool == 'jobs_list', 'a WhatsApp spelling is not counted as a tool')
local peer_rows, leaked = 0, {}
for _, entry in ipairs(legacy.connectors) do
  if type(entry) == 'table' and entry.peer == 'legacy' then
    peer_rows = peer_rows + 1
    for _, tool in ipairs(entry.tools or {}) do
      if tostring(tool.tool or ''):lower():find('whatsapp', 1, true) then leaked[#leaked + 1] = tool.tool end
    end
  end
end
check(peer_rows == 3, 'the older peer keeps its three real groups, and only those: ' .. peer_rows)
check(#leaked == 0, 'no WhatsApp spelling is a row of any peer: ' .. json.encode(leaked))
-- A peer whose only export is the retired name shows NO row, and neither does a peer with nothing at all.
local zombies, empties = 0, 0
for _, entry in ipairs(legacy.connectors) do
  if type(entry) == 'table' then
    if entry.peer == 'zombie' then zombies = zombies + 1 end
    if entry.peer == 'empty' then empties = empties + 1 end
  end
end
check(zombies == 0, 'a peer exporting only a retired WhatsApp name shows no row: ' .. zombies)
check(empties == 0, 'a peer with no connectors and no exported tools shows no row: ' .. empties)
check(command.toggle(ctx, 'legacy:mail', false, { call = peer_transport }).error == 'connector_registry_not_reported',
  'a group inferred from an older peer cannot be toggled')
seed_peer_cache() -- back to the peer that does report its registry, for the sections below

-- ---------------------------------------------------------------- 6. a running session is told
-- A session freezes its prefix (system prompt + tool list) on its first turn, so a catalogue change is
-- delivered as the existing `[session update]` note rather than by editing the prefix. This proves a
-- connector change takes that path: the note is owed, appended once, and names the tool that appeared.
command.toggle(ctx, 'native_reads', false)
-- P3 (mission peer-is-local): a tool is listed ONCE with the nodes that serve it, and openclaw serves this same
-- connector's tools - so while it is cached, enabling the connector here turns those entries from "on openclaw" into
-- this node's own instead of adding names. This section is about a connector appearing on THIS node; the kept peer
-- catalogue is set aside for it and put back after.
local FED_KEY = 'federation.catalog.v2'
local kept_federation = (json.decode(host.sql_query('SELECT value FROM meta WHERE key=?', json.encode({ FED_KEY })) or '[]')[1] or {}).value
host.sql_exec('INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
  json.encode({ FED_KEY, json.encode({ at = host.now(), peers = {} }) }))
local session = memory.start_session('fixture', 'chat', { user_id = 'master', node_id = '', title = 'mcp' })
local session_ctx = { session_id = session, user_id = 'master', role = 'master' }
local function catalogue()
  local out = {}
  for _, item in ipairs(tools.all('master')) do out[#out + 1] = item end
  return out
end
-- THE SESSION IN THIS ROW IS A CURRENT ONE: it froze on the run tool, as lua/core/agent.lua's build_context
-- always records (raw_mode native, decided). A record frozen from {system, tools} alone reads back as a
-- PRE-RELEASE thread, and since one-run-path r1 such a thread MOVES - its tool list is re-frozen once -
-- so "back to the frozen bytes" below would be judged against the moved list, not the one this row froze
-- (22/11: red on main f5373ef2 for that reason; the move itself is scripts/test-one-run-path.lua's subject).
local frozen, report = prompt_cache.enforce(session_ctx, { system = 'frozen system', tools = catalogue(), parts = {}, raw_mode = 'native', raw_decided = true })
check(report and report.created, 'the session freezes its prefix')
local baseline = #catalogue()
check(command.toggle(session_ctx, 'native_reads', true).ok, 'a master enables the connector mid-session')
check(#catalogue() == baseline + 4, 'the catalogue gained the connector\'s four tools')
local frozen2, report2 = prompt_cache.enforce(session_ctx, { system = 'frozen system', tools = catalogue(), parts = {}, raw_mode = 'native', raw_decided = true })
check(report2.changed == true, 'the running session sees a different catalogue')
check(report2.note_required == true, 'and owes it a note')
local added = (report2.detail or {}).tools_added or {}
local saw_name = false
for _, name in ipairs(added) do if name == mcp.namespace('native_reads', 'read_newest') then saw_name = true end end
check(saw_name, 'the added tool is the connector\'s own verbatim name')
local notes = prompt_cache.notes(session_ctx, frozen2, report2, {})
check(#notes == 1, 'the note is appended once')
check(contains(notes[1], '[session update]'), 'it is the existing session update')
check(contains(notes[1], mcp.namespace('native_reads', 'read_newest')), 'and it names the tool that appeared')
check(contains(notes[1], 'added:'), 'the note says what was added, not that everything was removed')
local _, report2b = prompt_cache.enforce(session_ctx, { system = 'frozen system', tools = catalogue(), parts = {}, raw_mode = 'native', raw_decided = true })
check(report2b.note_required == false, 'the session is not owed the note again')
check(#prompt_cache.notes(session_ctx, frozen2, report2b, {}) == 0, 'and it is not repeated')
check(frozen2 ~= nil, 'the frozen prefix is kept')
-- Turning it back off returns the catalogue to the bytes the session froze in: not `changed`, but the
-- last note in the transcript says the tools are there, so a note is still owed.
command.toggle(session_ctx, 'native_reads', false)
local frozen3, report3 = prompt_cache.enforce(session_ctx, { system = 'frozen system', tools = catalogue(), parts = {}, raw_mode = 'native', raw_decided = true })
check(report3.changed == false, 'the catalogue is back to the frozen bytes')
check(report3.note_required == true, 'and the session is still owed the note that says so')
check(#prompt_cache.notes(session_ctx, frozen3, report3, {}) == 1, 'which is delivered')


-- A peer that did not answer is one line under the list, never a failing row (17/11: "avell listed in the mcp").
do
  meta_set('federation.catalog.v2', json.encode({ at = host.now() - 240, peers = {
    ['node-avell'] = { name = 'avell', node_id = 'node-avell', error = 'peer_unreachable', tools = {} } } }))
  local silent_view = command.list({ role = 'master' }, { cache_only = true })
  local rows_for = 0
  for _, entry in ipairs(silent_view.connectors) do if entry.peer == 'avell' then rows_for = rows_for + 1 end end
  check(rows_for == 0, 'a silent peer draws no connector row')
  local set = command.views(silent_view, {})
  local first = table.concat(set.views[1].lines, '\n')
  check(first:find('peers not answering: avell (last refresh 4 min ago)', 1, true) ~= nil, 'it is named once on the first page: ' .. first)
end

if kept_federation then
  host.sql_exec('INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
    json.encode({ FED_KEY, kept_federation }))
end
print(string.format('mcp command ok (%d checks, 0 skipped; no server spawned, no peer called)', checks))
