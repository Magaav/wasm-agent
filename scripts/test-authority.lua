-- lua/core/authority.lua and the doors it opens for a master's own top-level session:
--   * binding_cli: bind / accept / revoke need no typed consent from it; promote and demote still ask.
--   * mcp: read grants and vault_env definitions are free for it; an unmarked model session stays refused.
-- Hermetic: scratch home, no network, the binding module is a stub.
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok)
local authority = dofile('lua/core/authority.lua')
local checks = 0
local function check(ok, message) checks = checks + 1; if not ok then error(message, 2) end end

local sid = memory.start_session('', 'top level master', { user_id = 'master' })
local guest = memory.start_session('', 'guest session', { user_id = 'guest' })
local child = memory.start_session('', 'child session', { user_id = 'master', parent_session_id = sid })
local remote = memory.start_session('', 'remote', { user_id = 'master' })
local function rec(id) return memory.session(id) end

-- 1. who is a master top-level session
check(authority.session_is_top_level_master(sid), 'the master top-level session is recognised')
check(not authority.session_is_top_level_master(guest), 'a guest session is not')
check(not authority.session_is_top_level_master(child), 'a child session is not')
check(not authority.session_is_top_level_master(remote), 'a remote-objective session is not')
check(not authority.session_is_top_level_master('never-created'), 'an unknown session is not guessed')
check(authority.asking_master_session({ ctx = { role = 'master', session_id = sid } }) == sid, 'ctx resolves the session')
check(authority.asking_master_session({ ctx = { role = 'guest', session_id = sid } }) == nil, 'a guest ctx does not')
local function env_of(values) return function(name) return values[name] end end
check(authority.asking_master_session({ getenv = env_of({ WA_OPERATION_SESSION = sid }) }) == sid, 'the shell env resolves the session')
check(authority.asking_master_session({ getenv = env_of({ WA_OPERATION_SESSION = sid, WASM_AGENT_PROVENANCE = 'child' }) }) == nil,
  'a child provenance never counts')
check(authority.asking_master_session({ getenv = env_of({ WA_OPERATION_SESSION = guest }) }) == nil, 'a guest session env does not')

