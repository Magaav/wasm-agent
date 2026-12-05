-- WHAT A TURN COST, AND WHAT TODAY MAY STILL SPEND (mission anthropic-api-is-a-provider).
--
-- WHY. An API key is a balance, not a subscription: every token is money that runs out, and a worker that
-- loops spends it without anyone watching. So this file does three things, and the order matters because the
-- guard is only worth having if it cannot be talked out of refusing:
--
--   1. IT REFUSES WHEN IT CANNOT KNOW THE PRICE (`M.require`). An unreadable price file, or a model the file
--      does not price, refuses the request BY NAME before any bytes leave. The earlier version recorded such a
--      request as "unpriced" at $0 and let it through - which is a guard that fails OPEN on exactly the day
--      the price file is missing, i.e. the day nobody is looking.
--   2. IT PRICES EVERY REPLY (`M.record`) and keeps a day book per day, per provider, per model, per session.
--      The book is APPEND-ONLY: one line per reply through `host.append_file` (O_APPEND + fsync), because the
--      node's state store has no locked update for a non-selection key (`lua/core/state.lua:104` locks only
--      selection keys, `:124-133` is a plain file write) and two sessions in one home doing a
--      read-modify-write of one document lose each other's rows - an undercount, and an undercount is a
--      ceiling that silently rises.
--   3. IT REFUSES AT THE CEILING, and keeps refusing mid-turn (`M.gate`): a NEW turn at the ceiling, and - past
--      M.HARD_STOP_FACTOR times the ceiling - the NEXT ROUND of a turn already running, under a different
--      name (`spend_ceiling_hard_stop`). A worker turn is hundreds of rounds: "a running turn finishes" must
--      not mean "a running turn is unbounded".
--
-- THE PRICES ARE DATA, NOT CODE. Every rate comes from config/model-prices.json, which carries the date it was
-- read and the URL of each number; nothing here spells a price. That file's owner is the operator: when
-- Anthropic reprices, one dated edit is the whole change, and a row proves the arithmetic against it.
--
-- A PRICE TIER APPLIES TO A REQUEST, NOT TO A DAY. Claude Haiku 5.5 charges more for a prompt over 100,000
-- tokens, and the prompt length that counts is every input token the request carried - uncached input, cache
-- reads AND cache writes (Claude Haiku 5.5 overview, Pricing). So the tier is chosen per request from the usage
-- the reply reported, and cache reads and writes are priced at their own rates, never at the input rate and
-- never at zero (see M.CACHE_TTL).
--
-- WHERE IT IS KEPT. `<state>/spend/<YYYY-MM-DD>.jsonl`, one line per reply, the newest M.DAYS_KEPT days.
-- WHOSE DAY BOOK IT IS: the node's - one per node state home (lua/core/state.lua:13-16 "base = paths.config()",
-- :24-28 "<base>/nodes/<node_id>"), shared by every session and every db that `wa` uses in that home, and
-- separate for a process given its own WASM_AGENT_HOME. So the ceiling is per node, not per worker; a fleet of
-- N nodes has N books, and a worker in its own sandbox home has one of its own. The process that owns the KEY
-- (the vault, which serves every request of it) is the only place a fleet-wide total can be kept: that is
-- written up as the follow-up brief in REPORT.md, not built here.
local json = dofile("lua/vendor/json.lua")
local state = dofile("lua/core/state.lua")

local M = {}

M.DIR = "spend"
M.DAYS_KEPT = 60

-- The ceiling, in dollars per calendar day, for the routes this file prices. An operator changes it with
-- WASM_AGENT_SPEND_DAILY_USD (a number, or "off" for no ceiling at all); the default is deliberate and low
-- enough that a runaway loop is a night's pay and not the balance - this route is filled with $100.
M.CEILING_ENV = "WASM_AGENT_SPEND_DAILY_USD"
M.DEFAULT_CEILING_USD = 20
-- Past this many times the ceiling, a running turn stops at its next round. 1.5 buys a turn that is nearly
-- done the rounds it needs and still bounds a loop: the worst case is 1.5x the day's ceiling, not infinity.
M.HARD_STOP_FACTOR = 1.5
M.PRICES_ENV = "WASM_AGENT_MODEL_PRICES"

