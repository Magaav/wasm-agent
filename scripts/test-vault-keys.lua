-- `/vault <name> <value>`: a key stored as `<name>.key` that the agent uses by name and never sees.
--
-- The promises checked here are the ones a leak would break: the value is written owner-only, it is
-- listed by name and never by value, the CLI echo and the queued row show the name only, and any tool
-- output that carries the value - however it got there - has it replaced before it is stored or sent.
--
-- Run from the repo root:
--   WASM_AGENT_KEYS_DIR=/tmp/k WA_SCRIPT=scripts/test-vault-keys.lua wa --db /tmp/x.db
local keys = dofile("lua/core/keys.lua")
local redact = dofile("lua/core/redact.lua")
local json = dofile("lua/vendor/json.lua")

local checks = 0
local function ok(condition, label, detail)
  checks = checks + 1
  if not condition then error(label .. (detail and (" - " .. tostring(detail)) or "")) end
end

ok((host.getenv("WASM_AGENT_KEYS_DIR") or "") ~= "", "the test runs against its own store (WASM_AGENT_KEYS_DIR), never the node's")

-- 1. Parsing and the masked echo.
local name, value = keys.parse("/vault github ghp_abcdefghijklmnopqrstuvwxyz0123")
ok(name == "github" and value == "ghp_abcdefghijklmnopqrstuvwxyz0123", "name and value split", tostring(name))
ok(keys.parse("/vault github") == "github", "a name alone parses")
ok(not keys.masked("/vault github s3cr3t-value"):find("s3cr3t", 1, true), "the echo never carries the value")
ok(keys.masked("/vault github s3cr3t-value"):find("github", 1, true), "the echo names the key")

-- 2. Names are file- and shell-safe.
ok(keys.set("../etc/passwd", "x").error == "invalid_key_name", "a path is not a name")
ok(keys.set("a b", "x").error == "invalid_key_name", "a space is not a name")
-- 3. Stored owner-only, listed by name, replaced in place.
local secret = "plain-looking-value-7f3a9c2e"
ok(host.write_file(keys.path('service_x'), secret), 'legacy fixture')
-- Mode bits are POSIX: the host sets 0600 under #[cfg(unix)] (secret_file, rust/wa-capabilities/src/host.rs). On
-- Windows the key is protected by the user profile's ACL and MSYS stat reports a synthetic 644, so the
-- check is Unix-only and says so (wasm_the_first gate, 30/10) - not a silent pass.
if package.config:sub(1, 1) == "/" then
  local mode = json.decode(host.exec("stat -c %a '" .. keys.path("service_x") .. "'", ""))
  ok(mode and tostring(mode.stdout or ""):match("^600"), "written 0600", mode and mode.stdout)
else
  io.stderr:write("vault keys: 0600 mode check skipped on Windows (no POSIX mode bits; the profile ACL applies)\n")
end

local listed = keys.names()
ok(table.concat(listed, ","):find("service_x", 1, true) ~= nil, "listed by name", table.concat(listed, ","))

-- 4. The value is an exact-value secret: a tool result that carries it is redacted, whatever its
-- shape (this one has no `sk-` prefix and no secret-looking name around it).
local result = redact.value({ stdout = "token is " .. secret .. " ok" }, { tool = "bash", args = { command = "env" } })
ok(not json.encode(result):find(secret, 1, true), "a tool result never carries a stored value", json.encode(result))
ok(not redact.text(redact.secrets("x " .. secret)):find(secret, 1, true), "the CLI redactor removes it too")

