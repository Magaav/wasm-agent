-- /login lists the API-key route beside the subscription, and a pasted key goes to wa-vault and noplace else
-- (run by scripts/test-anthropic-api-key.py against the vault it started).
local provider = dofile("lua/core/provider.lua")
local manager = dofile("lua/core/provider_management.lua")
local model_cli = dofile("lua/core/model_cli.lua")
local balloon = dofile("lua/core/balloon.lua")
local vault = dofile("lua/core/vault.lua")

local checks, failures = 0, 0
local function ok(value, label)
  checks = checks + 1
  if not value then failures = failures + 1; print("FAIL " .. label) end
end

ok(vault.base("anthropic-api") ~= nil, "the caller set WASM_AGENT_VAULT_URL to its vault")

-- The list names the route, beside the subscription.
local listing = balloon.text(manager.login_views(manager.state("local-operator"), {}), balloon.WIDTH)
ok(listing:find("Anthropic (API key)", 1, true) ~= nil, "/login lists Anthropic (API key)")
ok(listing:find("Anthropic (Claude subscription)", 1, true) ~= nil, "and the subscription is still there")

-- Paste the key on the route's own page: it goes to the vault in a secret field and is dropped here.
local key = "sk-ant-api03-fixture-KEY-0001"
local index
for at, row in ipairs(manager.state().providers) do if row.id == "anthropic-api" then index = at end end
ok(index ~= nil, "the route is one of /login's rows")
local answers = { { action = "select", index = index }, { action = "select", index = 1 }, { action = "submit", text = key }, { action = "cancel" } }
local specs, printed = {}, {}
local function scripted()
  return function(spec)
    specs[#specs + 1] = spec
    local answer = table.remove(answers, 1) or { action = "cancel" }
    return answer
  end
end
local io_ = { print = function(text) printed[#printed + 1] = tostring(text) end,
  copy = function() return true end }
io_.show = function(pages) return balloon.flow(pages, { open = scripted(), close = function() end }) end
manager.login_cli(io_)

local secret_field
for _, spec in ipairs(specs) do if spec.input == "secret" then secret_field = secret_field or spec end end
ok(secret_field ~= nil, "the key is asked for in a secret field, never on the chat line")
ok(not table.concat(printed, "\n"):find(key, 1, true), "the key is never printed into the transcript")
ok(not dofile("lua/vendor/json.lua").encode(specs):find(key, 1, true), "and no page carries it either")

local state = manager.state("local-operator")
local row
for _, candidate in ipairs(state.providers) do if candidate.id == "anthropic-api" then row = candidate end end
ok(row and row.source == "vault", "the route is reached through the vault")
ok(row and row.configured == true, "and the vault says the key is configured")
ok(provider.active().id == "anthropic-api", "the route is the one in use after the login")
ok(provider.active().api_key == vault.PLACEHOLDER, "this process holds only the placeholder")

-- /model lists the models of the route, the default first.
local listed = table.concat(provider.list_models(), ",")
ok(listed == "claude-haiku-5-5,claude-sonnet-5-5,claude-opus-5-5,claude-fable-5-2", "/model lists: " .. listed)
local picked = model_cli.model({ print = function() end, panel = function(spec)
  for at, option in ipairs(spec.options) do
    if option.label == "claude-sonnet-5-5" then return { action = "select", index = at } end
  end
  return { action = "cancel" }
end })
ok(picked == true and provider.settings().model == "claude-sonnet-5-5", "picking a model in /model sets it")

print(string.format("anthropic api key /login: %d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