-- THE CACHE TTL WA ACTUALLY ASKS FOR, and therefore the rate a cache write is priced at. The adapter places
-- `cache_control = {type = "ephemeral"}` at three places and never a `ttl` field
-- (lua/core/adapters/anthropic_messages.lua:413, :417, :426), which is Anthropic's 5-MINUTE cache; a 1-hour
-- cache is `ttl: "1h"` and is priced at 2x input instead of 1.25x (platform.claude.com/docs/en/about-claude/
-- pricing, read 02/12). So `cache_write_5m` is the rate that applies, the 1-hour rate is in the price file for
-- the day a request asks for it, and a row fails if a `ttl` ever appears in the adapter without this line
-- changing with it.
M.CACHE_TTL = "5m"

-- THE BOOK MUST BE WRITABLE, AND A FAILED WRITE MUST NOT BE FORGOTTEN. A reply that cannot be recorded is spend
-- nobody can see: the ceiling would never arrive, which is the same as having no ceiling. So the capability is
-- asked for before a request (M.can_record, refused by M.require) and a write that FAILS leaves a flag here that
-- refuses the next round with the reply's own numbers in the sentence - the request was already made and paid
-- for, so its usage is reported rather than dropped.
M.WRITE_FAILURE = nil

function M.can_record()
  return type(host.append_file) == "function"
end

-- The unrecorded reply, if there is one (nil otherwise). Read by /stats, a row, and M.gate.
function M.write_failure()
  return M.WRITE_FAILURE
end

local function describe(row)
  if type(row) ~= "table" then return "" end
  local usd = tonumber(row.usd)
  return string.format("%s: %d input, %d output, %d cache read, %d cache write tokens = %s",
    tostring(row.model or "?"), tonumber(row.input) or 0, tonumber(row.output) or 0,
    tonumber(row.cache_read) or 0, tonumber(row.cache_write) or 0,
    usd and string.format("$%.4f", usd) or "an unknown number of dollars")
end

