-- The paid route's spend, end to end, offline (mission spend-is-readable): a stub provider answers with usage, the
-- day book takes the records in spend/<day>.jsonl, `wa spend` reads the day's total, and a ceiling set just below
-- that total refuses the NEXT turn by its own sentence - before any bytes leave.
--
-- Hermetic: host.http is a stub that counts calls, the prices are a scratch file with round numbers, the key is a
-- fixture value, and the vault variables are cleared (scripts/lib/test-provider.lua). The day book lives in this
-- row's scratch home (scripts/lib/scratch-home.lua).
local fixture = dofile('scripts/lib/test-provider.lua')
local scratch = dofile('scripts/lib/scratch-home.lua')
local why = scratch.guard('test-spend-ceiling.lua')
if why then print('REFUSED ' .. why); os.exit(2) end

local json = dofile('lua/vendor/json.lua')
local checks, failures = 0, 0
local function ok(value, label)
  checks = checks + 1
  if not value then failures = failures + 1; print('FAIL ' .. label) end
  return value
end
local function near(a, b) return type(a) == 'number' and math.abs(a - b) < 1e-9 end

-- A scratch price file with round numbers: $1 input and $5 output per million tokens, one tier.
local home = host.getenv('WASM_AGENT_HOME') or ''
local prices_path = home .. '/spend-ceiling-prices.json'
local wrote = io.open(prices_path, 'w')
if not ok(wrote ~= nil, 'the scratch price file can be written: ' .. prices_path) then
  print(string.format('spend ceiling: %d checks, %d failed', checks, failures)); os.exit(1)
end
wrote:write(json.encode({ providers = { ['anthropic-api'] = { models = { ['claude-haiku-5-5'] = {
  tiers = { { input = 1, output = 5, cache_write_5m = 1.25, cache_write_1h = 2, cache_read = 0.1 } } } } } } }))
wrote:close()

local ENV = {
  ANTHROPIC_API_KEY = 'sk-ant-fixture-spend',
  WASM_AGENT_PROVIDER = 'anthropic-api',
  WASM_AGENT_MODEL_PRICES = prices_path,
  WASM_AGENT_SPEND_DAILY_USD = '20',
}
host.getenv = fixture.getenv(ENV, host.getenv)

-- The stub provider: every request is answered with 1000 input and 1000 output tokens, so each reply costs
-- (1000 * 1 + 1000 * 5) / 1e6 = $0.006 on the scratch prices.
local REPLY = json.encode({ id = 'msg_fixture', type = 'message', role = 'assistant', model = 'claude-haiku-5-5',
  content = { { type = 'text', text = 'fixture answer' } }, stop_reason = 'end_turn',
  usage = { input_tokens = 1000, output_tokens = 1000, cache_creation_input_tokens = 0, cache_read_input_tokens = 0 } })
local asked = 0
host.http = function(method, url, headers, payload)
  asked = asked + 1
  return json.encode({ status = 200, body = REPLY })
end
host.http_stream = host.http

local provider = dofile('lua/core/provider.lua')
local spend = dofile('lua/core/spend.lua')
local messages = { { role = 'user', content = 'In one word: what is a mutex?' } }

-- 1. two replies land in the day book -----------------------------------------------------------------------
local day = spend.today()
local day_file = spend.path_for(day)
pcall(host.delete_file, day_file)
for index = 1, 2 do
  local called, reply = pcall(provider.complete_with, 'claude-haiku-5-5', messages, nil, false,
    { session_id = 'spend-row-' .. index })
  ok(called and type(reply) == 'table', 'request ' .. index .. ' is answered by the stub: ' .. tostring(reply))
end
ok(asked == 2, 'exactly two requests left the node (' .. asked .. ')')
local text = host.read_file(day_file) or ''
local lines = 0
for line in text:gmatch('[^\n]+') do lines = lines + 1 end
ok(lines == 2, 'two lines in spend/' .. day .. '.jsonl (' .. lines .. ')')
ok(text:find('"provider":"anthropic-api"', 1, true) ~= nil, 'the lines name the provider')

-- 2. `wa spend` reads the day's total (captured through print) ----------------------------------------------
local function run_verb(argv)
  local out = {}
  local saved = print
  print = function(...)
    local parts = {}
    for index = 1, select('#', ...) do parts[#parts + 1] = tostring((select(index, ...))) end
    out[#out + 1] = table.concat(parts, '\t')
  end
  local code = spend.cli(argv)
  print = saved
  return code, table.concat(out, '\n')
end

local code, raw = run_verb({ 'spend', '--json' })
ok(code == 0, 'wa spend --json exits 0 (' .. tostring(code) .. ')')
local doc = json.decode(raw) or {}
ok(doc.day == day, 'it names the day: ' .. tostring(doc.day))
ok(doc.records == 2, 'it counts the records: ' .. tostring(doc.records))
ok(doc.providers and doc.providers['anthropic-api'] and near(doc.providers['anthropic-api'].usd, 0.012),
  'its total is the two replies, $0.012: ' .. tostring(doc.providers and doc.providers['anthropic-api'] and doc.providers['anthropic-api'].usd))
ok(doc.providers and doc.providers['anthropic-api'] and doc.providers['anthropic-api'].models['claude-haiku-5-5']
  and doc.providers['anthropic-api'].models['claude-haiku-5-5'].requests == 2, 'by model: two requests of claude-haiku-5-5')
ok(doc.ceiling and doc.ceiling['anthropic-api'] == 20, 'and the ceiling in force: $20')

local code_text, human = run_verb({ 'spend', '--day', day })
ok(code_text == 0 and human:find('$0.0120', 1, true) ~= nil, 'the human form prints the total: ' .. human)
ok(human:find('claude-haiku-5-5', 1, true) ~= nil, 'and the model')
ok(select(1, run_verb({ 'spend', '--day', '2001-13-45' })) == 2, 'a malformed --day is refused by name (exit 2)')

-- 3. a ceiling just below the day's total refuses the NEXT turn, before any bytes leave ----------------------
ENV.WASM_AGENT_SPEND_DAILY_USD = '0.01'
local before = asked
local refused, why_refused = pcall(provider.complete_with, 'claude-haiku-5-5', messages, nil, false,
  { session_id = 'spend-row-3' })
ok(not refused, 'the next turn is refused at a ceiling of $0.01 under the $0.012 spent')
ok(tostring(why_refused):find('anthropic_api_daily_ceiling', 1, true) ~= nil,
  'the refusal names the ceiling: ' .. tostring(why_refused))
ok(tostring(why_refused):find('this turn was not started', 1, true) ~= nil, 'and says the turn was not started')
ok(asked == before, 'and no request left the node (' .. (asked - before) .. ' sent)')
local _, after_ceiling = run_verb({ 'spend', '--json' })
local doc_after = json.decode(after_ceiling) or {}
ok(doc_after.ceiling and near(doc_after.ceiling['anthropic-api'], 0.01), 'the verb shows the same ceiling the gate held')

pcall(host.delete_file, prices_path)
if failures > 0 then
  print(string.format('spend ceiling: %d checks, %d failed', checks, failures))
  os.exit(1)
end
print(string.format('spend ceiling: %d checks, all passed (the book, wa spend, and the ceiling refusal)', checks))
