-- THE ONE ASK FOR A CONNECTOR TOKEN (C2c of mission mcp-creation-is-boring; mission connector-token-via-vault item 2).
--
-- A connector whose definition names a wa-vault entry for a header (`vault_headers`, lua/core/mcp.lua) gets its token
-- here and nowhere else: one secret page in an interactive master chat, the value straight to wa-vault's
-- `/login/mcp/<entry>` (lua/core/vault.lua set_mcp_token), the row's record of WHICH token the user stored, then
-- probe and on. Fable's rulings (03/12) that shape it:
--   3  the vault is reached over loopback, https or this host's own address, or nothing is asked;
--   4  the user types the BARE token: the header and its prefix come from the definition ("Bearer " for
--      Authorization), and the page shows them;
--   7  the page's first line is the destination host in full and who asked; only an interactive master chat asks -
--      a --once, worker, peer or wake turn answers needs_token and the next step;
--   8  keys.lua is not the store for /mcp login any more.
-- The value lives in this function's locals for the length of one request and is dropped before anything else runs.
local M = {}

local balloon = dofile('lua/core/balloon.lua')

local function definition_of(mcp, id)
  for _, server in ipairs(mcp.inventory().servers or {}) do
    if server.id == id then return server.definition end
  end
end

-- Answers {ok, id, state, ...} - never the value, its length or any part of it.
-- opts.asked_by: 'you' (the /mcp command) or 'the model in this chat'.
function M.ask(ctx, io, id, opts)
  opts = opts or {}
  ctx = ctx or {}
  local mcp = dofile('lua/core/mcp.lua')
  local vault = dofile('lua/core/vault.lua')
  local definition = definition_of(mcp, id)
  if type(definition) ~= 'table' then return { ok = false, error = 'unknown_connector', id = id } end
  local header, entry = mcp.vault_header(definition)
  if not entry then
    return { ok = false, error = 'connector_has_no_vault_header', id = id,
      note = id .. ' names no wa-vault entry for a header (vault_headers), so /mcp login has nothing to store: '
        .. 'a connector token is kept by wa-vault, and keys.lua is not the store for it any more' }
  end
  local login = '/mcp ' .. id .. ' login'
  -- Ruling 7: an ask needs a person at this chat. Anywhere else the answer is the state and the step.
  -- A master's own top-level session is the operator's surface (ctx.top_level_master): the interactive
  -- flag is not required of it, only the ask page itself.
  local top = ctx.top_level_master == true
  if ctx.role ~= 'master' or ctx.subagent or type(io) ~= 'table' or type(io.ask) ~= 'function'
      or (io.interactive ~= true and not top) then
    return { ok = false, error = 'mcp_needs_token', id = id, state = 'needs_token', asked = 'nobody',
      token = { name = entry, header = header }, next = login .. ' in an interactive chat',
      note = id .. ' needs token ' .. entry .. ': it is entered at an interactive chat (' .. login .. '); nothing was asked here' }
  end
  -- Ruling 3 and the vault's own presence, BEFORE the page opens: nobody types into a vault that cannot take it.
  local url = vault.url()
  local base, where = mcp.vault_base(url)
  if not base then
    if where == 'unset' then
      return { ok = false, error = 'vault_unset', id = id, state_word = 'vault down',
        note = 'vault down: this process has no wa-vault (WASM_AGENT_VAULT_URL is unset); nothing was asked or sent' }
    end
    return { ok = false, error = 'vault_plain_http', id = id, state_word = 'vault refused',
      note = 'the vault at ' .. tostring(url) .. ' is reached over plain http on the network; a token is not sent there' }
  end
  local entries, code, cause = vault.mcp_entries()
  if not entries then
    if code == 'vault_too_old' then
      return { ok = false, error = 'vault_too_old', id = id, state_word = 'vault too old',
        note = 'vault too old for connector tokens: wa-vault at ' .. base .. ' has no /mcp route; nothing was asked' }
    end
    return { ok = false, error = 'vault_unreachable', id = id, state_word = 'vault down',
      note = 'vault down: wa-vault at ' .. base .. ' did not answer (' .. tostring(cause or code) .. '); nothing was asked or sent' }
  end
  local scheme, _, authority = mcp.url_parts(definition.url)
  local prefix = header:lower() == 'authorization' and 'Bearer ' or ''
  local lines = {
    tostring(authority) .. ' - asked by ' .. tostring(opts.asked_by or 'you'),
    header .. ': ' .. prefix .. '\u{2022}\u{2022}\u{2022}\u{2022}',
    'kept by wa-vault as ' .. entry .. ' and sent only to ' .. tostring(scheme) .. '://' .. tostring(authority) .. '; this chat never keeps it',
  }
  local existing = entries[entry]
  if type(existing) == 'table' then lines[#lines + 1] = 'replaces the token stored for ' .. tostring(existing.upstream_host) end
  local value = io.ask(balloon.page({ title = 'Token for ' .. id, lines = lines, input = 'secret',
    placeholder = 'paste the token (without ' .. (prefix ~= '' and prefix or 'a prefix') .. ')' }))
  if type(value) ~= 'string' or value == '' then
    value = nil
    return { ok = false, error = 'cancelled', id = id, state = 'needs_token', note = 'nothing stored: ' .. id .. ' is as it was' }
  end
  local stored, message, why = vault.set_mcp_token(entry, { value = value, upstream = definition.url, header = header })
  value = nil
  if not stored then
    return { ok = false, error = 'mcp_token_not_stored', id = id, cause = why,
      note = 'not stored: wa-vault answered ' .. tostring(message) .. (why and (' (' .. tostring(why) .. ')') or '') }
  end
  local recorded = mcp.record_vault_token(id, stored)
  if not recorded.ok then
    return { ok = false, error = recorded.error, id = id, stored = true,
      note = 'stored in wa-vault, but this connector did not record it (' .. tostring(recorded.error) .. '); ' .. login .. ' again' }
  end
  local on = mcp.token_stored(id, ctx)
  on.stored = true
  return on
end

return M
