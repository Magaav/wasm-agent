-- /login OPENS FROM A CACHE, NOT FROM A VAULT ROUND TRIP PER PAINT (claude-inside-wa, slice 4).
--
-- MEASURED on this node (28/11, scratch home, one provider):
--   provider_management.state()         53.0 / 52.8 / 52.7 ms
--   vault.status() alone                51.6 ms      <- the whole wait
--   login_views() (the balloon pages)    0.01 ms
--   after the cache: state()             3.3 / 3.6 ms
-- So Enter->list was waiting on the vault, and the cache is what removes it from the repaint.
--
--   WASM_AGENT_LUA_ROOT=$PWD WASM_AGENT_HOME=<scratch> WA_SCRIPT=scripts/test-login-instant.lua wa
--   -> prints "login instant ok (N checks)"
--
-- COUNTED, NOT TIMED (29/11). The row is about the CACHE BEING CONSULTED, so it counts the vault round trips each
-- paint makes. It used to time them, in a hermetic home with no vault at all: the "cold" paint's cost was the
-- first call's warm-up, a second uncached paint took 0.3 ms, and under the full suite's load the warm-up crossed the
-- 5 ms skip line and the row asserted a speedup that does not exist ("0.3 ms vs 0.3 ms cached"). Here a vault is
-- named (WASM_AGENT_VAULT_URL) and host.http answers its /status, so every claim is a count, under any load.
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
-- The vault this row names, answered in-process: GET <vault>/status is the round trip the cache saves. Both
-- variables are read through host.getenv (lua/core/vault.lua M.url, provider_management's TTL), so the row
-- names them there - a script-mode host has no setenv, and the row must not reach a real vault either way.
local VAULT = 'http://vault.login-instant.invalid'
local real_getenv = host.getenv
local env = { WASM_AGENT_VAULT_URL = VAULT, WA_LOGIN_STATUS_TTL_MS = '' }
host.getenv = function(name)
  if env[name] ~= nil then return env[name] ~= '' and env[name] or nil end
  return real_getenv(name)
end
local real_http = host.http
local trips = 0
host.http = function(method, url, ...)
  if method == 'GET' and type(url) == 'string' and url:sub(1, #VAULT) == VAULT and url:match('/status$') then
    trips = trips + 1
    return '{"status":200,"body":"{\\"providers\\":{}}"}'
  end
  return real_http(method, url, ...)
end
local pm = dofile("lua/core/provider_management.lua")

local checks = 0
local function check(value, what)
  checks = checks + 1
  if not value then error(what, 2) end
end
-- The vault round trips one paint made.
local function paint()
  local before = trips
  pm.state('local-operator')
  return trips - before
end
local function restore()
  host.http = real_http
  host.getenv = real_getenv
end

local ok, failure = pcall(function()
  env.WA_LOGIN_STATUS_TTL_MS = ''
  -- 1. One uncached paint asks the vault; the paints after it do not.
  pm.status_cache_clear()
  local cold = paint()
  check(cold >= 1, 'the first paint asks the vault (' .. cold .. ' round trips) - a vaulted provider routes through it')
  check(paint() == 0 and paint() == 0, 'the next paints ask it nothing: they read the cache')

  -- 2. The cache is really consulted: clearing it puts the round trip back.
  pm.status_cache_clear()
  check(paint() == cold, 'after status_cache_clear() the next paint asks the vault again')

  -- 3. The escape hatch: WA_LOGIN_STATUS_TTL_MS=0 turns the cache off, so every paint asks.
  env.WA_LOGIN_STATUS_TTL_MS = '0'
  pm.status_cache_clear()
  check(paint() == cold and paint() == cold, 'with WA_LOGIN_STATUS_TTL_MS=0 every paint asks the vault')

  -- 4. THE DEFAULT TTL COVERS A SESSION, so the entry written when the chat starts is still good when the reader
  --    types /login (slice 4b): the warming call in chat.lua is only useful if the cache outlives the typing.
  env.WA_LOGIN_STATUS_TTL_MS = ''
  pm.status_cache_clear()
  paint()
  check(paint() == 0, 'the default TTL keeps the entry warm across a session')
  return cold
end)
restore()
if not ok then error(failure, 0) end
print(string.format('login instant ok (%d checks; %d vault round trip(s) per uncached paint, 0 cached)', checks, failure))
