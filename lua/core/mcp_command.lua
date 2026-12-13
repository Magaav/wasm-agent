-- `/mcp`: every connector this node can use, and the controls each one gives the model.
--
-- Two sources, one list. A connector either lives in this node's registry (`lua/core/mcp.lua`, stored in
-- `meta`) or on a peer that federates it (`lua/core/federation.lua`, `peer_<peer>__<tool>`). The operator
-- asked for one command that shows both, opens either one to the exact callable names the model is given,
-- and turns either one on or off. So this module *composes*; it never registers. The registry, its probe
-- records, the approval tiers and the federation cache are the existing ones: a connector's state here is
-- read from them at the moment of the call, never kept a second time, and the toggle goes through
-- `mcp.control` (validation, expected-revision CAS, probe-required enable) or through the peer's own
-- `federation` capability - so the rules that decide are the ones that already decide.
--
-- Names are verbatim. A local tool is `mcp_<id>_<name>_<hash8>` (`mcp.namespace`), a peer's is
-- `peer_<peer>__<that name>` (`federation.local_name`): the exact strings the model is offered, because a
-- view that abbreviates them costs the reader a hunt for the real name (session 10/11).
local json = dofile('lua/vendor/json.lua')
local M = {}

local function mcp_module() return dofile('lua/core/mcp.lua') end
-- The federation module, loaded ONCE for the life of this file's copy. It used to be a `dofile` per
-- call, and it is called once per peer tool (`local_name`) while a catalogue is composed: MEASURED on avell
-- 25/11, 34 peer tools cost ~45 ms of file loading for a table that never changed. Live reload swaps this
-- file (`lua/core/reload.lua`), so the memo is per version of the module, which is the same rule the page
-- builder above follows.
local federation_module
local function federation()
  if federation_module == nil then federation_module = dofile('lua/core/federation.lua') end
  return federation_module
end

-- A connector's state, from what the registry already recorded: enabled, or the last thing that failed.
-- `probe` is the handshake, `last_call` the last tool call; either failing is the error the reader needs,
-- and a connector that never probed is disabled, not broken.
local function local_state(server)
  if server.enabled == true then
    -- Still on, but the catalogue the operator approved is not the one the connector now reports: the next
    -- call refuses before dispatch until it is probed again. Saying `disabled` here (what a call used to do by
    -- turning the connector off) sent a reader looking for a connector that had never gone away.
    local stale = server.probe_stale
    if type(stale) == 'table' then
      return 'stale', 'its tool list changed since the last probe (' .. tostring(stale.error or 'schema_changed')
        .. '); it is still on, and a call refuses until it is probed again'
    end
    return 'enabled', nil
  end
  local probe = server.probe
  if type(probe) == 'table' and probe.ok ~= true then return 'failing', probe.error or 'probe_failed' end
  local call = server.last_call
  if type(call) == 'table' and call.ok == false then return 'failing', call.error or 'call_failed' end
  return 'disabled', nil
end

