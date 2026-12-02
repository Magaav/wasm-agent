-- WHAT A TURN COST, AND WHAT TODAY MAY STILL SPEND (mission anthropic-api-is-a-provider).
--
-- WHY. An API key is a balance, not a subscription: every token is money that runs out, and a worker that
-- loops spends it without anyone watching. The route this file serves (lua/core/provider.lua,
-- "anthropic-api") is paid per token, so two things have to be true before a fleet is pointed at it:
--
--   * the spend is VISIBLE - input, output, cache-read and cache-write tokens per request, per session and
--     per day, in dollars, read where the operator already looks (`/stats`) and by any row that asks;
--   * there is a CEILING, in dollars, that ends the spend rather than the record of it: at the ceiling a
--     NEW turn is refused by name and the turn already running finishes (the refusal is asked for at the
--     first model call of a turn, not in the middle of one).
--
-- THE PRICES ARE DATA, NOT CODE. Every rate comes from config/model-prices.json, which carries the date it
-- was read and the URL of each number; nothing here spells a price. That file's owner is the operator: when
-- Anthropic reprices, one dated edit is the whole change, and a test proves the arithmetic against it.
--
-- A PRICE TIER APPLIES TO A REQUEST, NOT TO A DAY. Claude Haiku 5.5 charges more for a prompt over 100,000
-- tokens, and the prompt length that counts is every input token the request carried - uncached input,
-- cache reads AND cache writes (Claude Haiku 5.5 overview, Pricing). So the tier is chosen per request from
-- the usage the reply reported, and cache reads and writes are priced at their own rates, never at the
-- input rate and never at zero. This is the difference between a real number and a comforting one: at
-- 1M-token worker contexts the tier is the higher one most of the time, five times the input rate.
--
-- WHERE IT IS KEPT. One small JSON document in the node's state (`spend`), a day book shaped like
-- lua/core/counters.lua's: totals per calendar day per provider, the same totals per session for the
-- current day, and the newest M.DAYS_KEPT days. A day the store never saw is absent, never 0.
local json = dofile("lua/vendor/json.lua")
local state = dofile("lua/core/state.lua")

local M = {}

-- The state document, its version, and how much of it is kept.
M.FILE = "spend"
M.VERSION = 1
M.DAYS_KEPT = 60
M.SESSIONS_KEPT = 400

-- The ceiling, in dollars per calendar day, for the routes this file prices. An operator changes it with
-- WASM_AGENT_SPEND_DAILY_USD (a number, or "off" for no ceiling at all); the default is deliberate and low
-- enough that a runaway loop is a night's pay and not the balance - this route is filled with $100.
M.CEILING_ENV = "WASM_AGENT_SPEND_DAILY_USD"
M.DEFAULT_CEILING_USD = 20
M.PRICES_ENV = "WASM_AGENT_MODEL_PRICES"

-- The file that owns the prices, as this process can reach it. WASM_AGENT_MODEL_PRICES is the test and
-- operator override; a checkout or an installed node has its tree at WASM_AGENT_LUA_ROOT (the same root that
-- resolves lua/vendor/json.lua), and the fallback is the working directory a dofile("lua/core/...") already
-- resolves from.
function M.prices_path()
  local override = host.getenv and host.getenv(M.PRICES_ENV) or ""
  if override ~= "" then return override end
  local root = host.getenv and host.getenv("WASM_AGENT_LUA_ROOT") or ""
  if type(root) == "string" and root ~= "" then return (root:gsub("/+$", "")) .. "/config/model-prices.json" end
  return "config/model-prices.json"
end

local loaded, loaded_from
-- The price document, or nil and a sentence. Read once per process: it is a few hundred bytes and it does not
-- change under a run (a reprice is a new build, and the file carries its own date).
function M.prices()
  if loaded ~= nil then return loaded, loaded_from end
  local path = M.prices_path()
  local text = host.read_file and host.read_file(path) or nil
  if type(text) ~= "string" or text == "" then
    loaded, loaded_from = false, "model_prices_unreadable: no price file at " .. tostring(path)
    return loaded, loaded_from
  end
  local ok, decoded = pcall(json.decode, text)
  if not ok or type(decoded) ~= "table" or type(decoded.providers) ~= "table" then
    loaded, loaded_from = false, "model_prices_invalid: " .. tostring(path) .. " is not the price document"
    return loaded, loaded_from
  end
  loaded, loaded_from = decoded, path
  return loaded, loaded_from
end

-- Forget the cached document (a test that writes a different price file, and nothing else).
function M.forget_prices() loaded, loaded_from = nil, nil end

