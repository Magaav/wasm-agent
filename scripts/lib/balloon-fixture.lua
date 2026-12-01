-- The data every balloon snapshot is taken from: an MCP inventory and a provider state, with no node, no
-- registry and no clock in them.
--
-- Why a fixture instead of a real registry: a snapshot that changes with the machine it ran on is not a
-- snapshot. These four connectors cover the four things the list has to say - connected, from a peer,
-- failed with an error long enough to wrap, and a credential the far end refused - and the tool table
-- covers a schema (so "input: chat, limit" is measured, not assumed) and a tool nobody approved.
local M = {}

function M.mcp_view()
  return {
    ok = true, read_only = false, role = 'master', revision = 42, peers_at = 1762700000,
    -- Eight connectors: two built-in (the WhatsApp service and the shipped Gmail connector), four added on
    -- this node, two on peer nodes, one of them the retired row. Counted the way `mcp_command.list` counts.
    counts = { connectors = 8, services = 8, built_in = 2, mcp = 6, here = 6, from_peers = 2, enabled = 5, tools = 10 },
    note = 'A change applies to new sessions at once; sessions already running are told on their next turn '
      .. 'by the existing [session update] note, because the callable tool list is part of the frozen prefix.',
    connectors = {
      {
        key = 'whatsapp', id = 'whatsapp', name = 'WhatsApp', where = 'this node', scope = 'built-in',
        type = 'built-in', node = 'openclaw', node_phrase = 'account on openclaw', state_label = 'connected',
        count_phrase = '36 chats',
        transport = 'native', state = 'enabled', enabled = true, tool_count = 3, approved = 3, discovered = 3,
        -- No `revision`: a built-in service has no registry row, so the page must not print one.
        observed = 'probe ok 4 min ago',
        policy = { tier = 'mcp', approval = 'each tool is approved locally as read or write',
          note = 'Trusted executable code, not a sandbox.' },
        tools = {
          { name = 'mcp_whatsapp_read', approval = 'read', published = true,
            description = 'Read one WhatsApp chat newest-first, from the linked device journal.',
            schema = '{"type":"object","properties":{"chat":{"type":"string"},"limit":{"type":"integer"}}}' },
          { name = 'mcp_whatsapp_search', approval = 'read', published = true,
            description = 'Search the journal by text.', schema = '{"type":"object","properties":{"query":{"type":"string"}}}' },
          { name = 'mcp_whatsapp_send', approval = 'write', published = true,
            description = 'Send one message to one chat.', schema = '{"type":"object","properties":{"chat":{},"text":{}}}' },
        },
      },
      {
        key = 'openclaw:whatsapp_native', id = 'whatsapp_native', name = 'whatsapp_native', peer = 'openclaw',
        type = 'MCP', node = 'openclaw', node_phrase = 'on openclaw',
        where = 'openclaw', scope = 'peer', transport = 'native', state = 'enabled', enabled = true,
        -- The node's own state, as `mcp_command.peer_connector` carries it (`federation.peer_state`): the row
        -- is named after the node and says whether that node answers (mission peer-tools-say-where-they-live).
        peer_online = true, peer_state = { state = 'online', phrase = 'online' },
        tool_count = 1, approved = 1, discovered = 1, revision = 7,
        policy = { tier = 'mcp', managed_by = 'openclaw (lua/core/mcp.lua there)',
          approval = 'approved on openclaw as read or write; this node calls it through the fabric' },
        tools = {
          { name = 'peer_openclaw__read_newest', approval = 'read', published = true,
            description = 'MCP whatsapp_native / read_newest: read one chat', schema = '{}' },
        },
      },
      {
        key = 'native_reads', id = 'native_reads', name = 'Filesystem reads', where = 'this node', scope = 'local',
        -- `origin` is `mcp_command.origin_of`'s answer, carried on every row the registry produces: it runs a
        -- script this agent does not ship, so it was added on this node.
        origin = 'custom',
        type = 'MCP', node = 'this node', node_phrase = 'on this node',
        transport = 'stdio', state = 'failing', enabled = false, tool_count = 0, approved = 1, discovered = 0,
        revision = 42, error = 'probe failed: connect to /run/wasm-agent/mcp/native_reads.sock: connection refused '
          .. '(the component was rebuilt without its socket, so this node has no catalogue of its tools)',
        policy = { tier = 'mcp', approval = 'each tool is approved locally as read or write' },
        tools = {
          { name = 'mcp_native_reads_read_newest_x9f1', tool = 'read_newest', approval = 'read', published = false,
            description = '(approved, but the last probe did not list this tool)', schema = '{}',
            note = 'approved_but_not_discovered' },
        },
      },
      {
        key = 'gated', id = 'gated', name = 'Gated reports', where = 'this node', scope = 'local', transport = 'http',
        origin = 'custom',
        type = 'MCP', node = 'this node', node_phrase = 'on this node',
        state = 'disabled', enabled = false, tool_count = 0, approved = 0, discovered = 0, revision = 42,
        error = '401 unauthorized: the access token was rejected by the reports service', secret_env = { 'GATED_MCP_TOKEN' },
        policy = { tier = 'mcp', approval = 'each tool is approved locally as read or write' }, tools = {},
      },
      {
        -- A connector this agent SHIPS (origin_of finds a runtime script in its arguments): it belongs
        -- under "wasm-agent built-in MCPs", next to the built-in WhatsApp service.
        key = 'mcp-mail', id = 'mcp-mail', name = 'Gmail', where = 'this node', scope = 'local', origin = 'built-in',
        type = 'built-in MCP', node = 'this node', node_phrase = 'on this node', transport = 'stdio',
        state = 'enabled', enabled = true, tool_count = 2, approved = 2, discovered = 2, revision = 42,
        policy = { tier = 'mcp', approval = 'each tool is approved locally as read or write' },
        tools = {
          { name = 'mcp_mcp-mail_search_4d2a1b90', tool = 'search', approval = 'read', published = true,
            description = 'MCP mcp-mail / search: search one mailbox', schema = '{"type":"object","properties":{"q":{}}}' },
          { name = 'mcp_mcp-mail_send_7c9e0f11', tool = 'send', approval = 'write', published = true,
            description = 'MCP mcp-mail / send: send one message', schema = '{"type":"object","properties":{"to":{}}}' },
        },
      },
      {
        -- A row whose NAME is a whole sentence: the list keeps a name and cuts it (24/11).
        key = 'reports', id = 'reports', name = 'Quarterly reports from the accounting service on the intranet',
        where = 'this node', scope = 'local', origin = 'custom',
        type = 'MCP', node = 'this node', node_phrase = 'on this node', transport = 'stdio',
        state = 'enabled', enabled = true, tool_count = 3, approved = 3, discovered = 3, revision = 42,
        policy = { tier = 'mcp', approval = 'each tool is approved locally as read or write' },
        tools = {
          { name = 'mcp_reports_list_00000001', tool = 'list', approval = 'read', published = true,
            description = 'MCP reports / list: list one quarter', schema = '{"type":"object","properties":{}}' },
        },
      },
      {
        key = 'mail:whatsapp_native', id = 'whatsapp_native', name = 'whatsapp_native', peer = 'mail',
        type = 'MCP', node = 'mail', node_phrase = 'on mail', where = 'mail', scope = 'peer', transport = 'native',
        peer_online = true, peer_state = { state = 'online', phrase = 'online' },
        state = 'enabled', enabled = true, tool_count = 1, approved = 1, discovered = 1, revision = 3,
        policy = { tier = 'mcp', approval = 'approved on mail as read or write' },
        tools = {
          { name = 'peer_mail__read_newest', approval = 'read', published = true,
            description = 'MCP whatsapp_native / read_newest: read one chat', schema = '{}' },
        },
      },
      {
        -- A registry row whose program went (state 'retired' is what mcp_command computes for the
        -- WhatsApp family): folded under "1 retired", never one of the two groups.
        key = 'whatsapp_go:retired', id = 'whatsapp_go', name = 'WhatsApp Go connector (retired)', where = 'this node',
        scope = 'local', origin = 'custom', type = 'custom MCP', node = 'this node', node_phrase = 'on this node',
        transport = 'stdio', state = 'retired', enabled = false, tool_count = 0, approved = 1, discovered = 1,
        revision = 42, note = 'retired: the WhatsApp Go connector was removed on 11/11 and this row is what is left of it.',
        policy = { tier = 'mcp', approval = 'each tool is approved locally as read or write' },
        tools = {
          { name = 'mcp_whatsapp_go_read_11223344', tool = 'read', approval = 'read', published = false,
            description = '(approved, but the last probe did not list this tool)', schema = '{}',
            note = 'superseded_by_mcp_whatsapp' },
        },
      },
    },
  }
end

function M.provider_state()
  return {
    selected = 'opencode-go', revision = 12,
    providers = {
      { id = 'opencode-go', label = 'OpenCode Go', source = 'vault', configured = true, enabled = true,
        operator_url = 'https://vault.example/#vault=0f7d1b0a-0000-4000-8000-000000000000' },
      { id = 'openai-sub', label = 'ChatGPT subscription', source = 'vault', configured = false,
        operator_url = nil, error = { code = 'vault_status_unknown' } },
      { id = 'env', label = 'Environment key', source = 'legacy environment', configured = true, enabled = true },
    },
  }
end

return M
