-- wa-vault: provider credentials this node *uses* and cannot *read* (docs/VAULT.md).
--
-- The agent has a shell running as the node's own user, so a key in this process's environment, its
-- files or its memory is a key the agent can print. With `WASM_AGENT_VAULT_URL` set, no key reaches
-- this process at all: a vaulted route sends its request to the vault with `PLACEHOLDER` where the
-- credential would be, and the vault - a separate process with its own storage - drops that header,
-- sets the real one and streams the upstream's answer back. Unset, nothing here is consulted and every
-- route behaves exactly as before.
local json = dofile("lua/vendor/json.lua")

local M = {}

-- What a vaulted route sends instead of a credential. Not a secret, and deliberately recognisable in
-- a log: the vault refuses to forward it, so seeing it upstream would itself be the bug.
M.PLACEHOLDER = "wa-vault-brokered"

-- The routes the vault serves, and the upstream host each one stands in for (for the attribution
-- rules in provider.lua, which belong to the service and not to the address we reach it by).
M.ROUTES = {
  ["opencode-go"] = { path = "/opencode-go/v1", upstream_host = "opencode.ai" },
  -- A Claude subscription (OAuth). The vault holds the account tokens, refreshes them and sets the
  -- Bearer header; the node posts `<base>/v1/messages` with the placeholder (vault/wa_vault.py).
  ["anthropic"] = { path = "/anthropic", upstream_host = "api.anthropic.com" },
  -- AN ANTHROPIC API KEY (mission anthropic-api-is-a-provider): the same upstream as the subscription and a
  -- different credential. The vault drops every inbound auth header, sets x-api-key and the API version, and
  -- refuses an anthropic-beta on this route by name (vault/wa_vault.py), so no key and no subscription header
  -- ever reaches this process or the upstream from here.
  ["anthropic-api"] = { path = "/anthropic-api", upstream_host = "api.anthropic.com" },
}

function M.url(provider_id)
  -- An explicit per-route override; `native` opts this route out of the global setting.
  -- Errors never fall back.
  local variable = ({["opencode-go"]="WASM_AGENT_OPENCODE_GO_VAULT_URL"})[provider_id]
  local specific = variable and host.getenv(variable)
  if specific == "native" then return nil end
  if type(specific) == "string" and specific ~= "" then return (specific:gsub("/+$", "")) end
  local ok, value = pcall(function() return host.getenv("WASM_AGENT_VAULT_URL") end)
  if not ok or type(value) ~= "string" or value == "" then return nil end
  return (value:gsub("/+$", ""))
end

-- The base URL a vaulted provider is reached at, or nil when there is no vault or no such route.
function M.base(provider_id)
  local url, route = M.url(provider_id), M.ROUTES[provider_id]
  if not url or not route then return nil end
  return url .. route.path
end

-- `{providers = {[id] = {configured, enabled, ...}}}` from the vault, or nil and a failure in the
-- credential lane's shape. Presence only: the vault has no endpoint that returns a value.
function M.status(provider_id)
  local url = M.url(provider_id)
  if not url then return nil, { code = "vault_unset", message = "WASM_AGENT_VAULT_URL is not set" } end
  local ok, raw = pcall(host.http, "GET", url .. "/status", json.encode({ Accept = "application/json" }), "")
  if not ok then return nil, { code = "vault_unreachable", message = tostring(raw) } end
  local decoded, response = pcall(json.decode, raw or "")
  if not decoded or type(response) ~= "table" or response.error then
    return nil, { code = "vault_unreachable",
      message = "wa-vault at " .. url .. " did not answer: " .. tostring(type(response) == "table" and response.error or raw) }
  end
  if tonumber(response.status) ~= 200 then
    return nil, { code = "vault_unreachable", message = "wa-vault /status answered HTTP " .. tostring(response.status) }
  end
  local parsed, payload = pcall(json.decode, response.body or "")
  if not parsed or type(payload) ~= "table" or type(payload.providers) ~= "table" then
    return nil, { code = "vault_unreachable", message = "wa-vault /status answered a body that is not its status" }
  end
  return payload, nil
end

-- One JSON call to the vault's node-side door; the payload or nil and a sentence. The vault's
-- answers carry presence, never a value, so the payload is safe to print. `provider_id` picks the
-- route's vault, so a per-route URL reaches the same vault the provider is brokered through.
local function call(method, path, body, provider_id)
  local url = M.url(provider_id)
  if not url then return nil, "no vault: WASM_AGENT_VAULT_URL is not set" end
  local ok, raw = pcall(host.http, method, url .. path,
    json.encode({ Accept = "application/json", ["Content-Type"] = "application/json" }),
    body and json.encode(body) or "")
  if not ok then return nil, tostring(raw) end
  local decoded, response = pcall(json.decode, raw or "")
  if not decoded or type(response) ~= "table" then return nil, "wa-vault answered something that is not JSON" end
  if response.error then return nil, "wa-vault at " .. url .. " is unreachable: " .. tostring(response.error) end
  local parsed, payload = pcall(json.decode, response.body or "")
  if not parsed or type(payload) ~= "table" then payload = {} end
  local status = tonumber(response.status) or 0
  if status < 200 or status >= 300 then
    local err = type(payload.error) == "table" and payload.error or {}
    return nil, tostring(err.message or ("HTTP " .. status)), tostring(err.code or status)
  end
  return payload
end

-- The node-side login door (vault/wa_vault.py, `ProxyHandler.login`).
-- A pasted API key, straight to the vault's key file (`<data>/keys/<provider>.key`). Replaces the one
-- stored and turns the provider on; the answer is presence only.
function M.set_key(provider_id, key) return call("POST", "/login/" .. provider_id, { key = key }, provider_id) end

-- The Claude-subscription sign-in, in two steps, and the account switch. The vault makes the PKCE pair
-- and keeps the verifier; the node gets the authorize URL to show, then hands back what the person
-- pasted. Every answer is presence only: accounts, which is active, whether one was refused.
function M.anthropic_login_start() return call("POST", "/login/anthropic/start", {}, "anthropic") end
function M.anthropic_login_finish(code) return call("POST", "/login/anthropic/finish", { code = code }, "anthropic") end
function M.anthropic_use(account) return call("POST", "/login/anthropic/use", { account = account }, "anthropic") end

return M
