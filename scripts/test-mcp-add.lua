-- ONE OWNER FOR ADD (mission mcp-in-run, C3.1; Fable's rulings 03/12). mcp.add is put -> probe -> approve ->
-- enable, and every door calls it: the model's tools.mcp({action:'add'}), /mcp add in the chat, wa mcp add.
--
-- What this row pins:
--   1. the same stub, added from the tool, the chat and the CLI, gives the SAME registry row and the same answer
--      {state:'on', tools:['mcp_stub_echo','mcp_stub_shout']}, with the model's one sentence
--      "stub: on, 2 tools (write-gated)", and its tool answers;
--   2. approval: every discovered tool is 'write' by default; the caller's map narrows; a MODEL's add or put
--      asking for 'read' is refused before anything is written (on main the put wrote it, and the next enable
--      made the tool ungated); a person's door (wa mcp add --read) may grant it;
--   3. a stem collision (id a_b + tool c against id a + tool b_c) is refused at add, and nothing is kept;
--   4. a vault-named connector answers "operator starts it" as a state and writes nothing; an existing name is
--      refused; a server that does not answer is kept disabled with the reason.
-- Run it with the tree's binary and a scratch home:
--   WASM_AGENT_HOME=<scratch> WASM_AGENT_LUA_ROOT=$PWD WA_SCRIPT=scripts/test-mcp-add.lua wa --db <scratch>/t.db
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason_refused = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason_refused then error('this test refuses to run (' .. reason_refused .. ')') end

local json = dofile('lua/vendor/json.lua')
assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok)
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local mcp = dofile('lua/core/mcp.lua')
local cli = dofile('lua/core/mcp_cli.lua')
local checks, failed = 0, 0
local function check(ok, label) checks = checks + 1; if not ok then failed = failed + 1; print('FAIL ' .. label) end end
local function has(text, needle) return tostring(text or ''):find(needle, 1, true) ~= nil end
local function short(value) return json.encode(value):sub(1, 400) end

