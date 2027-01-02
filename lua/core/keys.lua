-- Sealed controls and legacy file references are separate. Never export sealed values.
local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")

local M = { MASK = "[...masked]" }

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

function M.top_level(record)
  return type(record) == 'table' and record.parent_session_id == nil and record.kind ~= 'child'
    and record.objective ~= 'subagent' and record.objective ~= 'remote' and record.objective ~= 'coordinator'
end

local function valid_id(name)
  return type(name) == 'string' and #name <= 48 and name:match('^[%w_.%-]+$') and name ~= '.' and name ~= '..'
end

function M.control(request)
  if tostring(request.action):match('^mask_') then return {error='invalid_action'} end
  if request.action == nil then request.action = request.list == true and 'list' or 'set' end
  if request.action ~= 'list' and not valid_id(request.name) then return {error='invalid_key_name'} end
  local ok, result = pcall(function() return json.decode(host.vault_string_control(json.encode(request))) end)
  if not ok or type(result) ~= 'table' then return {error='vault_unavailable'} end
  if result.ok and request.action == 'list' then
    result.items = {}
    for i, key in ipairs(result.names) do result.items[i] = {name=key, mask=M.MASK} end
  elseif result.ok and not result.removed then result.mask = M.MASK end
  return result
end

function M.set(name, value)
  return M.control({action='set', name=name, value=value})
end

function M.manage_mask(line, ask)
  local action, name, inline = line:match('^/mask%s+(%a+)%s+(%S+)%s*(.*)$')
  local request
  if line == '/mask' or line == '/mask list' then
    request = {action='mask_list'}
  elseif (action == 'add' or action == 'remove') and valid_id(name) then
    local removing = action == 'remove'
    -- Creating a new rule takes the pattern inline (`/mask add NAME PATTERN`) without a prompt: a
    -- top-level session or a queued line creates it without a human typing the page. Removing a
    -- rule still asks the human to retype its name to confirm.
    inline = tostring(inline or ''):gsub('^%s+', ''):gsub('%s+$', '')
    local answer
    if removing or inline == '' then
      answer = type(ask) == 'function' and ask({title=action .. ' mask/' .. name, input='secret',
        lines={removing and 'Type the rule name to confirm removal.' or 'Enter a regex privately. Never paste a secret as a rule.'},
        placeholder=removing and 'rule name' or 'regex'}) or nil
    else
      answer = inline
    end
    if not answer or answer == '' or (removing and answer ~= name) then return 'cancelled' end
    request = {action='mask_' .. action, name=name}
    if removing then request.confirm=answer else request.value=answer end
  else return 'usage: /mask list or /mask add|remove [name[ pattern]]' end
  local ok, reply = pcall(function() return json.decode(host.vault_string_control(json.encode(request))) end)
  if not ok or type(reply) ~= 'table' then return 'vault_unavailable' end
  if not reply.ok then return reply.error or 'vault_unavailable' end
  if not name then return #reply.names == 0 and 'none' or table.concat(reply.names, ', ') end
  return (action == 'add' and 'added ' or 'removed ') .. name
end

function M.manage(line, ask)
  local action, name = line:match('^/vault%s+%-%-(%a+)%s+(%S+)%s*$')
  if line:match('^/vault%s+%-%-list%s*$') then
    local rows, result = {}, M.control({list=true})
    if not result.ok then return result.error end
    for _, item in ipairs(result.items) do rows[#rows+1] = item.name .. ':' .. item.mask end
    return #rows > 0 and table.concat(rows, ', ') or 'none'
  end
  if not valid_id(name) or not ({show=true,add=true,update=true,remove=true})[action] then
    return 'usage: /vault --list or /vault --show|--add|--update|--remove <name>'
  end
  local before = M.control({action='get',name=name})
  if not before.ok and before.error ~= 'key_not_found' then return before.error end
  if action == 'add' and before.ok then return 'key already exists' end
  if action ~= 'add' and not before.ok then return 'key not found' end
  if action == 'show' then return name .. ':' .. M.MASK end
  local removing = action == 'remove'
  local answer = ask({title=action .. ' string/' .. name, input='secret',
    lines={removing and 'Type the key name to confirm removal.' or 'Enter the value privately.'},
    placeholder=removing and 'key name' or 'value'})
  if not answer or answer == '' or (removing and answer ~= name) then return 'cancelled' end
  local request = {action=action, name=name, expected=before.version or 0}
  if removing then request.confirm = answer else request.value = answer end
  local result = M.control(request)
  if result.error == 'key_changed' then return 'key changed; retry' end
  if not result.ok then return result.error end
  if removing then return 'removed ' .. name end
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

-- Older binaries do not index legacy files. Only use the compatibility reader
-- when the current native matcher does not advertise that coverage.
function M.native_legacy()
  if not host or not host.vault_mask then return false end
  local ok, info = pcall(function() return json.decode(host.vault_mask('[]', 'features')) end)
  return ok and type(info) == 'table' and info.legacy_keys == true
end

function M.values()
  if M.native_legacy() then return {} end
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
  local name, value = rest:match("^([^%s:]+):(.*)$")
  if name then return name, value end
  name, value = rest:match("^(%S+)%s+(.+)$")
  if not name then name = rest:match("^(%S+)%s*$") end
  return name, value
end

-- What the CLI echoes for a `/vault` line: the command and the name, never the value.
function M.masked(line)
  local name, value = M.parse(line)
  if not name then return line end
  if not valid_id(name) then return '/vault ' .. M.MASK end
  return "/vault " .. name .. ((value and value ~= "") and " " .. M.MASK or "")
end

-- The prompt's line about keys: the names and how to use one, or nil when there are none.
function M.prompt_line()
  local names = M.names()
  if #names == 0 then return nil end
  return "Legacy credential names: " .. table.concat(names, ", ")
    .. ". Use only an authorized reference. Never read a key file into chat or tool output."
end

return M
