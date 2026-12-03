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
ok(refusal(503, '{"error":{"type":"overloaded_error","message":"payment provider hiccup"}}') == nil,
  'and a 5xx whose body happens to say payment is still an outage, not a verdict')
ok(refusal(400, '{"error":{"type":"invalid_request_error","message":"payment required"}}') ~= nil,
  'a 400 that names payment IS the balance refusal')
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
-- The book is APPEND-ONLY: one line per reply, so two sessions in one home cannot lose each other's rows
-- (lua/core/state.lua has no locked update for a non-selection key: :104 locks only selection keys, :124-133
-- is a plain file write). This row reads the lines back through the same API /stats uses.
local function reset()
  pcall(host.delete_file, spend.path_for(spend.today()))
end
reset()
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 50000, output_tokens = 1000 }, { session = 'session-1' })
local bucket = ok(spend.today_spend('anthropic-api'), 'the day book has today\'s bucket')
ok(bucket and math.abs(bucket.usd - 0.0055) < 1e-9, 'its dollars are the request\'s: ' .. tostring(bucket and bucket.usd))
ok(bucket and bucket.input == 50000 and bucket.output == 1000 and bucket.cache_read == 0 and bucket.cache_write == 0,
  'and its four token counts')
local report = table.concat(spend.report('anthropic-api', 'session-1'), '\n')
ok(report:find('$0.0055', 1, true) ~= nil, '/stats reads the dollars: ' .. report)
ok(report:find('cache read', 1, true) ~= nil and report:find('this session', 1, true) ~= nil, 'and the tokens and the session')
ok(report:find('claude-haiku-5-5', 1, true) ~= nil, 'and the model that spent it')

-- A SECOND SESSION'S REPLY IS A SECOND LINE, and both survive: the read-modify-write that used to lose one.
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 10000, output_tokens = 0 }, { session = 'session-2' })
local two = spend.today_spend('anthropic-api')
ok(two and two.requests == 2, 'two replies, two records on the day: ' .. tostring(two and two.requests))
ok(two and math.abs(two.usd - (0.0055 + 10000 * 0.1 / 1e6)) < 1e-9, 'and the day adds both: ' .. tostring(two and two.usd))
local lines = 0
for _ in (host.read_file(spend.path_for(spend.today())) or ''):gmatch('[^\n]+') do lines = lines + 1 end
ok(lines == 2, 'the day file holds one line per reply (' .. lines .. ')')

-- A ceiling the day has already crossed, but NOT past its hard stop: $0.0065 has been spent below, the ceiling
-- here is $0.005 and 1.5x is $0.0075 - so the turn-start refusal bites and a running turn still gets its rounds.
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_SPEND_DAILY_USD = '0.005' }, real_getenv)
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

-- ---- 7b. A RUNNING TURN IS BOUNDED TOO ---------------------------------------------------------
-- $0.0155 has been spent above (0.0055 + 0.001). With a $0.02 ceiling the day is over and a NEW turn is
-- refused, but a turn already running still gets its rounds - up to 1.5x the ceiling ($0.03).
local function spent_today() local b = spend.today_spend('anthropic-api'); return b and b.usd or 0 end
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_SPEND_DAILY_USD = '0.02' }, real_getenv)
ok(spent_today() < 0.02, 'the fixture has not reached this ceiling yet: ' .. tostring(spent_today()))
ok(spend.gate('anthropic-api', { round = 2 }) == nil, 'a running turn under the ceiling keeps its rounds')
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 100000, output_tokens = 0 }, { session = 'session-1' })
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 100000, output_tokens = 0 }, { session = 'session-1' })
ok(spent_today() > 0.02 and spent_today() < 0.03, 'now the day is past the ceiling and under the hard stop: ' .. tostring(spent_today()))
local new_turn = spend.gate('anthropic-api', { round = 1 })
ok(tostring(new_turn):find('anthropic_api_daily_ceiling', 1, true) ~= nil, 'a NEW turn is refused: ' .. tostring(new_turn))
ok(spend.gate('anthropic-api', { round = 2 }) == nil, 'and the turn already running is STILL allowed its rounds')
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 300000, output_tokens = 0 }, { session = 'session-1' })
ok(spent_today() > 0.03, 'past 1.5x the ceiling: ' .. tostring(spent_today()))
local stopped = spend.gate('anthropic-api', { round = 4 })
ok(tostring(stopped):find('spend_ceiling_hard_stop', 1, true) ~= nil, 'the NEXT ROUND is refused by its own name: ' .. tostring(stopped))
ok(tostring(stopped):find('anthropic_api_daily_ceiling', 1, true) == nil, 'and it is NOT the turn-start refusal')
ok(tostring(stopped):find('work done so far is kept', 1, true) ~= nil, 'and it says the turn ends with its work')
ok(spend.gate('anthropic-api', { round = nil, kind = 'compact' }) ~= nil, 'a compaction in that turn is a round too')
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_SPEND_DAILY_USD = 'off' }, real_getenv)
ok(spend.gate('anthropic-api', { round = 4 }) == nil, 'off is no hard stop either')
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n' }, real_getenv)