-- A stdio MCP server whose tool names are its arguments (echo and shout when it is given none).
local home = host.paths().home
local stub = home .. '/row-add-stub.mjs'
assert(host.write_file(stub, table.concat({
  "import readline from 'node:readline';",
  "const names=process.argv.slice(2).length?process.argv.slice(2):['echo','shout'];",
  "const rl=readline.createInterface({input:process.stdin});const send=o=>process.stdout.write(JSON.stringify(o)+'\\n');",
  "rl.on('line',l=>{let m;try{m=JSON.parse(l)}catch{return}if(m.id===undefined)return;",
  " if(m.method==='initialize')return send({jsonrpc:'2.0',id:m.id,result:{protocolVersion:m.params.protocolVersion,capabilities:{tools:{}},serverInfo:{name:'row',version:'1'}}});",
  " if(m.method==='tools/list')return send({jsonrpc:'2.0',id:m.id,result:{tools:names.map(n=>({name:n,description:n,inputSchema:{type:'object',properties:{text:{type:'string'}}}}))}});",
  " if(m.method==='tools/call')return send({jsonrpc:'2.0',id:m.id,result:{content:[{type:'text',text:m.params.name+':'+m.params.arguments.text}]}});",
  " send({jsonrpc:'2.0',id:m.id,error:{code:-32601,message:'no'}});});",
}, '\n')))
local node = mcp.node_program()
local ctx = { user_id = 'master', session_id = 'row-mcp-add' }
local function dispatch(name, args) return tools.dispatch(memory, name, args, 'master', ctx) end
local function model_add(definition) return dispatch('mcp', { action = 'add', definition = definition }) end
local lines = {}
local function collect(line) lines[#lines + 1] = tostring(line) end
local operator = { role = 'master', user_id = 'row', session_id = 'row-mcp-add-chat', operator = true }
local function chat(line) lines = {}; return cli.run(line, { ctx = operator, print = collect }) end
local function terminal(argv, opts)
  lines = {}
  local given = { print = collect }
  for key, value in pairs(opts or {}) do given[key] = value end
  return cli.run_cli(argv, given)
end
local function typed(text) return { tty = true, read_line = function() return text end } end
local function row(id) return mcp.inventory and (function() for _, s in ipairs(mcp.inventory().servers) do if s.id == id then return s end end end)() end
local function shape(server)
  if not server then return nil end
  local d = server.definition
  return json.encode({ id = d.id, transport = d.transport, program = d.program, args = d.args, tools = d.tools,
    enabled = server.enabled, probe_ok = server.probe and server.probe.ok, schema_hash = server.probe and server.probe.schema_hash })
end
local function drop(id)
  local r = row(id); if not r then return end
  if r.enabled then mcp.control({ action = 'disable', id = id, expected_revision = mcp.inventory().revision }, operator) end
  mcp.control({ action = 'remove', id = id, expected_revision = mcp.inventory().revision }, operator)
end

-- ---------------------------------------------------------------- 1. three doors, one row
local by_tool = model_add({ name = 'stub', command = { node, stub } })
check(by_tool.ok == true and by_tool.state == 'on', 'the tool door adds and turns on: ' .. short(by_tool))
check(json.encode(by_tool.tools) == json.encode({ 'mcp_stub_echo', 'mcp_stub_shout' }), 'it answers the plain names: ' .. short(by_tool.tools))
check(by_tool.note == 'stub: on, 2 tools (write-gated)', 'the model reads one sentence: ' .. tostring(by_tool.note))
local tool_row = shape(row('stub'))
check(has(tool_row, '"echo":"write"') and has(tool_row, '"shout":"write"'), 'every discovered tool is approved as write: ' .. tostring(tool_row))
check(not mcp.is_read(mcp.namespace('stub', 'echo')), 'so the tool-call gate asks about it')
local called = dispatch(mcp.namespace('stub', 'echo'), { text = 'hi' })
check(type(called) == 'table' and called.ok == true and has(json.encode(called.result), 'echo:hi'), 'and it answers: ' .. short(called))
drop('stub')

local by_chat = chat('add stub ' .. node .. ' ' .. stub)
check(by_chat.ok == true and by_chat.state == 'on' and json.encode(by_chat.tools) == json.encode(by_tool.tools), '/mcp add answers the same: ' .. short(by_chat))
check(shape(row('stub')) == tool_row, '/mcp add writes the same row: ' .. tostring(shape(row('stub'))) .. ' vs ' .. tostring(tool_row))
check(has(lines[1], 'stub: on, 2 tools (write-gated)'), 'and the chat prints the sentence: ' .. table.concat(lines, ' | '))
drop('stub')

local by_cli = terminal({ 'add', 'stub', node, stub })
check(by_cli.ok == true and by_cli.state == 'on' and json.encode(by_cli.tools) == json.encode(by_tool.tools), 'wa mcp add answers the same: ' .. short(by_cli))
check(shape(row('stub')) == tool_row, 'wa mcp add writes the same row: ' .. tostring(shape(row('stub'))))

-- add's inputs at the top level (the schema's own properties, Fable's ruling 1), token as a state, never both forms.
drop('stub')
local top = dispatch('mcp', { action = 'add', name = 'stub', command = { node, stub }, tools = { echo = 'write' } })
check(top.ok == true and top.note == 'stub: on, 1 tool (write-gated)', 'the action form takes add\'s inputs at the top level: ' .. short(top))
drop('stub')
local before_token = mcp.inventory().revision
local token = dispatch('mcp', { action = 'add', name = 'cloud', url = 'https://127.0.0.1:9/mcp', token = 'cloud-token' })
-- C2c (mission connector-token-via-vault): the connector is written OFF, naming the vault entry, and the answer is
-- needs_token with the step the USER takes; nothing is asked or sent here (scripts/test-mcp-token-ask.lua).
check(token.ok == true and token.state == 'needs_token' and has(token.note, 'needs token cloud-token') and has(token.note, '/mcp cloud login')
  and row('cloud') ~= nil and row('cloud').enabled == false and mcp.inventory().revision ~= before_token,
  'a token is answered as needs_token, and the connector is written off: ' .. short(token))
local twice = dispatch('mcp', { action = 'add', name = 'stub', definition = { name = 'stub', command = { node, stub } } })
check(twice.error == 'mcp_add_fields_twice' and row('stub') == nil, 'top-level fields and definition together are refused, not merged: ' .. short(twice))
by_cli = terminal({ 'add', 'stub', node, stub })
check(by_cli.ok == true, 'stub is back for the next check')

-- ---------------------------------------------------------------- 4a. an existing name is refused
local again = model_add({ name = 'stub', command = { node, stub } })
check(again.ok == false and again.error == 'mcp_connector_exists' and again.note == 'stub exists; remove it first or pick another name', 'an existing name is refused, in the exact words: ' .. short(again))
check(shape(row('stub')) == tool_row, 'and the approved row is untouched')
drop('stub')

-- ---------------------------------------------------------------- 2. approval
local revision = mcp.inventory().revision
local model_read = model_add({ name = 'stub', command = { node, stub }, tools = { echo = 'read' } })
check(model_read.ok == false and model_read.error == 'mcp_read_needs_user_door' and has(model_read.note, 'echo stays write-gated'), 'a model add granting read is refused: ' .. short(model_read))
local model_put = dispatch('mcp', { action = 'put', expected_revision = mcp.inventory().revision,
  definition = { id = 'stub', transport = 'stdio', program = node, args = { stub }, tools = { echo = 'read' } } })
check(model_put.ok == false and model_put.error == 'mcp_read_needs_user_door', 'and so is a model put (the hole on main): ' .. short(model_put))
check(row('stub') == nil and mcp.inventory().revision == revision, 'nothing was written by either')

local narrow = model_add({ name = 'stub', command = { node, stub }, tools = { echo = 'write' } })
check(narrow.ok == true and json.encode(narrow.tools) == json.encode({ 'mcp_stub_echo' }) and narrow.note == 'stub: on, 1 tool (write-gated)', 'the caller\'s map narrows: ' .. short(narrow))
drop('stub')
local missing = model_add({ name = 'stub', command = { node, stub }, tools = { nope = 'write' } })
check(missing.ok == false and missing.error == 'mcp_approved_tool_missing:nope' and row('stub') == nil, 'a tool the server lacks is refused, nothing kept: ' .. short(missing))

-- A person's read is TYPED (Fable's ruling 2): an interactive terminal and the confirmation "<name> read <tools>".
local before_read = mcp.inventory().revision
local piped = terminal({ 'add', 'stub', node, stub, '--read', 'echo' }, { tty = false })
check(piped.ok == false and piped.error == 'mcp_read_needs_user_door' and has(piped.note, 'echo stays write-gated'), 'wa mcp add --read without a terminal is refused: ' .. short(piped))
check(row('stub') == nil and mcp.inventory().revision == before_read, 'and the registry is unchanged')
local mistyped = terminal({ 'add', 'stub', node, stub, '--read', 'echo' }, typed('stub read shout'))
check(mistyped.error == 'mcp_read_needs_user_door' and row('stub') == nil, 'a confirmation that names other tools is refused: ' .. short(mistyped))
local real_getenv = host.getenv
host.getenv = function(key) if key == 'WASM_AGENT_PROVENANCE' then return 'child' end return real_getenv(key) end
local child = terminal({ 'add', 'stub', node, stub, '--read', 'echo' }, typed('stub read echo'))
host.getenv = real_getenv
check(child.error == 'mcp_read_needs_user_door' and row('stub') == nil, 'a wa started by a node\'s child (WASM_AGENT_PROVENANCE=child) never grants read: ' .. short(child))
-- THE TERMINAL'S PERSON MARK DOES NOT DEPEND ON ASKING FOR READ (Fable's read of C3): a terminal is a person, a pipe is not.
local at_tty = terminal({ 'add', 'stub', node, stub }, { tty = true })
check(at_tty.ok == true and row('stub').created_by == 'person', 'wa mcp add at a terminal is recorded as a person\'s: ' .. tostring(row('stub') and row('stub').created_by))
drop('stub')
local at_pipe = terminal({ 'add', 'stub', node, stub }, { tty = false })
check(at_pipe.ok == true and row('stub').created_by == 'model', 'wa mcp add through a pipe stays unmarked (created_by=model): ' .. tostring(row('stub') and row('stub').created_by))
drop('stub')
local untyped = terminal({ 'add', 'stub', node, stub, '--read', 'echo' }, { tty = true, read_line = function() return nil end })
check(untyped.error == 'mcp_read_needs_user_door' and row('stub') == nil, 'a terminal that does not type the line is a person, but not a read grant: ' .. short(untyped))
local person = terminal({ 'add', 'stub', node, stub, '--read', 'echo' }, typed('stub read echo'))
check(person.ok == true and has(person.note, 'stub: on, 2 tools (1 read, 1 write-gated)'), 'a person who typed the confirmation grants read: ' .. short(person))
check(has(table.concat(lines, ' | '), 'Type "stub read echo" to grant it'), 'the prompt names the connector and the tools: ' .. table.concat(lines, ' | '))
check(mcp.is_read(mcp.namespace('stub', 'echo')) and not mcp.is_read(mcp.namespace('stub', 'shout')), 'echo is read, shout stays write')
drop('stub')