-- Whether this route's money is known at all: a route whose provider has models in the price document is
-- gated and recorded; every other route is untouched by this file (it has no prices, so it could be neither
-- billed nor refused honestly).
function M.priced(provider_id)
  local prices = M.prices()
  if prices == false or prices == nil then return false end
  local provider = type(prices.providers) == "table" and prices.providers[provider_id] or nil
  return type(provider) == "table" and type(provider.models) == "table" and next(provider.models) ~= nil
end

-- One model's price entry, or nil when this file has no price for it: an unpriced model spends money
-- nobody counted, and that is a fact to say, never a 0 to print.
function M.model_prices(provider_id, model)
  local prices = M.prices()
  if prices == false or prices == nil then return nil end
  local provider = type(prices.providers) == "table" and prices.providers[provider_id] or nil
  if type(provider) ~= "table" or type(provider.models) ~= "table" then return nil end
  return provider.models[model]
end

-- The tier a request falls in, from the tokens it actually carried. Tiers are read in order and the first
-- one whose up_to_prompt_tokens covers the prompt wins; a nil bound is "no upper bound" (the last tier).
function M.tier_for(entry, prompt_tokens)
  local tiers = type(entry) == "table" and entry.tiers or nil
  if type(tiers) ~= "table" then return nil end
  local count = tonumber(prompt_tokens) or 0
  for index, tier in ipairs(tiers) do
    local up_to = tier.up_to_prompt_tokens
    if up_to == nil or count <= tonumber(up_to) then return tier, index end
  end
  return tiers[#tiers], #tiers
end

-- How many tokens of the prompt this usage really carried: uncached input plus cache writes plus cache
-- reads. wa's normalized input already counts the cached share (lua/core/adapters/anthropic_messages.lua),
-- so the uncached part is what is left after removing the two cache numbers, floored at 0 for a provider
-- that reports them inconsistently.
function M.prompt_tokens(usage)
  usage = type(usage) == "table" and usage or {}
  local read = tonumber(usage.cache_read_tokens) or 0
  local write = tonumber(usage.cache_write_tokens) or 0
  local total = tonumber(usage.input_tokens) or 0
  local uncached = math.max(0, total - read - write)
  return uncached + read + write, uncached, read, write
end

-- THE ARITHMETIC, in one place, per request: dollars for one reply, and the numbers it was computed from.
-- Returns nil and a sentence when the model has no price here - never a made-up rate.
function M.dollars(provider_id, model, usage)
  local entry = M.model_prices(provider_id, model)
  if not entry then
    local _, why = M.prices()
    return nil, "unpriced_model: " .. tostring(provider_id) .. "/" .. tostring(model) ..
      " has no price in " .. tostring(M.prices_path()) .. " (" .. tostring(why) .. ")"
  end
  local prompt, uncached, read, write = M.prompt_tokens(usage)
  local tier, index = M.tier_for(entry, prompt)
  if not tier then return nil, "unpriced_model: " .. tostring(model) .. " has no tier" end
  local function rate(name) return tonumber(tier[name]) or 0 end
  -- A 1-hour cache write is priced at 2x input and a 5-minute one at 1.25x, but the API reports only that a
  -- write happened (cache_creation_input_tokens). wa places 5-minute breakpoints only
  -- (lua/core/adapters/anthropic_messages.lua sends cache_control: {type = "ephemeral"}), so the 5-minute
  -- price is the one that applies; the 1-hour rate is in the file for the day a request asks for it.
  local dollars = (uncached * rate("input") + read * rate("cache_read")
    + write * rate("cache_write_5m") + (tonumber(usage and usage.output_tokens) or 0) * rate("output")) / 1000000
  return dollars, {
    provider = provider_id, model = model, tier = index, prompt_tokens = prompt,
    input_tokens = uncached, output_tokens = tonumber(usage and usage.output_tokens) or 0,
    cache_read_tokens = read, cache_write_tokens = write,
    rates = tier,
  }
end

-- A calendar day on this node's own clock, as the day book's key.
function M.today()
  local seconds = (host.now and host.now() or os.time() * 1000) / 1000
  return os.date("%Y-%m-%d", math.floor(seconds))
end

local function zero()
  return { input = 0, output = 0, cache_read = 0, cache_write = 0, requests = 0, usd = 0, models = {} }
end

-- The document, or an empty one. A store that cannot be read is an empty day book, never an error: telemetry
-- must not end a turn (lua/core/counters.lua makes the same call).
function M.read()
  local text = state.read(M.FILE)
  local ok, decoded = pcall(json.decode, type(text) == "string" and text or "")
  if not ok or type(decoded) ~= "table" or tonumber(decoded.version) ~= M.VERSION then
    return { version = M.VERSION, days = {}, sessions = {} }
  end
  if type(decoded.days) ~= "table" then decoded.days = {} end
  if type(decoded.sessions) ~= "table" then decoded.sessions = {} end
  return decoded
end

local function bump(bucket, detail, dollars)
  bucket.input = bucket.input + detail.input_tokens
  bucket.output = bucket.output + detail.output_tokens
  bucket.cache_read = bucket.cache_read + detail.cache_read_tokens
  bucket.cache_write = bucket.cache_write + detail.cache_write_tokens
  bucket.requests = bucket.requests + 1
  bucket.usd = bucket.usd + dollars
  if type(bucket.models) ~= "table" then bucket.models = {} end
  local model = bucket.models[detail.model]
  if type(model) ~= "table" then model = zero(); bucket.models[detail.model] = model end
  model.input = model.input + detail.input_tokens
  model.output = model.output + detail.output_tokens
  model.cache_read = model.cache_read + detail.cache_read_tokens
  model.cache_write = model.cache_write + detail.cache_write_tokens
  model.requests = model.requests + 1
  model.usd = model.usd + dollars
end

local function round6(value) return math.floor(value * 1000000 + 0.5) / 1000000 end

-- Record one reply. Returns the dollars it cost and the detail, or nil and the reason it could not be priced
-- (which is recorded as an unpriced request, so the count and the tokens stay true even when the money is
-- unknown). Never raises.
function M.record(provider_id, model, usage, opts)
  opts = opts or {}
  if type(provider_id) ~= "string" or provider_id == "" then return nil, "no provider named" end
  local dollars, detail = M.dollars(provider_id, model, usage)
  local document = M.read()
  local day = M.today()
  if type(document.days[day]) ~= "table" then document.days[day] = {} end
  if type(document.days[day][provider_id]) ~= "table" then document.days[day][provider_id] = zero() end
  local bucket = document.days[day][provider_id]
  if dollars then
    bump(bucket, detail, dollars)
  else
    -- Unpriced: the tokens are known, the money is not. `unpriced` counts them so a reader can see the gap.
    bucket.unpriced = (tonumber(bucket.unpriced) or 0) + 1
    bucket.requests = bucket.requests + 1
  end
  bucket.usd = round6(bucket.usd or 0)
  local session = tostring(opts.session or "")
  if session ~= "" and dollars then
    local entry = document.sessions[session]
    if type(entry) ~= "table" or tostring(entry.day) ~= day or tostring(entry.provider) ~= provider_id then
      entry = zero(); entry.day = day; entry.provider = provider_id
      document.sessions[session] = entry
    end
    bump(entry, detail, dollars)
    entry.usd = round6(entry.usd or 0)
  end
  -- The book is bounded: the newest days, and today's newest sessions.
  local days = {}
  for name in pairs(document.days) do days[#days + 1] = name end
  table.sort(days)
  for index = 1, math.max(0, #days - M.DAYS_KEPT) do document.days[days[index]] = nil end
  local sessions = {}
  for name, entry in pairs(document.sessions) do
    if type(entry) == "table" and tostring(entry.day) == day then sessions[#sessions + 1] = name end
  end
  if #sessions > M.SESSIONS_KEPT then
    table.sort(sessions)
    for index = 1, #sessions - M.SESSIONS_KEPT do document.sessions[sessions[index]] = nil end
  end
  pcall(state.write, M.FILE, json.encode(document))
  return dollars, detail
end

-- What this provider has spent today: the bucket and its dollars. Absent (no request today) is nil, so a
-- reader can say "nothing spent" rather than "$0.00 of a file that does not exist".
function M.today_spend(provider_id, document)
  document = document or M.read()
  local day = type(document.days) == "table" and document.days[M.today()] or nil
  local bucket = type(day) == "table" and day[provider_id] or nil
  if type(bucket) ~= "table" then return nil end
  return bucket
end

-- The daily ceiling for a provider, in dollars, or nil for "no ceiling": the operator's number, or the
-- default. "off"/"none"/"0" is no ceiling - said on purpose, not by leaving a variable blank.
function M.ceiling_usd(provider_id)
  local raw = host.getenv and host.getenv(M.CEILING_ENV) or ""
  raw = tostring(raw or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if raw == "" then return M.DEFAULT_CEILING_USD end
  local lowered = raw:lower()
  if lowered == "off" or lowered == "none" or lowered == "0" then return nil end
  local value = tonumber(raw)
  if not value or value <= 0 then return M.DEFAULT_CEILING_USD end
  return value
end

local function name_of(provider_id)
  return (tostring(provider_id or "provider"):gsub("[^%w]+", "_"):gsub("_+$", "")) .. "_daily_ceiling"
end

-- THE REFUSAL AT THE CEILING. Asked at the FIRST model call of a turn (round 1, or a call that belongs to no
-- round), so a turn already running finishes its own rounds and pays for them, and the next turn does not
-- start. `opts.round` is the loop's own counter (lua/core/agent.lua: `round = round + 1`, first call 1).
function M.gate(provider_id, opts)
  opts = type(opts) == "table" and opts or {}
  local round = tonumber(opts.round)
  if round ~= nil and round > 1 then return nil end
  local kind = tostring(opts.kind or "")
  -- A compaction or a summary is the turn in flight making room for itself; refusing it would end the turn
  -- this rule exists to let finish.
  if round == nil and (kind == "compact" or kind == "compaction" or kind == "summary" or kind == "title") then
    return nil
  end
  local ceiling = M.ceiling_usd(provider_id)
  if not ceiling then return nil end
  local bucket = M.today_spend(provider_id)
  local spent = tonumber(bucket and bucket.usd) or 0
  if spent < ceiling then return nil end
  return name_of(provider_id) .. ": " .. tostring(provider_id) .. " has spent " .. string.format("$%.2f", spent) ..
    " of its " .. string.format("$%.2f", ceiling) .. " daily ceiling today (" .. M.today() ..
    "); this turn was not started. Raise the ceiling with " .. M.CEILING_ENV .. "=<dollars> (or off), " ..
    "and the spend so far is in /stats"
end

-- The rows /stats prints, and any row or script reads: today's dollars and tokens for the provider in use,
-- this session's share, and the ceiling. Plain sentences, so a person reads a number and not a schema.
function M.report(provider_id, session)
  local rows = {}
  local document = M.read()
  local bucket = M.today_spend(provider_id, document)
  local ceiling = M.ceiling_usd(provider_id)
  local ceiling_text = ceiling and string.format("of $%.2f ceiling", ceiling) or "no ceiling"
  if not bucket then
    rows[#rows + 1] = string.format("%-14s today: nothing spent yet (%s)", tostring(provider_id), ceiling_text)
  else
    -- The four counts as the API reports them (`in` is the UNCACHED input, as the Messages API counts it),
    -- and the prompt total those four add up to - which is what the price tier is chosen from, so a reader
    -- can check a tier against the number that decided it.
    rows[#rows + 1] = string.format(
      "%-14s today: $%.4f %s  (in %d, out %d, cache read %d, cache write %d, prompt %d, %d request(s))",
      tostring(provider_id), tonumber(bucket.usd) or 0, ceiling_text, bucket.input, bucket.output,
      bucket.cache_read, bucket.cache_write,
      (tonumber(bucket.input) or 0) + (tonumber(bucket.cache_read) or 0) + (tonumber(bucket.cache_write) or 0),
      bucket.requests)
    if tonumber(bucket.unpriced) and tonumber(bucket.unpriced) > 0 then
      rows[#rows + 1] = string.format("%-14s %d request(s) had no price in %s: tokens counted, dollars unknown",
        "", tonumber(bucket.unpriced), M.prices_path())
    end
    local models = type(bucket.models) == "table" and bucket.models or {}
    local names = {}
    for name in pairs(models) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do
      local model = models[name]
      rows[#rows + 1] = string.format("%-14s %s: $%.4f (%d in, %d out, %d cache read, %d cache write)",
        "", tostring(name), tonumber(model.usd) or 0, model.input, model.output, model.cache_read, model.cache_write)
    end
  end
  local entry = session and tostring(session) ~= "" and document.sessions[tostring(session)] or nil
  if type(entry) == "table" then
    rows[#rows + 1] = string.format("%-14s this session: $%.4f (%d in, %d out, %d cache read, %d cache write, %d request(s))",
      "", tonumber(entry.usd) or 0, entry.input, entry.output, entry.cache_read, entry.cache_write, entry.requests)
  end
  local day = document.days[M.today()]
  local others = {}
  for name in pairs(type(day) == "table" and day or {}) do
    if name ~= provider_id then others[#others + 1] = name end
  end
  table.sort(others)
  for _, name in ipairs(others) do
    rows[#rows + 1] = string.format("%-14s today: $%.4f", tostring(name), tonumber(day[name].usd) or 0)
  end
  return rows
end

return M