local function sorted_keys(map)
  local keys = {}
  for name in pairs(map or {}) do keys[#keys + 1] = name end
  table.sort(keys)
  return keys
end

-- One registry entry, with every tool it knows about and whether the model is offered it right now.
-- A tool the operator approved but the last probe did not list is shown too: it is the reason `enable`
-- refuses (`mcp_approved_tool_missing`), and hiding it would make that refusal look arbitrary.
-- Built-in or custom (operator 17/11: "/mcp should say if that mcp is native to our agent or added"): a
-- registry row whose program runs one of the scripts this agent ships (`mcp.RUNTIME`, the files every install
-- carries) is built-in - Gmail is `mcp-mail.mjs` - and anything else was added on this node.
local function origin_of(mcp, definition)
  local shipped = {}
  for _, file in ipairs(mcp.RUNTIME or {}) do shipped[file] = true end
  for _, arg in ipairs(type(definition.args) == 'table' and definition.args or {}) do
    local base = tostring(arg):match('([^/\\]+)$')
    if base and shipped[base] then return 'built-in' end
  end
  return 'custom'
end

-- THE STDIO CHILD'S OWN LIFE (mission connector-supervisor, item 3). A connector that keeps a read session
-- keeps a process, and "it went quiet" and "its child was killed" are the two things a reader cannot tell
-- apart from a tool count. mcp_session keeps one row per connector (started, healthy, restarting, stopped)
-- and this reads it - memoised, the same rule the federation module above follows: the file is loaded once
-- per version of the module, never once per connector.
local session_module
local function session_row(id)
  if session_module == nil then
    local ok, module = pcall(dofile, 'lua/core/mcp_session.lua')
    session_module = ok and type(module) == 'table' and module or false
  end
  if not session_module then return nil end
  local ok, row = pcall(session_module.session_state, id)
  if not ok or type(row) ~= 'table' then return nil end
  return row
end
local function local_connector(mcp, server, revision)
  local state, error = local_state(server)
  local definition = server.definition or {}
  local approved = definition.tools or {}
  local tools, published, seen = {}, 0, {}
  -- A connector in the WhatsApp family is shown and still toggled by the operator, but its tools are not
  -- offered to the model any more: since 11/11 the one WhatsApp surface is `mcp_whatsapp_<verb>`
  -- (`lua/core/whatsapp.lua`, one exact name per question on every node). Saying so here is what keeps
  -- `/mcp` from listing a row as "callable now" when the callable name is a different one.
  local superseded = mcp.whatsapp_family ~= nil and mcp.whatsapp_family(server.id)
  if superseded then published = 0 end
  -- A connector of the WhatsApp family is RETIRED, not broken, and the row says so instead of repeating
  -- the last probe error it recorded.
  --
  -- The Go connector (`connectors/whatsapp`) went on 11/11 (Phase 4) and nothing in this tree serves its
  -- port any more; 28787/8787 belongs to unrelated services now. A registry row can outlive its program,
  -- and the row used to keep publishing `failing` with the last error it saw - "connector stopped, port
  -- 8787 held by space-serve", "down ~37h" - which reads as a live incident: session b393f280 spent ten
  -- rounds chasing a connector that cannot be started again before it gave up on the task. A retired
  -- thing must SAY it is retired, once, in the place the model reads it.
  local retired = nil
  if superseded then
    state, error = 'retired', nil
    retired = 'retired: the WhatsApp Go connector was removed on 11/11 and this row is what is left of it. '
      .. 'It is not stopped, absent or down, and no port it used to hold says anything about this node. '
      .. 'WhatsApp is mcp_whatsapp_* - one surface, answered by the node that holds the account.'
  end
  local function add(tool_name, description, schema, note)
    local tier = approved[tool_name]
    local is_published = server.enabled == true and tier ~= nil and note == nil and not superseded
    if is_published then published = published + 1 end
    tools[#tools + 1] = {
      name = mcp.namespace(server.id, tool_name), tool = tool_name,
      description = description, schema = schema,
      approval = tier or 'not approved', published = is_published, note = note,
    }
    seen[tool_name] = true
  end
  for _, tool in ipairs(type(server.probe) == 'table' and server.probe.tools or {}) do
    -- The catalogue's own description, composed the way `mcp.schemas` composes it: what the model reads.
    add(tool.name, 'MCP ' .. server.id .. ' / ' .. tool.name .. ': ' .. tostring(tool.description or ''),
      tool.input_schema_json)
  end
  for _, tool_name in ipairs(sorted_keys(approved)) do
    if not seen[tool_name] then
      add(tool_name, '(approved, but the last probe did not list this tool)',
        '{"type":"object","properties":{}}', 'approved_but_not_discovered')
    end
  end
  table.sort(tools, function(a, b) return a.name < b.name end)
  if superseded then
    -- The reason, on every row, so an operator who wondered why the tools vanished from the catalogue
    -- finds the answer where the connector is listed instead of guessing.
    -- The reason is a note, never the `error` a failing probe carries: a connector the operator turned
    -- off is still `disabled` (that is the truth about it), and one that is on but whose tools are offered
    -- elsewhere says why next to its state.
    for _, tool in ipairs(tools) do tool.note = tool.note or 'superseded_by_mcp_whatsapp' end
  end
  -- A retired row keeps its facts but not its last failure's words: the probe/observed/last-call error
  -- strings are what carried the port 8787 / "down ~37h" noise to the model, and none of it is true any
  -- more. `retired_at` is the fact that replaces them.
  local reported_probe, observed, last_call = server.probe, server.observed_status, server.last_call
  if superseded then
    local function cleared(value)
      if type(value) ~= 'table' then return value end
      local copy = {}
      for key, item in pairs(value) do if key ~= 'error' then copy[key] = item end end
      if next(copy) == nil then return nil end
      copy.retired = true
      return copy
    end
    reported_probe, observed, last_call = cleared(reported_probe), cleared(observed), cleared(last_call)
  end
  -- The built-in surface owns the key `whatsapp` (`whatsapp.service_row`): a retired registry row of that
  -- family keeps its place in the list, its tools and its history, but not the name a reader types -
  -- `/mcp whatsapp` opens the surface that answers, and this row answers to `whatsapp:retired`.
  local key = server.id
  if superseded then key = server.id .. ':retired' end
  return {
    key = key, id = server.id, name = superseded and ((server.name or server.id) .. ' (retired)') or (server.name or server.id),
    -- What it is and where it runs, as columns a reader scans (13/11): `type` is the kind of service,
    -- `node` is its bare home, and `node_phrase` is that home as a clause. Nothing is grouped by node any
    -- more - the node is a column, so a flat list sorted by it stays a flat list.
    type = origin_of(mcp, definition) .. ' MCP', origin = origin_of(mcp, definition),
    node = 'this node', node_phrase = 'on this node',
    where = 'this node', scope = 'local', transport = definition.transport or 'unknown',
    state = state, error = error, enabled = server.enabled == true,
    tool_count = published, approved = #sorted_keys(approved), discovered = #(server.probe and server.probe.tools or {}),
    revision = revision, observed = observed, last_call = last_call, probe = reported_probe,
    -- The vault keys this connector's definition names, by NAME only (`secret_env`): the detail page is
    -- where a reader learns which key to store, and a value never crosses this boundary.
    secret_env = definition.secret_env,
    -- The wa-vault entry its header token is kept under (`vault_headers`, C2), by NAME only.
    vault_entry = (function() for _, entry in pairs(type(definition.vault_headers) == 'table' and definition.vault_headers or {}) do return entry end end)(),
    -- Why it is not connected and the next step (`mcp.reason`, the one owner of that sentence), and when the
    -- last probe ran: every non-connected row says this, in the list and on its page.
    reason = (not superseded) and server.reason or nil, since = server.probe_at,
    note = retired or (superseded and 'superseded_by_mcp_whatsapp' or nil),
    tools = tools, session = session_row(server.id),
    policy = { tier = 'mcp', managed_by = 'lua/core/mcp.lua',
      approval = 'each tool is approved locally as read or write; a connector stays disabled until a probe passed',
      note = 'Trusted executable code, not a sandbox. Enabling requires a successful probe and every approved tool present.' },
  }
end

-- This node's registry, as one list. Used by the local view and by a peer answering `federation catalog`:
-- the peer reports exactly what it would show itself, so the master's copy of the answer needs no second
-- interpretation.
function M.local_connectors(ctx)
  local ok, inventory = pcall(function() return mcp_module().inventory() end)
  if not ok then
    return {}, { ok = false, error = 'mcp_registry_unreadable', detail = tostring(inventory) }
  end
  if inventory.ok == false then return {}, { ok = false, error = inventory.error or 'mcp_registry_unreadable' } end
  local list = {}
  for _, server in ipairs(inventory.servers or {}) do
    list[#list + 1] = local_connector(mcp_module(), server, inventory.revision)
  end
  return list, { ok = true, revision = inventory.revision }
end

-- One peer connector, in this node's naming: every tool it exports is `peer_<peer>__<name>`, and a tool is
-- published only when the peer actually exported it in the same answer (the two lists cannot drift).
local function peer_connector(peer, connector, exported)
  local tools, published = {}, 0
  for _, tool in ipairs(connector.tools or {}) do
    local name = federation().local_name(peer.name, tool.name)
    local is_published = exported[name] == true
    if is_published then published = published + 1 end
    tools[#tools + 1] = {
      name = name, tool = tool.name, description = tool.description, schema = tool.schema,
      parameters = tool.parameters, approval = tool.approval or 'unknown',
      published = is_published, note = connector.enabled ~= true and 'connector_disabled' or tool.note,
    }
  end
  table.sort(tools, function(a, b) return a.name < b.name end)
  return {
    key = tostring(peer.name) .. ':' .. tostring(connector.id), id = connector.id, peer = peer.name,
    -- A peer on this build says built-in or custom itself; an older one does not, and stays plain `MCP`.
    type = connector.origin and (tostring(connector.origin) .. ' MCP') or 'MCP', origin = connector.origin,
    node = tostring(peer.name), node_phrase = 'on ' .. tostring(peer.name),
    node_id = peer.node_id, where = tostring(peer.name), scope = 'peer',
    -- WHERE IT LIVES AND WHETHER IT CAN BE CALLED NOW (mission peer-tools-say-where-they-live, item 2): both
    -- facts come from `federation.peer_state`, the one owner of them, and never from a second reading of the
    -- cache here. A peer nothing has been heard from is `unknown`, which is not `online`.
    peer_online = peer.online ~= false and peer.offline ~= true,
    peer_state = federation().peer_state(peer),
    peer_last_seen = tonumber(peer.last_seen) or tonumber(peer.at),
    name = connector.name or connector.id, transport = connector.transport or 'unknown',
    state = connector.state or (connector.enabled and 'enabled' or 'disabled'), error = connector.error,
    enabled = connector.enabled == true,
    tool_count = published, approved = connector.approved or #tools, discovered = #tools,
    revision = connector.revision, last_call = connector.last_call,
    tools = tools,
    policy = { tier = 'mcp', managed_by = tostring(peer.name) .. ' (lua/core/mcp.lua there)',
      approval = 'approved on ' .. tostring(peer.name) .. ' as read or write; this node calls it through the fabric',
      note = connector.note or ('Runs on ' .. tostring(peer.name) .. '; its own write gates and approvals still decide.') },
  }
end

-- Every online peer's connectors, from the federation cache (never the network: this is a view, and
-- `federation.catalog` refreshes on its own ten-minute rule). A peer on an older build reports tools and
-- no registry, and is shown as one connector that says so rather than as nothing.
-- Every online peer's connectors, from the federation cache. `opts.cache_only` reads it without the
-- ten-minute refresh: a window's GET has its own timeout and must not inherit the federation budget, so it
-- shows the cache and its age instead of waiting.
function M.peer_connectors(opts)
  opts = opts or {}
  local ok, cache = pcall(function()
    if opts.cache_only then return federation().cached() end
    return federation().catalog()
  end)
  if not ok or type(cache) ~= 'table' then return {}, { ok = false, error = 'federation_cache_unreadable' } end
  local list, silent = {}, {}
  local peers = {}
  for _, peer in pairs(cache.peers or {}) do peers[#peers + 1] = peer end
  table.sort(peers, function(a, b) return tostring(a.name) < tostring(b.name) end)
  for _, peer in ipairs(peers) do
    local exported = {}
    for _, tool in ipairs(peer.tools or {}) do exported[federation().local_name(peer.name, tool.name)] = true end
    if type(peer.connectors) == 'table' and #peer.connectors > 0 then
      for _, connector in ipairs(peer.connectors) do
        list[#list + 1] = peer_connector(peer, connector, exported)
      end
    elseif #(peer.tools or {}) > 0 then
      -- An older peer reports its exported tools and not its registry. Group them by the peer's OWN words -
      -- `mcp.schemas` composes `MCP <id> / <tool>: ...`, and `[native] ...` is its native path - so the
      -- operator still sees that peer's connectors as connectors, with the exact names. Nothing here is a
      -- guess: a tool matching neither pattern keeps its own "other exported tools" group, and every group
      -- says the registry was not reported, so `toggle` refuses instead of pretending it could.
      local groups, order = {}, {}
      local function bucket(id, label, transport)
        if not groups[id] then
          groups[id] = { name = label, transport = transport, tools = {} }
          order[#order + 1] = id
        end
        return groups[id]
      end
      -- A peer's WhatsApp spelling is not a tool this node can call (it is not in the catalogue, it does
      -- not resolve, and a call to it answers the one surface's refusal), so it is not a row here either.
      -- Without this, a peer that still exports `whatsapp_operator` - the second send path retired 14/11 -
      -- showed as "<peer> (other exported tools) · 1 tool": the stray row the operator pointed at on 14/11.
      local whatsapp_spelling = type(federation().whatsapp_spelling) == 'function'
        and federation().whatsapp_spelling or function() return false end
      for _, tool in ipairs(peer.tools) do
        if not whatsapp_spelling(tool.name) then
          local description = tostring(tool.description or '')
          local id = description:match('^MCP ([%w_%-]+) / ')
          local label, transport
          if id then
            label, transport = id, 'unknown'
          elseif description:sub(1, 8) == '[native]' then
            id, label, transport = 'native', tostring(peer.name) .. ' native', 'native'
          else
            id, label, transport = '*', tostring(peer.name) .. ' (other exported tools)', 'unknown'
          end
          local group = bucket(id, label, transport)
          group.tools[#group.tools + 1] = { name = federation().local_name(peer.name, tool.name), tool = tool.name,
            description = description, parameters = tool.parameters, approval = tool.effect or 'unknown',
            published = true }
        end
      end
      for _, id in ipairs(order) do
        local group = groups[id]
        table.sort(group.tools, function(a, b) return a.name < b.name end)
        list[#list + 1] = {
          key = tostring(peer.name) .. ':' .. id, id = id, peer = peer.name, node_id = peer.node_id,
          where = tostring(peer.name), scope = 'peer', name = group.name, transport = group.transport,
          peer_online = peer.online ~= false and peer.offline ~= true,
          peer_state = federation().peer_state(peer),
          peer_last_seen = tonumber(peer.last_seen) or tonumber(peer.at),
          state = 'enabled', enabled = true, tool_count = #group.tools, approved = #group.tools,
          discovered = #group.tools, tools = group.tools,
          policy = { tier = 'mcp', managed_by = tostring(peer.name),
            approval = 'the peer decided each tool\'s effect; this node cannot read its registry',
            note = 'The peer did not report its connector registry (older build): its exported tools are grouped '
              .. 'by its own descriptions, and cannot be turned on or off from here.' },
          note = 'connector_registry_not_reported',
        }
      end
    elseif #(peer.tools or {}) == 0 and peer.error then
      -- A node that did not answer is not a connector (operator 17/11: "avell listed in the mcp" - a
      -- restart during the refresh drew it as a failing row). It is named once under the list instead.
      silent[#silent + 1] = tostring(peer.name)
    end
  end
  table.sort(silent)
  -- `cache` rides along with the rows: a paint asks for the catalogue ONCE and hands the same answer to
  -- the WhatsApp row below (`owner_catalog`), which used to ask the store for it twice more - MEASURED on
  -- avell 25/11, one `meta_get` on the operator's 2 GB store is 47 ms, so 150 ms of a 3.5 s `wa mcp list`
  -- was the same catalogue queried three times.
  return list, { ok = true, at = cache.at, silent = silent, cache = cache }
end

-- The list `/mcp` prints and the window renders. `read_only` is the guest's answer: the same inventory,
-- with no controls (the toggle refuses, and says why).
-- The built-in services, as rows of the same list the MCP connectors live in (13/11).
--
-- WhatsApp is not a connector - it has no registry row, nothing to probe and nothing to turn on - and
-- because this list was built from the registry it simply did not appear, while a peer's Gmail did. A
-- reader asking `/mcp` "what can this machine reach" is asking about services, not about one transport,
-- so the built-in answer is a row: the same columns as every other row, no special case in the renderer.
local function builtin_services(opts)
  local loaded, whatsapp = pcall(dofile, 'lua/core/whatsapp.lua')
  if not loaded or type(whatsapp) ~= 'table' or type(whatsapp.service_row) ~= 'function' then return {} end
  local ok, row = pcall(whatsapp.service_row, opts)
  if not ok or type(row) ~= 'table' then return {} end
  return { row }
end

-- An age, in the words a reader can act on: the list never asks another node, so the rows it shows for
-- other nodes are the last answer this node kept, and how old that answer is decides whether to trust it.
function M.age_phrase(at)
  local seconds = (tonumber(host.now()) or 0) - (tonumber(at) or 0)
  if seconds < 0 then seconds = 0 end
  if seconds < 60 then return 'less than a minute' end
  local minutes = math.floor(seconds / 60)
  if minutes < 60 then return string.format('%d min', minutes) end
  local hours = math.floor(minutes / 60)
  if hours < 24 then return string.format('%d h %d min', hours, minutes % 60) end
  return string.format('%d days', math.floor(hours / 24))
end

-- Ask every online peer for its catalogue, NOW, and say what came back.
--
-- This is the only path of this file that waits on another node, and only because a reader asked for it:
-- `/mcp refresh` in a chat, `wa mcp list --refresh` from a shell. Every paint (`M.list` with
-- `opts.cache_only`, which is what the chat, the mid-run snapshot and `wa mcp list` do) reads the cache
-- and prints its age instead. The refresh itself keeps `federation.refresh`'s own budget and roster rule -
-- nothing about WHO is asked changes here, only WHEN.
function M.refresh_peers()
  local ok, cache = pcall(function() return federation().refresh() end)
  if not ok or type(cache) ~= 'table' then
    return { ok = false, error = 'federation_refresh_failed', detail = tostring(cache) }
  end
  local answered, silent, tools, connectors = {}, {}, 0, 0
  for _, peer in pairs(cache.peers or {}) do
    local name = tostring(peer.name or peer.node_id or '?')
    -- The same rule `peer_connectors` draws its rows by: a peer that answered with no tool and an error did
    -- not answer, and is named rather than counted.
    if #(peer.tools or {}) == 0 and peer.error then
      -- The NAME only: the registry's error code (`refresh_budget_spent`, `no_answer`) is not a word to put in
      -- a sentence a person reads (Fable, 25/11) - the catalogue's own page names it where a reader is
      -- diagnosing, and this line says the one thing the reader needs: who did not answer in time.
      silent[#silent + 1] = name
    else
      answered[#answered + 1] = name
      tools = tools + #(peer.tools or {})
      connectors = connectors + #(peer.connectors or {})
    end
  end
  table.sort(answered)
  table.sort(silent)
  return { ok = true, at = cache.at, peers = answered, silent = silent, tools = tools, connectors = connectors,
    total = #answered + #silent }
end

-- What a refresh did, in one line a reader can check against the rows below it.
function M.refresh_text(answer)
  answer = type(answer) == 'table' and answer or {}
  if answer.ok ~= true then
    -- The reason first, the code in brackets after it (Fable, 25/11): a reader gets the sentence, and a
    -- person diagnosing gets the exact code without it being the sentence.
    return 'the other nodes were not asked again: ' .. tostring(answer.detail or 'no reason given')
      .. ' (' .. tostring(answer.error or 'unknown') .. ')'
  end
  if (tonumber(answer.total) or 0) == 0 then
    return 'catalogue re-read: this node has no online peer to ask'
  end
  local text = string.format('catalogue re-read: %d of %d peer%s answered · %d connector%s · %d tool%s',
    #(answer.peers or {}), answer.total, answer.total == 1 and '' or 's',
    tonumber(answer.connectors) or 0, (tonumber(answer.connectors) or 0) == 1 and '' or 's',
    tonumber(answer.tools) or 0, (tonumber(answer.tools) or 0) == 1 and '' or 's')
  if type(answer.silent) == 'table' and #answer.silent > 0 then
    text = text .. ' · no answer in time: ' .. table.concat(answer.silent, ', ')
  end
  return text
end

function M.list(ctx, opts)
  opts = opts or {}
  local role = type(ctx) == 'table' and ctx.role or 'guest'
  local read_only = not (role == 'master' or role == 'admin')
  local local_list, registry = M.local_connectors(ctx)
  local peer_list, peers_meta = M.peer_connectors(opts)
  local connectors = {}
  -- The built-in services first, then this node's registry, then the peers'. One list: every row says
  -- which node it lives on, so nothing needs a heading over a group of them.
  -- The catalogue is handed down rather than re-read: `service_row` asks it twice (who owns the account,
  -- and the "is it up" check), and `opts.owner_catalog` is the seam it already has for a caller that has
  -- the answer. Absent a peer read at all (the cache was unreadable), it falls back to its own read.
  local builtin_opts = opts
  if type(peers_meta) == 'table' and type(peers_meta.cache) == 'table' then
    local shared = peers_meta.cache
    builtin_opts = setmetatable({ owner_catalog = function() return shared end }, { __index = opts })
  end
  for _, entry in ipairs(builtin_services(builtin_opts)) do connectors[#connectors + 1] = entry end
  for _, entry in ipairs(local_list) do connectors[#connectors + 1] = entry end
  for _, entry in ipairs(peer_list) do connectors[#connectors + 1] = entry end
  local enabled, tools, built_in = 0, 0, 0
  for _, entry in ipairs(connectors) do
    if entry.enabled == true then enabled = enabled + 1 end
    tools = tools + (tonumber(entry.tool_count) or 0)
    if entry.type == 'built-in' then built_in = built_in + 1 end
  end
  -- HOW OLD THE PEER HALF IS, worked out HERE and not in the renderer: `list` is the one place that knows
  -- when the cache was written (`peers_meta.at`) and whether it holds anything worth dating. Absent when this
  -- node holds no peer answer at all, because "read never ago" is noise on a node with no peers.
  local peers_age
  if type(peers_meta) == 'table' and tonumber(peers_meta.at) and tonumber(peers_meta.at) > 0
    and (#peer_list > 0 or (type(peers_meta.silent) == 'table' and #peers_meta.silent > 0)) then
    peers_age = M.age_phrase(peers_meta.at)
  end
  -- NEVER READ IS NOT "NO PEER CONNECTORS" (25/11). A cache with no `at` means this node has not asked
  -- anybody yet - a node bound a minute ago, or one whose first read is still ahead. Without a word on the
  -- page that reads exactly like "there is nothing on the other nodes", which is the one thing this list
  -- cannot know from an empty cache. Only a master's view carries peers at all (`read_only` is the guest's),
  -- so only a master is told.
  local peers_never = type(peers_meta) == 'table' and peers_meta.ok == true
    and not (tonumber(peers_meta.at) and tonumber(peers_meta.at) > 0) and read_only == false
  return {
    ok = true, connectors = connectors, read_only = read_only, role = role,
    revision = registry and registry.revision, registry_error = registry and registry.error,
    peers_at = peers_meta and peers_meta.at, peers_silent = peers_meta and peers_meta.silent,
    peers_age = peers_age, peers_never = peers_never or nil,
    counts = { connectors = #connectors, services = #connectors, built_in = built_in,
      mcp = #connectors - built_in, here = #local_list, from_peers = #peer_list,
      enabled = enabled, tools = tools },
    note = read_only
      and 'Read-only: turning a connector on or off needs a master (the same rule the mcp tool follows).'
      or 'A change applies to new sessions at once; sessions already running are told on their next turn '
        .. 'by the existing [session update] note, because the callable tool list is part of the frozen prefix.',
  }
end

-- The connector a key names. Keys are the list's own (`whatsapp`, `openclaw:whatsapp_native`), and a bare
-- id that only one connector has is accepted, because that is what a reader types.
function M.find(view, key)
  key = tostring(key or '')
  for _, entry in ipairs(view.connectors or {}) do if entry.key == key then return entry end end
  local matches = {}
  for _, entry in ipairs(view.connectors or {}) do if entry.id == key then matches[#matches + 1] = entry end end
  if #matches == 1 then return matches[1] end
  if #matches > 1 then return nil, matches end
  return nil
end

-- What one connector gives the model, verbatim: the names, their descriptions and their exact schemas.
function M.inspect(ctx, key, opts)
  local view = M.list(ctx, opts)
  local entry, ambiguous = M.find(view, key)
  if not entry then
    if ambiguous then
      local keys = {}
      for _, item in ipairs(ambiguous) do keys[#keys + 1] = item.key end
      return { ok = false, error = 'connector_ambiguous', keys = keys }
    end
    return { ok = false, error = 'unknown_connector', key = tostring(key) }
  end
  return { ok = true, connector = entry, read_only = view.read_only, note = view.note }
end

-- The audit line, on the node whose registry moved. `harness_events` is where this node already records
-- durable node state (a session update lands there too), so a control action is one more row of the same
-- ledger rather than a second log. Never fatal: an audit write that fails must not undo the change.
local function audit(ctx, action, payload)
  local session = type(ctx) == 'table' and ctx.session_id or nil
  pcall(function()
    dofile('lua/core/telemetry.lua').event(session and session ~= '' and session or 'mcp-command',
      '', '', 'mcp_control', action, payload)
  end)
end

-- Turn one connector on or off, through the path that owns it.
--
-- Local: `mcp.control`, with the revision read in this same call - validation, the probe requirement and
-- the CAS are unchanged, so a change that raced another writer refuses instead of overwriting it.
-- Peer: `federation.control`, which asks the peer's own registry under a verified master's authority; the
-- peer validates, audits and answers with its new state, and this node writes that answer into its cache
-- so its own catalogue changes at once.
function M.toggle(ctx, key, enable, opts)
  opts = opts or {}
  local view = M.list(ctx, opts)
  if view.read_only then
    return { ok = false, error = 'forbidden', effect = 'none',
      note = 'Read-only: turning a connector on or off needs a master.' }
  end
  local entry = M.find(view, key)
  if not entry then return { ok = false, error = 'unknown_connector', key = tostring(key) } end
  if entry.scope == 'built-in' then
    return { ok = false, error = 'built_in_service', connector = entry.key, effect = 'none',
      note = tostring(entry.name) .. ' is built in, not a connector: it has no registry row and nothing to turn '
        .. 'on or off here. The account lives on ' .. tostring(entry.node) .. ', where its component runs.' }
  end
  local action = enable and 'enable' or 'disable'
  if entry.scope == 'local' then
    if type(view.revision) ~= 'number' then
      return { ok = false, error = 'mcp_registry_unreadable', detail = view.registry_error }
    end
    local answer = mcp_module().control({ action = action, id = entry.id,
      expected_revision = tonumber(opts.expected_revision) or view.revision,
      -- The operator's voucher for a native binary (`/mcp <key> on --native <path>`): passed through
      -- to the control call, which records its sha256 in the approval (docs/VAULT.md).
      native = type(opts) == 'table' and opts.native or nil }, ctx)
    if not answer.ok then
      audit(ctx, action, { connector = entry.key, where = 'this node', ok = false, error = answer.error,
        revision = answer.revision })
      answer.connector = entry.key
      answer.where = 'this node'
      return answer
    end
    audit(ctx, action, { connector = entry.key, where = 'this node', ok = true, enabled = answer.enabled,
      revision = answer.revision, by = type(ctx) == 'table' and ctx.user_id or nil })
    local after = M.inspect(ctx, entry.key, opts)
    return { ok = true, action = action, connector = entry.key, where = 'this node', id = entry.id,
      enabled = answer.enabled == true, revision = answer.revision,
      connector_state = after.ok and after.connector or nil, note = view.note }
  end
  if entry.note == 'connector_registry_not_reported' then
    return { ok = false, error = 'connector_registry_not_reported', connector = entry.key, where = entry.where,
      effect = 'none', note = 'That peer reported tools, not its registry: it cannot be turned on or off from here.' }
  end
  local answer = federation().control(entry.peer, { action = action, id = entry.id,
    expected_revision = entry.revision }, { ctx = ctx, call = opts.call })
  audit(ctx, action, { connector = entry.key, where = entry.peer, ok = answer.ok == true, error = answer.error,
    revision = answer.revision, by = type(ctx) == 'table' and ctx.user_id or nil })
  if not answer.ok then
    answer.connector = entry.key
    answer.where = entry.peer
    return answer
  end
  local after = M.inspect(ctx, entry.key, opts)
  return { ok = true, action = action, connector = entry.key, where = entry.peer, id = entry.id,
    enabled = answer.enabled == true, revision = answer.revision,
    connector_state = after.ok and after.connector or nil, note = view.note }
end

-- ------------------------------------------------------- the balloon (one screen, three levels)
--
-- What `/mcp` shows, as pages `lua/core/balloon.lua` draws - the SAME pages whether the reader is between
-- runs (the interpreter opens them) or in the middle of one (the client draws the published stack from
-- `host.local_view` while this interpreter is blocked in the model call).
--
-- The shape it replaces, and why. `/mcp` printed a table of connector rows, a wall of prose per
-- connector, and every tool's input schema as raw JSON; changing one meant typing `/mcp <key> on`. The
-- operator's words were "a horrible ux". So: one screen listing every connector with its state, tool
-- count and last error on one line; Enter opens the connector (where it runs, the error in full, what it
-- gives the model); its tools are one keypress further, with the schema *summarised* as the fields it
-- takes rather than pasted.
--
-- Actions are pages too, and always as a `run` line - `/mcp <key> probe`, `/mcp <key> off` - never a Lua
-- callback: the client cannot run one (it has no registry), so an option the client can draw has to be a
-- line the interpreter executes. Mid-run that line is queued for the next turn, and the balloon says so.
local balloon = dofile('lua/core/balloon.lua')
-- The list itself (two groups, a mark, a short name, a tool count) lives in its own module, because it is
-- rows and nothing else: "we should list wasm-agent built-in MCPs and User MCPs and simplificate just list
-- how many tools it has" (Victor, 24/11). This file keeps owning the connectors and the pages.
local mcp_list = dofile('lua/core/mcp_list.lua')
-- A page line that carries data (a list of input fields, a note, a peer list) is wrapped to the
-- client's 400-character limit before it is a line: `rust/wa-cli-views/src/spec.rs` refuses the WHOLE
-- view for one long line, and a refused `/mcp` page is one the reader never sees (Victor, 21/11).
local view_lines = dofile('lua/core/view_lines.lua')

-- Append `text` as the lines it needs. Every data-carrying row of a page goes through here.
local function push(lines, text)
  for _, line in ipairs(view_lines.wrap_line(text)) do lines[#lines + 1] = line end
  return lines
end

-- The one word a reader scans for, per state the registry reports. `enabled` is the registry's word for a
-- connector that answered its last probe and is published; nobody outside `lua/core/mcp.lua` says it.
local STATE_LABELS = {
  enabled = 'connected', stale = 'stale', failing = 'failed', disabled = 'disabled',
  -- A row whose program was removed (`514a1c41`): retired, not broken, and the one word that says so.
  retired = 'retired',
}

-- Whether the connector's own error says the far end refused a credential: the one case where turning it
-- on is not the next action, signing in is.
local function credential_refused(entry)
  local text = tostring(entry.error or ''):lower()
  return text:find('401', 1, true) or text:find('403', 1, true) or text:find('unauthor', 1, true)
    or text:find('not logged in', 1, true) or text:find('login', 1, true)
    or text:find('credential', 1, true) or text:find('token expired', 1, true)
end

-- The state, in one word. `needs login` wins: a credential the far end refused is more useful to know than
-- that the last call failed, and it names the next action.
function M.state_label(entry)
  -- A built-in service reports its own word (`connected` / `offline` / `unknown`): it has no registry
  -- state to translate, and calling it `enabled` would be a claim about a component nobody asked about.
  if entry.state_label ~= nil then return tostring(entry.state_label) end
  if credential_refused(entry) then return 'needs login' end
  return STATE_LABELS[tostring(entry.state)] or tostring(entry.state or 'unknown')
end

-- The stdio child's life as one line a reader scans (mission connector-supervisor, item 3). The reason names
-- what ended the session, never a code: `ended` is its process, `idle` is the child's own idle exit, and
-- `not_submitted` is a call the far end refused before it could be sent.
M.SESSION_STATE = { started = 'starting', healthy = 'healthy', restarting = 'restarting', stopped = 'stopped' }
M.SESSION_REASON = { idle = 'it had gone idle', ended = 'its process ended', not_submitted = 'a call could not be sent' }
function M.session_line(session)
  local line = 'session: ' .. (M.SESSION_STATE[tostring(session.state)] or tostring(session.state or 'unknown'))
  local restarts = tonumber(session.restarts) or 0
  if restarts > 0 then
    line = line .. string.format(' \u{b7} restarted %s', restarts == 1 and 'once' or (restarts .. ' times'))
    local reason = M.SESSION_REASON[tostring(session.because)]
    if reason then line = line .. ' (' .. reason .. ')' end
  end
  return line .. ' \u{b7} ' .. M.age_phrase(session.at) .. ' ago'
end
-- "6 tools", "1 tool", "no tool": the list's own wording, so a row and a Tools page cannot count the same
-- connector two ways.
local function tools_phrase(count) return mcp_list.tools_phrase(count) end

-- The vault keys this connector's definition names (`secret_env`), by name. Only the NAMES: a value never
-- leaves the vault, and this page is the only place a reader learns which name to store.
local function vault_keys(entry)
  local names = {}
  for _, name in ipairs(entry.secret_env or {}) do names[#names + 1] = tostring(name) end
  return names
end

-- The input a tool takes, summarised: its field names, or "none". The old detail pasted the whole JSON
-- schema; at 80 columns that was unreadable, and the fields are what a reader is actually asking about.
local function input_fields(tool)
  local schema = tool.schema or tool.parameters
  if type(schema) == 'string' then
    local decoded
    if pcall(function() decoded = json.decode(schema) end) and type(decoded) == 'table' then schema = decoded end
  end
  if type(schema) ~= 'table' then return 'unknown' end
  local names = {}
  for name in pairs(schema.properties or {}) do names[#names + 1] = tostring(name) end
  table.sort(names)
  if #names == 0 then return 'none' end
  return table.concat(names, ', ')
end

-- One tool, in full but not in JSON: what it does, how it is approved, whether the model is offered it
-- now, and the fields it takes.
function M.tool_page(tool, entry, back)
  local lines = {
    'from ' .. tostring(entry.key) .. ' (' .. tostring(entry.where) .. ')',
    string.format('approval: %s \u{b7} %s', tostring(tool.approval or 'unknown'),
      tool.published and 'the model is offered it now' or 'not offered to the model now'),
  }
  push(lines, 'input: ' .. input_fields(tool))
  if tool.description and tool.description ~= '' then
    for _, line in ipairs(balloon.wrap(tostring(tool.description), balloon.WIDTH, '')) do lines[#lines + 1] = line end
  end
  if tool.note then push(lines, 'note: ' .. tostring(tool.note)) end
  return balloon.page({ title = tostring(tool.name), lines = lines,
    options = { { label = 'Back', hint = 'the connector', back = true } } })
end

-- What one connector's tools are, as a page of options: one per tool, with its approval and whether the
-- model is offered it.
function M.tools_page(entry, links, back)
  local options = {}
  for index, tool in ipairs(entry.tools or {}) do
    options[#options + 1] = {
      -- The tool's own name (`colmeio.cloud.attachments.delete`), not the model-facing one: that one is
      -- the name cut to 24 characters plus 8 hex of sha256(server+tool) so cut names cannot collide,
      -- and three different tools read the same up to the hash (17/11). The tool page shows both.
      label = tostring(tool.tool or tool.name),
      hint = string.format('%s \u{b7} %s', tostring(tool.approval or 'unknown'),
        tool.published and 'callable now' or 'not callable now'),
      page = links.tool[index],
    }
  end
  options[#options + 1] = { label = 'Back', hint = 'the connector', back = true }
  local lines = {
    string.format('%s \u{b7} %s', tostring(entry.key),
      -- The count phrase of the row above, so the two pages cannot say "no tools" and "no tool" about
      -- the same connector (Fable 24/11).
      tools_phrase(#(entry.tools or {}))),
  }
  if #(entry.tools or {}) == 0 then
    lines[#lines + 1] = 'This connector gives the model no tool: it has not been probed, or it exposes none.'
  else
    lines[#lines + 1] = 'The exact name the model is given, then how it is approved. Enter opens one.'
  end
  return balloon.page({ title = 'Tools', lines = lines, options = options, selected = 1 })
end

-- One connector: where it runs, how it stands, the error in full, and what can be done from here.
--
-- The actions are the node's real verbs and nothing more: `probe` re-reads the tool list (that is what
-- "reconnect" means here), `on`/`off` is the registry's own enable/disable, and `login` is offered only
-- when the connector's definition names a vault key - an invented sign-in flow would be a lie on screen.
function M.detail_page(entry, links, opts)
  opts = opts or {}
  local lines = {
    string.format('type: %s \u{b7} %s \u{b7} transport %s', tostring(entry.type or 'MCP'),
      tostring(entry.node_phrase or ('on ' .. tostring(entry.where))), tostring(entry.transport)),
    -- A built-in service has no registry revision, so the clause is left out rather than printed as
    -- `revision ?`: the page says what it does know.
    string.format('where: %s (%s)%s', tostring(entry.where), tostring(entry.scope),
      entry.revision ~= nil and (' \u{b7} revision ' .. tostring(entry.revision)) or ''),
    string.format('state: %s \u{b7} %s callable now (approved %s, discovered %s)', M.state_label(entry),
      tostring(entry.tool_count or 0), tostring(entry.approved or 0), tostring(entry.discovered or 0)),
  }
  if type(entry.session) == 'table' then push(lines, M.session_line(entry.session)) end
  if entry.count_phrase then push(lines, 'carries: ' .. tostring(entry.count_phrase)) end
  if entry.note then push(lines, 'note: ' .. tostring(entry.note)) end
  if entry.observed then push(lines, 'last observation: ' .. tostring(entry.observed)) end
  if type(entry.reason) == 'table' then
    push(lines, 'why: ' .. tostring(entry.reason.detail or entry.reason.why)
      .. (tonumber(entry.since) and (' (probed ' .. M.age_phrase(entry.since) .. ' ago)') or ''))
    push(lines, 'next: ' .. tostring(entry.reason.next))
  end
  local error_text = entry.error and tostring(entry.error) or ''
  if entry.last_call and type(entry.last_call) == 'table' and entry.last_call.ok == false and entry.last_call.error then
    error_text = error_text ~= '' and error_text or tostring(entry.last_call.error)
  end
  if error_text ~= '' then
    lines[#lines + 1] = 'error:'
    for _, line in ipairs(balloon.wrap(error_text, balloon.WIDTH, '  ')) do lines[#lines + 1] = line end
  else
    lines[#lines + 1] = 'error: none reported'
  end
  if entry.policy and entry.policy.approval then
    for _, line in ipairs(balloon.wrap('approval: ' .. tostring(entry.policy.approval), balloon.WIDTH, '')) do
      lines[#lines + 1] = line
    end
  end
  local options = {
    { label = (entry.tools and #entry.tools > 0) and ('Tools (' .. #entry.tools .. ')') or 'Tools',
      hint = 'names, approvals, inputs', page = links.tools },
  }
  if entry.scope == 'built-in' then
    -- Nothing to probe and nothing to turn off: a built-in service has no registry row. The page says
    -- where the account lives rather than offering a verb that could only be refused.
    options[#options + 1] = { label = 'Where it runs', hint = tostring(entry.node_phrase or entry.node), back = true }
  elseif entry.scope == 'local' then
    options[#options + 1] = { label = 'Reconnect', hint = 'probe again, now', run = '/mcp ' .. entry.key .. ' probe' }
    options[#options + 1] = entry.enabled
      and { label = 'Turn off', hint = 'the model stops seeing its tools', run = '/mcp ' .. entry.key .. ' off' }
      or { label = 'Turn on', hint = 'needs a passed probe and every approved tool', run = '/mcp ' .. entry.key .. ' on' }
    local keys = vault_keys(entry)
    if entry.vault_entry then
      options[#options + 1] = { label = 'Enter token', hint = 'kept by wa-vault as ' .. tostring(entry.vault_entry), run = '/mcp ' .. entry.key .. ' login' }
    elseif M.state_label(entry) == 'needs login' or #keys > 0 then
      options[#options + 1] = { label = 'Sign in', hint = #keys > 0 and ('vault key ' .. table.concat(keys, ', '))
        or 'no vault key is named by this connector', run = '/mcp ' .. entry.key .. ' login' }
    end
  else
    options[#options + 1] = { label = 'Reconnect', hint = 'on ' .. tostring(entry.where) .. ', from there',
      run = '/mcp ' .. entry.key .. ' probe' }
    if not entry.note then
      options[#options + 1] = entry.enabled
        and { label = 'Turn off', hint = 'asks ' .. tostring(entry.where), run = '/mcp ' .. entry.key .. ' off' }
        or { label = 'Turn on', hint = 'asks ' .. tostring(entry.where), run = '/mcp ' .. entry.key .. ' on' }
    end
  end
  options[#options + 1] = { label = 'Back', hint = 'the list', back = true }
  return balloon.page({ title = tostring(entry.key) .. (entry.name and entry.name ~= entry.key and (' \u{b7} ' .. tostring(entry.name)) or ''),
    lines = lines, options = options, selected = 1, hint = 'Enter opens \u{b7} Esc or \u{2190} goes back' })
end

-- The whole `/mcp` balloon: the list and one detail page per connector, plus its tools and their pages.
-- `links` is the bookkeeping a linked stack needs; nothing here reads a clock or a registry twice.
function M.views(view, opts)
  opts = opts or {}
  view = view or { connectors = {}, counts = {} }
  local pages = {}
  -- THE LIST IS TWO GROUPS OF ROWS (24/11): "wasm-agent built-in MCPs", then "User MCPs", a mark and a tool
  -- count per connector, and one folded row for the connectors that live on other nodes and one for the retired
  -- entries. `mcp_list` composes the rows - it decides nothing about a connector's state or origin, it reads
  -- what this file already worked out - and this function is what turns a row into a page link.
  local plan = mcp_list.plan(view, { state_label = M.state_label })
  local link_of = {}
  -- A panel stack has a cap (`max_pages`, the client's MAX_VIEWS = 64 for the mid-run snapshot): over it,
  -- the per-tool pages go and each Tools page still names every tool (17/11, work: 72 panels were refused
  -- whole, so mid-run /mcp never showed and was rebuilt at every round).
  -- `list_only`: the caller prints the list and nothing else (`wa mcp list`, which renders the first
  -- page as text). Building the 130 pages a full stack holds - every connector's detail, its tools and every
  -- tool's page - cost 60 ms of the 3.5 s `wa mcp list` for pages that were never read; the rows are the
  -- same, only the links to them are absent. `--all` and every in-chat walk build the whole stack.
  local total = 1
  for _, entry in ipairs(view.connectors or {}) do total = total + 2 + #(entry.tools or {}) end
  local compact = tonumber(opts.max_pages) ~= nil and total > tonumber(opts.max_pages)
  local index = 1
  for _, entry in ipairs(opts.list_only and {} or view.connectors or {}) do
    index = index + 1
    local detail_index = index
    index = index + 1
    local tools_index = index
    local tool_pages = {}
    for tool_number in ipairs(compact and {} or entry.tools or {}) do
      index = index + 1
      tool_pages[tool_number] = index
    end
    local links = { tools = tools_index, tool = tool_pages }
    pages[detail_index] = M.detail_page(entry, links, opts)
    pages[tools_index] = M.tools_page(entry, links, detail_index)
    for tool_number, tool in ipairs(entry.tools or {}) do
      if tool_pages[tool_number] then pages[tool_pages[tool_number]] = M.tool_page(tool, entry, detail_index) end
    end
    -- A connector opens the page it always opened: the detail, with its tools, its state and its actions.
    link_of[entry.key] = detail_index
  end
  -- The folded rows: one page per fold, each a row per connector that would otherwise repeat a name in the
  -- list above. A row here links to the SAME detail page, so the two spellings of one connector are one
  -- connector.
  local fold_page = {}
  for _, fold in ipairs(opts.list_only and {} or plan.folded) do
    index = index + 1
    local options = {}
    for _, row in ipairs(fold.rows) do
      options[#options + 1] = { label = row.label, hint = row.hint, page = link_of[row.key] }
    end
    options[#options + 1] = { label = 'Back', hint = 'the list', back = true }
    -- The fold's own sentence, wrapped: a line that is cut by the renderer ("the same connector on another
    -- node is not a second...") is the same defect this change removes from the rows.
    local fold_lines = {}
    for _, line in ipairs(fold.lines) do push(fold_lines, line) end
    pages[index] = balloon.page({ title = fold.title, lines = fold_lines, options = options, selected = 1 })
    -- WHICH KIND OF PAGE THIS IS, as data (mission peer-tools-say-where-they-live): a fold is now one page
    -- per node (`peers:<node>`), so a reader - the window, a test, a client - can no longer tell a fold from
    -- a connector's own page by its title, and matching on words was how the tests did it before. `fold`
    -- names the kind, and the title stays the node's own name.
    pages[index].fold = fold.kind
    fold_page[fold.kind] = index
  end
  local lines = { plan.lines[1] }
  if view.read_only then
    -- The reason, in one row that fits: the guest's own note is a paragraph, and a list is not the place
    -- for it (it is on the connector's page, in full).
    lines[#lines + 1] = 'read-only: a master turns a connector on or off'
  end
  local list = balloon.page({ title = plan.title, lines = lines, options = {}, selected = 1, numbered = false,
    hint = 'Enter opens a connector \u{b7} Esc or \u{2190} closes' })
  pages[1] = list
  if #(view.connectors or {}) == 0 then
    list.lines[#list.lines + 1] = 'no MCP servers: none on this node and none shared by another node.'
  end
  -- HOW OLD THE PEER HALF IS (25/11). The list never asks another node, so its peer rows are the last
  -- answer this node kept; the age is the one fact that says whether to trust them, and the verb that
  -- re-reads them is the CALLER's (`opts.refresh_verb`): the same builder draws a chat balloon and
  -- `wa mcp list`, and a reader has to be told the spelling their own surface answers to.
  if view.peers_age then
    push(list.lines, string.format('other nodes: read %s ago · %s re-reads them',
      tostring(view.peers_age), tostring(opts.refresh_verb or '/mcp refresh')))
  elseif view.peers_never then
    -- The verb is the same one; it is "reads" here because there is nothing yet to re-read.
    push(list.lines, string.format('other nodes: not read yet · %s reads them',
      tostring(opts.refresh_verb or '/mcp refresh')))
  end
  -- Peers that did not answer the last refresh: one line, not rows posing as connectors.
  if type(view.peers_silent) == 'table' and #view.peers_silent > 0 then
    local age = tonumber(view.peers_at) and math.max(0, math.floor(((tonumber(host.now()) or 0) - view.peers_at) / 60)) or nil
    push(list.lines, 'peers not answering: ' .. table.concat(view.peers_silent, ', ')
      .. (age and string.format(' (last refresh %d min ago)', age) or ''))
  end
  -- One heading per group, in the order `mcp_list` gives them, and the heading row is the first row's:
  -- an empty group keeps its heading and says why it is empty there, because a heading with nothing under
  -- it reads as a rendering bug.
  for _, section in ipairs(plan.sections) do
    -- An empty group has no row to carry its heading, and a heading with nothing under it reads as a
    -- rendering bug. So the list says it once, under the count, and the groups that DO have rows keep
    -- their heading: "1 server" alone would leave a reader wondering whether nothing was added or the
    -- list simply did not look.
    if #section.rows == 0 then
      lines[#lines + 1] = section.group == 'built_in'
        and 'no built-in MCPs on this node'
        or 'no user MCPs on this node'
    end
    for position, row in ipairs(section.rows) do
      list.options[#list.options + 1] = {
        heading = position == 1 and section.heading or nil,
        label = row.label, hint = row.hint, page = link_of[row.key],
      }
    end
  end
  -- THE REASON FOR EVERY ROW THAT IS NOT CONNECTED (mission mcp-creation-is-boring, item 3): the row's two
  -- words are not enough to act on ("not reachable" was all avell's Colmeio Cloud said, for a missing header
  -- variable), and the detail used to be on the selected row's page only. One line per such row, under the
  -- count: its name, the reason and the next step - the same sentence the probe answered in the chat.
  for _, section in ipairs(plan.sections) do
    for _, row in ipairs(section.rows) do
      local reason = (not row.healthy) and type(row.entry) == 'table' and row.entry.reason or nil
      if type(reason) == 'table' then
        local since = tonumber(row.entry.since) and (' (probed ' .. M.age_phrase(row.entry.since) .. ' ago)') or ''
        -- Wrapped, never cut: the reason is the part of the row a reader acts on.
        for _, line in ipairs(balloon.wrap(string.format('%s: %s%s. next: %s', tostring(row.name), tostring(reason.why),
          since, tostring(reason.next)), balloon.WIDTH, '  ')) do lines[#lines + 1] = line end
      end
    end
  end
  for position, fold in ipairs(plan.folded) do
    -- The row is the words the brief asks for and nothing else: the count of what it hides is IN the label
    -- ("On other nodes - 2 hidden"), so a hint here would only be a second sentence on a list row.
    -- The FIRST folded row carries an empty heading: that is the blank row that sets the folds apart from
    -- the group above them, so "1 retired" and "On other nodes" do not read as connectors of this node
    -- (Fable, 24/11).
    list.options[#list.options + 1] = { label = fold.label, page = fold_page[fold.kind],
      heading = position == 1 and '' or nil }
  end
  return { command = '/mcp', captured_at = host.now and host.now() or os.time(), views = pages, view = view }
end

-- The list as text: the balloon's own rendering of its first page (a pipe gets this, and so does a snapshot).
function M.text(view, width)
  local set = M.views(view)
  return balloon.text({ set.views[1] }, width or balloon.WIDTH)
end

-- One connector as text: its page and the tools it offers, in the same rendering.
function M.detail_text(entry, width)
  local set = M.views({ connectors = { entry }, counts = { connectors = 1, here = 1, enabled = entry.enabled and 1 or 0,
    tools = entry.tool_count or 0 } })
  return balloon.text(set.views, width or balloon.WIDTH)
end

-- ---------------------------------------------------------------- add
--
-- `/mcp add` and `wa mcp add`: a person's add, through the one owner (`mcp.add`). The ctx is the person's (no
-- `model` flag), so it may grant 'read'; everything else - the default approval, the refusals, the sentence - is
-- the owner's and the same as the model's door.
function M.add(ctx, args)
  local answer = mcp_module().add(args, ctx)
  audit(ctx, 'add', { connector = type(args) == 'table' and (args.name or args.id) or nil, where = 'this node',
    ok = answer.ok == true, error = answer.error, state = answer.state,
    tools = type(answer.tools) == 'table' and #answer.tools or nil, by = type(ctx) == 'table' and ctx.user_id or nil })
  return answer
end

-- ---------------------------------------------------------------- reconnect
--
-- "Reconnect" is the registry's own `probe`: read the tool list again and cache it. A stale connector
-- (its tool list moved under an approved set) is fixed by this and nothing else, which is why it is the
-- first action on the detail page. A peer connector is probed on the node that runs it - this node cannot
-- start a process there - and says so instead of pretending.
function M.probe(ctx, key, opts)
  opts = opts or {}
  local view = M.list(ctx, opts)
  local entry = M.find(view, key)
  if not entry then return { ok = false, error = 'unknown_connector', key = tostring(key) } end
  if entry.scope == 'built-in' then
    return { ok = false, error = 'built_in_service', connector = entry.key, effect = 'none',
      note = tostring(entry.name) .. ' is built in and has no probe: its surface is there whenever the '
        .. 'component runs on ' .. tostring(entry.node) }
  end
  if entry.scope ~= 'local' then
    return { ok = false, error = 'connector_probe_remote', connector = entry.key, where = entry.where,
      effect = 'none', note = 'a connector is probed on the node that runs it: run /mcp there, from that node' }
  end
  -- The revision this view read, as `toggle` sends it: without one the registry's CAS refused EVERY probe from
  -- here (`mcp_store_revision_changed ... revision nil`), so the one next step every refusal names - `/mcp <key>
  -- probe`, the Reconnect option - could not run (measured on main 051601e2c, 03/12).
  local answer = mcp_module().control({ action = 'probe', id = entry.id,
    expected_revision = tonumber(opts.expected_revision) or view.revision }, ctx)
  audit(ctx, 'probe', { connector = entry.key, where = 'this node', ok = answer.ok == true,
    error = answer.error, tools = type(answer.tools) == 'table' and #answer.tools or nil })
  local after = M.inspect(ctx, entry.key, opts)
  return { ok = answer.ok == true, action = 'probe', connector = entry.key, where = 'this node',
    error = answer.error, tools = type(answer.tools) == 'table' and #answer.tools or nil,
    -- The reason and the next step (`mcp.reason`), so `/mcp <key> probe` in the chat says the same sentence
    -- the list shows: the refusal printer appends `note`.
    reason = answer.reason, next = answer.next,
    note = answer.ok ~= true and answer.reason and (tostring(answer.reason) .. '. next: ' .. tostring(answer.next)) or nil,
    connector_state = after.ok and after.connector or nil }
end

return M