if keys.native_legacy() then
  local saved, reads = host, 0
  host = setmetatable({read_file=function(path)
    if path == keys.path('service_x') then reads = reads + 1; return nil end
    return saved.read_file(path)
  end}, {__index=saved})
  ok(#keys.values() == 0, 'no plaintext in the Lua legacy redactor')
  ok(redact.scan(secret).VAULT_MASK == 1, 'native legacy match detectable without key bytes')
  ok(redact.messages({{content=secret}})[1].content == keys.MASK, 'legacy value masked again before dispatch')
  ok(redact.user(secret) == keys.MASK and reads == 0, 'legacy masking does not read key into Lua')
  host = saved
end

-- 5. The prompt line lists names, not paths or values.
local line = keys.prompt_line()
ok(line and not line:find('$(cat', 1, true) and not line:find(keys.dir(),1,true), 'no shell materialization advice')
ok(line and line:find("service_x", 1, true) and not line:find(secret, 1, true), "the prompt names the key only", line)

local mask = '[...masked]'
local nested = redact.value({ payload = { [secret] = { stderr = secret } } })
ok(not json.encode(nested):find(secret, 1, true), 'nested field names and values are scrubbed')
ok(nested.payload[mask].stderr == mask, 'vault output uses the terminal mask')
ok(keys.masked('/vault github ' .. secret) == '/vault github ' .. mask, 'masked terminal echo')
-- Old stores may contain a one-character key. Keep structural names usable.
ok(host.write_file(keys.path('small'), 'o'), 'legacy key fixture')
local shape = redact.value({stdout = 'o', ok = true, nested = {o = 'o'}})
ok(shape.ok and shape.stdout == mask and shape.nested[mask] == mask, 'legacy secret preserves schema')

if keys.native_legacy() then
  local msg = redact.messages({{role='user', content='o'}})[1]
  ok(msg.role == 'user' and msg.content == mask, 'short credential preserves message protocol')
end
ok(host.read_file(keys.path('small')) == 'o', 'rejected update preserves previous key')
ok(host.write_file(keys.path('small'), 'q7!'), 'legacy short key fixture')
ok(redact.secrets('got q7!') == 'got ' .. mask, 'short keys are not ignored')
ok(host.write_file(keys.path('prefix'), 'plain-looking'), 'overlapping keys')
ok(redact.secrets(secret) == mask, 'longer credential matched first')
local both = redact.value({[secret] = true, ['q7!'] = false})
ok(both[mask] ~= nil and both[mask .. '#2'] ~= nil, 'two masked fields survive')
local collision = mask:sub(1, 4)
ok(host.write_file(keys.path('small'), collision), 'rotate to a mask substring')
local once = redact.secrets(collision)
ok(not once:find(collision, 1, true) and once == redact.secrets(once), 'stable fallback for conflicting marker')
local again = redact.value({ stdout = secret, [collision] = collision })
ok(again.stdout == once and again[once] == once, 'structured output uses the safe fallback too')
for _, name in ipairs({'small','prefix','service_x'}) do host.exec("rm -f '" .. keys.path(name) .. "'", "") end
-- Exercise the private Lua protocol without ever opening a node vault. The real
-- engine round trip through hybrid share/import is in fleet_sync's pair test.
local entry, version = nil, 0
local original = host
host = setmetatable({vault_string_control=function() error('sealed') end}, {__index=original})
ok(keys.set('sample',secret).error == 'vault_unavailable' and not host.read_file(keys.path('sample')), 'no fallback')
host.vault_string_control = function(body)
  local r = json.decode(body)
  local a = r.action
  local function fail(code) return json.encode({error=code}) end
  if r.expected and r.expected ~= version then return fail('key_changed') end
  local replaced = entry ~= nil
  if a == 'list' then -- metadata only
  elseif not entry and (a == 'update' or a == 'get') then return fail('key_not_found')
  elseif entry and (a == 'add' or a == 'create') then return fail('key_already_exists')
  elseif a == 'delete' or a == 'remove' then
    if r.confirm ~= r.name then return fail('confirmation_required') end
    entry, version = nil, 0
    return json.encode({ok=true,removed=true})
  elseif a == 'set' or a == 'add' or a == 'create' or a == 'update' then
    if r.value:find('%z') then return fail('string_invalid') end
    entry, version = r.value, version+1
  elseif a ~= 'get' then return fail('invalid_action') end
  return json.encode({ok=true,names=entry and {'sample'} or {},version=version,replaced=replaced})
end
local function manage(action, answer)
  return keys.manage('/vault --' .. action .. ' sample', function(page)
    assert(page.input == 'secret')
    return answer
  end)
end
ok(manage('update',secret)=='key not found','update never creates')
ok(manage('add',nil)=='cancelled','cancel add')
ok(manage('add',secret)=='added sample','add via prompt')
ok(manage('add','different')=='key already exists','add never replaces')
ok(manage('remove','wrong')=='cancelled','wrong confirmation')
ok(entry == secret,'unchanged after cancellation')
ok(manage('update','replacement')=='updated sample','update via prompt')
ok(keys.manage('/vault --remove sample',function() keys.set('sample',secret); return 'sample' end)=='key changed; retry','stale confirmation refused')
ok(keys.manage('/vault --add ../bad',error):match('usage'),'invalid name never prompted')
ok(keys.manage('/vault --update sample extra',error):match('usage'),'no inline secret')
ok(manage('remove','sample')=='removed sample','confirmed removal')
ok(host.read_file(keys.path('sample'))==nil,'removed from scratch store')
ok(keys.top_level({}) and not keys.top_level(nil) and not keys.top_level({parent_session_id='p'})
  and not keys.top_level({objective='subagent'}), 'only root sessions')
local text = '  synthetic: two words $%!?  '
local cmd = '/vault sample:' .. text
local key, parsed = keys.parse(cmd)
ok(key == 'sample' and parsed == text and keys.masked(cmd) == '/vault sample ' .. mask, 'colon syntax masked')
local function control(action, value, confirm)
  local reply = keys.control({action=action, name='sample', value=value, confirm=confirm})
  local encoded = json.encode(reply)
  ok(not encoded:find(text,1,true) and not encoded:find(secret,1,true), 'metadata only')
  return reply
end
ok(control('update', text).error == 'key_not_found', 'no implicit create')
ok(control('create', text).ok and host.read_file(keys.path('sample')) == nil, 'create arbitrary string')
ok(control('add', secret).error == 'key_already_exists', 'no overwrite')
ok(control('get').mask == mask and control('list').items[1].mask == mask, 'masked reads')
ok(keys.manage('/vault --show sample', error) == 'sample:' .. mask, 'private show')
ok(keys.manage('/vault --list', error) == 'sample:' .. mask, 'private listing')
ok(control('update', 'bad\0value').error and entry == text, 'reject control bytes')
ok(control('update', secret).replaced and entry == secret, 'update')
ok(control('delete', nil, 'wrong').error == 'confirmation_required', 'require confirmation')
ok(control('bogus', text).error and control(nil, text).replaced, 'unknown action refused; legacy set')
ok(control('delete', nil, 'sample').removed and control('get').error == 'key_not_found', 'delete')
-- Drive the same host batch boundary for a value not known to the file reader.
local original_host = host
local sealed_value = 'synthetic-opaque-marker'
host = setmetatable({vault_mask=function(body)
  local fields = json.decode(body)
  for i, field in ipairs(fields) do fields[i] = field:gsub('synthetic%-opaque%-marker', mask) end
  return json.encode(fields)
end}, {__index=original_host})
local history = {{role='user',content=sealed_value}}
local wire = redact.messages(history)
ok(wire[1].content == mask and history[1].content == sealed_value, 'history protected without mutation')
local raw = json.raw(json.encode({[sealed_value]=sealed_value,plain=sealed_value}))
local encoded = json.encode(redact.messages({{content=raw}}))
ok(not encoded:find(sealed_value,1,true) and encoded:find(mask,1,true), 'provider re-encoding cannot restore raw secrets')
ok(json.encode(raw):find(sealed_value,1,true), 'source raw object not mutated')
ok(redact.user(sealed_value) == mask, 'sealed pasted value')
ok(redact.value({stdout=sealed_value}).stdout == mask, 'sealed script value')
host.vault_mask=function() error('unavailable') end
ok(redact.user(sealed_value) == mask, 'broken native reply fails closed')
host.vault_string_control=function(body)
  local r=json.decode(body)
  if r.action=='mask_list' then return json.encode({ok=true,names={'demo'}}) end
  if r.action=='mask_add' then
    assert((r.name=='demo' and r.value=='demo-[0-9]+') or (r.name=='inline' and r.value=='inline-[0-9]+'))
    return json.encode({ok=true})
  end
  assert(r.action=='mask_remove' and r.name=='demo' and r.confirm=='demo')
  return json.encode({ok=true})
end
ok(keys.manage_mask('/mask add demo',function(page) assert(page.input=='secret');return 'demo-[0-9]+' end)=='added demo','private mask prompt')
ok(keys.manage_mask('/mask list',error)=='demo','names only')
ok(keys.manage_mask('/mask add inline inline-[0-9]+',nil)=='added inline','inline mask creation needs no prompt')
ok(keys.manage_mask('/mask remove demo',function()return 'wrong' end)=='cancelled','confirm removal')
ok(keys.manage_mask('/mask remove demo',function(page) assert(page.input=='secret'); return 'demo' end)=='removed demo','removal still asks the human to confirm')
host=original_host
print("vault keys ok (" .. checks .. " checks)")
