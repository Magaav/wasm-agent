-- The /mcp page cannot grant 'read', with any session (Fable's read of C3, 03/12).
--
-- A session proves no person yet: an empty X-WA-Session resolves to the local default master (lua/core/users.lua
-- M.resolve) for ANY local process, and POST /login mints a master session from a bare user id. So server.lua's
-- wa_mcp gives its ctx no person mark (mcp.is_person). What this row pins:
--   1. an empty session cannot grant read: refused with mcp_read_needs_user_door, the page's sentence names the two
--      doors that can (the chat and the terminal), and the registry is unchanged;
--   2. a real user session (users.login) cannot either: the same sentence, the registry unchanged;
--   3. a put without read is accepted and recorded unmarked (created_by=model, the lowest).
-- The content type (POST /mcp takes application/json only) is decided before Lua, in
-- rust/wa-capabilities/src/serve.rs (mcp_post_refusal): mcp_post_tests there, and the real request row
-- scripts/test-mcp-page-http.sh against a scratch node.
-- Run it with the tree's binary and a scratch home:
--   WASM_AGENT_HOME=<scratch> WASM_AGENT_LUA_ROOT=$PWD WA_SCRIPT=scripts/test-mcp-page.lua wa --db <scratch>/t.db
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason_refused = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason_refused then error('this test refuses to run (' .. reason_refused .. ')') end

local json = dofile('lua/vendor/json.lua')
assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok)
local memory = dofile('lua/core/memory.lua'); memory.setup()
local users = dofile('lua/core/users.lua')
dofile('lua/core/server.lua')
local mcp = dofile('lua/core/mcp.lua')
local checks, failed = 0, 0
local function check(ok, label) checks = checks + 1; if not ok then failed = failed + 1; print('FAIL ' .. label) end end
local function has(text, needle) return tostring(text or ''):find(needle, 1, true) ~= nil end
local function row(id) for _, s in ipairs(mcp.inventory().servers) do if s.id == id then return s end end end
local function put(id, tools, session)
  return json.decode(wa_mcp(json.encode({ action = 'put', expected_revision = mcp.inventory().revision,
    definition = { id = id, transport = 'stdio', program = '/usr/bin/node', args = { '/srv/x.mjs' }, tools = tools } }), session))
end

local before = mcp.inventory().revision
local empty = put('pagex', { echo = 'read' }, '')
check(empty.ok == false and empty.error == 'mcp_read_needs_user_door', 'an empty session cannot grant read: ' .. json.encode(empty))
local SENTENCE = 'this page cannot grant read on this node; the chat (/mcp add --read) and the terminal (wa mcp add --read) can.'
check(has(empty.note, SENTENCE), 'and the page says so, naming the chat and the terminal: ' .. tostring(empty.note))
check(row('pagex') == nil and mcp.inventory().revision == before, 'the registry is unchanged')

local token = users.login(users.default_user().id)
check(type(token) == 'string' and token ~= '', 'a real user session exists for the next check')
local signed = put('pagex', { echo = 'read' }, token)
check(signed.ok == false and signed.error == 'mcp_read_needs_user_door', 'a real user session cannot grant read either: ' .. json.encode(signed))
check(has(signed.note, SENTENCE), 'with the same sentence: ' .. tostring(signed.note))
check(row('pagex') == nil and mcp.inventory().revision == before, 'and the registry is unchanged')

local bare = put('pagey', { echo = 'write' }, '')
check(bare.ok == true and row('pagey').created_by == 'model', 'an empty-session put without read is accepted and recorded unmarked: ' .. json.encode(bare))
local signed_bare = put('pagez', { echo = 'write' }, token)
check(signed_bare.ok == true and row('pagez').created_by == 'model', 'so is a signed-in one: ' .. json.encode(signed_bare))

local invalid_ok = pcall(wa_mcp, json.encode({ action = 'list' }), 'not-a-session')
check(not invalid_ok, 'a session that does not resolve is refused, never read as the default')

if failed > 0 then print(string.format('mcp-page FAILED %d of %d checks', failed, checks)); os.exit(1) end
print(string.format('mcp-page ok (%d checks)', checks))
