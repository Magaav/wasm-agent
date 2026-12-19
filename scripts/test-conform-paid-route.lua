-- THE DROPPED ANSWER: a text-only reply reaches the conformance suite, on the paid route's real seam.
--
-- WHY THIS ROW EXISTS. MEASURED 02/12 by a real `wa conform claude-haiku-5-5` against the published binary with
-- an API key: 5/10, and four of the failures printed `no answer [answer=0 reasoning=0 calls=0 finish=stop]`
-- while the day book showed 48-50 output tokens on every one of those calls. The reply had arrived. The suite
-- read `answer_text` - the ADAPTER's record field (lua/core/adapters/normalize.lua) - off the seam's reply,
-- and `provider.complete_with` answers `content` (lua/core/provider.lua). Nothing wrote `answer_text` there, so
-- every text-dependent task measured zero bytes on EVERY route, and the detail line measured the same wrong
-- field, so it printed `answer=0` over a reply that carried an answer.
--
-- HOW THE ROWS MISSED IT. `scripts/test-conform-profile.lua` judges `conform.decide`, the profile store and
-- the door, and never drives `conform.run` - so the seam between the suite and the provider was under no row
-- at all. The one thing that would have caught it is this row's shape: feed the suite a reply that only the
-- PROVIDER can produce, and read what the task checks see.
--
-- THE REPLIES ARE THE REAL API'S OWN BODIES (tests/fixtures/anthropic/text-reply.json and .sse: captured
-- 02/12 from api.anthropic.com for claude-haiku-5-5 with ids and signatures removed), byte for byte. The text
-- is the one field this row changes, and it changes nothing else - a stub shaped like the API cannot pass a
-- check the API's own reply would fail.
--
-- Hermetic: no network, no vault, no database. Run from the repo root:
--   WA_SCRIPT=scripts/test-conform-paid-route.lua wa --db /tmp/x.db
if not host then error('this test runs under the node (WA_SCRIPT), not plain Lua') end
local scratch = dofile('scripts/lib/scratch-home.lua')
local why_scratch = scratch.guard('test-conform-paid-route.lua')
if why_scratch then print('REFUSED ' .. why_scratch); os.exit(2) end

local json = dofile('lua/vendor/json.lua')
local fixture = dofile('scripts/lib/test-provider.lua')

local checks, failures = 0, 0
local function ok(value, label)
  checks = checks + 1
  if not value then failures = failures + 1; print('FAIL ' .. label) end
  return value
end

-- ---- the real bodies, and the one field this row varies ------------------------------------------
local json_body = host.read_file('tests/fixtures/anthropic/text-reply.json')
local sse_body = host.read_file('tests/fixtures/anthropic/text-reply.sse')
if not ok(type(json_body) == 'string' and json_body ~= '', 'the captured whole-body reply is in the tree') then
  print(string.format('conform paid route: %d checks, %d failed', checks, failures)); os.exit(1)
end
if not ok(type(sse_body) == 'string' and sse_body ~= '', 'the captured streamed reply is in the tree') then
  print(string.format('conform paid route: %d checks, %d failed', checks, failures)); os.exit(1)
end
local template = json.decode(json_body)
ok(type(template) == 'table' and template.type == 'message' and template.role == 'assistant',
  'it is an assistant message')
ok(type(template.content) == 'table' and #template.content == 1 and template.content[1].type == 'text',
  'with ONE text block - the shape a text-only reply has')
ok(template.stop_reason == 'end_turn', 'and its stop_reason is end_turn')
ok(type(template.usage) == 'table' and template.usage.output_tokens == 4,
  'and the usage the API reported (' .. tostring(template.usage and template.usage.output_tokens) .. ' output tokens)')

-- One reply, byte-shaped like the capture, with the text replaced. Everything else is the API's own.
local function whole_body(text)
  local copy = json.decode(json_body)
  copy.content[1].text = text
  return json.encode(copy)
