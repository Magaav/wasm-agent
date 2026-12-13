-- The one ask for a connector token (C2c of mission mcp-creation-is-boring; mission connector-token-via-vault item 2).
-- HERMETIC, on the vault rows' harness (scripts/lib/mcp-vault-scratch.lua): its own wa_vault.py and MCP stub.
--
-- What it pins (Fable's rulings 03/12):
--   1. add with a token writes the connector OFF with vault_headers, asks nothing, sends nothing, and answers
--      needs_token with the destination host and who types the value (the user).
--   2. ruling 7: outside an interactive master chat (a --once, worker, peer or wake turn) /mcp login asks nothing
--      and answers needs_token and the next step.
--   3. at an interactive chat it asks EXACTLY ONCE, the page's first line is the destination host and who asked, the
--      second the header with its prefix (ruling 4); the value goes to wa-vault, the row records the generation, and
--      the answer is the probe's - "listed, N tools, on" once the client speaks the vault route.
--   4. Esc stores nothing; ruling 8: /mcp login does not write keys.lua for any connector.
--   5. the random canary typed at the page is found nowhere: the node's home (memory.db, request files, operation
--      logs, journals), this chat's own /proc cmdline and environ.
-- Run: WASM_AGENT_HOME=<scratch> GATE_ROOT=<scratch> WASM_AGENT_LUA_ROOT=$PWD WA_SCRIPT=scripts/test-mcp-token-ask.lua wa --db <scratch>/t.db
local json = dofile('lua/vendor/json.lua')
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason_refused = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason_refused then error('this test refuses to run (' .. reason_refused .. ')') end
local scratch = dofile('scripts/lib/mcp-vault-scratch.lua')
local here = scratch.start('scripts/test-mcp-token-ask.lua')
local q, sh = scratch.q, scratch.sh

assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok)
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local mcp = dofile('lua/core/mcp.lua')
local vault = dofile('lua/core/vault.lua')
local cli = dofile('lua/core/mcp_cli.lua')
local checks, failed, pending = 0, 0, {}
local function check(ok, label) checks = checks + 1; if not ok then failed = failed + 1; print('FAIL ' .. label) end end
local function has(text, needle) return tostring(text or ''):find(needle, 1, true) ~= nil end
local function row_of(id) for _, server in ipairs(mcp.inventory().servers) do if server.id == id then return server end end end
local ctx = { user_id = 'master', role = 'master', session_id = 'row-mcp-token-ask', operator = true }
local host_port = here.stub:match('^http://([^/]+)')

