-- The Anthropic API-KEY route, offline: its profile, its headers, its refusals, and the money
-- (mission anthropic-api-is-a-provider).
--
-- What this row is for: the two Anthropic routes are the easiest pair in this tree to confuse, and confusing
-- them spends the wrong account. An API-KEY request must carry the key and the protocol version and NOTHING of
-- the subscription's - no anthropic-beta, no claude-cli user agent, no x-app, no system prefix - because the
-- subscription's headers exist to make an OAuth session work and the account behind them is a different one.
-- So the header sets are asserted by NAME here, on both routes, and the subscription's is asserted unchanged.
--
-- The rest is money: the route's prices are DATA (config/model-prices.json, dated, sourced) and this row prices
-- three requests by hand, including one over Claude Haiku 5.5's 100,000-token tier boundary and one with cache
-- reads and writes at their own rates, then drives the daily ceiling to a refusal and proves a turn already
-- running is not refused (round 2).
--
-- Hermetic: no network, no vault, no database. The state file the day book lives in goes to this row's scratch
-- home, and the vault variables are cleared by scripts/lib/test-provider.lua's getenv.
local fixture = dofile('scripts/lib/test-provider.lua')
local scratch = dofile('scripts/lib/scratch-home.lua')
local why = scratch.guard('test-anthropic-api-key.lua')
if why then print('REFUSED ' .. why); os.exit(2) end

local json = dofile('lua/vendor/json.lua')
local checks, failures = 0, 0
local function ok(value, label)
  checks = checks + 1
  if not value then failures = failures + 1; print('FAIL ' .. label) end
  return value
end