end
-- The streamed capture, with `message_stop` dropped when the reply must arrive CUT: the model's bytes are
-- on the wire and the message never closed, which is the shape `survives_cut` is about.
local function body_stream(text, cut)
  local lines, kept = {}, {}
  for line in (sse_body .. '\n'):gmatch('([^\n]*)\n') do lines[#lines + 1] = line end
  local index = 1
  while index <= #lines do
    local line = lines[index]
    if line == 'event: message_stop' then
      if not cut then
        kept[#kept + 1] = line
        if lines[index + 1] then kept[#kept + 1] = lines[index + 1] end
      end
      index = index + 2
    elseif text ~= nil and line:find('"text_delta"', 1, true) then
      kept[#kept + 1] = (line:gsub('"text":"[^"]*"', function() return '"text":' .. json.encode(text) end))
      index = index + 1
    else
      kept[#kept + 1] = line
      index = index + 1
    end
  end
  return table.concat(kept, '\n') .. '\n'
end
ok(body_stream(nil, true):find('message_stop', 1, true) == nil, 'a cut stream carries no message_stop')
ok(body_stream(nil, false):find('"message_stop"', 1, true) ~= nil, 'a whole stream still closes')

-- ---- the route: an Anthropic API key, its prices, no vault -------------------------------------
local env = {
  ANTHROPIC_API_KEY = 'sk-ant-fixture-conform',
  WASM_AGENT_PROVIDER = 'anthropic-api',
  -- The price file this row prices from, resolved the way the node resolves it: the tree's own when a
  -- checkout is in force, else the relative path the row runs from.
  WASM_AGENT_MODEL_PRICES = (host.getenv('WASM_AGENT_LUA_ROOT') or '.') .. '/config/model-prices.json',
  -- No ceiling: this row measures the ANSWER, not the money (scripts/test-anthropic-api-key.lua owns that).
  WASM_AGENT_SPEND_DAILY_USD = 'off',
}
fixture.refuse_vault('test-conform-paid-route.lua')
local real_getenv = host.getenv
host.getenv = fixture.getenv(env, real_getenv)

local provider = dofile('lua/core/provider.lua')
local conform = dofile('lua/core/conform.lua')
local spend = dofile('lua/core/spend.lua')
local prices_readable = spend.prices()
if not ok(type(prices_readable) == 'table', 'the price file is readable (' .. tostring(spend.prices_path()) .. ')') then
  print(string.format('conform paid route: %d checks, %d failed', checks, failures)); os.exit(1)
end

-- The prompts the suite asks, answered the way a real model answers them.
local PORTUGUESE = 'Um sandbox e um ambiente isolado de execucao: o programa roda sem alcancar a maquina.'
local MUTEX = 'A mutex is a lock that only one thread may hold at a time.'
local function text_for(body)
  local prompt = ''
  for index = #(body.messages or {}), 1, -1 do
    local message = body.messages[index]
    if message.role == 'user' then
      local parts = {}
      for _, block in ipairs(type(message.content) == 'table' and message.content or {}) do
        if type(block) == 'table' and block.type == 'text' then parts[#parts + 1] = block.text end
      end
      prompt = table.concat(parts, '\n')
      break
    end
  end
  if prompt:find('Explique em portugues', 1, true) then return PORTUGUESE end
  if prompt:find('Reply with exactly', 1, true) then return 'CONFORMED' end
  if prompt:find('what is a mutex', 1, true) then return MUTEX end
  return 'ok'
end

-- The host hands a request's headers over ENCODED (lua/core/provider.lua: json.encode(headers)), so the
-- stub decodes them: a stub that indexed the string would answer "no key" for every call and the row would
-- be measuring its own mistake.
local sent = 0
local urls, keys = {}, {}
host.http = function(method, url, headers, payload)
  sent = sent + 1
  local sent_headers = json.decode(headers) or {}
  urls[#urls + 1] = tostring(url)
  keys[#keys + 1] = tostring(sent_headers['x-api-key'])
  return json.encode({ status = 200, body = whole_body(text_for(json.decode(payload) or {})) })
end

-- ---- 1. what the seam answers, and what the task checks read ------------------------------------
local messages = { { role = 'user', content = 'In one sentence: what is a mutex?' } }
local cok, reply = pcall(provider.complete_with, 'claude-haiku-5-5', messages, nil, false, { session_id = 'row-1' })
ok(cok and type(reply) == 'table', 'the paid route answers: ' .. tostring(reply))
if cok and type(reply) == 'table' then
  ok(tostring(reply.content) == MUTEX, 'and its text is the model\'s: ' .. tostring(reply.content))
  -- THE CANARY: the seam does NOT answer the adapter record's field. This is the fact that made four tasks
  -- report `no answer`; if the seam ever starts carrying `answer_text` this line says so instead of the row
  -- silently measuring a second shape.
  ok(reply.answer_text == nil, 'the seam answers `content`, never `answer_text` (that is the defect this row guards)')
  ok(type(reply.normalized) == 'table' and reply.normalized.answer_text == MUTEX,
    'the adapter record rides along, and IT is where answer_text lives')
  local record = conform.as_record(reply)
  ok(type(record) == 'table', 'conform.as_record reads the seam')
  ok(record.answer_text == MUTEX, 'and answers the text the task checks read: ' .. tostring(record.answer_text))
  ok(#(record.tool_calls or {}) == 0 and record.finish_reason == 'stop', 'with no calls and the stop reason')
  ok(record.cut == nil, 'and not flagged as cut')
  -- The shape a reply has when only the seam answers it (no adapter record at all): the text still arrives.
  local bare = conform.as_record({ content = MUTEX, finish_reason = 'stop', tool_calls = {} })
  ok(bare and bare.answer_text == MUTEX, 'a seam reply with no record still carries its text')
  -- Reasoning rides the same way (the reasoning field, never the answer).
  local reasoned = conform.as_record({ content = '', reasoning = 'thinking it over', finish_reason = 'stop', tool_calls = {} })
  ok(reasoned.answer_text == '' and reasoned.reasoning == 'thinking it over', 'reasoning is read as reasoning')
  -- A CUT reply: the seam says stream_complete = false, and the record says so to the check.
  local cut_reply = conform.as_record({ content = 'half an ans', finish_reason = 'stop', tool_calls = {}, stream_complete = false })
  ok(cut_reply.cut == true and cut_reply.answer_text == 'half an ans', 'a cut reply keeps its bytes and is flagged')
end

-- ---- 2. the suite, driven through the REAL seam ------------------------------------------------
local before = sent
local profile = conform.run('claude-haiku-5-5', function(model, msgs, tools, stream, opts)
  return provider.complete_with(model, msgs, tools, stream, opts)
end, function() end, function() return { system = 'conform paid route row', tools = nil } end)
local by_id = {}
for _, task in ipairs(profile.tasks or {}) do by_id[task.id] = task end
ok(sent > before, 'the suite made real calls through the seam (' .. (sent - before) .. ')')
ok(#urls == sent and urls[1]:find('/v1/messages', 1, true) ~= nil, 'every call went to the Messages API: ' .. tostring(urls[1]))
ok(keys[1] == 'sk-ant-fixture-conform', 'with the key in x-api-key, not a Bearer: ' .. tostring(keys[1]))
-- THE FOUR THE REAL RUN LOST, all text-only.
ok(by_id.keeps_language and by_id.keeps_language.passed,
  'keeps_language passes: ' .. tostring(by_id.keeps_language and by_id.keeps_language.why))
ok(by_id.finishes_with_answer and by_id.finishes_with_answer.passed,
  'finishes_with_answer passes: ' .. tostring(by_id.finishes_with_answer and by_id.finishes_with_answer.why))
ok(by_id.reply_exactly and by_id.reply_exactly.passed,
  'reply_exactly passes: ' .. tostring(by_id.reply_exactly and by_id.reply_exactly.why))
-- survives_cut is measured below through the stream, where a cut is a real shape.

-- ---- 3. the day book is not a lie about the answer, and the detail line reports the bytes ----------
-- A task whose check fails for a REASON OTHER THAN an empty answer must still report its bytes: `answer=0`
-- over a reply that carried text is precisely the sentence an operator was given on 02/12.
local failed = by_id.acts_in_answer
if ok(type(failed) == 'table', 'a task that needs an action did not pass on a text-only reply') then
  if not failed.passed then
    ok(tostring(failed.detail or ''):find('answer=' .. #'ok', 1, true) ~= nil,
      'its detail line reports the bytes it measured: ' .. tostring(failed.detail))
    ok(tostring(failed.detail or ''):find('answer=0 ', 1, true) == nil,
      'and never `answer=0` over a reply with text: ' .. tostring(failed.detail))
  end
end

-- ---- 4. the streamed door: a text-only reply, whole and cut ------------------------------------
local function stream_call(sse)
  host.http_sse = function(method, url, headers, payload, on_line)
    for line in (sse .. '\n'):gmatch('([^\n]*)\n') do
      if type(on_line) == 'function' then
        local more = on_line(line)
        if more == false then break end
      end
    end
    return json.encode({ status = 200, body = '', termination = 'stop' })
  end
  return pcall(provider.complete_with, 'claude-haiku-5-5', messages, nil, true, { session_id = 'row-stream' })
end
local sok, streamed = stream_call(body_stream(PORTUGUESE, false))
ok(sok and type(streamed) == 'table' and tostring(streamed.content) == PORTUGUESE,
  'a streamed text-only reply keeps its text: ' .. tostring(streamed and streamed.content))
if sok and type(streamed) == 'table' then
  ok(streamed.stream_complete == true, 'and it is complete (message_stop arrived)')
  local record = conform.as_record(streamed)
  ok(record.answer_text == PORTUGUESE, 'the checks read the streamed text too')
  ok(record.cut == nil, 'and it is not a cut')
  local passes, why = dofile('lua/core/conform_tasks.lua').TASKS[5].check(record)
  ok(passes == true, 'keeps_language passes on the streamed reply: ' .. tostring(why))
end
local cok2, cut_stream = stream_call(body_stream(PORTUGUESE, true))
ok(cok2 and type(cut_stream) == 'table', 'a cut stream still answers: ' .. tostring(cut_stream))
if cok2 and type(cut_stream) == 'table' then
  ok(tostring(cut_stream.content) == PORTUGUESE, 'and the bytes it did write are kept: ' .. tostring(cut_stream.content))
  ok(cut_stream.stream_complete == false, 'and it is flagged incomplete')
  local record = conform.as_record(cut_stream)
  ok(record.cut == true, 'the checks see the cut')
  local passes, why = dofile('lua/core/conform_tasks.lua').TASKS[7].check(record)
  ok(passes == true, 'survives_cut passes on a cut reply that kept its text: ' .. tostring(why))
end

-- ---- 5. and the suite AGREES about what it stored -----------------------------------------------
ok(type(profile.rates) == 'table' and profile.rates.keeps_language == 1 and profile.rates.reply_exactly == 1,
  'the stored rates carry the text tasks as passed')
ok(profile.total == 10 and type(profile.passed) == 'number',
  'and the profile still measures all ten (' .. tostring(profile.passed) .. '/' .. tostring(profile.total) .. ')')

host.getenv = real_getenv
print(string.format('conform paid route: %d checks, %d failed', checks, failures))
os.exit(failures == 0 and 0 or 1)
