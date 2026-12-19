-- Creating a connector is one act, and a connector that is not connected says why (mission
-- mcp-creation-is-boring, items 2 and 3; Victor 03/12: "creating a mcp should be boring ... a reliable /mcp
-- creation", after avell's Colmeio Cloud sat as "! not reachable" for a day while its real fault was a header
-- variable the node did not have).
--
-- What this row pins:
--   1. `mcp.reason` - the ONE owner of "why not connected, and the next step" - turns each failure a probe
--      really produces into its own words: needs token (naming the variable), not reachable (with the
--      system's own cause), exited N (with the first stderr line), no program, not MCP, http N, timed out,
--      not probed, off - and nil for a connector that is on and passed.
--   2. the model's door (`mcp` put through tools.dispatch) PROBES at creation: a working stdio server is
--      answered "probed: 1 tool discovered, 1 approved", a failing one with the reason and the next step, and a
--      missing header variable is refused in preflight with the variable named and nothing sent.
--   3. /mcp's list (and `wa mcp list`, the same page) says the reason for EVERY row that is not connected, and
--      the row's two words are the reason's, not a bare "not reachable".
--   4. `/mcp <key> probe` runs: on main it sent no expected_revision and the registry refused every one
--      (`mcp_store_revision_changed ... revision nil`), so the next step every refusal names could not run.
-- Run it with the tree's binary and a scratch home:
--   WASM_AGENT_HOME=<scratch> WASM_AGENT_LUA_ROOT=$PWD WA_SCRIPT=scripts/test-mcp-creation-reason.lua wa --db <scratch>/t.db
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason_refused = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason_refused then error('this test refuses to run (' .. reason_refused .. ')') end

local json = dofile('lua/vendor/json.lua')
assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok)
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local mcp = dofile('lua/core/mcp.lua')
local command = dofile('lua/core/mcp_command.lua')
local checks, failed = 0, 0
local function check(ok, label) checks = checks + 1; if not ok then failed = failed + 1; print('FAIL ' .. label) end end
local function has(text, needle) return tostring(text or ''):find(needle, 1, true) ~= nil end

-- ---------------------------------------------------------------- 1. the reason, from each real failure shape
local http = { id = 'h', transport = 'http', url = 'http://127.0.0.1:9/mcp', tools = { x = 'read' } }
local stdio = { id = 's', transport = 'stdio', program = '/usr/bin/node', args = { '/srv/s.mjs' }, tools = { x = 'read' } }
local function reason(definition, probe, extra)
  local row = { definition = definition, probe = probe, enabled = false }
  for key, value in pairs(extra or {}) do row[key] = value end
  return mcp.reason(row)