-- ---- 7c. THE GUARD FAILS CLOSED ---------------------------------------------------------------
-- A price file this process cannot read, and a model it does not price: both refuse BEFORE a request, by
-- name. The earlier version recorded such a request at $0 and let it through.
for _, name in ipairs(api.models) do
  ok(type(spend.model_prices('anthropic-api', name)) == 'table', name .. ' has a price entry in the data file')
  local entry = spend.model_prices('anthropic-api', name)
  if type(entry) == 'table' then
    for _, tier in ipairs(entry.tiers or {}) do
      ok(tonumber(tier.input) and tonumber(tier.output) and tonumber(tier.cache_read)
        and tonumber(tier.cache_write_5m) and tonumber(tier.cache_write_1h),
        name .. ' prices input, output, cache read, 5m and 1h writes in every tier')
    end
  end
end
ok(spend.require('anthropic-api', 'claude-haiku-5-5') == nil, 'a priced model passes the guard')
local unpriced = spend.require('anthropic-api', 'claude-not-a-model')
ok(tostring(unpriced):find('unpriced_model', 1, true) ~= nil, 'an unpriced model is refused by name: ' .. tostring(unpriced))
ok(tostring(unpriced):find('not started', 1, true) ~= nil, 'and says no request was made')
local real_prices_path = spend.prices_path()
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_MODEL_PRICES = '/nonexistent/model-prices.json' }, real_getenv)
spend.forget_prices()
ok(spend.priced('anthropic-api') == false, 'with no readable price file the route is not priced')
local unreadable = spend.require('anthropic-api', 'claude-haiku-5-5')
ok(tostring(unreadable):find('model_prices_unreadable', 1, true) ~= nil, 'and the guard REFUSES rather than passing: ' .. tostring(unreadable))
ok(tostring(unreadable):find('not started', 1, true) ~= nil, 'and says no request was made')
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_MODEL_PRICES = real_prices_path }, real_getenv)
spend.forget_prices()
ok(spend.require('anthropic-api', 'claude-haiku-5-5') == nil, 'and a readable one passes again')

-- ---- 7c2. THE BOOK THAT CANNOT BE WRITTEN -----------------------------------------------------
-- A reply nobody can record is spend nobody can see: the ceiling would never arrive. So the capability is
-- asked for before a request, and a write that FAILS refuses the next round with that reply's own numbers.
local real_append = host.append_file
ok(type(real_append) == 'function', 'this host has append_file, so the book can be written')
ok(spend.can_record() == true and spend.require('anthropic-api', 'claude-haiku-5-5') == nil, 'and the guard passes')
host.append_file = nil
spend.WRITE_FAILURE = nil
ok(spend.can_record() == false, 'with no append_file the capability answers false')
local unwritable = spend.require('anthropic-api', 'claude-haiku-5-5')
ok(tostring(unwritable):find('spend_book_unwritable', 1, true) ~= nil, 'and the guard REFUSES by that name: ' .. tostring(unwritable))
ok(tostring(unwritable):find('not started', 1, true) ~= nil, 'before the turn starts')
ok(tostring(unwritable):find('ceiling would never arrive', 1, true) ~= nil, 'and says what an unrecorded spend means')
local no_record, why_not = spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 50000, output_tokens = 1000 }, { session = 's-x' })
ok(no_record == nil and tostring(why_not):find('spend_book_unwritable', 1, true) ~= nil, 'a record with no book answers the same name')
ok(type(spend.write_failure()) == 'table', 'and the failure is remembered')
host.append_file = real_append

