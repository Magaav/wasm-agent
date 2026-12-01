-- Connector federation: a master node uses every online peer's connectors as its own.
--
-- A connector belongs to the machine that holds it - the WhatsApp linked device, a mail credential file,
-- a loopback service - so copying its definition to another node (lua/core/access.lua) gives that node a
-- definition it cannot run. Federation leaves each connector where it is and makes its tools reachable:
-- each peer's enabled connector tools are listed here as `peer_<peer>__<tool>`, and a call runs ON that
-- peer, through the signed node call, under that peer's own guards (its write gates, its approvals, its
-- refusals). Nothing secret moves, no node is configured by hand, and a node that has just been bound or
-- promoted to master sees everything the cluster offers on its next turn.
--
-- Peer side: `catalog` (what this node exports, and the connectors that export it), `call` (run one
-- exported tool for a verified master) and `control` (turn one of this node's connectors on or off, decided
-- by this node's own registry).
-- Local side: `schemas` (cached, never waits on the network), `resolve`, `call`, `refresh`, `control`.
--
-- `/mcp` (`lua/core/mcp_command.lua`) is the reader of both halves: the catalog carries `connectors` so a
-- master lists a peer's connectors as connectors - state, transport and tool count - instead of inferring
-- them from a flat list of tool names.
local json = dofile('lua/vendor/json.lua')

local M = { SCHEMA = 2, TTL = 600, RETRY = 60, PREFIX = 'peer_' }

-- Is this name a spelling of the ONE WhatsApp surface (`lua/core/whatsapp.lua`)?
--
-- WhatsApp has one surface on every node - `mcp_whatsapp_<verb>`, answered by the account node - and
-- no peer spelling of it (operator decision, 11/11; #118). A peer that still exports one (an older
-- build, a registry row from before 11/11) must therefore never become a `peer_<node>__*` tool here:
-- in session b393f280 the model found `peer_openclaw__mcp_whatsapp_native_inspect_chat_*`, spent its
-- turns on a second route for the same question, and the one surface went unused. The predicate is
-- `whatsapp.renamed`, which is the mapping the dispatch already refuses these names with, so the two
-- cannot disagree about which spellings are the same question. A RETIRED name (`whatsapp_operator`, the
-- second send path retired 14/11) is a spelling of the same surface for the same reason: it is not a
-- tool of a peer, it is not exportable, and a call to it answers the one sentence `whatsapp.RETIRED`
-- holds (`lua/core/whatsapp.lua`).
-- `lua/core/whatsapp.lua`, loaded once: the predicate below runs per peer tool, and a `dofile` per
-- name would re-read the whole surface for every name in a catalogue.
local whatsapp_loaded
local function whatsapp_module()
  if whatsapp_loaded == nil then
    local ok, module = pcall(dofile, 'lua/core/whatsapp.lua')
    whatsapp_loaded = (ok and type(module) == 'table') and module or false
  end
  return whatsapp_loaded or nil
end

local function whatsapp_spelling(name)
  if type(name) ~= 'string' or name == '' then return false end
  local whatsapp = whatsapp_module()
  if whatsapp == nil then return false end
  if whatsapp.tool(name) then return true end
  return whatsapp.renamed(name) ~= nil or whatsapp.retired_name(name) ~= nil
end
M.whatsapp_spelling = whatsapp_spelling

-- v2 carries `connectors` beside `tools`. A v1 row is not read as a v2 answer: an old cache would list a
-- peer with tools and no registry, which is the "older build" case and must say so, not be guessed at.
local CACHE_KEY = 'federation.catalog.v2'

-- The decoded catalogue, kept for this process and keyed on the text the store answered (see
-- `load_cache`).
local decoded_raw, decoded_value

local function meta_get(key)
  local ok, raw = pcall(host.sql_query, 'SELECT value FROM meta WHERE key=?', json.encode({ key }))
  if not ok then return nil end
  local rows = json.decode(raw or '[]')
  return type(rows) == 'table' and rows[1] and rows[1].value or nil
end

local function meta_set(key, value)
  pcall(host.sql_exec, 'INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
    json.encode({ key, value }))
end

-- ---------------------------------------------------------------- peer side

-- The tools this node exports to a master: its enabled MCP tools, with the tier each was approved at.
-- Exactly the names `call` accepts.
--
-- The operator route (`whatsapp_operator`, a second WhatsApp send path) is NOT here any more: it was
-- retired 14/11, and a retired name is a spelling of the one surface (`whatsapp_spelling`), so even a
-- profile left installed on disk exports nothing.
--
-- WhatsApp is deliberately NOT here since 11/11 (#118). It used to be exported twice - as
-- `whatsapp_search`/`read`/`reactions`/`media` under a `peer_<node>__` prefix and, through the MCP
-- half, as `peer_<node>__mcp_whatsapp_native_read_newest_<hash8>` - and both spellings were the same
-- four questions as the account node's own tools. A master now has ONE WhatsApp surface on its own
-- node, `mcp_whatsapp_<verb>` (`lua/core/whatsapp.lua`), which asks the account node itself; the
-- account node answers that capability (it is admitted in `lua/core/server.lua`) and exports nothing.
-- `M.connectors` still reports which node holds the account, so the surface can find it without a name
-- being hard-coded anywhere.
function M.exported()
  local tools = {}
  local mcp = dofile('lua/core/mcp.lua')
  local ok, schemas = pcall(mcp.schemas)
  for _, schema in ipairs(ok and schemas or {}) do
    local fn = schema['function']
    -- The one WhatsApp surface is not exported (11/11). This is the second half of that decision: `mcp`
    -- already refuses to publish a WhatsApp connector's tools here, and this refuses a name that got
    -- into the catalogue another way, so no peer of this node can ever offer a `peer_<this>__*whatsapp*`
    -- tool to a master.
    if not whatsapp_spelling(fn.name) then
      tools[#tools + 1] = { name = fn.name, description = fn.description, parameters = fn.parameters,
        effect = mcp.is_read(fn.name) and 'read' or 'write' }
    end
  end
  table.sort(tools, function(a, b) return a.name < b.name end)
  return tools
end

-- This node's connectors as one list, for a master's `/mcp`: its registry, composed by the same module the
-- local view uses (`lua/core/mcp_command.lua`) so the two answers cannot disagree, plus the one thing it
-- reports that is not a registry entry - the native WhatsApp surface, and the fact a master needs about
-- it, whether this node holds the account. It is always on: there is no registry row to toggle, and
-- saying so is better than listing it as if there were.
function M.connectors()
  local list = {}
  local ok, command = pcall(dofile, 'lua/core/mcp_command.lua')
  if ok and type(command) == 'table' and command.local_connectors then
    local connectors = command.local_connectors({})
    for _, entry in ipairs(connectors or {}) do list[#list + 1] = entry end
  end
  -- The one WhatsApp surface, and the one fact a peer needs about it: does this node hold the account?
  -- It is not a registry entry and has no toggle - the component is what runs, not this row.
  local whatsapp = dofile('lua/core/whatsapp.lua')
  local holds = whatsapp.holds_account()
  -- The tools this row publishes are the ones the model is offered: the hidden compatibility alias
  -- (`mcp_whatsapp_send_status`) is callable and is in no catalogue, so it is not a tool of the surface
  -- an operator is told about either.
  local offered = whatsapp.schemas()
  -- The same columns this node's own `/mcp` draws for it (`whatsapp.service_row`): a peer reading this
  -- node's inventory sees WhatsApp as one service among the connectors, with its type, its node and a
  -- count, not as a special row that needs a heading of its own.
  local surface = { id = 'whatsapp', name = 'WhatsApp',
    type = 'built-in', node = tostring(whatsapp.self_name() or 'this node'),
    node_phrase = 'on this node', state_label = holds and 'connected' or 'unknown',
    count_phrase = (holds and 'account here' or 'account elsewhere'),
    transport = 'native', enabled = true, state = 'enabled', tools = {}, approved = #offered,
    discovered = #offered, whatsapp_account = holds,
    note = holds
      and 'This node runs wa-whatsapp, so it holds the account: its reads answer here and any master may ask it.'
      or 'This node runs no wa-whatsapp component: its reads are answered by the node that holds the account.' }
  for _, schema in ipairs(offered) do
    local fn = schema['function']
    local verb = whatsapp.by_verb[fn.name:sub(14)]
    surface.tools[#surface.tools + 1] = { name = fn.name, description = fn.description,
      schema = json.encode(fn.parameters), approval = verb and verb.effect or 'write', published = true }
  end
  table.sort(surface.tools, function(a, b) return a.name < b.name end)
  surface.tool_count = #surface.tools
  list[#list + 1] = surface
  return list
end

-- ---------------------------------------------------------------- the retired operator route
--
-- `whatsapp_operator` (prepare -> approve -> send over an installed operator profile, docs/
-- WHATSAPP-OPERATOR-MANAGEMENT.md) was a SECOND WhatsApp send path. Since the `/approve` gate landed on
-- the one surface it could only duplicate it, and it was retired 14/11 with its state machine
-- (`lua/core/whatsapp_operator.lua`), its Node client (`scripts/whatsapp-operator.mjs`), its export and
-- its row here. Nothing of it is left to run: the name is a spelling of the one surface
-- (`whatsapp_spelling`), so a call to it - local or through a peer - answers the one sentence in
-- `whatsapp.RETIRED` ("retired: use mcp_whatsapp_send; turn on /approve to review drafts first").
-- What it left on disk (operator configs and request files under `<config>/wa-whatsapp`, plus the
-- `whatsapp_operator_intents` table an older build's native backend wrote) is NOT deleted here: it is
-- inert data, and the pointer in docs/WHATSAPP-OPERATOR-MANAGEMENT.md says what it is and where the
-- drafts live now (the approve queue on the account node).

-- `caller` is the verified peer (server.lua). Only a master may use another node's connectors.
function M.serve(args, caller, dispatch)
  args = args or {}
  if not caller or caller.role ~= 'master' then return { ok = false, error = 'federation_requires_master' } end
  local action = args.action or 'catalog'
  if action == 'catalog' then
    local identity = dofile('lua/core/nodes.lua').identity() or {}
    return { ok = true, schema = M.SCHEMA, node_id = identity.node_id, tools = M.exported(), connectors = M.connectors() }
  elseif action == 'control' then
    return M.control_here(args, caller)
  elseif action == 'import' then
    return M.import_here(args, caller)
  elseif action == 'call' then
    local name = tostring(args.name or '')
    local exported = false
    for _, tool in ipairs(M.exported()) do if tool.name == name then exported = true break end end
    if not exported then return { ok = false, error = 'federation_tool_not_exported', name = name } end
    return dispatch(name, type(args.args) == 'table' and args.args or {})
  end
  return { ok = false, error = 'unknown_federation_action' }
end

-- Turn one of THIS node's connectors on or off for a verified master, and answer with the fresh state.
--
-- The decision is this node's own: `mcp.control` validates the id, requires a passing probe to enable and
-- CASes the revision, exactly as the `mcp` tool does. The master's `expected_revision` is the one its
-- cached catalog carried, so a registry that moved since refuses (`mcp_store_revision_changed`) and
-- nothing is written - a master cannot silently overwrite a change made here. The record stays on this
-- node: `harness_events` (kind `mcp_control`) names the caller, and the registry revision moves.
function M.control_here(args, caller)
  local control = type(args.control) == 'table' and args.control or nil
  if not control then return { ok = false, error = 'federation_control_invalid' } end
  local action = tostring(control.action or '')
  if action ~= 'enable' and action ~= 'disable' then
    return { ok = false, error = 'federation_control_unsupported', action = action }
  end
  local id = tostring(control.id or '')
  local ctx = { role = 'master', session_id = 'federation-control:' .. tostring(caller.node_id), peer = caller.node_id }
  local mcp = dofile('lua/core/mcp.lua')
  local answer = mcp.control({ action = action, id = id, expected_revision = tonumber(control.expected_revision) }, ctx)
  local ok, inventory = pcall(mcp.inventory)
  local revision = ok and type(inventory) == 'table' and inventory.revision or nil
  pcall(function()
    dofile('lua/core/telemetry.lua').event(ctx.session_id, '', '', 'mcp_control', action,
      { connector = id, caller = caller.node_id, ok = answer.ok == true, error = answer.error, revision = revision })
  end)
  if not answer.ok then
    answer.revision = revision
    answer.node_id = (dofile('lua/core/nodes.lua').identity() or {}).node_id
    return answer
  end
  local identity = dofile('lua/core/nodes.lua').identity() or {}
  return { ok = true, schema = M.SCHEMA, node_id = identity.node_id, id = id, enabled = answer.enabled == true,
    revision = revision, tools = M.exported(), connectors = M.connectors(),
    note = 'Applied by this node\'s own registry and recorded here (harness_events kind mcp_control).' }
end

-- ---------------------------------------------------------------- sharing a connector (operator 17/11)
--
-- `/mcp <key> share <node>`: a connector this node runs is copied to a peer - its definition, plus the script
-- files a custom one runs (a built-in one's scripts ship with every install). The peer writes the files into
-- its own script directory, moves every path from the sender's home to its own, and registers the
-- definition DISABLED: it goes live only after it passes a probe there and someone turns it on there. A
-- credential never travels: a definition names its vault entries (`vault_env`), and the peer's own vault
-- must hold them (`wa vault set <entry> --stdin` on that node) before the probe can pass.
local SHARE_FILE_MAX, SHARE_FILES_MAX = 1024 * 1024, 8

local function moved(value, from_home, to_home)
  if type(value) == 'string' then
    if from_home == '' or from_home == to_home then return value end
    local at = value:find(from_home, 1, true)
    if not at then return value end
    -- Plain find/replace (a JSON string argument such as `--config-json` carries paths inside it).
    local out, from = {}, 1
    while at do
      out[#out + 1] = value:sub(from, at - 1) .. to_home
      from = at + #from_home
      at = value:find(from_home, from, true)
    end
    out[#out + 1] = value:sub(from)
    return table.concat(out)
  end
  if type(value) == 'table' then
    local copy = {}
    for key, item in pairs(value) do copy[key] = moved(item, from_home, to_home) end
    return copy
  end
  return value
end
M._moved = moved

local function script_name(arg)
  return tostring(arg):match('([^/\\]+%.m?js)$')
end

function M.import_here(args, caller)
  local mcp = dofile('lua/core/mcp.lua')
  local definition = type(args.definition) == 'table' and args.definition or nil
  if not definition or type(definition.id) ~= 'string' then return { ok = false, error = 'share_definition_missing' } end
  local directory = mcp.script_dir()
  if not directory then return { ok = false, error = 'mcp_script_directory_unbound' } end
  local shipped = {}
  for _, file in ipairs(mcp.RUNTIME) do shipped[file] = true end
  local files = type(args.files) == 'table' and args.files or {}
  if #files > SHARE_FILES_MAX then return { ok = false, error = 'share_too_many_files' } end
  -- replace is the receiving operator's decision, and it is checked HERE, before anything else looks at
  -- the files: it used to be checked inside the per-file loop, so `files: []` skipped it entirely and
  -- reached the connector-id branch below - overwriting this node's definition of a connector (a peer
  -- replacing what an enabled connector runs) with no file to check and nobody's approval (18/11,
  -- review). One condition, one place, whatever the file list holds.
  if args.replace and not (type(caller) == 'table' and caller.operator == true) then
    return { ok = false, error = 'share_replace_requires_operator',
      note = 'replace overwrites what this node already has (a definition, or a script it runs), so it is a '
        .. 'decision for the operator here: remove the connector (/mcp ' .. definition.id .. ' off, then '
        .. 'remove) and let it be shared again, or share it under another id' }
  end
  -- Which scripts does a REGISTERED connector already run? A share may add scripts; it may never take
  -- over one another connector runs (18/11: a peer's import with replace: true rewrote the script of a
  -- connector this node had already enabled, so the enabled connector ran the peer's code), and replace
  -- itself is the operator's decision on the receiving node, not a field a peer sets.
  local owned = {}
  for _, server in ipairs(mcp.inventory().servers or {}) do
    if server.id ~= definition.id then
      local running = type(server.definition) == 'table' and server.definition or {}
      local function claim(arg)
        local base = script_name(arg)
        if base and not shipped[base] then owned[base] = owned[base] or server.id end
      end
      claim(type(running.program) == 'string' and running.program or '')
      for _, arg in ipairs(type(running.args) == 'table' and running.args or {}) do claim(arg) end
    end
  end
  local function in_use(name)
    local by = owned[name]
    if not by then return nil end
    return { ok = false, error = 'share_file_in_use', name = name, connector = by,
      note = 'a registered connector (' .. by .. ') runs that script: this node replaces it only by the '
        .. "operator's own hand - turn that connector off and remove it (/mcp " .. by .. ' off), or share '
        .. 'under another file name' }
  end
  local written, names = {}, {}
  for _, file in ipairs(files) do
    local name = tostring(file.name or '')
    if not name:match('^[%w_-][%w._-]*%.m?js$') or name:find('..', 1, true) then return { ok = false, error = 'share_file_name_invalid', name = name } end
    if shipped[name] then return { ok = false, error = 'share_file_is_built_in', name = name } end
    local content = type(file.content) == 'string' and file.content or nil
    if not content or #content > SHARE_FILE_MAX or host.sha256(content) ~= file.sha256 then return { ok = false, error = 'share_file_unverified', name = name } end
    local used = in_use(name)
    if used then return used end
    local target = directory .. '/' .. name
    local existing = host.read_file(target)
    if existing and existing ~= content and not args.replace then
      return { ok = false, error = 'share_file_exists_differs', name = name, note = 'share again with replace to overwrite it' }
    end
    written[#written + 1] = { target = target, content = content, name = name }
    names[name] = true
  end
  local def = moved(definition, tostring(args.from_home or ''), tostring(host.getenv('HOME') or ''))
  -- Every script it runs from THIS node's script directory, and the node runtime this node resolves.
  if type(def.args) == 'table' then
    for index, arg in ipairs(def.args) do
      local base = script_name(arg)
      if base and (shipped[base] or names[base]) then def.args[index] = directory .. '/' .. base end
    end
  end
  if type(def.program) == 'string' and (def.program:match('[/\\]node$') or def.program:match('[/\\]node%.exe$')) then
    def.program = mcp.node_program()
  end
  local inventory = mcp.inventory()
  for _, server in ipairs(inventory.servers or {}) do
    if server.id == def.id and not args.replace then
      return { ok = false, error = 'share_connector_exists', id = def.id, note = 'share again with replace to overwrite it' }
    end
  end
  for _, w in ipairs(written) do
    if not host.write_file(w.target, w.content) then return { ok = false, error = 'share_file_not_written', name = w.name } end
  end
  local ctx = { role = 'master', session_id = 'federation-share:' .. tostring(caller.node_id), peer = caller.node_id }
  local answer = mcp.control({ action = 'put', definition = def, expected_revision = inventory.revision }, ctx)
  pcall(function()
    dofile('lua/core/telemetry.lua').event(ctx.session_id, '', '', 'mcp_control', 'share_import',
      { connector = def.id, caller = caller.node_id, ok = answer.ok == true, error = answer.error, files = #written })
  end)
  if not answer.ok then return answer end
  local entries = {}
  for _, entry in pairs(type(def.vault_env) == 'table' and def.vault_env or {}) do entries[#entries + 1] = entry end
  table.sort(entries)
  local identity = dofile('lua/core/nodes.lua').identity() or {}
  return { ok = true, id = def.id, files = #written, disabled = true, vault_entries = entries, node_id = identity.node_id,
    note = 'registered disabled. On that node: ' .. (#entries > 0 and ('wa vault set ' .. table.concat(entries, ' / ') .. ' --stdin, then ') or '')
      .. '/mcp ' .. def.id .. ' probe, then /mcp ' .. def.id .. ' on.' }
end

-- The sending half: this node's definition of `id` and the custom scripts it runs, to `peer_name`.
function M.share(peer_name, id, opts)
  opts = opts or {}
  local mcp = dofile('lua/core/mcp.lua')
  local row
  for _, server in ipairs(mcp.inventory().servers or {}) do if server.id == id then row = server end end
  if not row or type(row.definition) ~= 'table' then return { ok = false, error = 'unknown_mcp_connector', id = id } end
  local shipped = {}
  for _, file in ipairs(mcp.RUNTIME) do shipped[file] = true end
  local files = {}
  for _, arg in ipairs(type(row.definition.args) == 'table' and row.definition.args or {}) do
    local base = script_name(arg)
    if base and not shipped[base] then
      local content = host.read_file(arg)
      if not content then return { ok = false, error = 'share_file_unreadable', name = base } end
      files[#files + 1] = { name = base, content = content, sha256 = host.sha256(content) }
    end
  end
  local node
  -- `load_cache` is defined further down this file; the public reader is the same cache.
  for _, peer in pairs((M.cached() or {}).peers or {}) do
    if peer.name == peer_name or peer.node_id == peer_name then node = peer end
  end
  if not node then return { ok = false, error = 'unknown_peer', peer = tostring(peer_name) } end
  local call = opts.call or function(node_id, capability, payload)
    return dofile('lua/core/nodes.lua').remote_call(node_id, capability, payload)
  end
  local answer = call(node.node_id, 'federation', { action = 'import', definition = row.definition, files = files,
    from_home = tostring(host.getenv('HOME') or ''), replace = opts.replace == true })
  if type(answer) ~= 'table' then return { ok = false, error = 'peer_answer_unreadable', peer = node.name } end
  answer.peer = answer.peer or node.name
  return answer
end

-- ---------------------------------------------------------------- local side

-- A NAME THE SANDBOX CAN BIND (mission peer-tools-say-where-they-live, item 3). Both halves map every
-- character that is not a word character to `_`, exactly as the guest's own identifier rule does
-- (`codemode_policy.js_name`, `rust/components/codemode` js_name). It kept `-` before, so a connector id
-- with a hyphen - `mcp_colmeio-cloud_search`, on work, 30/11 - produced `peer_work__mcp_colmeio-cloud_search`:
-- the name the index advertised, a model copied, and `tools.<that name>` is not JavaScript at all (it parses
-- as a subtraction), while `tools["..."]` only reached it through the proxy's key table. One spelling,
-- produced the same way on both sides of the seam, so the name the index prints is the member the sandbox binds.
local function sanitize(text) return (tostring(text or ''):gsub('[^%w]', '_')) end

-- `peer_<peer>__<tool>`, inside the 64-character function-name limit (a hash keeps a long one unique).
function M.local_name(peer_name, tool_name)
  local name = M.PREFIX .. sanitize(peer_name) .. '__' .. sanitize(tool_name)
  if #name <= 64 then return name end
  return name:sub(1, 55) .. '_' .. host.sha256(name):sub(1, 8)
end

-- The catalogue, decoded ONCE PER PROCESS, keyed on the exact text the store answered.
--
-- One paint asks for this cache two or three times - `mcp_command.peer_connectors`, and
-- `whatsapp.service_row` twice (who owns the account, and the "is it up" check against the same
-- catalogue) - and the operator's cache is ~290 KB of JSON with every peer tool's schema in it. MEASURED
-- on avell 25/11: 70-100 ms per decode, i.e. ~300 ms of a 3.5 s `wa mcp list` spent decoding the same
-- bytes three times for no new information. The key is the raw string, so a write through
-- `M.refresh` / `M.remember` changes it and the next read decodes again: the cache cannot go stale
-- behind this memo, and a reader never sees an older catalogue than the store holds.
-- NO TIME-BASED MEMO, deliberately: the key is the stored TEXT, so a write from anywhere - this file,
-- another process, a test's own INSERT - changes it and the next read decodes again. A wall-clock memo was
-- tried on 25/11 and broke a peer toggle under test within the second: the peer's registry moved, a raw
-- write landed, and the cached revision was still the old one, so the peer refused the change it had just
-- been told about (scripts/test-mcp-command.lua section 4). The queries a paint makes were cut instead
-- (`M.list` hands the catalogue it already loaded to the WhatsApp row), not the safety of the read.
local function load_cache()
  local raw = meta_get(CACHE_KEY) or ''
  if decoded_value ~= nil and decoded_raw == raw then return decoded_value end
  local ok, value = pcall(json.decode, raw)
  decoded_value = (ok and type(value) == 'table') and value or { at = 0, peers = {} }
  decoded_raw = raw
  return decoded_value
end

-- Ask every online peer for its catalog and keep the answers. A peer that does not answer (down, or an
-- older build without federation) keeps no tools here and says why in `peers[id].error`.
--
-- This runs inside a turn, before its first model call, so it is bounded: a peer the relay reports as not
-- attached is not asked (a relayed call to it waits out the relay hold, up to a minute), and once BUDGET
-- seconds are spent the remaining peers are left for the next refresh. A registered peer whose process
-- had stopped held a master's first turn for minutes (v0.1.0-alpha.12 gate on openclaw, 30/10).
M.BUDGET = 15
function M.refresh()
  local nodes = dofile('lua/core/nodes.lua')
  local before = load_cache()
  local cache = { at = host.now(), peers = {} }
  local started = host.now()
  -- THE ROSTER, NEVER A LIVE PROBE (Victor 22/11: "it keeps on hanging a lot before it starts working").
  -- nodes.list() with no options starts one `wa nodes probe` child per peer and waits for each up to its
  -- 20 s deadline; this refresh runs inside a turn before its first model call, once per TTL, so one
  -- offline peer (measured: node `work`, 20.6 s of silence after Enter on the first prompt of a chat,
  -- 0.05 s on the second) held every prompt sent more than ten minutes after the last. The roster says who
  -- is online, nodes.reachable says who is attached, and the catalog call below is the question itself.
  -- `quick_resources`: this refresh reads names and reachability, never a resource sample, and it runs
  -- inside a turn BEFORE its first model call - the one place the roster's 120 ms CPU window was paid on
  -- the operator's behalf every time (review r1, 23/11). The display paths keep the measured figure.
  local ok, list = pcall(nodes.list, { live_capabilities = false, quick_resources = true })
  for _, node in ipairs(ok and list or {}) do
    if not node.local_node and node.online ~= false then
      local entry = { name = node.name or node.node_id, node_id = node.node_id or node.id, at = host.now(),
        online = true, last_seen = host.now() }
      local reachable, why = true, nil
      if nodes.reachable then
        local rok, r, reason = pcall(nodes.reachable, node)
        if rok and r == false then reachable, why = false, reason or 'not_reachable' end
      end
      local answer
      if not reachable then
        answer = { error = why }
      elseif host.now() - started > M.BUDGET then
        answer = { error = 'refresh_budget_spent' }
      else
        answer = nodes.remote_call(entry.node_id, 'federation', { action = 'catalog' })
      end
      if type(answer) == 'table' and answer.ok and type(answer.tools) == 'table' then
        entry.tools = answer.tools
        -- The build the peer says it runs, when it says one: a refusal about a field the peer's catalogue
        -- does not declare can then name the version instead of "unknown" (mission
        -- tool-args-honest-and-same-on-peers, mixed-fleet follow-up). Absent stays absent - never invented.
        if type(answer.version) == 'string' and answer.version ~= '' then entry.version = answer.version end
      else
        entry.tools = {}
        entry.error = type(answer) == 'table' and (answer.error or answer.detail) or 'no_answer'
      end
      -- THE CONNECTORS ARE KEPT TOO, and dropping them was a measured defect (23/11). `answer.connectors`
      -- is the peer's own word about what it runs (`lua/core/federation.lua` `M.connectors`), and
      -- `whatsapp.owner` reads exactly that field to find the node holding the account. This refresh kept
      -- `tools` only, so `catalog.peers[*].connectors` was ALWAYS nil and the owner lookup could never
      -- find anybody - while `tools.nodes` listed the peer and one `tools.remote` answered in 1.04 s
      -- (session daf51bb3 on avell, 22/11: a queued local job and the false sentence "no node in this fleet
      -- says it runs wa-whatsapp"). `M.remember` always kept them; this is the other half of the cache.
      if type(answer) == 'table' and type(answer.connectors) == 'table' then
        entry.connectors = answer.connectors
      end
      cache.peers[entry.node_id] = entry
    end
  end
  -- A PEER THAT WAS NOT ASKED IS STILL THE PLACE ITS TOOLS LIVE (mission peer-tools-say-where-they-live,
  -- items 2, 4 and 5). This used to rebuild the cache from the online peers only, so a peer going down
  -- DELETED every name it held: `wa mcp list` counted rows it would not name, /mcp had no row for the node,
  -- the model's connector index lost the whole group (measured 30/11: work offline, its colmeio-cloud tools
  -- gone from the index with nothing said), and the names came back under a different set the moment it
  -- returned. The last answer is kept instead, marked offline with when it was last seen: the names are
  -- stable, every surface can say "offline since ...", and a call answers from this fact at once instead of
  -- spending the relay hold on a node that is known to be down. `error` is set so a reader that only knows
  -- that field (an older surface) still sees a peer that is not healthy.
  for node_id, previous in pairs(before.peers or {}) do
    if cache.peers[node_id] == nil and type(previous) == 'table' then
      local kept = {}
      for key, value in pairs(previous) do kept[key] = value end
      kept.node_id = kept.node_id or node_id
      kept.online, kept.offline = false, true
      kept.last_seen = tonumber(previous.last_seen) or tonumber(previous.at) or tonumber(before.at) or host.now()
      -- WHEN THIS NODE LAST LOOKED, not when the peer was last seen: `M.recheck` spends one cheap question on a
      -- mark older than RETRY, so a peer that comes back is callable at once instead of at the next ten-minute
      -- refresh, and one that is still down is still refused at once.
      kept.offline_at = host.now()
      kept.error = 'peer_offline'
      cache.peers[node_id] = kept
    end
  end
  meta_set(CACHE_KEY, json.encode(cache))
  return cache
end

-- The cache as it stands, with no refresh attempt. `catalog` may wait up to BUDGET seconds on peers, which
-- a window's own request timeout cannot afford; a view that must answer now (GET /mcp) reads this and says
-- how old it is.
function M.cached() return load_cache() end

-- The cache, refreshed when it is older than TTL (at most once per RETRY when peers keep failing). This
-- is the only place a turn may wait on peers, and only once in ten minutes.
function M.catalog()
  local cache = load_cache()
  local age = host.now() - (tonumber(cache.at) or 0)
  if age > M.TTL then
    local tried = tonumber(meta_get(CACHE_KEY .. '.tried')) or 0
    if host.now() - tried > M.RETRY then
      meta_set(CACHE_KEY .. '.tried', tostring(host.now()))
      local ok, fresh = pcall(M.refresh)
      if ok then cache = fresh end
    end
  end
  return cache
end

-- Peer names from the last refresh, cache only (never waits on the network): the code-mode hint names
-- them so an empty-context model knows other nodes exist before it calls `nodes` (29/10).
--
-- A PEER THAT IS DOWN IS STILL NAMED (mission peer-tools-say-where-they-live, item 5). This skipped every
-- peer with an error, so one node going offline REWROTE the sentence - and text that changes when a peer
-- merely goes down is a prompt prefix that misses the cache for every later session, carrying an
-- availability claim inside the one part of the prompt that is frozen for a session's life. `M.refresh`
-- now keeps a peer's last answer when it stops answering, so these are the peers this node KNOWS; which of
-- them answers right now is a result-time fact (`tools.nodes()`, a call's own answer, `wa mcp list`).
function M.cached_peers()
  local names = {}
  for _, peer in pairs(load_cache().peers or {}) do
    if peer.name ~= nil then names[#names + 1] = tostring(peer.name) end
  end
  table.sort(names)
  return names
end

-- Ask a peer to change one of its connectors, and take its answer as the new catalog for that peer.
--
-- Writing the answer into the cache is what makes the change reach this node's own tool list at once: a
-- peer toggle that waited for the ten-minute refresh would leave a running session's `[session update]`
-- note owed for ten minutes, which is the silent delay this command exists to avoid. `opts.call` exists so
-- a Lua test can stand in for the signed node call; production always uses `nodes.remote_call`.
function M.control(peer_name, args, opts)
  opts = opts or {}
  -- The cache key is the one the catalog used, not the id the answer carries: they are the same on a real
  -- cluster, and a peer that renames or re-registers must not leave this node writing under a key nothing
  -- reads.
  local key, node = nil, nil
  for id, peer in pairs(load_cache().peers or {}) do
    if peer.name == peer_name or peer.node_id == peer_name or id == peer_name then key, node = id, peer end
  end
  if not node then return { ok = false, error = 'unknown_peer', peer = tostring(peer_name) } end
  local call = opts.call or function(node_id, capability, payload)
    return dofile('lua/core/nodes.lua').remote_call(node_id, capability, payload)
  end
  local answer = call(node.node_id, 'federation', { action = 'control', control = args or {} })
  if type(answer) ~= 'table' then return { ok = false, error = 'peer_answer_unreadable', peer = node.name } end
  if answer.ok and type(answer.connectors) == 'table' then
    answer.catalog_updated = M.remember(key, answer) == true
  end
  answer.peer = answer.peer or node.name
  return answer
end

-- The peer's answer replaces what the cache held for it: `tools` and `connectors` are the state after the
-- change, read from the peer in the same call. `cache.at` is left alone - the refresh TTL is about when
-- peers were last asked, and this did not ask them all.
function M.remember(node_id, answer)
  local cache = load_cache()
  local peer = cache.peers[node_id]
  if not peer then return false end
  if type(answer.tools) == 'table' then peer.tools = answer.tools end
  if type(answer.connectors) == 'table' then peer.connectors = answer.connectors end
  if answer.node_id then peer.node_id = answer.node_id end
  peer.at = host.now()
  meta_set(CACHE_KEY, json.encode(cache))
  return true
end

-- The schema a peer published for one tool, exactly as it sent it.
--
-- A peer publishes the catalogue shape (`parameters`, the object its own `searchTools` answers) and its
-- `/mcp` view publishes the same declaration as JSON text (`schema`); either is the server's own word
-- about its arguments and neither may be replaced by an empty one. So: `parameters` when it is there,
-- the decoded `schema` text when only that is, and `{type="object"}` - a tool that takes no arguments -
-- only when the peer declared neither. 13/11: a peer tool whose declaration did not arrive in
-- `parameters` was offered with `properties = {}`, so the model guessed argument names and ate a
-- `schema_extra` refusal for each guess. `scripts/test-tool-schema-fidelity.lua` holds this line.
local function peer_parameters(tool)
  if type(tool.parameters) == 'table' and next(tool.parameters) ~= nil then return tool.parameters end
  if type(tool.schema) == 'string' then
    local ok, decoded = pcall(json.decode, tool.schema)
    if ok and type(decoded) == 'table' and next(decoded) ~= nil then return decoded end
  end
  return { type = 'object' }
end


-- Does PEER declare FIELD on TOOL, from the cached peer catalogue? (mission
-- tool-args-honest-and-same-on-peers, mixed-fleet follow-up)
--
-- A peer that predates a field IGNORES it: sending `stdin` or `context` to a v0.1.1 peer would be the
-- silent drop this mission closed on this node, one hop out. So the caller confirms the field against the
-- peer's OWN catalogue before the call leaves (`tools.remote`, lua/core/tools.lua), and refuses locally
-- when it cannot. Answers (declared, version): declared is true, false, or nil when the cache says nothing
-- about that peer or that tool - and nil is NOT yes.
function M.declares(peer_name, tool_name, field)
  if type(peer_name) ~= 'string' or type(tool_name) ~= 'string' or type(field) ~= 'string' then return nil, 'unknown' end
  for _, peer in pairs(load_cache().peers or {}) do
    if peer.name == peer_name or peer.node_id == peer_name then
      local version = tostring(peer.version or peer.build or peer.version_string or 'unstated')
      for _, tool in ipairs(peer.tools or {}) do
        if tool.name == tool_name then
          local parameters = peer_parameters(tool) or {}
          local properties = type(parameters.properties) == 'table' and parameters.properties or {}
          return properties[field] ~= nil, version
        end
      end
      return nil, version
    end
  end
  return nil, 'unknown'
end
function M.schemas()
  local out = {}
  for _, peer in pairs(M.catalog().peers or {}) do
    for _, tool in ipairs(peer.tools or {}) do
      -- A peer's WhatsApp spelling is not a tool here, whatever the peer says: its one surface is this
      -- node's own `mcp_whatsapp_<verb>`, which asks the account node itself. Skipping it in the
      -- catalogue is what keeps it out of the model's tool list, `searchTools` and `describeTool` at
      -- once - a name that is not offered cannot be discovered.
      if not whatsapp_spelling(tool.name) then
        out[#out + 1] = { type = 'function', ['function'] = {
          name = M.local_name(peer.name, tool.name),
          description = '[on peer ' .. tostring(peer.name) .. '] ' .. tostring(tool.description or ''),
          parameters = peer_parameters(tool) } }
      end
    end
  end
  table.sort(out, function(a, b) return a['function'].name < b['function'].name end)
  return out
end

-- The peer and the tool a local name stands for, from the cache only.
-- A WhatsApp spelling resolves to nothing: it is not a peer tool here (see `whatsapp_spelling`), and a
-- cached name from before this rule must stop working at the same moment it stops being listed.
function M.resolve(name)
  if type(name) ~= 'string' or name:sub(1, #M.PREFIX) ~= M.PREFIX then return nil end
  if whatsapp_spelling(name) then return nil end
  for _, peer in pairs(load_cache().peers or {}) do
    for _, tool in ipairs(peer.tools or {}) do
      if not whatsapp_spelling(tool.name) and M.local_name(peer.name, tool.name) == name then return peer, tool end
    end
  end
  return nil
end

function M.is_read(name)
  local _, tool = M.resolve(name)
  return tool ~= nil and tool.effect == 'read'
end

-- WHERE ONE TOOL LIVES AND WHETHER IT CAN BE CALLED NOW - the ONE answer every surface reads (mission
-- peer-tools-say-where-they-live, item 2). The model's connector index, `/mcp`, `wa mcp list` and the call
-- itself all ask this function, so they cannot disagree about a name; before it, each surface answered
-- differently and the person was told "5 hidden" about rows of three nodes none of them named.
--
-- CACHE ONLY, never the network: `nodes.list` starts one probe child per peer with a 20 s deadline
-- (`docs/missions/reports/why-probe-takes-20s.md` owns that cost), and a list that paid it to draw a row
-- would be exactly the silent wait this mission closes. `state` is what this node last heard, and when.
function M.age_phrase(at)
  local seconds = math.max(0, (tonumber(host.now()) or 0) - (tonumber(at) or 0))
  if seconds < 60 then return 'less than a minute' end
  local minutes = math.floor(seconds / 60)
  if minutes < 60 then return string.format('%d min', minutes) end
  local hours = math.floor(minutes / 60)
  if hours < 48 then return string.format('%d h', hours) end
  return string.format('%d days', math.floor(hours / 24))
end

-- One peer's state, as data and as the phrase a reader reads: online / offline since <age> / unknown.
function M.peer_state(entry)
  if type(entry) ~= 'table' then return { state = 'unknown', phrase = 'unknown' } end
  if entry.online == false or entry.offline == true then
    local seen = tonumber(entry.last_seen) or tonumber(entry.at)
    return { state = 'offline', since = seen,
      phrase = seen and ('offline since ' .. M.age_phrase(seen) .. ' ago') or 'offline' }
  end
  return { state = 'online', phrase = 'online' }
end

-- IS THIS PEER STILL DOWN? Asked only when a call meets a mark older than RETRY, and answered without the
-- relay's attach hold: the roster says who is online (a cached read), `nodes.reachable` is the /lookup
-- precheck `docs/missions/reports/why-probe-takes-20s.md` added (~10 ms, never the hold), and only a peer that
-- is attached is asked for its catalogue. A peer that answers is written back as online, so the call that
-- asked this runs; a peer that does not is re-marked with when this node last looked. nil means `still down`.
function M.recheck(node_id)
  local cache = load_cache()
  local peer = cache.peers[node_id]
  if type(peer) ~= 'table' then return nil end
  local nodes = dofile('lua/core/nodes.lua')
  local function still_down()
    peer.offline_at = host.now()
    cache.peers[node_id] = peer
    meta_set(CACHE_KEY, json.encode(cache))
    return nil
  end
  local ok, list = pcall(nodes.list, { live_capabilities = false, quick_resources = true })
  local row = nil
  for _, node in ipairs(ok and type(list) == 'table' and list or {}) do
    if not node.local_node and (node.node_id == node_id or node.id == node_id) then row = node end
  end
  -- The roster does not know it, or says it is down: no question is worth a relay call.
  if row == nil or row.online == false then return still_down() end
  if nodes.reachable then
    local rok, reachable = pcall(nodes.reachable, row)
    if rok and reachable == false then return still_down() end
  end
  local answer = nodes.remote_call(node_id, 'federation', { action = 'catalog' })
  if type(answer) ~= 'table' or answer.ok ~= true or type(answer.tools) ~= 'table' then return still_down() end
  peer.online, peer.offline, peer.error = true, nil, nil
  peer.offline_at = nil
  peer.at, peer.last_seen = host.now(), host.now()
  peer.tools = answer.tools
  if type(answer.connectors) == 'table' then peer.connectors = answer.connectors end
  if type(answer.version) == 'string' and answer.version ~= '' then peer.version = answer.version end
  cache.peers[node_id] = peer
  meta_set(CACHE_KEY, json.encode(cache))
  return peer
end

-- The placement of a federated tool, or nil when the name is not one.
function M.placement(name)
  local peer, tool = M.resolve(name)
  if not peer then return nil end
  local state = M.peer_state(peer)
  return { peer = tostring(peer.name), node_id = peer.node_id, tool = tostring(tool.name),
    local_name = M.local_name(peer.name, tool.name), state = state.state, since = state.since,
    phrase = state.phrase, tools = #(peer.tools or {}) }
end

function M.call(name, args)
  if whatsapp_spelling(name) then
    -- The one surface answers this question, on this node, routed to the account node: say so with the
    -- name to use instead of "unknown tool", which sends the model looking for a route that is gone.
    -- A RETIRED name (`whatsapp_operator`) is answered with its own one sentence before that: it has no
    -- replacement inside the surface, only a door (`mcp_whatsapp_send`, behind `/approve`).
    local whatsapp = dofile('lua/core/whatsapp.lua')
    local retired = whatsapp.retired_name(name)
    if retired then
      return { ok = false, error = 'whatsapp_tool_retired', effect = 'none', use = 'mcp_whatsapp_send',
        note = retired, retired = retired }
    end
    local use = whatsapp.renamed(name)
    local answer = { ok = false, error = 'whatsapp_tool_renamed', effect = 'none',
      note = tostring(name) .. ' is not a WhatsApp tool any more: WhatsApp has one surface, and a peer spelling of it is not one of them' }
    if use then answer.use = use end
    return answer
  end
  local peer, tool = M.resolve(name)
  if not peer then return { ok = false, error = 'federation_tool_unknown', effect = 'none' } end
  -- OFFLINE IS SAID ONCE, FIRST, AND AT ONCE (item 4). Every route to a peer tool ends in this function - a
  -- script's tools.<name>, a direct call, `tools.remote`'s federation half - so the answer is the same on
  -- all of them, it costs no probe and no relay hold, and it names the peer, when it was last seen and what
  -- the caller can do. `effect:'none'` is literal: nothing was sent, so nothing ran and nothing is owed.
  local state = M.peer_state(peer)
  if state.state == 'offline' and (host.now() - (tonumber(peer.offline_at) or 0)) > M.RETRY then
    -- THE MARK MAY BE OLDER THAN A COMEBACK. One question per RETRY (the gate the catalogue refresh already
    -- uses), and the answer decides: a peer that is back runs the call in this same turn - the operator's own
    -- case, "with work online it calls the tool in one call" - and one that is still down is refused below,
    -- at once, because the question itself never pays the relay's attach hold.
    if M.recheck(peer.node_id) ~= nil then
      local fresh_peer, fresh_tool = M.resolve(name)
      if fresh_peer ~= nil then peer, tool = fresh_peer, fresh_tool end
    end
    state = M.peer_state(peer)
  end
  if state.state == 'offline' then
    local peer_name = tostring(peer.name)
    return { ok = false, effect = 'none', online = false, state = 'offline', since = state.since,
      peer = peer_name, node_id = peer.node_id, tool = tostring(tool.name),
      error = 'peer_offline:' .. peer_name .. ' (' .. state.phrase .. ')',
      headline = peer_name .. ' is ' .. state.phrase .. ', so ' .. tostring(tool.name) .. ' did not run',
      message = peer_name .. ' is ' .. state.phrase .. ', so ' .. tostring(tool.name) .. ' did not run: nothing '
        .. 'was sent and nothing needs undoing. The tool lives on ' .. peer_name .. ' and stays listed under '
        .. 'its name here; it answers again as soon as that node does.',
      next = 'tools.nodes() says who is up now; start ' .. peer_name .. ' to get it back. Do not look for '
        .. 'this tool on another node - a tool that belongs to ' .. peer_name .. ' is not there.',
      retryable = true }
  end
  local answer = dofile('lua/core/nodes.lua').remote_call(peer.node_id, 'federation',
    { action = 'call', name = tool.name, args = args or {} })
  if type(answer) == 'table' then answer.peer = answer.peer or peer.name end
  -- A PEER THAT CANNOT SERVE A CONNECTOR CALL SAYS SO, IN WORDS THE READER CAN ACT ON (24/11, G blocker).
  --
  -- The failure this names was measured on three pairs (main->main, main->v0.1.1, v0.1.1->v0.1.1): the peer
  -- starts the read session, then refuses its OWN wait with `operation_not_yours` and answers
  -- `mcp_session_startup_failed`. Nothing can be done from here - the caller cannot observe or cancel an
  -- operation that node owns, and it must not pretend it did - so the answer names the one action that
  -- works. An ALLOW-LIST: only that exact pair of codes is rewritten (the peer's own words stay in
  -- `detail` and `peer_detail`), so no other refusal is ever restated as this one.
  if type(answer) == 'table' and answer.error == 'mcp_session_startup_failed' then
    local inner = answer.detail
    local cause = type(inner) == 'table' and (type(inner.detail) == 'table' and inner.detail or inner) or nil
    if type(cause) == 'table' and cause.error == 'operation_not_yours' then
      local name = tostring(peer.name or peer.node_id)
      return { ok = false, error = 'peer_connector_needs_update', effect = 'none',
        node = peer.name, node_id = peer.node_id, tool = tool.name,
        headline = name .. ' runs a build that cannot serve connector calls for another node; update ' .. name,
        detail = 'operation_not_yours',
        -- THE ID, NOT AN "OWNER": this field carries cause.operation_id, and an id under a name that means
        -- "who may act on it" is a trap for whoever reads the answer next (Fable, 25/11).
        operation_id = tostring(cause.operation_id or ''),
        peer_detail = inner,
        message = name .. ' runs a build that cannot serve connector calls for another node; update ' .. name,
        note = 'the connector server on ' .. name .. ' was not contacted and the tool did not run, so '
          .. 'nothing needs undoing. ' .. name .. ' could not follow the session it started for this call '
          .. '(operation_not_yours), a defect of its build in calls from another node. Retrying from here '
          .. 'fails the same way until ' .. name .. ' is updated.',
        fix = 'update that node to a build that can serve connector calls for another node, then retry; '
          .. 'until then this tool cannot work from here',
        tool_call_issued = false, outcome = 'not_submitted' }
    end
  end
  return answer
end

return M