-- The environment this row reasons about: a key that ends in a newline (the ordinary shape of a key that came
-- out of a file or a shell variable), and no vault anywhere near it.
local env = { ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n' }
-- The REAL getenv, captured once: fixture.getenv falls back to `host.getenv` at call time, so a second fixture
-- installed without it would fall back to the FIRST fixture and answer a variable the row had just unset.
local real_getenv = host.getenv
host.getenv = fixture.getenv(env, real_getenv)

local adapter = dofile('lua/core/adapters/anthropic_messages.lua')
local provider = dofile('lua/core/provider.lua')
local spend = dofile('lua/core/spend.lua')

local function route(id)
  for _, candidate in ipairs(provider.providers()) do if candidate.id == id then return candidate end end
end

-- ---- 1. the profile ---------------------------------------------------------------------------
local api = ok(route('anthropic-api'), 'the route anthropic-api exists')
local subscription = ok(route('anthropic'), 'the subscription route is still there')
ok(api.label == 'Anthropic (API key)', 'its label is Anthropic (API key): ' .. tostring(api.label))
ok(api.transport == 'anthropic-messages', 'it speaks the Messages protocol')
ok(api.credential == 'x-api-key', 'its credential is x-api-key')
ok(api.subscription ~= true, 'it is NOT a subscription')
ok(api.pi_provider == 'anthropic', 'its ids are Anthropic\'s')
ok(api.default_model == 'claude-haiku-5-5', 'the default model is claude-haiku-5-5')
ok(table.concat(api.models, ',') == 'claude-haiku-5-5,claude-sonnet-5-5,claude-opus-5-5,claude-fable-5-2',
  'the ids are the current four: ' .. table.concat(api.models, ','))
ok(api.limits_from_replies ~= true, 'no rate-limit windows are read off a reply (that is the subscription\'s)')
ok(api.base_url == 'https://api.anthropic.com', 'with no vault it is reached directly: ' .. tostring(api.base_url))
ok(api.upstream_host == 'api.anthropic.com', 'its attribution host is api.anthropic.com')

-- ---- 2. the headers, by name, on both routes ---------------------------------------------------
local function names(headers)
  local out = {}
  for name in pairs(headers) do out[#out + 1] = name:lower() end
  table.sort(out)
  return out
end
local key_headers = provider.request_headers(api, adapter, { session_id = 'session-1' })
ok(key_headers['x-api-key'] == 'sk-ant-fixture-0001',
  'the key reaches the header with its trailing newline trimmed: ' .. tostring(key_headers['x-api-key']))
ok(key_headers['Authorization'] == nil, 'an API key is not sent as an Authorization header')
ok(key_headers['anthropic-version'] == '2023-06-01', 'the API version header is sent')
local expected = { 'accept', 'anthropic-version', 'content-type', 'user-agent', 'x-api-key' }
ok(table.concat(names(key_headers), ',') == table.concat(expected, ','),
  'the header set is exactly the protocol\'s and the key: ' .. table.concat(names(key_headers), ','))
local banned = provider.subscription_header_names(adapter)
local carried = {}
for _, name in ipairs(banned) do
  if key_headers[name] ~= nil then carried[#carried + 1] = name end
end
ok(#carried == 0, 'none of the subscription\'s headers is on an api-key request: ' .. table.concat(carried, ','))
ok(tostring(key_headers['User-Agent']):find(provider.subscription_user_agent(adapter), 1, true) == nil,
  'and it does not claim to be the subscription client: ' .. tostring(key_headers['User-Agent']))

-- The subscription's own set is unchanged: it still carries its betas, its client identity and its version.
local subscription_headers = provider.request_headers(subscription, adapter, { session_id = 'session-1', managed_effort = true })
ok(subscription_headers['anthropic-beta'] ~= nil and subscription_headers['anthropic-beta']:find('oauth-2025-04-20', 1, true) ~= nil,
  'the subscription still sends its OAuth betas: ' .. tostring(subscription_headers['anthropic-beta']))
ok(subscription_headers['x-app'] == 'cli' and tostring(subscription_headers['User-Agent']):find('^claude%-cli/') ~= nil,
  'the subscription still sends pi\'s client identity')
ok(subscription_headers['anthropic-version'] == '2023-06-01', 'the subscription still sends the version')
ok(subscription_headers['x-api-key'] == nil, 'the subscription never carries an api key header')
ok(tostring(subscription_headers['Authorization']):find('^Bearer ') ~= nil, 'the subscription still sends its Bearer placeholder')

-- ---- 3. a key that is not a key ----------------------------------------------------------------
local whitespace = select(2, pcall(provider.credential_value, { id = 'anthropic-api', api_key = 'sk-ant aaa' }))
ok(tostring(whitespace):find('anthropic_api_key_malformed', 1, true) ~= nil,
  'whitespace INSIDE a key is refused by name: ' .. tostring(whitespace))
local empty = select(2, pcall(provider.credential_value, { id = 'anthropic-api', api_key = '  \r\n ' }))
ok(tostring(empty):find('anthropic_api_key_refused', 1, true) ~= nil, 'an empty key is refused by name')
ok(tostring(empty):find('/login', 1, true) ~= nil, 'and the refusal names the door that sets it: ' .. tostring(empty))
ok(tostring(empty):find('ANTHROPIC_API_KEY', 1, true) ~= nil, 'and the variable a vault-less node uses')
ok(provider.credential_value({ id = 'anthropic-api', api_key = '\r\n sk-ant-clean \t' }) == 'sk-ant-clean',
  'ASCII whitespace at both ends is trimmed, whatever order it arrives in')

-- ---- 4. the two named refusals -----------------------------------------------------------------
local function refusal(status, body, retry)
  return provider.anthropic_api_refusal(api, status, body, retry)
end
local refused = refusal(401, '{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}')
ok(tostring(refused):find('anthropic_api_key_refused', 1, true) ~= nil, '401 is anthropic_api_key_refused: ' .. tostring(refused))
ok(tostring(refused):find('/login', 1, true) ~= nil, 'and the refusal names /login, the real door')
ok(tostring(refused):find('wa vault set', 1, true) == nil, 'and it does NOT name the Rust vault, which this route cannot read')
ok(tostring(refused):find('nothing was retried', 1, true) ~= nil, 'and says it was not retried')
local absent = refusal(401, '{"error":{"code":"vault_credential_absent","message":"wa-vault holds no anthropic-api key - paste it with /login in wa chat"}}')
ok(tostring(absent):find('anthropic_api_key_refused', 1, true) ~= nil and tostring(absent):find('wa-vault holds no key for this route', 1, true) ~= nil,
  'the vault\'s own absent-key answer keeps its sentence: ' .. tostring(absent))
local billing = refusal(402, '{"type":"error","error":{"type":"billing_error","message":"Your account has an unpaid balance"}}')
ok(tostring(billing):find('anthropic_api_balance_exhausted', 1, true) ~= nil, '402 is anthropic_api_balance_exhausted: ' .. tostring(billing))
local spent = refusal(400, '{"error":{"type":"invalid_request_error","message":"Your credit balance is too low to access the API"}}')
ok(tostring(spent):find('anthropic_api_balance_exhausted', 1, true) ~= nil, 'a 400 that names the credit balance is the same refusal: ' .. tostring(spent))
local capped = refusal(429, '{"error":{"type":"rate_limit_error","message":"your usage tier spend cap has been reached"}}')
ok(tostring(capped):find('anthropic_api_balance_exhausted', 1, true) ~= nil, 'a spend-cap 429 is the balance refusal, not a wait: ' .. tostring(capped))
ok(refusal(429, '{"error":{"type":"rate_limit_error","message":"slow down"}}', 2000) == nil,
  'an ordinary 429 is left to the rate-limit retry')
ok(refusal(500, 'boom') == nil, 'a 5xx is left to the transient retry')
ok(provider.anthropic_api_refusal(subscription, 401, '{}') == nil,
  'the subscription route is not answered here: its 401 is wa-vault\'s sentence to give')
ok(provider.is_final(tostring(refused)) and provider.is_final(tostring(billing)),
  'both refusals are final, so the loop does not replay them')
ok(not provider.is_final('provider_http_429: slow down [retry_after_ms=2000]'), 'a rate limit is still not final')

-- ---- 5. the prices are data, dated and sourced -------------------------------------------------
local prices, source = spend.prices()
if not ok(type(prices) == 'table', 'the price file is readable: ' .. tostring(source)) then
  print(string.format('anthropic api key: %d checks, %d failed', checks, failures)); os.exit(1)
end
ok(tostring(prices.fetched_at):match('^%d%d%d%d%-%d%d%-%d%d$') ~= nil, 'the price file carries the date it was read: ' .. tostring(prices.fetched_at))
ok(type(prices.sources) == 'table' and #prices.sources >= 3, 'and every number\'s source is named')
for _, entry in ipairs(prices.sources) do
  ok(type(entry.url) == 'string' and entry.url:find('^https://', 1) ~= nil, 'a source url: ' .. tostring(entry.url))
end
local haiku = spend.model_prices('anthropic-api', 'claude-haiku-5-5')
ok(type(haiku) == 'table' and #haiku.tiers == 2, 'Claude Haiku 5.5 has TWO prompt-length tiers')
ok(tonumber(haiku.tiers[1].up_to_prompt_tokens) == 100000 and haiku.tiers[2].up_to_prompt_tokens == nil,
  'the boundary is 100,000 tokens and the second tier has no upper bound')
ok(tonumber(haiku.tiers[1].input) == 0.1 and tonumber(haiku.tiers[1].output) == 0.5
  and tonumber(haiku.tiers[2].input) == 0.5 and tonumber(haiku.tiers[2].output) == 2.5,
  'the two tiers\' input and output prices')
ok(tonumber(haiku.tiers[1].cache_read) == 0.01 and tonumber(haiku.tiers[1].cache_write_5m) == 0.125
  and tonumber(haiku.tiers[2].cache_read) == 0.05 and tonumber(haiku.tiers[2].cache_write_5m) == 0.625,
  'and cache reads and 5-minute writes at their own prices, per tier')
for _, name in ipairs({ 'claude-sonnet-5-5', 'claude-opus-5-5', 'claude-fable-5-2' }) do
  local entry = spend.model_prices('anthropic-api', name)
  ok(type(entry) == 'table' and tonumber(entry.context) == 1000000 and tonumber(entry.max_output) == 128000,
    name .. ' carries its documented window and output cap')
end
ok(spend.priced('anthropic-api') and not spend.priced('opencode-go'),
  'only the priced route is gated and recorded')

-- ---- 6. the arithmetic, by hand ----------------------------------------------------------------
local function near(got, want) return got ~= nil and math.abs(got - want) < 1e-9 end
local small = spend.dollars('anthropic-api', 'claude-haiku-5-5',
  { input_tokens = 50000, output_tokens = 1000 })
ok(near(small, 50000 * 0.1 / 1e6 + 1000 * 0.5 / 1e6), '50k in + 1k out at tier 1 = $0.0055: ' .. tostring(small))
local cached = spend.dollars('anthropic-api', 'claude-haiku-5-5',
  { input_tokens = 60000, output_tokens = 1000, cache_read_tokens = 40000, cache_write_tokens = 10000 })
ok(near(cached, (10000 * 0.1 + 40000 * 0.01 + 10000 * 0.125 + 1000 * 0.5) / 1e6),
  'cache reads and writes are priced at their own rates: ' .. tostring(cached))
local at_bound = spend.dollars('anthropic-api', 'claude-haiku-5-5', { input_tokens = 100000 })
ok(near(at_bound, 100000 * 0.1 / 1e6), 'exactly 100,000 prompt tokens is still tier 1: ' .. tostring(at_bound))
local over = spend.dollars('anthropic-api', 'claude-haiku-5-5', { input_tokens = 100001 })
ok(near(over, 100001 * 0.5 / 1e6), 'one token over is tier 2, at five times the input rate: ' .. tostring(over))
local with_cache_over = spend.dollars('anthropic-api', 'claude-haiku-5-5',
  { input_tokens = 200000, cache_read_tokens = 150000, cache_write_tokens = 10000, output_tokens = 100 })
ok(near(with_cache_over, (40000 * 0.5 + 150000 * 0.05 + 10000 * 0.625 + 100 * 2.5) / 1e6),
  'over the boundary the cache prices are the higher tier\'s too: ' .. tostring(with_cache_over))

-- ---- 7. the day book, and the ceiling -----------------------------------------------------------
local function reset()
  pcall(host.write_file, dofile('lua/core/state.lua').path(spend.FILE), '')
end
reset()
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 50000, output_tokens = 1000 }, { session = 'session-1' })
local bucket = ok(spend.today_spend('anthropic-api'), 'the day book has today\'s bucket')
ok(bucket and math.abs(bucket.usd - 0.0055) < 1e-9, 'its dollars are the request\'s: ' .. tostring(bucket and bucket.usd))
ok(bucket and bucket.input == 50000 and bucket.output == 1000 and bucket.cache_read == 0 and bucket.cache_write == 0,
  'and its four token counts')
local document = spend.read()
local entry = document.sessions['session-1']
ok(type(entry) == 'table' and math.abs(entry.usd - 0.0055) < 1e-9, 'the session\'s share is recorded too')
local report = table.concat(spend.report('anthropic-api', 'session-1'), '\n')
ok(report:find('$0.0055', 1, true) ~= nil, '/stats reads the dollars: ' .. report)
ok(report:find('cache read', 1, true) ~= nil and report:find('this session', 1, true) ~= nil, 'and the tokens and the session')
ok(report:find('claude-haiku-5-5', 1, true) ~= nil, 'and the model that spent it')

-- A ceiling the day has already crossed.
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_SPEND_DAILY_USD = '0.001' }, real_getenv)
local refused_turn = spend.gate('anthropic-api', { round = 1 })
ok(tostring(refused_turn):find('anthropic_api_daily_ceiling', 1, true) ~= nil,
  'the ceiling refuses a NEW turn by name: ' .. tostring(refused_turn))
ok(tostring(refused_turn):find('WASM_AGENT_SPEND_DAILY_USD', 1, true) ~= nil and tostring(refused_turn):find('/stats', 1, true) ~= nil,
  'and names the knob that raises it and where the spend is read')
ok(spend.gate('anthropic-api', { round = 2 }) == nil, 'a turn already running finishes its own rounds')
ok(spend.gate('anthropic-api', { round = nil, kind = 'compact' }) == nil, 'a compaction inside a turn is not a new turn')
ok(spend.gate('anthropic-api', { round = 1, kind = 'plan' }) ~= nil, 'a new turned asked straight at round 1 is refused')
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_SPEND_DAILY_USD = 'off' }, real_getenv)
ok(spend.ceiling_usd('anthropic-api') == nil and spend.gate('anthropic-api', { round = 1 }) == nil,
  'off is no ceiling, said on purpose')
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n' }, real_getenv)
ok(spend.ceiling_usd('anthropic-api') == spend.DEFAULT_CEILING_USD, 'unset is the default ceiling, not no ceiling')
ok(spend.gate('anthropic-api', { round = 1 }) == nil, 'and a day under it is not refused')