-- The append itself fails (a read-only or full state directory): the reply is paid for, so its numbers travel.
host.append_file = function() return false end
spend.WRITE_FAILURE = nil
local wrote, detail = spend.record('anthropic-api', 'claude-haiku-5-5',
  { input_tokens = 50000, output_tokens = 1000 }, { session = 's-y' })
ok(wrote == nil and tostring(detail):find('spend_book_unwritable', 1, true) ~= nil, 'a failed append is not swallowed: ' .. tostring(detail))
local kept = spend.write_failure()
ok(type(kept) == 'table' and kept.input == 50000 and kept.output == 1000, 'the unrecorded reply is kept with its tokens')
ok(kept and math.abs((kept.usd or 0) - 0.0055) < 1e-9, 'and its dollars: ' .. tostring(kept and kept.usd))
local stopped_round = spend.gate('anthropic-api', { round = 3 })
ok(tostring(stopped_round):find('spend_book_unwritable', 1, true) ~= nil,
  'the NEXT round is refused under the same name: ' .. tostring(stopped_round))
ok(tostring(stopped_round):find('50000 input', 1, true) ~= nil and tostring(stopped_round):find('$0.0055', 1, true) ~= nil,
  'and the refusal carries the request that was already made: ' .. tostring(stopped_round))
ok(tostring(stopped_round):find('stopped at its next round', 1, true) ~= nil, 'and says the turn was stopped')
ok(spend.write_failure() == nil, 'reported once, then cleared')
ok(spend.gate('anthropic-api', { round = 4 }) == nil or tostring(spend.gate('anthropic-api', { round = 4 })):find('spend_book_unwritable', 1, true) == nil,
  'a second round is not refused by the same failure twice')
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 1000, output_tokens = 0 }, { session = 's-z' })
spend.WRITE_FAILURE = nil
host.append_file = function() return false end
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 1000, output_tokens = 0 }, { session = 's-z' })
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_SPEND_DAILY_USD = 'off' }, real_getenv)
spend.WRITE_FAILURE = nil
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 1000, output_tokens = 0 }, { session = 's-z' })
ok(spend.gate('anthropic-api', { round = 2 }) == nil, 'off disables the book refusal too: unmetered on purpose')
host.append_file = real_append
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n' }, real_getenv)
spend.WRITE_FAILURE = nil