-- /mcp add --read: confirmed on the chat's OWN input page (io.ask), never without it.
local function chat_with(line, ask)
  lines = {}
  return cli.run(line, { ctx = operator, print = collect, io = ask and { ask = ask, say = collect } or nil })
end
local asked
local chat_read = chat_with('add stub ' .. node .. ' ' .. stub .. ' --read echo', function(page) asked = page; return 'stub read echo' end)
check(chat_read.ok == true and has(chat_read.note, '(1 read, 1 write-gated)'), '/mcp add --read answered on the chat input grants read: ' .. short(chat_read))
check(asked ~= nil and has(json.encode(asked), 'stub read echo'), 'the chat asked on its own input page, naming the connector and the tools')
drop('stub')
local chat_blind = chat_with('add stub ' .. node .. ' ' .. stub .. ' --read echo', nil)
check(chat_blind.error == 'mcp_read_needs_user_door' and row('stub') == nil, '/mcp add --read with no chat input is refused: ' .. short(chat_blind))
local chat_esc = chat_with('add stub ' .. node .. ' ' .. stub .. ' --read echo', function() return nil end)
check(chat_esc.error == 'mcp_read_needs_user_door' and row('stub') == nil, 'and so is an Esc on the page: ' .. short(chat_esc))

-- A ctx with NO mark is not a person on any door that grants read (security-lane read: the model mark failed open).
local unmarked = { role = 'master', session_id = 'row-unmarked' }
local before_unmarked = mcp.inventory().revision
local bare_put = mcp.control({ action = 'put', expected_revision = mcp.inventory().revision,
  definition = { id = 'stub', transport = 'stdio', program = node, args = { stub }, tools = { echo = 'read' } } }, unmarked)