end
local cases = {
  { 'a header variable the node lacks', reason({ id = 'c', transport = 'http', url = 'https://cloud.example/mcp',
      headers = { Authorization = 'WA_ROW_NEVER_SET_HEADER' }, tools = { x = 'read' } },
      { ok = false, error = 'missing_environment_reference', phase = 'preflight', cause = 'missing:WA_ROW_NEVER_SET_HEADER' }),
    'needs token', { 'header Authorization reads WA_ROW_NEVER_SET_HEADER', 'nothing was sent to cloud.example:443' } },
  { 'a refused connection', reason(http, { ok = false, error = 'fetch failed', cause = 'ECONNREFUSED 127.0.0.1:9' }),
    'not reachable', { 'could not connect to 127.0.0.1:9 (ECONNREFUSED 127.0.0.1:9)', '/mcp h probe' } },
  { 'a 401', reason(http, { ok = false, error = 'mcp_http_401' }), 'needs token', { 'answered 401' } },
  { 'a server that exits', reason(stdio, { ok = false, error = 'mcp_stdio_eof', phase = 'initialize', server_exit_code = 1,
      server_stderr_tail = 'boom: config missing\nmore' }), 'exited 1', { 'exited 1 before answering initialize; its stderr is on the connector\'s page' } },
  { 'a program that is not there', reason(stdio, { ok = false, error = 'mcp_cleanup_failed:spawn /srv/x ENOENT', server_exit_code = -2 }),
    'no program', { 'was not found on this node' } },
  { 'a page that is not MCP', reason(http, { ok = false, error = 'unsupported_mcp_content_type' }), 'not MCP', { 'not as an MCP server' } },
  { 'another HTTP status', reason(http, { ok = false, error = 'mcp_http_502' }), 'http 502', { 'answered HTTP 502' } },
  { 'a probe that never settled', reason(http, { ok = false, error = 'mcp_operation_unsettled' }), 'timed out', { 'did not finish' } },
  { 'never probed', reason(http, nil), 'not probed', { 'never probed' } },
  { 'passed but off', reason(http, { ok = true, tools = { { name = 'x' } } }), 'disabled', { '1 tool discovered, 1 approved', '/mcp h on' } },
  { 'an unknown code is said as it is', reason(http, { ok = false, error = 'mcp_something_new' }), 'failed', { 'mcp_something_new' } },
}
for _, case in ipairs(cases) do
  local label, got, word, phrases = case[1], case[2], case[3], case[4]
  check(type(got) == 'table' and got.word == word, label .. ': the word is ' .. word .. ' (got ' .. json.encode(got) .. ')')
  for _, phrase in ipairs(phrases) do check(got and (has(got.why, phrase) or has(got.next, phrase)), label .. ': says "' .. phrase .. '": ' .. json.encode(got)) end
  check(got and type(got.next) == 'string' and got.next ~= '', label .. ': names a next step')
end
check(mcp.reason({ definition = http, enabled = true, probe = { ok = true, tools = {} } }) == nil, 'a connected connector has no reason')
check((reason(http, { ok = false, error = 'fetch failed' }) or {}).word ~= 'needs token', 'a connection failure is never called a credential')
-- 3a (mission connector-token-via-vault, 13/12): the sentence names the PROCESS that lacks the variable. Each `wa`
-- process reads ~/.wasm-agent/env once, at start; on avell two open chats said "needs token" while the node had the
-- header, and the old next step sent the reader to restart wa-serve - the process that already had it.
do
  local cloud = { id = 'c', transport = 'http', url = 'https://cloud.example/mcp', headers = { Authorization = 'WA_ROW_NEVER_SET_HEADER' }, tools = { x = 'read' } }
  local failed_probe = { ok = false, error = 'missing_environment_reference', phase = 'preflight', cause = 'missing:WA_ROW_NEVER_SET_HEADER' }
  local saved = rawget(_G, '__wa_process_role')
  rawset(_G, '__wa_process_role', nil)
  local in_chat = reason(cloud, failed_probe) or {}
  rawset(_G, '__wa_process_role', 'node')
  local in_node = reason(cloud, failed_probe) or {}
  rawset(_G, '__wa_process_role', saved)
  check(has(in_chat.why, "which this chat's process does not have") and has(in_chat.next, 'start a fresh chat')
    and not has(in_chat.next, 'restart wa serve'), 'in a chat the reason names the chat and a fresh start: ' .. json.encode(in_chat))
  check(has(in_node.why, "which the node's process (wa serve) does not have") and has(in_node.next, 'restart wa serve')
    and not has(in_node.next, 'fresh chat'), 'in the node the reason names the node and its restart: ' .. json.encode(in_node))
  check(has(in_chat.next, '/mcp c probe') and has(in_node.next, '/mcp c probe'), 'both end in the probe')
end