-- ---- 7d. THE CACHE TTL THE PRICE ASSUMES -------------------------------------------------------
-- The rate a cache write is priced at is the TTL the request asked for. The adapter asks for the 5-minute
-- cache (cache_control = {type = 'ephemeral'}, no ttl field); if that ever becomes ttl: '1h', the price must
-- change with it - so the row reads the adapter's own source.
ok(spend.CACHE_TTL == '5m', 'the ledger prices cache writes at the 5-minute rate')
-- THE SOURCE THE NODE ACTUALLY RUNS. A checkout keeps it in the tree; an installed node has no tree at all
-- and runs the copy the binary carries (`dofile`'s own rule: EMBEDDED when no lua root is set). Reading only
-- the file made this section unmeasurable on the very install it is about, and this row now also runs FROM THE
-- BUILT BINARY with cwd=/ (scripts/test-binary-data-files.sh).
local function source_of(rel)
  if type(EMBEDDED) == 'table' and type(EMBEDDED[rel]) == 'string' and EMBEDDED[rel] ~= '' then
    return EMBEDDED[rel], 'embedded'
  end
  local handle = io.open(rel, 'rb')
  local text = handle and handle:read('a') or ''
  if handle then handle:close() end
  return text, 'file '
end
local adapter_source, adapter_where = source_of('lua/core/adapters/anthropic_messages.lua')
ok(adapter_source ~= '', 'the adapter source is readable (' .. tostring(adapter_where) .. ')')
ok(adapter_source:find('cache_control', 1, true) ~= nil, 'the adapter places cache_control breakpoints')
ok(adapter_source:find('ttl', 1, true) == nil,
  'and asks for NO ttl, so every breakpoint is the 5-minute cache the ledger prices')

-- ---- 7e. THE BOOK'S DAY IS THE NODE'S DAY, ON THE REAL CLOCK ----------------------------------
-- MEASURED 02/12 from a published binary: every line carried `at = 1796250` and the book wrote
-- `spend/1970-01-21.jsonl`, because both readers divided the epoch by 1000 (lua/core/spend.lua). The
-- sections above ran on the REAL host clock the whole time and still missed it, and the reason is the one
-- this section is written against: every path they built came from `spend.today()` itself, so a wrong clock
-- agreed with itself. A row that asks a clock what day it is always passes. So this section compares the
-- book against facts it does not own - `host.now()` and `os.date` - and against the file the gate goes on to
-- read.
local now = host.now()
ok(type(now) == 'number', 'host.now() answers a number')
ok(type(now) == 'number' and now >= 1e9 and now < (spend.MILLISECOND_FLOOR or 1e11),
  'host.now() is EPOCH SECONDS: ' .. tostring(now))
ok(type(spend.now_seconds) == 'function', 'spend.now_seconds() exists: the ONE reader of the clock')
if type(spend.now_seconds) == 'function' then
  ok(math.abs(spend.now_seconds() - now) < 60,
    'it reads the host clock, in the same unit: ' .. tostring(spend.now_seconds()))
  -- A MILLISECOND host is divided exactly once. The floor is what makes that a fact and not a guess.
  local real_now = host.now
  host.now = function() return now * 1000 end
  ok(math.abs(spend.now_seconds() - now) < 60, 'a millisecond host.now() is read as the same seconds')
  host.now = real_now
end
local real_day = os.date('%Y-%m-%d', math.floor(now))
ok(spend.today() == real_day, 'the book\'s day is the REAL day: ' .. spend.today() .. ', expected ' .. real_day)
ok(spend.today() ~= '1970-01-21', 'and not the 1970 day a clock divided by 1000 produces')

-- ONE DAY, ONE FILE, ONE CLOCK. The line `record` appends is in today's file with the real time on it, and
-- the gate that decides the ceiling reads THAT file - not another day's.
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_SPEND_DAILY_USD = 'off' }, real_getenv)
local day_path = spend.path_for(spend.today())
ok(day_path:find(spend.today(), 1, true) ~= nil, 'the day file is named for the day: ' .. day_path)
ok(day_path:find('1970-', 1, true) == nil, 'and never 1970')
local before_lines = 0
for _ in (host.read_file(day_path) or ''):gmatch('[^\n]+') do before_lines = before_lines + 1 end
spend.record('anthropic-api', 'claude-haiku-5-5', { input_tokens = 1000, output_tokens = 10 }, { session = 'clock-row' })
local after_lines = 0
local last_line = nil
for line in (host.read_file(day_path) or ''):gmatch('[^\n]+') do
  after_lines = after_lines + 1
  last_line = line
end
ok(after_lines == before_lines + 1, 'the record landed in TODAY\'S file (' .. tostring(before_lines) .. ' -> ' .. tostring(after_lines) .. ')')
local last_row = last_line and json.decode(last_line) or nil
ok(type(last_row) == 'table', 'and its line decodes')
ok(type(last_row) == 'table' and tonumber(last_row.at) ~= nil
  and math.abs(tonumber(last_row.at) - now) < 60,
  'the line carries the REAL time it was made: at=' .. tostring(last_row and last_row.at) .. ' vs host.now()=' .. tostring(now))
ok(type(last_row) == 'table' and tonumber(last_row.at) < 1e11,
  'in seconds, the unit the file name is made from')

-- THE GATE READS WHAT THE RECORD WROTE. A ceiling under today's spend refuses a new turn AND names the day
-- it measured: a gate on another day's file would answer "nothing spent" and let the turn through.
local spent_now = spend.today_spend('anthropic-api')
ok(spent_now ~= nil and tonumber(spent_now.usd) > 0, 'the bucket for the day sums the line just written: ' .. tostring(spent_now and spent_now.usd))
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n', WASM_AGENT_SPEND_DAILY_USD = '0.000001' }, real_getenv)
local clock_refusal = spend.gate('anthropic-api', { round = 1 })
ok(tostring(clock_refusal):find('anthropic_api_daily_ceiling', 1, true) ~= nil,
  'the ceiling refuses on the file the record wrote: ' .. tostring(clock_refusal))
ok(tostring(clock_refusal):find(real_day, 1, true) ~= nil,
  'and the refusal names the REAL day: ' .. tostring(clock_refusal))
host.getenv = fixture.getenv({ ANTHROPIC_API_KEY = 'sk-ant-fixture-0001\n' }, real_getenv)
spend.WRITE_FAILURE = nil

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