-- ---- 8. the body: the API's own shape, and none of the subscription's --------------------------
local messages = { { role = 'system', content = 'wa system prompt' }, { role = 'user', content = 'hello' } }
local tools = { { type = 'function', ['function'] = { name = 'run', description = 'run code',
  parameters = { type = 'object', properties = {} } } } }
local key_body = adapter.request(messages, tools, { model = 'claude-haiku-5-5', stream = true,
  max_tokens = 1024, api_key_effort = 'medium' })
ok(#key_body.system == 1 and key_body.system[1].text == 'wa system prompt',
  'an api-key body has ONE system block: wa\'s own, with no Claude Code prefix')
ok(key_body.system[1].cache_control ~= nil and key_body.tools[1].cache_control ~= nil,
  'the prompt-cache breakpoints the adapter places are still placed')
ok(key_body.thinking == nil or (key_body.thinking.type == 'adaptive' and key_body.thinking.display == nil),
  'thinking is the API\'s shape, not pi\'s: ' .. json.encode(key_body.thinking))
ok(key_body.output_config == nil or key_body.output_config.effort == 'medium', 'the effort is top-level')
ok(key_body.stream == true and key_body.tools[1].name == 'run', 'streamed, with the run tool')
local subscription_body = adapter.request(messages, tools, { model = 'claude-haiku-5-5', stream = true,
  max_tokens = 1024, subscription = true, effort = 'medium', managed_effort = false })
ok(#subscription_body.system == 2 and subscription_body.system[1].text == adapter.SUBSCRIPTION_SYSTEM_PREFIX,
  'the subscription body still carries the reported Claude Code prefix')

print(string.format('anthropic api key: %d checks, %d failed', checks, failures))
os.exit(failures == 0 and 0 or 1)