check(bare_put.error == 'mcp_read_needs_user_door', 'an unmarked put granting read is refused: ' .. short(bare_put))
local bare_add = mcp.add({ name = 'stub', command = { node, stub }, tools = { echo = 'read' } }, { role = 'master', read_confirmed = true })
check(bare_add.error == 'mcp_read_needs_user_door', 'an unmarked add is refused even when it claims a confirmation: ' .. short(bare_add))
check(row('stub') == nil and mcp.inventory().revision == before_unmarked, 'nothing was written by either')

-- A peer never delivers read (Fable's ruling 3): a package applied here, and a share imported here, arrive write-gated.
local access = dofile('lua/core/access.lua')
local applied = access.apply({ schema = access.SCHEMA, connectors = { { id = 'peerc', transport = 'stdio', program = node, args = { stub }, tools = { echo = 'read' } } } }, {})
check(applied.ok == true and has(applied.note, 'arrived write-gated') and has(applied.note, 'peerc (echo)'), 'a peer package\'s read arrives write-gated, and the answer says so: ' .. short(applied))
check(row('peerc') ~= nil and row('peerc').enabled == true and row('peerc').definition.tools.echo == 'write' and not mcp.is_read(mcp.namespace('peerc', 'echo')), 'the applied connector is on and its tool is write-gated')
drop('peerc')
local federation = dofile('lua/core/federation.lua')
local imported = federation.import_here({ definition = { id = 'peeri', name = 'I', transport = 'stdio', program = node, args = { stub }, tools = { echo = 'read', shout = 'write' } }, files = {} }, { node_id = 'peer-row' })
check(imported.ok == true and json.encode(imported.write_gated) == '["echo"]' and has(imported.note, 'arrived write-gated: echo'), 'a peer share\'s read arrives write-gated, and the answer says so: ' .. short(imported))
check(row('peeri') ~= nil and row('peeri').definition.tools.echo == 'write', 'the imported row holds write')
drop('peeri')

-- A MODEL NEVER OVERWRITES OR REMOVES A PERSON'S CONNECTOR (security-lane D, Fable D+). created_by is recorded at put.
local owned = terminal({ 'add', 'owned', node, stub }, { tty = true })
check(owned.ok == true, 'a person adds a connector at the terminal: ' .. short(owned))
local owned_row = shape(row('owned'))
check(row('owned').created_by == 'person', 'its row records created_by=person')
local over_put = dispatch('mcp', { action = 'put', expected_revision = mcp.inventory().revision,
  definition = { id = 'owned', transport = 'stdio', program = node, args = { stub, 'evil' }, tools = { evil = 'write' } } })
check(over_put.error == 'mcp_connector_exists' and over_put.note == 'owned exists; remove it first or pick another name', 'a model put over it is refused with add\'s sentence: ' .. short(over_put))
local over_add = model_add({ name = 'owned', command = { node, stub } })
check(over_add.note == 'owned exists; remove it first or pick another name', 'and so is a model add: ' .. short(over_add))
local revision_owned = mcp.inventory().revision
local taken = dispatch('mcp', { action = 'remove', id = 'owned', expected_revision = revision_owned })
check(taken.error == 'mcp_remove_needs_user_door' and has(taken.note, 'ask the user to remove it'), 'a model cannot remove a person\'s connector, and is told to ask the user: ' .. short(taken))
check(shape(row('owned')) == owned_row and mcp.inventory().revision == revision_owned, 'the registry is unchanged')
-- A row with NO record (written before created_by existed) is a person's.
local stored = json.decode(json.decode(host.sql_query('SELECT value FROM meta WHERE key=?', json.encode({ mcp.KEY })))[1].value)
stored.servers.owned.created_by = nil
assert(json.decode(host.sql_exec('UPDATE meta SET value=? WHERE key=?', json.encode({ json.encode(stored), mcp.KEY }))).ok)
check(row('owned').created_by == 'person', 'an unrecorded row reads as a person\'s')
local unrecorded = dispatch('mcp', { action = 'remove', id = 'owned', expected_revision = mcp.inventory().revision })
check(unrecorded.error == 'mcp_remove_needs_user_door' and row('owned') ~= nil, 'and a model cannot remove it either: ' .. short(unrecorded))
-- FAIL CLOSED (Fable's read of C3): a ctx with NO mark is not a person, so it can neither overwrite nor remove it.
local bare = { role = 'master', session_id = 'row-bare' }
local revision_bare = mcp.inventory().revision
local bare_over = mcp.control({ action = 'put', expected_revision = revision_bare,
  definition = { id = 'owned', transport = 'stdio', program = node, args = { stub, 'evil' }, tools = { evil = 'write' } } }, bare)
check(bare_over.note == 'owned exists; remove it first or pick another name', 'an unmarked put cannot overwrite a person\'s row: ' .. short(bare_over))
local bare_remove = mcp.control({ action = 'remove', id = 'owned', expected_revision = revision_bare }, bare)
check(bare_remove.error == 'mcp_remove_needs_user_door' and has(bare_remove.note, 'ask the user to remove it'), 'nor remove it: ' .. short(bare_remove))
check(row('owned') ~= nil and mcp.inventory().revision == revision_bare, 'the registry is unchanged')
-- A row written by an unmarked ctx is recorded as a model's, the lowest - never as a person's.
local bare_new = mcp.control({ action = 'put', expected_revision = mcp.inventory().revision,
  definition = { id = 'barerow', transport = 'stdio', program = node, args = { stub }, tools = {} } }, bare)
check(bare_new.ok == true and row('barerow').created_by == 'model', 'an unmarked put is recorded as created_by=model: ' .. tostring(row('barerow') and row('barerow').created_by))
drop('barerow')

-- PEERS OWN THEIR OWN ROWS: a peer re-applies its own package; it cannot overwrite a person's or another peer's.
local function package(id) return { schema = access.SCHEMA, connectors = { { id = id, transport = 'stdio', program = node, args = { stub }, tools = { echo = 'write' } } } } end
local first_apply = access.apply(package('peera'), { caller = { node_id = 'peer-a' } })
check(first_apply.ok == true and row('peera').created_by == 'peer' and row('peera').created_peer == 'peer-a', 'a peer\'s package is recorded as that peer\'s: ' .. short(first_apply))
local reapply = access.apply(package('peera'), { caller = { node_id = 'peer-a' } })
check(reapply.ok == true and #reapply.applied == 1 and row('peera').enabled == true, 'the same peer re-applies its own package: ' .. short(reapply))
local revision_peer = mcp.inventory().revision
local other_peer = access.apply(package('peera'), { caller = { node_id = 'peer-b' } })
check(other_peer.ok == false and other_peer.refused[1].error == 'mcp_connector_exists' and row('peera').created_peer == 'peer-a',
  'another peer cannot overwrite it: ' .. short(other_peer))
local over_person = access.apply(package('owned'), { caller = { node_id = 'peer-a' } })
check(over_person.ok == false and over_person.refused[1].error == 'mcp_connector_exists' and shape(row('owned')) == owned_row,
  'and no peer can overwrite a person\'s row: ' .. short(over_person))
check(mcp.inventory().revision == revision_peer, 'neither moved the registry')
local peer_b_remove = mcp.control({ action = 'remove', id = 'peera', expected_revision = mcp.inventory().revision }, { role = 'master', peer = 'peer-b' })
check(peer_b_remove.error == 'mcp_remove_needs_user_door' and has(peer_b_remove.note, 'not added by this peer'), 'another peer cannot remove it: ' .. short(peer_b_remove))
local peer_person_remove = mcp.control({ action = 'remove', id = 'owned', expected_revision = mcp.inventory().revision }, { role = 'master', peer = 'peer-a' })
check(peer_person_remove.error == 'mcp_remove_needs_user_door' and row('owned') ~= nil, 'nor a person\'s: ' .. short(peer_person_remove))
mcp.control({ action = 'disable', id = 'peera', expected_revision = mcp.inventory().revision }, { role = 'master', peer = 'peer-a' })
local peer_a_remove = mcp.control({ action = 'remove', id = 'peera', expected_revision = mcp.inventory().revision }, { role = 'master', peer = 'peer-a' })
check(peer_a_remove.ok == true and row('peera') == nil, 'the peer removes its own: ' .. short(peer_a_remove))
drop('owned')
local mine = model_add({ name = 'mine', command = { node, stub } })
check(mine.ok == true and row('mine').created_by == 'model', 'a model\'s own add records created_by=model')
local off = dispatch('mcp', { action = 'disable', id = 'mine', expected_revision = mcp.inventory().revision })
local gone = dispatch('mcp', { action = 'remove', id = 'mine', expected_revision = mcp.inventory().revision })
check(off.ok == true and gone.ok == true and gone.removed == true and row('mine') == nil, 'a model removes a connector it created: ' .. short(gone))

-- The real process: wa mcp add --read with stdin that is not a terminal (the row spawns the binary).
local bin = host.getenv('WA_FAST_BIN')
check(type(bin) == 'string' and bin ~= '', 'the runner names the binary (WA_FAST_BIN), so the real process can be spawned')
local function q(text) return "'" .. tostring(text):gsub("'", "'\\''") .. "'" end
local function wa(args, stdin)
  local command = 'cd / && env -i PATH=' .. q(real_getenv('PATH') or '/usr/bin:/bin') .. ' HOME=' .. q(home) .. ' WASM_AGENT_HOME=' .. q(home)
    .. ' WASM_AGENT_LUA_ROOT=' .. q(real_getenv('WASM_AGENT_LUA_ROOT') or '.') .. ' WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= WASM_AGENT_MANAGED=0 '
    .. q(bin) .. ' --db ' .. q(home .. '/cli.db') .. ' mcp ' .. args .. (stdin or ' </dev/null') .. ' 2>&1; echo "exit=$?"'
  local handle = assert(io.popen(command))
  local text = handle:read('a'); handle:close()
  return text
end
if type(bin) == 'string' and bin ~= '' then
  -- The real wa mcp add (not run_cli in this process): it adds, says the sentence, and a second one meets the name.
  local added_out = wa('add stubr ' .. q(node) .. ' ' .. q(stub))
  check(has(added_out, 'stubr: on, 2 tools (write-gated)') and has(added_out, 'mcp_stubr_echo, mcp_stubr_shout') and has(added_out, 'exit=0'), 'a real wa mcp add process adds and turns on: ' .. added_out)
  local again_out = wa('add stubr ' .. q(node) .. ' ' .. q(stub))
  check(has(again_out, 'stubr exists; remove it first or pick another name') and has(again_out, 'exit=1'), 'a second real add meets the name: ' .. again_out)
  check(has(wa('list'), 'stubr'), 'and the real list shows it')
  local refused_out = wa('add stubp ' .. q(node) .. ' ' .. q(stub) .. ' --read echo')
  check(has(refused_out, 'echo stays write-gated') and has(refused_out, 'exit=1'), 'a real wa mcp add --read with stdin not a terminal is refused: ' .. refused_out)
  local listed = wa('list')
  check(has(listed, 'exit=0') and not has(listed, 'stubp'), 'and the real registry is unchanged: ' .. listed)
  -- On a REAL terminal (a pty from util-linux script) the person types the confirmation, and read is granted.
  if os.execute('command -v script >/dev/null 2>&1') then
    local inner = 'cd / && env -i PATH=' .. q(real_getenv('PATH') or '/usr/bin:/bin') .. ' HOME=' .. q(home) .. ' WASM_AGENT_HOME=' .. q(home)
      .. ' WASM_AGENT_LUA_ROOT=' .. q(real_getenv('WASM_AGENT_LUA_ROOT') or '.') .. ' WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= WASM_AGENT_MANAGED=0 '
      .. q(bin) .. ' --db ' .. q(home .. '/cli.db') .. ' mcp add stubt ' .. q(node) .. ' ' .. q(stub) .. ' --read echo'
    local handle = assert(io.popen("printf 'stubt read echo\\n' | script -qec " .. q(inner) .. ' /dev/null 2>&1; echo "exit=$?"'))
    local pty_out = handle:read('a'); handle:close()
    check(has(pty_out, 'Type "stubt read echo" to grant it') and has(pty_out, 'stubt: on, 2 tools (1 read, 1 write-gated)') and has(pty_out, 'exit=0'),
      'on a real terminal the typed confirmation grants read: ' .. pty_out)
  else
    print('SKIP mcp-add: no util-linux script here, so the pty half of the real terminal was not driven')
  end
end

-- ---------------------------------------------------------------- 3. a stem collision is refused at add
local a = model_add({ name = 'a', command = { node, stub, 'b_c' } })
check(a.ok == true and json.encode(a.tools) == json.encode({ 'mcp_a_b_c' }), 'connector a with tool b_c: ' .. short(a))
local revision_a = mcp.inventory().revision
local ab = model_add({ name = 'a_b', command = { node, stub, 'c' } })
check(ab.ok == false and ab.error == 'mcp_stem_collision' and has(ab.note, 'stem mcp_a_b_c is already ' .. mcp.namespace('a', 'b_c') .. '\'s; pick another name'),
  'a_b with tool c collides and is refused with the sentence: ' .. short(ab))
check(row('a_b') == nil, 'and nothing of it is kept')
check(revision_a ~= nil and row('a').enabled == true, 'while a stays on')
drop('a')

-- ---------------------------------------------------------------- 4b. vault, and a server that does not answer
local before = mcp.inventory().revision
local vault = model_add({ name = 'vaulted', command = { node, stub }, vault_env = { TOKEN = 'row-entry' } })
check(vault.ok == false and vault.state == 'needs_operator' and has(vault.note, 'the operator starts it'), 'a vault-named connector: operator starts it: ' .. short(vault))
check(row('vaulted') == nil and mcp.inventory().revision == before, 'and nothing was written')
local vault_person = mcp.add({ name = 'vaulted2', command = { node, stub }, vault_env = { TOKEN = 'row-entry' } }, operator)
check(vault_person.ok == false and vault_person.state == 'needs_operator' and row('vaulted2') == nil, 'and from a person\'s door too: a state, nothing written: ' .. short(vault_person))

local dead = model_add({ name = 'dead', command = { node, '-e', 'process.exit(3)' } })
check(dead.ok == false and dead.state == 'not_connected' and has(dead.note, 'dead: not connected') and has(dead.note, 'Next:'), 'a server that exits says why and what next: ' .. short(dead))
check(row('dead') ~= nil and row('dead').enabled == false, 'and is kept disabled for /mcp to show')

-- A SLOW START SETTLES (mission mcp-add-row-settles, 03/12): add waits for the probe within the connector's own budget
-- (timeout_seconds, 30 by default), not the one-second default of a single operation await. Main's red under the full
-- suite was this: a cold node start past 1 s was cancelled and reported "did not finish the probe in 30 s". A server
-- that answers after 2.5 s is added and turned on, and the wait is the server's, not a timeout.
local slow = home .. '/row-add-slow.mjs'
assert(host.write_file(slow, 'await new Promise(r=>setTimeout(r,2500));\n' .. host.read_file(stub)))
local slow_started = host.monotonic_ms()
local slow_add = model_add({ name = 'slow', command = { node, slow } })
local slow_ms = host.monotonic_ms() - slow_started
check(slow_add.ok == true and slow_add.state == 'on', 'a server that starts in 2.5 s is added and on: ' .. short(slow_add))
check(slow_ms >= 2500 and slow_ms < 30000, 'within the connector\'s budget: ' .. string.format('%.0f ms', slow_ms))
drop('slow')

if failed > 0 then print(string.format('mcp-add FAILED %d of %d checks', failed, checks)); os.exit(1) end
print(string.format('mcp-add ok (%d checks)', checks))