-- ---------------------------------------------------------------- 2. creation probes (the model's door)
local home = host.paths().home
local stub = home .. '/row-stub-stdio.mjs'
assert(host.write_file(stub, table.concat({
  "import readline from 'node:readline';",
  "const rl=readline.createInterface({input:process.stdin});const send=o=>process.stdout.write(JSON.stringify(o)+'\\n');",
  "rl.on('line',l=>{let m;try{m=JSON.parse(l)}catch{return}if(m.id===undefined)return;",
  " if(m.method==='initialize')return send({jsonrpc:'2.0',id:m.id,result:{protocolVersion:m.params.protocolVersion,capabilities:{tools:{}},serverInfo:{name:'row',version:'1'}}});",
  " if(m.method==='tools/list')return send({jsonrpc:'2.0',id:m.id,result:{tools:[{name:'echo',description:'echo',inputSchema:{type:'object',properties:{text:{type:'string'}}}}]}});",
  " if(m.method==='tools/call')return send({jsonrpc:'2.0',id:m.id,result:{content:[{type:'text',text:'row:'+m.params.arguments.text}]}});",
  " send({jsonrpc:'2.0',id:m.id,error:{code:-32601,message:'no'}});});",
}, '\n')))
local node = mcp.node_program()
local ctx = { user_id = 'master', session_id = 'row-mcp-creation' }
local function dispatch(name, args) return tools.dispatch(memory, name, args, 'master', ctx) end
local function put(definition) return dispatch('mcp', { action = 'put', definition = definition, expected_revision = mcp.inventory().revision }) end

-- A MODEL cannot grant 'read' (Fable's ruling 1, C3.1): the tier the tool-call gate never asks about is a person's
-- grant. On main this put was written, and the enable below made echo ungated.
local read_put = put({ id = 'readput', transport = 'stdio', program = node, args = { stub }, tools = { echo = 'read' } })
check(read_put.ok == false and read_put.error == 'mcp_read_needs_user_door' and has(read_put.note, 'echo stays write-gated'),
  'a model put granting read is refused with the sentence: ' .. json.encode(read_put):sub(1, 300))
local readput_row = false
for _, server in ipairs(mcp.inventory().servers) do if server.id == 'readput' then readput_row = true end end
check(not readput_row, 'and nothing was written')
local good = put({ id = 'good', name = 'Good', transport = 'stdio', program = node, args = { stub }, tools = { echo = 'write' } })
check(good.ok == true and good.enabled == false, 'a working server is written, still disabled: ' .. json.encode(good):sub(1, 300))
check(type(good.probe) == 'table' and good.probe.ok == true and good.probe.discovered == 1 and good.probe.approved == 1,
  'and probed at creation: 1 discovered, 1 approved: ' .. json.encode(good.probe))
check(has(good.note, 'probed: 1 tool discovered, 1 approved') and has(good.note, '/mcp good on'), 'the answer says so and names the next step: ' .. tostring(good.note))
local on = dispatch('mcp', { action = 'enable', id = 'good', expected_revision = mcp.inventory().revision })
check(on.ok == true, 'enable needs no second probe: ' .. json.encode(on):sub(1, 200))
local called
for _, schema in ipairs(mcp.schemas()) do
  if schema['function'].name:find('^mcp_good_echo') then called = dispatch(schema['function'].name, { text = 'hi' }) end
end
check(type(called) == 'table' and called.ok == true and has(json.encode(called.result), 'row:hi'), 'and its tool answers in the same process: ' .. json.encode(called):sub(1, 200))

local exits = put({ id = 'exits', transport = 'stdio', program = node, args = { '-e', 'console.error("row: config missing DATABASE_URL=postgres://row-user:row-pass@db/x");process.exit(1)' }, tools = { x = 'write' } })
check(exits.ok == true and exits.state_word == 'exited 1' and has(exits.reason, 'row: config missing'),
  'a server that exits is answered with its exit and its stderr line: ' .. json.encode(exits):sub(1, 400))
check(has(exits.note, 'Next:'), 'and the next step, in the same answer: ' .. tostring(exits.note))

local token = put({ id = 'token', transport = 'http', url = 'http://127.0.0.1:9/mcp', headers = { Authorization = 'WA_ROW_NEVER_SET_HEADER' }, tools = { x = 'write' } })
check(token.state_word == 'needs token' and has(token.reason, 'WA_ROW_NEVER_SET_HEADER') and has(token.reason, 'nothing was sent'),
  'a header variable the node lacks is named, and nothing is sent: ' .. json.encode(token):sub(1, 400))
check(type(token.probe) == 'table' and token.probe.error == 'missing_environment_reference', 'the code is unchanged: ' .. json.encode(token.probe))

-- ---------------------------------------------------------------- 3. the list says why, for every row not connected
local view = command.list({ role = 'master' }, { cache_only = true })
local set = command.views(view, { list_only = true })
local text = table.concat(set.views[1].lines, '\n')
local hints = {}
for _, option in ipairs(set.views[1].options) do hints[#hints + 1] = tostring(option.label) .. ' = ' .. tostring(option.hint) end
local hint_text = table.concat(hints, '\n')
check(has(hint_text, 'exits = exited 1') and has(hint_text, 'token = needs token'), 'each row carries the reason\'s two words: ' .. hint_text)
check(not has(hint_text, 'not reachable'), 'and no row says "not reachable" for a fault that is not a connection: ' .. hint_text)
check(has(text, 'exits: ') and has(text, 'its stderr is on the') and has(text, 'token: ') and has(text, 'WA_ROW_NEVER_SET_HEADER'),
  'the list says why for every row that is not connected: ' .. text)
-- THE STDERR LINE STAYS OFF THE LIST (Fable 03/12): the list is the screen that gets shared, and redaction only knows
-- the secrets it was told about. A program printing its DATABASE_URL shows it on its page, never on a list.
check(not has(text, 'DATABASE_URL') and not has(text, 'row: config missing') and not has(hint_text, 'DATABASE_URL'),
  'and a failed program\'s stderr line is not on the list: ' .. text)
local page_text = ''
for _, page in ipairs(command.views(view, {}).views or {}) do
  local body = table.concat(page.lines or {}, '\n')
  if has(body, 'why: ') and has(body, 'exited 1') then page_text = body end
end
check(has(page_text, 'row: config missing DATABASE_URL='), 'and it is on the connector\'s own page: ' .. page_text:sub(1, 400))
check(not has(text, 'Good: '), 'and nothing for the one that is: ' .. text)

-- ---------------------------------------------------------------- 4. /mcp <key> probe runs
local again = command.probe({ role = 'master' }, 'exits', {})
check(again.error ~= 'mcp_store_revision_changed', '/mcp <key> probe is not refused by the registry\'s revision check: ' .. json.encode(again):sub(1, 300))
check(has(again.note, 'row: config missing') and has(again.note, 'next:'), 'and its refusal is the same sentence the list shows: ' .. tostring(again.note))

-- ---------------------------------------------------------------- 5. a put meets the probe's workspace gate
-- A put PROBES at creation, so in a session whose workspace is required it is refused exactly as a probe is
-- (security-lane read 03/12: on main a probe was refused there and a put was not; creation would have launched one).
local bound = { session_workspace = function() return { required = true, state = 'allocated', worktree = '/nonexistent' } end }
local probe_bound = tools.dispatch(bound, 'mcp', { action = 'probe', id = 'exits' }, 'master', ctx) or {}
local put_bound = tools.dispatch(bound, 'mcp', { action = 'put', definition = { id = 'bound-put', transport = 'stdio', program = node, args = { stub }, tools = { echo = 'write' } }, expected_revision = mcp.inventory().revision }, 'master', ctx) or {}
check(probe_bound.error == 'workspace_execution_context_unsupported', 'a probe in a required-workspace session is refused: ' .. tostring(probe_bound.error))
check(put_bound.error == probe_bound.error, 'and a put there is refused the same way, before it creates or probes: ' .. tostring(put_bound.error))

if failed > 0 then print(string.format('mcp-creation-reason FAILED %d of %d checks', failed, checks)); os.exit(1) end
print(string.format('mcp-creation-reason ok (%d checks)', checks))
