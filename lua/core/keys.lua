-- `/vault <name> <value>`: a key the agent can *use* in a command without ever *seeing* it.
--
-- One file per key, `~/.wasm-agent/keys/<name>.key`, mode 0600 (the host writes every `*.key`
-- private, see `secret_file` in rust/wa-capabilities/src/host.rs). The agent is told the names and the path,
-- never a value, and uses one by reference - `curl -H "Authorization: Bearer $(cat ~/.wasm-agent/keys/github.key)"`
-- - so the value goes from the file into the child process and nowhere else.
--
-- Reading one back is not prevented (the agent's shell runs as the same user), it is made useless:
-- every value stored here is an exact-value secret for `redact.lua`, so a `cat`, an `env` dump or a
-- verbose curl that echoes it has the value replaced before the result is stored, shown, journalled
-- or sent to the provider. The shape rules there also mask any output of a call that names a `.key`.
--
-- The value itself never passes through anything that remembers: not the transcript (the CLI echoes
-- `/vault <name> xxxx[...value_masked]`), not the editor's history (terminal_editor.rs skips `/vault ` lines), not
-- steering (a slash line is never steered), not a model turn. The window posts it to `/vault/key`
-- from a password field; its composer refuses to send a `/vault` line as a message.
local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")

local M = { MASK = "xxxx[...value_masked]" }

-- Short enough to type, safe as a file name and as a shell word: no path, no dot, no space.
M.NAME = "^[%a_][%w_%-]*$"
M.MAX_NAME = 64
M.MAX_VALUE = 16384

-- `WASM_AGENT_KEYS_DIR` moves the store (tests, a second node on one machine).
function M.dir()
  local override = host.getenv("WASM_AGENT_KEYS_DIR")
  if type(override) == "string" and override ~= "" then return (override:gsub("/+$", "")) end
  return paths.home() .. "/.wasm-agent/keys"
end

function M.path(name)
  return M.dir() .. "/" .. name .. ".key"
end

function M.valid_name(name)
  return type(name) == "string" and #name <= M.MAX_NAME and name:match(M.NAME) ~= nil
end

-- Store one key. Returns `{ok=true, name, path, replaced}` or `{error=code, note}`; never the value.
function M.set(name, value)
  if not M.valid_name(name) then
    return { error = "invalid_key_name",
      note = "a name is letters, digits, _ or -, starting with a letter or _, at most " .. M.MAX_NAME .. " characters" }
  end
  if type(value) ~= 'string' then return { error = 'key_value_required' } end
  if value:find('[\r\n]') then return { error = 'key_value_multiline', note = 'a key is one line' } end
  if value:find('%c') then return { error = 'invalid_key_value' } end
  value = value:gsub('^%s+', ''):gsub('%s+$', '')
  if value == "" then return { error = "key_value_required", note = "usage: /vault <name> <value>" } end
  if #value > M.MAX_VALUE then return { error = "key_value_too_long" } end
  if #value < 4 then return { error = "key_value_too_short", note = "a vault key must be at least four bytes" } end
  local path = M.path(name)
  local replaced = type(host.read_file(path)) == "string"
  if not host.write_file(path, value) then return { error = "key_write_failed", path = path } end
  return { ok = true, name = name, path = path, replaced = replaced }
end

function M.top_level(record)
  return type(record) == 'table' and record.parent_session_id == nil and record.objective ~= 'subagent'
end

-- Master window only. Legacy list and implicit upsert keep their reply fields.
function M.control(request)
  local action, name = request.action, request.name
  if request.list == true or action == 'list' then
    local names, items = M.names(), {}
    for i, key in ipairs(names) do items[i] = {name=key, mask=M.MASK} end
    return {ok=true, names=names, items=items, dir=M.dir()}
  end
  local result
  if action == nil or action == 'set' then
    result = M.set(name, request.value)
  else
    if not M.valid_name(name) then return {error='invalid_key_name'} end
    local exists = type(host.read_file(M.path(name))) == 'string'
    if action == 'add' or action == 'create' then
      if exists then return {error='key_already_exists'} end
      result = M.set(name, request.value)
    elseif action == 'get' or action == 'update' or action == 'remove' or action == 'delete' then
      if not exists then return {error='key_not_found'} end
      if action == 'update' then
        result = M.set(name, request.value)
      elseif action == 'get' then
        result = {ok=true, name=name}
      else
        if request.confirm ~= name then return {error='confirmation_required'} end
        if not host.remove_file or not host.remove_file(M.path(name)) then return {error='key_removal_failed'} end
        result = {ok=true, name=name, removed=true}
      end
    else
      return {error='invalid_action'}
    end
  end
  if result.ok and not result.removed then result.mask = M.MASK end
  result.names = M.names()
  return result
end

-- Operator-only CLI. Never parse a value from a management command. Recheck
-- after the prompt so a concurrent replacement is not silently overwritten.
function M.manage(line, ask)
  local action, name = line:match('^/vault%s+%-%-(%a+)%s+(%S+)%s*$')
  if line:match('^/vault%s+%-%-list%s*$') then
    local rows = {}
    for _, item in ipairs(M.control({list=true}).items) do rows[#rows+1] = item.name .. ':' .. item.mask end
    return #rows > 0 and table.concat(rows, ', ') or 'none'
  end
  if action == 'show' and M.valid_name(name) then
    return M.control({action='get', name=name}).ok and name .. ':' .. M.MASK or 'key not found'
  end
  if not M.valid_name(name) or (action ~= 'add' and action ~= 'update' and action ~= 'remove') then
    return 'usage: /vault --list or /vault --show|--add|--update|--remove <name>'
  end
  local path = M.path(name)
  local before = host.read_file(path)
  if action == 'add' and before ~= nil then return 'key already exists' end
  if action ~= 'add' and before == nil then return 'key not found' end
  local removing = action == 'remove'
  local answer = ask({ title = action .. ' key ' .. name, input = 'secret',
    lines = { removing and 'Type the key name to confirm removal.' or 'Enter the value here, never in a tool argument.' },
    placeholder = removing and 'key name' or 'value' })
  if not answer or answer == '' or (removing and answer ~= name) then return 'cancelled' end
  if host.read_file(path) ~= before then return 'key changed; retry' end
  if removing then
    if not host.remove_file or not host.remove_file(path) then return 'key removal failed' end
    return 'removed ' .. name
  end
  local result = M.set(name, answer)
  if not result.ok then return result.error end
  return (result.replaced and 'updated ' or 'added ') .. name
end

-- The stored keys' names, sorted. Names only: this is what the prompt and the UI list.
function M.names()
  local names = {}
  local ok, listing = pcall(function() return json.decode(host.list_dir(M.dir())) end)
  if not ok or type(listing) ~= "table" or type(listing.entries) ~= "table" then return names end
  for _, entry in ipairs(listing.entries) do
    local name = entry.kind == "file" and type(entry.name) == "string" and entry.name:match("^(.+)%.key$")
    if name and M.valid_name(name) then names[#names + 1] = name end
  end
  table.sort(names)
  return names
end

-- Every stored value, for the exact-value redactor. Never printed by anyone.
function M.values()
  local values = {}
  for _, name in ipairs(M.names()) do
    local value = host.read_file(M.path(name))
    if type(value) == "string" then
      value = value:gsub("^%s+", ""):gsub("%s+$", "")
      if #value > 0 then values[#values + 1] = { name = "VAULT_KEY:" .. name, value = value, mask = M.MASK } end
    end
  end
  return values
end

-- `/vault <name> <value>` as typed, split. The value is everything after the name (one line).
function M.parse(line)
  local rest = tostring(line or ""):match("^/vault%s*(.*)$")
  if not rest then return nil end
  local name, value = rest:match("^([^%s:]+):%s*(.*)$")
  if name then return name, value end
  name, value = rest:match("^(%S+)%s+(.+)$")
  if not name then name = rest:match("^(%S+)%s*$") end
  return name, value
end

-- What the CLI echoes for a `/vault` line: the command and the name, never the value.
function M.masked(line)
  local name, value = M.parse(line)
  if not name then return line end
  if not M.valid_name(name) then return '/vault ' .. M.MASK end
  return "/vault " .. name .. ((value and value ~= "") and " " .. M.MASK or "")
end

-- The prompt's line about keys: the names and how to use one, or nil when there are none.
function M.prompt_line()
  local names = M.names()
  if #names == 0 then return nil end
  return "Stored keys (values are never shown to you; output containing one is redacted): "
    .. table.concat(names, ", ") .. ". Each is the file " .. M.dir() .. "/<name>.key; use it by reference inside "
    .. "the command, e.g. \"$(cat " .. M.dir() .. "/<name>.key)\", never print, echo or copy it."
end

return M
