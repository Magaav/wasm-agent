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
local function terminal(argv) lines = {}; return cli.run_cli(argv, { print = collect }) end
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

-- ---------------------------------------------------------------- 4a. an existing name is refused
local again = model_add({ name = 'stub', command = { node, stub } })
check(again.ok == false and again.error == 'mcp_connector_exists' and has(again.note, 'stub is already a connector'), 'an existing name is refused: ' .. short(again))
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

local person = terminal({ 'add', 'stub', node, stub, '--read', 'echo' })
check(person.ok == true and has(person.note, 'stub: on, 2 tools (1 read, 1 write-gated)'), 'a person\'s door may grant read: ' .. short(person))
check(mcp.is_read(mcp.namespace('stub', 'echo')) and not mcp.is_read(mcp.namespace('stub', 'shout')), 'echo is read, shout stays write')
drop('stub')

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

if failed > 0 then print(string.format('mcp-add FAILED %d of %d checks', failed, checks)); os.exit(1) end
print(string.format('mcp-add ok (%d checks)', checks))