-- WHERE THE PRICES ARE, IN THE ORDER THIS PROCESS CAN REACH THEM. ONE list, read by M.prices and named by
-- every refusal, so "where it looked" and "what it read" cannot disagree.
--
--   1. WASM_AGENT_MODEL_PRICES, the operator's and a test's override - ALONE when it is set, so a fixture can
--      say "the file is missing" without a copy beside it answering instead.
--   2. WASM_AGENT_LUA_ROOT/config/model-prices.json: a checkout, the same root that resolves lua/vendor/json.lua.
--   3. <install dir>/config/model-prices.json: AN INSTALLED NODE. The binary embeds the Lua but NOT config/,
--      so a node with no LUA_ROOT had nowhere to read the prices from and the paid route refused before the
--      model on every binary install (MEASURED 02/12: `model_prices_unreadable: no price file at
--      config/model-prices.json`, 0/10 on the published binary). The install directory is the one rule the
--      installer, the sentinel and the core already share (lua/core/update.lua `install_dir`, scripts/deploy.sh
--      INSTALL_DIR) and it is where the tree's own config/ data already lands: config/release-keys.txt ships
--      to <install>/config/release-keys.txt. The prices ship the same way, in the same parts set
--      (scripts/deploy-shipped.json, so one-commit-install's manifest covers it), because that file BELONGS to
--      the operator - a reprice is one dated edit of a data file, not a rebuild of a binary.
--   4. config/model-prices.json against the working directory, last and only for a checkout that set no root.
--      It is the relative path that failed on every binary node, so it answers a developer's convenience and
--      never a node's need.
M.PRICES_REL = "config/model-prices.json"
function M.prices_candidates()
  local out = {}
  local override = host.getenv and host.getenv(M.PRICES_ENV) or ""
  if type(override) == "string" and override ~= "" then return { override } end
  local root = host.getenv and host.getenv("WASM_AGENT_LUA_ROOT") or ""
  if type(root) == "string" and root ~= "" then
    out[#out + 1] = (root:gsub("/+$", "")) .. "/" .. M.PRICES_REL
  end
  local install = M.install_dir()
  if install ~= "" then out[#out + 1] = install .. "/" .. M.PRICES_REL end
  out[#out + 1] = M.PRICES_REL
  return out
end

-- WHERE THIS NODE'S INSTALL PUT ITS DATA, or "" when it cannot be named. `lua/core/update.lua` owns the rule
-- (WA_INSTALL_DIR, else <home>/.local/bin on this OS and <LOCALAPPDATA>/wasm-agent on Windows) and the sentinel
-- finds the node it restarts by it, so this must not be a second spelling of the same idea. Asked through a
-- pcall and dofile'd lazily: spend.lua is loaded by provider.lua on the request path, and a module that fails
-- to load must never take the price guard with it.
function M.install_dir()
  local ok, update = pcall(dofile, "lua/core/update.lua")
  if not ok or type(update) ~= "table" or type(update.install_dir) ~= "function" then return "" end
  local asked, dir = pcall(update.install_dir)
  if not asked or type(dir) ~= "string" then return "" end
  return (dir:gsub("/+$", ""))
end

-- The file that owns the prices, as this process can reach it: the first candidate that READS, else the first
-- one it would have read (so a refusal names a real place rather than nothing).
function M.prices_path()
  local candidates = M.prices_candidates()
  for _, path in ipairs(candidates) do
    local text = host.read_file and host.read_file(path) or nil
    if type(text) == "string" and text ~= "" then return path end
  end
  return candidates[1]
end

local loaded, loaded_from
-- The price document, or false and a sentence. Read once per process: it is a few hundred bytes and it does not
-- change under a run (a reprice is a new build, and the file carries its own date).
function M.prices()
  if loaded ~= nil then return loaded, loaded_from end
  local tried = {}
  for _, path in ipairs(M.prices_candidates()) do
    local text = host.read_file and host.read_file(path) or nil
    if type(text) == "string" and text ~= "" then
      local ok, decoded = pcall(json.decode, text)
      if not ok or type(decoded) ~= "table" or type(decoded.providers) ~= "table" then
        loaded, loaded_from = false, tostring(path) .. " is not the price document"
        return loaded, loaded_from
      end
      loaded, loaded_from = decoded, path
      return loaded, loaded_from
    end
    tried[#tried + 1] = tostring(path)
  end
  loaded, loaded_from = false, "no price file at " .. table.concat(tried, ", or ")
  return loaded, loaded_from
end

function M.forget_prices() loaded, loaded_from = nil, nil end

-- Whether this route's money is known at all: a route whose provider has models in the price document is
-- gated and recorded; every other route is untouched by this file.
function M.priced(provider_id)
  local prices = M.prices()
  if prices == false or prices == nil then return false end
  local provider = type(prices.providers) == "table" and prices.providers[provider_id] or nil
  return type(provider) == "table" and type(provider.models) == "table" and next(provider.models) ~= nil
end

-- One model's price entry, or nil when this file has no price for it.
function M.model_prices(provider_id, model)
  local prices = M.prices()
  if prices == false or prices == nil then return nil end
  local provider = type(prices.providers) == "table" and prices.providers[provider_id] or nil
  if type(provider) ~= "table" or type(provider.models) ~= "table" then return nil end
  return provider.models[model]
end

-- THE TIER A REQUEST FALLS IN, from the tokens it actually carried. Tiers are read in order and the first one
-- whose `up_to_prompt_tokens` covers the prompt wins; a nil bound is "no upper bound" (the last tier).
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

-- How many tokens of the prompt this usage really carried: uncached input plus cache writes plus cache reads.
-- wa's normalized input already counts the cached share (lua/core/adapters/anthropic_messages.lua), so the
-- uncached part is what is left after removing the two cache numbers.
function M.prompt_tokens(usage)
  usage = type(usage) == "table" and usage or {}
  local read = tonumber(usage.cache_read_tokens) or 0
  local write = tonumber(usage.cache_write_tokens) or 0
  local total = tonumber(usage.input_tokens) or 0
  local uncached = math.max(0, total - read - write)
  return uncached + read + write, uncached, read, write
end

-- THE ARITHMETIC, in one place, per request: dollars for one reply, and the numbers it was computed from.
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
  local write_rate = M.CACHE_TTL == "1h" and rate("cache_write_1h") or rate("cache_write_5m")
  local dollars = (uncached * rate("input") + read * rate("cache_read")
    + write * write_rate + (tonumber(usage and usage.output_tokens) or 0) * rate("output")) / 1000000
  return dollars, {
    provider = provider_id, model = model, tier = index, prompt_tokens = prompt,
    input_tokens = uncached, output_tokens = tonumber(usage and usage.output_tokens) or 0,
    cache_read_tokens = read, cache_write_tokens = write, cache_ttl = M.CACHE_TTL,
    rates = tier,
  }
end

-- THE MONEY MUST BE KNOWABLE BEFORE A REQUEST (fail closed). Two refusals, both by name and both before any
-- bytes leave: a price file this process cannot read or understand, and a model the file does not price. A
-- route that cannot say what a request costs does not get to make it.
function M.require(provider_id, model)
  local prices, why = M.prices()
  if prices == false or prices == nil then
    return "model_prices_unreadable: " .. tostring(why) .. ", so the cost of a " .. tostring(provider_id) ..
      " request cannot be known; this turn was not started. Restore " .. tostring(M.prices_path()) ..
      " (the dated price file) or set " .. M.PRICES_ENV .. " to it"
  end
  if not M.model_prices(provider_id, model) then
    return "unpriced_model: " .. tostring(provider_id) .. "/" .. tostring(model) .. " has no price in " ..
      tostring(M.prices_path()) .. "; this turn was not started. Add the model's prices to that file " ..
      "(it carries the date and the source of every number) or pick a model it prices"
  end
  if not M.can_record() then
    return "spend_book_unwritable: this node has no append_file, so what a reply costs could not be recorded, " ..
      "the day book would stay empty and the daily ceiling would never arrive; this turn was not started and " ..
      "nothing was sent. Set " .. M.CEILING_ENV .. "=off to run this route unmetered on purpose"
  end
  return nil
end

-- NOW, IN SECONDS, IN ONE PLACE, and the file name and the line's `at` both come from it.
--
-- `host.now()` is EPOCH SECONDS as a float (rust/wa-capabilities/src/host.rs, `now`: `as_secs_f64()`), and
-- `os.time()` is whole seconds, so neither is divided here.
--
-- MEASURED 02/12 on the paid route, from a published binary: every line carried `at = 1796250` and the book
-- wrote `spend/1970-01-21.jsonl`. BOTH readers divided the clock by 1000 - `M.today` as
-- `host.now() / 1000` and `M.record` as `floor(host.now() / 1000)` - so the node counted epoch seconds as if
-- they were milliseconds and believed it was 21 January 1970. The rows missed it because the only reader that
-- compares the day (`scripts/test-anthropic-api-key.lua`) built its path from `spend.today()` itself: a row
-- that asks a clock what day it is always agrees with that clock.
--
-- A host that answered MILLISECONDS is caught by MAGNITUDE, not by a second convention: 10^11 seconds is the
-- year 5138 and 10^11 milliseconds is 1973, so a value at or above the floor is a millisecond clock and is
-- divided exactly once.
M.MILLISECOND_FLOOR = 1e11
function M.now_seconds()
  local raw = host.now and host.now() or nil
  if type(raw) ~= "number" or raw ~= raw or raw <= 0 then
    local fallback = os.time()
    return type(fallback) == "number" and fallback or 0
  end
  if raw >= M.MILLISECOND_FLOOR then return raw / 1000 end
  return raw
end

-- A calendar day on this node's own clock.
function M.today()
  return os.date("%Y-%m-%d", math.floor(M.now_seconds()))
end

local function day_key(seconds)
  return os.date("%Y-%m-%d", math.floor(seconds))
end

-- One file per day: `<state>/spend/<YYYY-MM-DD>.jsonl`, one record per line.
function M.path_for(day)
  return state.path(M.DIR .. "/" .. tostring(day) .. ".jsonl")
end

-- Today's records, oldest first. A line that does not decode is SKIPPED and counted, never fatal: a torn line
-- costs one record, and a ledger that raises costs a turn.
function M.records(day)
  local text = host.read_file and host.read_file(M.path_for(day or M.today())) or nil
  local out, skipped = {}, 0
  if type(text) ~= "string" or text == "" then return out, skipped end
  for line in text:gmatch("[^\n]+") do
    local ok, decoded = pcall(json.decode, line)
    if ok and type(decoded) == "table" then out[#out + 1] = decoded else skipped = skipped + 1 end
  end
  return out, skipped
end

local function zero()
  return { input = 0, output = 0, cache_read = 0, cache_write = 0, requests = 0, usd = 0, models = {} }
end

local function add(bucket, row, dollars)
  bucket.input = bucket.input + (tonumber(row.input) or 0)
  bucket.output = bucket.output + (tonumber(row.output) or 0)
  bucket.cache_read = bucket.cache_read + (tonumber(row.cache_read) or 0)
  bucket.cache_write = bucket.cache_write + (tonumber(row.cache_write) or 0)
  bucket.requests = bucket.requests + 1
  bucket.usd = bucket.usd + (dollars or 0)
  if type(bucket.models) ~= "table" then bucket.models = {} end
  local model = bucket.models[tostring(row.model)]
  if type(model) ~= "table" then model = zero(); bucket.models[tostring(row.model)] = model end
  model.input = model.input + (tonumber(row.input) or 0)
  model.output = model.output + (tonumber(row.output) or 0)
  model.cache_read = model.cache_read + (tonumber(row.cache_read) or 0)
  model.cache_write = model.cache_write + (tonumber(row.cache_write) or 0)
  model.requests = model.requests + 1
  model.usd = model.usd + (dollars or 0)
end

local function round6(value) return math.floor(value * 1000000 + 0.5) / 1000000 end

-- Record one reply: ONE APPENDED LINE, priced from the file. Returns the dollars and the detail, or nil and
-- the reason it could not be priced (which is still appended, with its tokens, so the gap is visible rather
-- than a $0 pretending to be a price). Never raises.
function M.record(provider_id, model, usage, opts)
  opts = opts or {}
  if type(provider_id) ~= "string" or provider_id == "" then return nil, "no provider named" end
  if not M.can_record() then
    M.WRITE_FAILURE = { provider = provider_id, model = tostring(model), session = tostring(opts.session or ""),
      at = math.floor(M.now_seconds()) }
    return nil, "spend_book_unwritable: this node has no append_file"
  end
  local dollars, detail = M.dollars(provider_id, model, usage)
  local row = {
    provider = provider_id, model = tostring(model), session = tostring(opts.session or ""),
    input = detail and detail.input_tokens or 0, output = detail and detail.output_tokens or 0,
    cache_read = detail and detail.cache_read_tokens or 0, cache_write = detail and detail.cache_write_tokens or 0,
    tier = detail and detail.tier or nil, cache_ttl = M.CACHE_TTL,
    usd = dollars and round6(dollars) or nil, unpriced = (dollars == nil) or nil,
    at = math.floor(M.now_seconds()),
  }
  if not dollars then
    local function count(usage_field) return tonumber(type(usage) == "table" and usage[usage_field]) or 0 end
    row.input, row.output = count("input_tokens"), count("output_tokens")
    row.cache_read, row.cache_write = count("cache_read_tokens"), count("cache_write_tokens")
  end
  local day = M.today()
  local wrote, written = pcall(host.append_file, M.path_for(day), json.encode(row) .. "\n")
  if not wrote or written ~= true then
    -- The reply is paid for and the book did not take it: keep ITS numbers, so the refusal can report them.
    M.WRITE_FAILURE = row
    return nil, "spend_book_unwritable: " .. tostring(M.path_for(day)) .. " did not take the record"
  end
  -- The window advances one day at a time without listing the directory: the day that falls out of it is a name
  -- this process can compute. THE CAPABILITY IS `host.remove_file`: `host.delete_file` is nil at run time and a
  -- nil capability does not fail loudly - it skips its work, which is exactly how a sweep once deleted nothing
  -- with a green test (scripts/lib/host-capability-names.lua:4-7, and the row that refused this file at
  -- lua/core/spend.lua). The name is checked before the call for the same reason: a host without it keeps the day
  -- files and says so nowhere, so the probe is the truth and not an assumption.
  if type(host.remove_file) == "function" then
    local dropped = day_key(os.time() - M.DAYS_KEPT * 86400)
    if dropped ~= day then pcall(host.remove_file, M.path_for(dropped)) end
  end
  return dollars, detail
end

-- Today's totals for one provider, summed from the day's lines. Absent (no request today) is nil, so a reader
-- can say "nothing spent" rather than "$0.00 of a file that does not exist".
local function summarise(records, provider_id)
  local bucket = nil
  for _, row in ipairs(records) do
    if tostring(row.provider or "") == tostring(provider_id) then
      if not bucket then bucket = zero() end
      add(bucket, row, tonumber(row.usd))
      if row.unpriced then bucket.unpriced = (tonumber(bucket.unpriced) or 0) + 1 end
    end
  end
  if bucket then bucket.usd = round6(bucket.usd) end
  return bucket
end

function M.today_spend(provider_id)
  return summarise(M.records(M.today()), provider_id)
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

-- THE REFUSALS AT THE CEILING. A NEW turn (round 1, or a call that belongs to no round) is refused at the
-- ceiling; a turn ALREADY RUNNING keeps its rounds until M.HARD_STOP_FACTOR times the ceiling, where its NEXT
-- ROUND is refused and the turn ends with the work so far. Two names, because they are two different events
-- for the reader: the first says the day is spent, the second says a turn that started under the ceiling did
-- not get to finish under it. `opts.round` is the loop's own counter (lua/core/agent.lua: `round = round + 1`,
-- first call 1). A compaction or a summary inside a turn is that turn making room for itself: it is a ROUND,
-- not a new turn.
function M.gate(provider_id, opts)
  opts = type(opts) == "table" and opts or {}
  local ceiling = M.ceiling_usd(provider_id)
  -- "off" is the operator saying "unmetered on purpose", so it disables the book's refusal too.
  if not ceiling then return nil end
  -- A REPLY THAT COULD NOT BE RECORDED REFUSES THE NEXT ROUND, ONCE, with its own usage in the sentence: the
  -- spend is real, it is just not in the book, and letting the turn continue would make the total a guess.
  local unwritten = M.WRITE_FAILURE
  if unwritten then
    M.WRITE_FAILURE = nil
    return "spend_book_unwritable: the reply just made could not be written to " .. tostring(M.path_for(M.today())) ..
      ", so this turn was stopped at its next round and its spend is not in the daily total: " ..
      describe(unwritten) .. ". Fix the state directory this node writes (it may be read-only or full), or set " ..
      M.CEILING_ENV .. "=off to run this route unmetered on purpose"
  end
  local bucket = M.today_spend(provider_id)
  local spent = tonumber(bucket and bucket.usd) or 0
  local round = tonumber(opts.round)
  local kind = tostring(opts.kind or "")
  local in_flight = round ~= nil and round > 1
  if in_flight or (round == nil and (kind == "compact" or kind == "compaction" or kind == "summary" or kind == "title")) then
    if spent < ceiling * M.HARD_STOP_FACTOR then return nil end
    return "spend_ceiling_hard_stop: " .. tostring(provider_id) .. " has spent " .. string.format("$%.2f", spent) ..
      " today, past " .. string.format("$%.2f", ceiling * M.HARD_STOP_FACTOR) .. " (the " ..
      string.format("$%.2f", ceiling) .. " ceiling plus its hard stop); this turn was stopped at its next round, " ..
      "and the work done so far is kept. Today: " .. M.today() .. ". Raise the ceiling with " .. M.CEILING_ENV ..
      "=<dollars> (or off), and the spend so far is in /stats"
  end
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
  local records = M.records(M.today())
  local bucket = summarise(records, provider_id)
  local ceiling = M.ceiling_usd(provider_id)
  local ceiling_text = ceiling and string.format("of $%.2f ceiling", ceiling) or "no ceiling"
  if not bucket then
    rows[#rows + 1] = string.format("%-14s today: nothing spent yet (%s)", tostring(provider_id), ceiling_text)
  else
    -- The four counts as the API reports them (`in` is the UNCACHED input) and the prompt total they add up to,
    -- which is what the price tier was chosen from, so a reader can check a tier against its own number.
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
  local mine = nil
  for _, row in ipairs(records) do
    if tostring(row.session or "") == tostring(session or "") and tostring(row.provider or "") == tostring(provider_id) then
      if not mine then mine = zero() end
      add(mine, row, tonumber(row.usd))
    end
  end
  if mine then
    rows[#rows + 1] = string.format("%-14s this session: $%.4f (%d in, %d out, %d cache read, %d cache write, %d request(s))",
      "", round6(mine.usd), mine.input, mine.output, mine.cache_read, mine.cache_write, mine.requests)
  end
  local others = {}
  for _, row in ipairs(records) do
    local name = tostring(row.provider or "")
    if name ~= tostring(provider_id) and not others[name] then others[name] = true end
  end
  local names = {}
  for name in pairs(others) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local other = summarise(records, name)
    rows[#rows + 1] = string.format("%-14s today: $%.4f", tostring(name), tonumber(other and other.usd) or 0)
  end
  return rows
end


-- `wa spend [--day YYYY-MM-DD] [--json]`. READ-ONLY: it prints the day book the record path wrote (one line per
-- reply, M.record) and changes nothing. /stats shows today's total for the route in use; this reads ANY day, every
-- priced route in the book, and the ceiling each one is held to (mission spend-is-readable).
function M.cli(args)
  local day, as_json = nil, false
  local index = 2
  while index <= #args do
    local word = tostring(args[index] or "")
    local value = word:match("^%-%-day=(.+)$")
    if value then
      day = value
    elseif word == "--day" then
      day = args[index + 1]
      index = index + 1
    elseif word == "--json" then
      as_json = true
    elseif word == "--help" or word == "-h" then
      print("wa spend [--day YYYY-MM-DD] [--json]   what the day's paid replies cost, by provider and model, against the daily ceiling")
      return 0
    else
      print("spend: unknown argument " .. word .. " (wa spend [--day YYYY-MM-DD] [--json])")
      return 2
    end
    index = index + 1
  end
  day = day or M.today()
  local year, month, dom = nil, nil, nil
  if type(day) == "string" then
    local y, m, d = day:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    year, month, dom = tonumber(y), tonumber(m), tonumber(d)
  end
  if not (year and month and dom and month >= 1 and month <= 12 and dom >= 1 and dom <= 31) then
    print("spend: --day must be YYYY-MM-DD, got " .. tostring(day))
    return 2
  end
  local records, skipped = M.records(day)
  local buckets, order = {}, {}
  for _, row in ipairs(records) do
    local id = tostring(row.provider or "?")
    if not buckets[id] then buckets[id] = zero(); order[#order + 1] = id end
    add(buckets[id], row, tonumber(row.usd))
    if row.unpriced then buckets[id].unpriced = (buckets[id].unpriced or 0) + 1 end
  end
  table.sort(order)
  local doc = { day = day, book = M.path_for(day), records = #records, skipped = skipped, providers = {}, ceiling = {} }
  for _, id in ipairs(order) do
    local bucket = buckets[id]
    bucket.usd = round6(bucket.usd)
    doc.providers[id] = { usd = bucket.usd, requests = bucket.requests, input = bucket.input, output = bucket.output,
      cache_read = bucket.cache_read, cache_write = bucket.cache_write, unpriced = bucket.unpriced, models = bucket.models }
    -- A ceiling is named only for a route the price file prices (the one the gate holds); "off" is said on purpose.
    if M.priced(id) then doc.ceiling[id] = M.ceiling_usd(id) or "off" end
  end
  if as_json then print(json.encode(doc)); return 0 end
  if #order == 0 then
    print(string.format("spend %s: nothing recorded (book %s)", day, doc.book))
    return 0
  end
  print(string.format("spend %s: %d record(s), book %s", day, #records, doc.book))
  if skipped > 0 then print(string.format("  %d unreadable line(s) skipped", skipped)) end
  for _, id in ipairs(order) do
    local p = doc.providers[id]
    local ceiling = doc.ceiling[id]
    local held
    if ceiling == nil then
      held = "not a priced route, no ceiling"
    elseif ceiling == "off" then
      held = "no ceiling (off)"
    elseif p.usd >= ceiling then
      held = string.format("of $%.4f daily ceiling: AT OR OVER it, the next new turn is refused", ceiling)
    else
      held = string.format("of $%.4f daily ceiling", ceiling)
    end
    print(string.format("%-14s $%.4f %s  (%d request(s), in %d, out %d, cache read %d, cache write %d)",
      id, p.usd, held, p.requests, p.input, p.output, p.cache_read, p.cache_write))
    local names = {}
    for name in pairs(p.models or {}) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do
      local m = p.models[name]
      print(string.format("  %-12s %s: $%.4f (%d request(s), in %d, out %d, cache read %d, cache write %d)",
        "", name, round6(m.usd), m.requests, m.input, m.output, m.cache_read, m.cache_write))
    end
    if p.unpriced and p.unpriced > 0 then
      print(string.format("  %-12s %d request(s) had no price: tokens counted, dollars unknown", "", p.unpriced))
    end
  end
  return 0
end

return M