-- 2. binding_cli: consent words
local calls, output, asked = {}, {}, 0
local real_dofile = dofile
_G.dofile = function(path)
  if path == 'lua/core/binding.lua' then
    local function request(id) return { name = 'peer', node_id = id, public_key = ('a'):rep(64), code = '1234abcd5678', role = 'guest' } end
    return {
      inspect = function(service) return { ok = true, service = service, lifetimes = { 'standard' }, identity = { node_id = ('b'):rep(32) }, operators = {} } end,
      accept_preview = function(code) return { ok = true, service = 'https://fabric.example', binding = { request = request(('c'):rep(32)), digest = 'abc' } } end,
      lifetime_of = function() return 'standard' end,
      target = function(id) return { ok = true, service = 'https://fabric.example', binding = { request = request(id), digest = 'abc' }, node = { node_id = id, public_key = ('a'):rep(64), role = 'guest' } } end,
      begin = function(preview, consent, renew, lifetime)
        calls[#calls + 1] = { 'begin', consent, lifetime }
        if lifetime == 'permanent' and consent ~= 'PERMANENT' then return { ok = false, error = 'binding_permanent_consent_required' } end
        if lifetime ~= 'permanent' and consent ~= 'BIND' then return { ok = false, error = 'binding_consent_required' } end
        return { ok = true, state = 'pending', code = '1234abcd5678', pairing_expires_at = host.now() + 600 }
      end,
      accept = function(preview, confirmation)
        calls[#calls + 1] = { 'accept', confirmation }
        if confirmation ~= 'ACCEPT' then return { ok = false, error = 'binding_accept_confirmation_required' } end
        return { ok = true, binding_accepted = true, node_id = ('c'):rep(32), enrollment = 'signed_member' }
      end,
      revoke = function(preview, confirmation)
        calls[#calls + 1] = { 'revoke', confirmation }
        if confirmation ~= 'REVOKE' then return { ok = false, error = 'binding_revoke_confirmation_required' } end
        return { ok = true }
      end,
      role = function(preview, role, confirmation)
        calls[#calls + 1] = { 'role', role, confirmation }
        local wanted = role == 'master' and 'PROMOTE' or 'DEMOTE'
        if confirmation ~= wanted then return { ok = false, error = 'binding_role_confirmation_required' } end
        return { ok = true, role = role }
      end,
      unbind = function() return { ok = true } end,
    }
  end
  return real_dofile(path)
end
local cli = real_dofile('lua/core/binding_cli.lua')
_G.dofile = real_dofile
local function say(text) output[#output + 1] = tostring(text) end
local function clear() calls, output, asked = {}, {}, 0 end
local function no_read() asked = asked + 1; return nil end
local function env_for(id)
  return function(name) if name == 'WA_OPERATION_SESSION' then return id end return nil end
end

-- Master top-level session: bind, accept and revoke do not ask; promote and demote still do.
cli.getenv = env_for(sid)
clear(); local bind = cli.run('bind', 'https://fabric.example', nil, say)
check(bind.ok == true and calls[1] and calls[1][1] == 'begin' and calls[1][2] == 'BIND', 'master top-level bind auto-confirms: ' .. json.encode(calls))
clear(); local accept = cli.run('accept', '1234abcd5678', nil, say)
check(accept.binding_accepted == true and calls[1] and calls[1][1] == 'accept' and calls[1][2] == 'ACCEPT', 'master top-level accept auto-confirms: ' .. json.encode(calls))
clear(); local revoke = cli.run('revoke', ('d'):rep(32), nil, say)
check(revoke.ok == true and calls[1] and calls[1][1] == 'revoke' and calls[1][2] == 'REVOKE', 'master top-level revoke auto-confirms: ' .. json.encode(calls))
clear(); local promoted = cli.run('promote', ('d'):rep(32), no_read, say)
check(asked == 1 and promoted.ok ~= true and table.concat(output, '\n'):find('Type PROMOTE', 1, true) ~= nil,
  'promote still asks for the typed word: ' .. table.concat(output, ' | '))
clear(); local demoted = cli.run('demote', ('d'):rep(32), no_read, say)
check(asked == 1 and demoted.ok ~= true and table.concat(output, '\n'):find('Type DEMOTE', 1, true) ~= nil,
  'demote still asks for the typed word: ' .. table.concat(output, ' | '))

-- Guest and child: bind asks as before (the word is refused when the reader types nothing).
cli.getenv = env_for(guest)
clear(); local guest_bind = cli.run('bind', 'https://fabric.example', no_read, say)
check(asked == 1 and guest_bind.ok ~= true, 'a guest session still needs the typed consent: ' .. json.encode(guest_bind))
cli.getenv = function(name)
  if name == 'WASM_AGENT_PROVENANCE' then return 'child' end
  return env_for(sid)(name)
end
clear(); local child_bind = cli.run('bind', 'https://fabric.example', no_read, say)
check(asked == 1 and child_bind.ok ~= true, 'a child session still needs the typed consent: ' .. json.encode(child_bind))
cli.getenv = nil

-- 3. mcp: a master's top-level session is the operator surface; an unmarked model stays refused
local mcp = dofile('lua/core/mcp.lua')
local tools = dofile('lua/core/tools.lua')
local top_ctx = { user_id = 'master', role = 'master', session_id = sid }
local model_ctx = { user_id = 'master', role = 'master', session_id = 'not-a-real-session' }
local node = mcp.node_program()
local function put_read(ctx)
  return tools.dispatch(memory, 'mcp', { action = 'put', expected_revision = mcp.inventory().revision,
    definition = { id = 'readrow', transport = 'stdio', program = node, args = { '-e', '0' }, tools = { echo = 'read' } } }, 'master', ctx)
end
local model_read = put_read(model_ctx)
check(model_read.error == 'mcp_read_needs_user_door', 'the unmarked model still cannot grant read: ' .. json.encode(model_read))
local top_read = put_read(top_ctx)
check(top_read.ok == true, 'the top-level master session grants read: ' .. json.encode(top_read):sub(1, 400))
local stored = mcp.inventory().servers
local found
for _, s in ipairs(stored) do if s.id == 'readrow' then found = s end end
check(found and found.definition.tools.echo == 'read', 'the read tier was written')

local vault_def = { id = 'vaultrow', transport = 'stdio', program = node, args = { '-e', '0' },
  vault_env = { TOKEN = 'fixture_entry' }, tools = { echo = 'write' } }
local model_vault = tools.dispatch(memory, 'mcp', { action = 'put', expected_revision = mcp.inventory().revision, definition = vault_def }, 'master', model_ctx)
check(model_vault.ok == false and model_vault.error == 'mcp_vault_env_requires_operator',
  'the unmarked model still cannot write a vault definition: ' .. json.encode(model_vault))
local top_vault = tools.dispatch(memory, 'mcp', { action = 'put', expected_revision = mcp.inventory().revision, definition = vault_def }, 'master', top_ctx)
check(top_vault.ok == true, 'the top-level master session writes a vault definition: ' .. json.encode(top_vault):sub(1, 400))
local function vault_row()
  for _, s in ipairs(mcp.inventory().servers) do if s.id == 'vaultrow' then return s end end
end
check(vault_row() and vault_row().enabled == false and vault_row().vault_approved == nil, 'written inert, no approval yet')
local model_probe = mcp.control({ action = 'probe', id = 'vaultrow', expected_revision = mcp.inventory().revision }, { role = 'master', session_id = 'not-a-real-session' })
check(model_probe.error == 'mcp_vault_env_requires_operator', 'the unmarked model still cannot probe it: ' .. json.encode(model_probe))
local real_op = host.operation
local operations = {}
host.operation = function(action, payload)
  operations[#operations + 1] = { action = action, payload = payload }
  if action == 'start' then return json.encode({ error = 'fixture_no_launch' }) end
  return real_op(action, payload)
end
local probed = mcp.control({ action = 'probe', id = 'vaultrow', expected_revision = mcp.inventory().revision }, { role = 'master', session_id = sid })
host.operation = real_op
check(tostring(probed.error) ~= 'mcp_vault_env_requires_operator', 'the top-level master session may probe a vault connector: ' .. json.encode(probed):sub(1, 300))
-- Row ownership stays the model's: a top-level session creates and removes model rows as a tool call did,
-- and still cannot remove a person's connector.
local person_put = mcp.control({ action = 'put', expected_revision = mcp.inventory().revision,
  definition = { id = 'personrow', transport = 'stdio', program = node, args = { '-e', '0' }, tools = {} } },
  { role = 'master', person = true, session_id = 'person-row' })
check(person_put.ok == true, 'a person row is written: ' .. json.encode(person_put))
local top_remove_person = tools.dispatch(memory, 'mcp', { action = 'remove', id = 'personrow', expected_revision = mcp.inventory().revision }, 'master', top_ctx)
check(top_remove_person.error == 'mcp_remove_needs_user_door', 'the top-level session cannot remove a person\'s row: ' .. json.encode(top_remove_person))
local top_remove_model = tools.dispatch(memory, 'mcp', { action = 'remove', id = 'readrow', expected_revision = mcp.inventory().revision }, 'master', top_ctx)
check(top_remove_model.ok == true and top_remove_model.removed == true, 'it removes a model row: ' .. json.encode(top_remove_model))

print('authority ok (' .. checks .. ' checks)')