-- ---------------------------------------------------------------- 1. add ... token (the model's door)
local added = tools.dispatch(memory, 'mcp', { action = 'add', name = 'cloud', url = here.stub, token = 'row-cloud-token' }, 'master',
  { user_id = 'master', session_id = 'row-mcp-token-ask' }) or {}
check(added.ok == true and added.state == 'needs_token' and added.asked == 'user' and type(added.token) == 'table'
  and added.token.name == 'row-cloud-token' and added.token.header == 'Authorization' and added.token.destination_host == host_port,
  'add with a token answers needs_token, the entry, the header and the destination host: ' .. json.encode(added):sub(1, 500))
check(has(added.note, '/mcp cloud login') and has(added.note, 'nothing was sent'), 'and the step the user takes: ' .. tostring(added.note))
local written = row_of('cloud')
check(written and written.enabled == false and written.definition.vault_headers and written.definition.vault_headers.Authorization == 'row-cloud-token',
  'the connector is written off, naming the entry: ' .. json.encode(written and written.definition or {}))
check(#here.requests() == 0, 'nothing reached the upstream')
local plain = tools.dispatch(memory, 'mcp', { action = 'add', name = 'plain', url = 'http://cloud.example/mcp', token = 't' }, 'master',
  { user_id = 'master', session_id = 'row-mcp-token-ask' }) or {}
check(plain.ok == false and row_of('plain') == nil, 'a token is never bound to a plain-http host: ' .. json.encode(plain):sub(1, 200))

-- ---------------------------------------------------------------- 2. nowhere to ask: no question, the state and the step
local asked = 0
local printed = {}
local function emit(text) printed[#printed + 1] = tostring(text) end
local once = cli.run('cloud login', { print = emit, io = { interactive = false, ask = function() asked = asked + 1; return 'never' end }, ctx = ctx })
check(asked == 0 and once.ok == false and once.state == 'needs_token' and has(once.next, '/mcp cloud login'),
  'a turn with no person at it asks nothing: ' .. json.encode(once))
local worker = cli.run('cloud login', { print = emit, io = { interactive = true, ask = function() asked = asked + 1; return 'never' end },
  ctx = { user_id = 'master', role = 'master', subagent = true } })
check(asked == 0 and worker.state == 'needs_token', 'nor does a worker: ' .. json.encode(worker))
check(type(vault.mcp_entries()) == 'table' and vault.mcp_entries()['row-cloud-token'] == nil, 'and nothing reached the vault')

-- ---------------------------------------------------------------- 3. Esc stores nothing
local esc = cli.run('cloud login', { print = emit, io = { interactive = true, ask = function() return nil end }, ctx = ctx })
check(esc.ok == false and esc.error == 'cancelled' and vault.mcp_entries()['row-cloud-token'] == nil, 'Esc stores nothing: ' .. json.encode(esc))

-- ---------------------------------------------------------------- 4. the one ask
local CANARY = 'askcanary' .. host.uuid():gsub('-', '') .. host.uuid():gsub('-', '')
here.expect(CANARY)
local pages = {}
local answer = cli.run('cloud login', { print = emit, ctx = ctx, io = { interactive = true,
  ask = function(page) pages[#pages + 1] = page; return CANARY end } })
check(#pages == 1, 'exactly one ask: ' .. #pages)
local lines = pages[1] and pages[1].lines or {}
check(lines[1] == host_port .. ' - asked by you', 'its first line is the destination host and who asked: ' .. tostring(lines[1]))
check(lines[2] == 'Authorization: Bearer \u{2022}\u{2022}\u{2022}\u{2022}', 'then the header and its prefix: ' .. tostring(lines[2]))
check(pages[1] and pages[1].input == 'secret', 'the input is a secret one')
local entry = vault.mcp_entries()['row-cloud-token']
check(type(entry) == 'table' and entry.generation == 1 and entry.upstream_host == host_port, 'the vault holds it, bound to the host: ' .. json.encode(entry))
local recorded = row_of('cloud')
local raw_store = json.decode(json.decode(host.sql_query('SELECT value FROM meta WHERE key=?', json.encode({ mcp.KEY })))[1].value)
local token_row = raw_store.servers.cloud.vault_token or {}
check(token_row.generation == 1 and token_row.entry == 'row-cloud-token' and token_row.set_at ~= nil, 'the row records which token the user stored: ' .. json.encode(token_row))
if answer.ok == true then
  check(has(answer.note, 'cloud: listed, ') and has(answer.note, ', on'), 'the ask ends "listed, N tools, on": ' .. tostring(answer.note))
  check(recorded and recorded.enabled == true, 'and the connector is on')
else
  pending[#pending + 1] = '"listed, N tools, on" (the client does not speak the vault route yet: ' .. tostring(answer.state_word) .. ')'
  check(answer.stored == true and answer.state_word ~= nil and #here.requests() == 0,
    'stored, and the probe says why it could not list yet, with nothing sent upstream: ' .. json.encode(answer):sub(1, 300))
end
for _, line in ipairs(printed) do check(not has(line, CANARY), 'no printed line carries the token') end

-- ---------------------------------------------------------------- 5. ruling 8: keys.lua is not the store
local node = mcp.node_program()
local env_put = tools.dispatch(memory, 'mcp', { action = 'put', definition = { id = 'envkey', transport = 'stdio', program = node, args = { '-e', '0' },
  env = { ROW_KEY = 'ROW_KEY' }, secret_env = { 'ROW_KEY' }, tools = { x = 'write' } }, expected_revision = mcp.inventory().revision }, 'master',
  { user_id = 'master', session_id = 'row-mcp-token-ask' }) or {}
local keys_asked = 0
local refused = cli.run('envkey login', { print = emit, ctx = ctx, io = { interactive = true, ask = function() keys_asked = keys_asked + 1; return 'never-stored' end } })
check(env_put.ok == true and keys_asked == 0 and refused.ok == false and refused.error == 'connector_has_no_vault_header',
  '/mcp login does not ask for, or store, a keys.lua credential: ' .. json.encode(refused))
local code, listing = sh('ls -A ' .. q(host.paths().home .. '/.wasm-agent/keys') .. ' 2>/dev/null; true')
check(listing:gsub('%s', '') == '', 'and keys.lua holds nothing: ' .. listing)

-- ---------------------------------------------------------------- 6. the canary is nowhere
local hits = here.grep(CANARY, { host.paths().home })
check(hits == '', 'the token is in no file of the node\'s home: ' .. hits)
local pid = tostring((json.decode(host.runtime_info() or '{}') or {}).process_id or '')
check(pid:match('^%d+$') ~= nil, 'this chat names its own pid: ' .. pid)
local readable = select(1, sh('test -r /proc/' .. pid .. '/environ && test -r /proc/' .. pid .. '/cmdline', '', 10)) == 0
check(readable, 'this chat\'s /proc cmdline and environ are readable')
local proc = here.grep(CANARY, { '/proc/' .. pid .. '/cmdline', '/proc/' .. pid .. '/environ' })
check(proc == '', 'nor in this chat\'s /proc cmdline or environ: ' .. proc)
-- The control: the same grep FINDS the token where it is meant to be, the scratch vault's own key file.
local kept = here.grep(CANARY, { here.scratch .. '/vault' })
check(kept:find('mcp-row-cloud-token', 1, true) ~= nil, 'and the same grep finds it in the vault\'s key file, so a miss above is a real miss: ' .. kept)
CANARY = nil

for _, item in ipairs(pending) do print('PENDING ' .. item) end
if failed > 0 then print(string.format('mcp-token-ask FAILED %d of %d checks', failed, checks)); os.exit(1) end
print(string.format('mcp-token-ask ok (%d checks, %d pending the client)', checks, #pending))
