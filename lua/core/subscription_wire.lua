-- The ChatGPT-subscription wire: our own SSE client for `codex/responses`, with no Node and no pi.
--
-- RISK, and it is the whole reason this file is shaped the way it is: this is a *private* protocol.
-- The endpoint, the headers and the event names below are not a published API; they were measured
-- from pi 0.87.1 (MIT) and from what this client already sends, and they can change under us without
-- notice. Owning this route means owning that breakage - so the endpoint and the fixed headers are
-- constants at the top of this one file, the event mapping is in the same file directly below them,
-- and `tests/fixtures/subscription/codex-responses-sse.txt` holds one real recorded stream, so a
-- future break is diagnosable against real wire bytes instead of from memory. When it breaks,
-- change this file and re-record the fixture; nothing else needs to move.
--
-- What lives where, because the halves must not drift:
--   * this file  - the endpoint, the headers, the request body, the SSE framing, the event mapping,
--                  the result contract, and the usage endpoint. It is the only thing that talks to
--                  chatgpt.com.
--   * lua/core/openai_sub_catalogue.lua - which ids this route serves and how each one maps a
--                  thinking level onto `reasoning.effort`. No pi read at request time.
--   * lua/core/openai_sub_auth.lua     - the credential (owned by another lane, and named what
--                  that lane named and verified it). This file calls exactly one thing on it:
--                  `token()` -> `{access, account_id, expires}, failure`, and it reads *both*
--                  returns - see the seam below. It never reads pi's auth file, and it never
--                  returns a token to a caller.
--   * host.http_sse (rust/wa-host/src/host.rs) - the socket, the read, cancellation and the
--                  timeouts. It hands over response lines and knows nothing about this protocol.
--
-- Cancellation and deadlines: `host.run_cancelled()` and `WASM_AGENT_SUBSCRIPTION_TIMEOUT` are
-- checked on every line, inside the read, so a cancelled run or an over-budget call stops the stream
-- where it is instead of after it ends. A stream that ends without a terminal event is an ERROR
-- (`subscription_stream_truncated`) and never a partial success: half an answer that looks like an
-- answer is the failure mode this contract exists to prevent.
local json = dofile('lua/vendor/json.lua')
local catalogue = dofile('lua/core/openai_sub_catalogue.lua')
local M = {}

-- ---------------------------------------------------------------------------------------------
-- The endpoint and the fixed headers. Measured; private; one place.
-- ---------------------------------------------------------------------------------------------

-- `model.baseUrl` + `/codex/responses` in pi 0.87.1 (opencodex-responses.js resolveCodexUrl).
M.ENDPOINT = 'https://chatgpt.com/backend-api/codex/responses'

-- The rate-limit windows `M.limits()` reads. Same host, same credential, different path.
M.USAGE_ENDPOINT = 'https://chatgpt.com/backend-api/wham/usage'

-- The client identity this route is known to accept. `codex-cli` is what this client already sent
-- for the usage endpoint before any of this was ported, and the live check in
-- `scripts/check-subscription-wire-live.lua` re-measures it against `codex/responses`. `originator`
-- stays the same claim as the User-Agent rather than a second, contradictory one: pi sends
-- `originator: pi` with its own User-Agent, and we are not pi.
M.USER_AGENT = 'codex-cli'
M.ORIGINATOR = 'codex-cli'
M.OPENAI_BETA = 'responses=experimental'

-- Fixed body fields, each one measured in pi's buildRequestBody for this route.
M.TEXT_VERBOSITY = 'low'                       -- body.text.verbosity
M.REASONING_SUMMARY = 'auto'                   -- body.reasoning.summary
M.INCLUDE = {'reasoning.encrypted_content'}    -- body.include
M.PARALLEL_TOOL_CALLS = true                   -- body.parallel_tool_calls
M.DEFAULT_INSTRUCTIONS = 'You are a helpful assistant.'

-- Thinking levels, in pi's own order (models.js EXTENDED_THINKING_LEVELS), because the clamp below
-- is a search through this list and the order is what decides the answer.
M.THINKING_LEVELS = {'off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'persistent'}

-- The event names this file consumes. Kept as a list rather than only as branches, because "what
-- does the endpoint send us" is a question a future break asks, and a reader can answer it here.
M.EVENTS = {
  'response.created',
  'response.output_item.added',
  'response.output_item.done',
  'response.output_text.delta',
  'response.refusal.delta',
  'response.reasoning_summary_text.delta',
  'response.reasoning_summary_part.done',
  'response.reasoning_text.delta',
  'response.function_call_arguments.delta',
  'response.function_call_arguments.done',
  'response.completed',
  'response.incomplete',
  'response.failed',
  'error',
}

-- An event that ends the response. Until one of these arrives, the stream is unfinished, whatever
-- arrived before it - that is what makes a truncated stream an error rather than a short answer.
M.TERMINAL_EVENTS = {
  ['response.completed'] = true,
  ['response.incomplete'] = true,
  ['response.failed'] = true,
}

-- The decision preview cap the UI reads. Code points, not bytes: the count is displayed next to
-- text a reader sees, and a UTF-8 byte count overcounts every non-ASCII character.
M.DECISION_PREVIEW_CHARS = 256
-- A live socket can stream whitespace into one argument for minutes. Count only
-- consecutive padding in unfinished deltas, never the size of the tool or answer.
local ARGUMENT_PADDING_LIMIT = 16 * 1024
local STEERING_QUIET_MS = 30000

-- ---------------------------------------------------------------------------------------------
-- Small text helpers
-- ---------------------------------------------------------------------------------------------

-- Code points in `text`, or its byte length when the utf8 library is unavailable. Only used for
-- counters and preview caps.
local function codepoints(text)
  text = tostring(text or '')
  if utf8 and utf8.len then return utf8.len(text) or #text end
  return #text
end

-- The first `count` code points of `text`. `utf8.offset` counts from 1, so the byte after the last
-- wanted code point is the offset of `count + 1`.
local function preview(text, count)
  text = tostring(text or '')
  if codepoints(text) <= count then return text end
  if utf8 and utf8.offset then
    local cut = utf8.offset(text, count + 1)
    if cut then return text:sub(1, cut - 1) end
  end
  return text:sub(1, count)
end

-- ---------------------------------------------------------------------------------------------
-- The credential seam
-- ---------------------------------------------------------------------------------------------

-- The credential module's own name, and the one place this file names it. The lane that owns the
-- credential shipped `openai_sub_auth.lua` and verified it - its own store, single-flight refresh
-- counted across processes, rotation, its failure taxonomy, no secrets in what it prints - so this
-- file adopts that name. Renaming the verified artifact to match its caller, or shipping a second
-- module (or a shim) that re-exports it, would make the two halves agree about a *name* while
-- leaving two files that can disagree about a *credential*, which is the defect this closes.
M.CREDENTIAL_MODULE = 'lua/core/openai_sub_auth.lua'

-- wa-vault (docs/VAULT.md). With `WASM_AGENT_VAULT_URL` set, this route's token lives in the vault
-- and never in this process: the two endpoints go through the vault's fixed `openai-sub` route, and
-- the seam is `lua/core/vault.lua`, whose `token()` answers presence from the vault and hands this file
-- a placeholder that the vault replaces. The headers below are built exactly as before; the vault
-- drops the placeholder `Authorization`/`chatgpt-account-id` and sets the real ones.
do
  local vault = dofile('lua/core/vault.lua')
  local base = vault.base('openai-sub')
  if base then
    M.ENDPOINT = base .. '/codex/responses'
    M.USAGE_ENDPOINT = base .. '/wham/usage'
    M.CREDENTIAL_MODULE = 'lua/core/vault.lua'
  end
end

-- A failure of this file's own making, in the credential lane's shape: a `code` to branch on plus a
-- sentence, and a `tostring` that reads like that lane's own sentence. Used only for the two cases
-- the credential module cannot report for itself - its file missing/unloadable, or `token()`
-- answering with neither a credential nor a failure.
local function credential_failure(code, message)
  return setmetatable({ code = code, message = message },
    { __tostring = function(self)
      return tostring(self.code) .. (self.message and (': ' .. tostring(self.message)) or '')
    end })
end
M.credential_failure = credential_failure

-- `{access, account_id, expires}` from the lane that owns the credential. Called per request, never
-- cached here: whoever owns the token owns its refresh, and a copy in this process is a second
-- opinion about when it expired.
--
-- The seam returns **two** values and this file reads both. `token()` answers an absent store
-- (`subscription_credentials_absent`, naming the login to run), a rejected refresh
-- (`refresh_rejected:<status>`), a live lock (`locked`) and an expired flow (`flow_expired`) as
-- `nil, {code, message}`. Reading only the first value collapsed all four into the same bare nil,
-- and a caller cannot act on that: "log in", "another process is refreshing, wait" and "the server
-- refused the refresh token" need three different answers. The second value is passed through
-- unchanged - the code is the callable part, the message is what a log should show.
function M.credential(opts)
  local ok, module = pcall(dofile, M.CREDENTIAL_MODULE)
  if not ok or type(module) ~= 'table' or type(module.token) ~= 'function' then
    return nil, credential_failure('subscription_credential_unavailable',
      M.CREDENTIAL_MODULE .. ' must return {token = function() -> {access, account_id, expires}}')
  end
  local value, failure = module.token({expected_generation=opts and opts.credential_generation})
  if type(value) == 'table' and type(value.access) == 'string' and value.access ~= '' then
    return value
  end
  if type(failure) == 'table' and type(failure.code) == 'string' then return nil, failure end
  return nil, credential_failure('subscription_credential_missing',
    'token() returned no access token and no failure of its own')
end

-- The seam itself. `M.complete` calls through this, so a test or a diagnostic can answer without
-- the credential lane's file; nothing in the runtime path replaces it.
M.credential_provider = M.credential

-- The deadline this route applies to one request, in seconds. Same variable, same bound and same
-- refusal as the pi-backed path used, so a change of transport does not silently change the budget.
function M.request_timeout()
  local raw = host.getenv('WASM_AGENT_SUBSCRIPTION_TIMEOUT') or host.getenv('WASM_AGENT_LLM_TIMEOUT')
  local seconds = raw and tonumber(raw) or 3600
  if not seconds or seconds ~= math.floor(seconds) or seconds < 1 or seconds > 86400 then
    error('invalid_subscription_timeout: expected 1..86400 seconds')
  end
  return seconds
end

-- ---------------------------------------------------------------------------------------------
-- The request: headers, and the Responses body
-- ---------------------------------------------------------------------------------------------

function M.headers(credential, session_id)
  local headers = {
    ['Authorization'] = 'Bearer ' .. credential.access,
    ['chatgpt-account-id'] = tostring(credential.account_id or ''),
    ['originator'] = M.ORIGINATOR,
    ['User-Agent'] = M.USER_AGENT,
    ['OpenAI-Beta'] = M.OPENAI_BETA,
    ['accept'] = 'text/event-stream',
    ['content-type'] = 'application/json',
  }
  if session_id and session_id ~= '' then
    headers['session-id'] = session_id
    headers['x-client-request-id'] = session_id
  end
  return headers
end

-- The text of a message whose content may be a string or a part list. Assistant and system
-- messages are text here: this client never attaches an image to either (an image belongs to a user
-- message or a tool result), and pi's Responses conversion drops a non-text part of an assistant
-- message for the same reason.
local function flat_text(content)
  if type(content) == 'string' then return content end
  local parts = {}
  for _, part in ipairs(type(content) == 'table' and content or {}) do
    if type(part) == 'table' and part.type == 'text' then parts[#parts + 1] = part.text or '' end
  end
  return table.concat(parts, '')
end

-- Responses message ids are their own namespace (`msg_...`), and longer than 64 characters are not
-- accepted. The durable wasm-agent id is still the useful part: it is what makes a replayed message
-- recognisable, so it is sanitised rather than replaced.
function M.response_message_id(id)
  local value = tostring(id or 'message'):gsub('[^%w_%-]', '_')
  value = 'msg_' .. value
  if #value > 64 then value = value:sub(1, 64) end
  return value
end

-- A tool-call id as this route stores it: `call_...|fc_...`. The item part is dropped when it is not
-- an `fc_*` id - the Responses validator rejects a function_call whose item id is another kind of
-- id, and pi drops it in the same case (a call that came from another route or another model).
function M.tool_id_parts(id)
  local text = tostring(id or '')
  local call_id, item_id = text:match('^([^|]*)|(.*)$')
  if not call_id then return text, nil end
  if item_id == '' then item_id = nil end
  if item_id and not item_id:match('^fc_') then item_id = nil end
  return call_id, item_id
end

-- An image part, as this route wants it: a data URL on an input_image item.
local function image_item(url)
  local mime, data = tostring(url or ''):match('^data:([^;]+);base64,(.*)$')
  if not mime then error('subscription_image_part_unsupported: expected a data: URL') end
  return {type = 'input_image', detail = 'auto', image_url = 'data:' .. mime .. ';base64,' .. data}
end

-- A user message's content as Responses input items.
local function user_content(content)
  if type(content) == 'string' then
    if content == '' then return {} end
    return {{type = 'input_text', text = content}}
  end
  local parts = {}
  for _, part in ipairs(content or {}) do
    if type(part) == 'table' and part.type == 'text' then
      parts[#parts + 1] = {type = 'input_text', text = part.text or ''}
    elseif type(part) == 'table' then
      parts[#parts + 1] = image_item(part.image_url and part.image_url.url)
    else
      error('subscription_message_part_unsupported: ' .. type(part))
    end
  end
  return parts
end

-- A tool result's `output`: text, or a part list when the id accepts images. The three fallbacks are
-- the endpoint's own vocabulary for "there was nothing to say", and they are kept: an empty string
-- where a result was expected reads as a tool that answered nothing.
function M.tool_output(content, entry)
  local text, images = {}, {}
  if type(content) == 'string' then
    text[#text + 1] = content
  else
    for _, part in ipairs(content or {}) do
      if type(part) == 'table' and part.type == 'text' then
        text[#text + 1] = part.text or ''
      elseif type(part) == 'table' then
        images[#images + 1] = part.image_url and part.image_url.url
      else
        error('subscription_tool_output_part_unsupported: ' .. type(part))
      end
    end
  end
  local joined = table.concat(text, '\n')
  if #images == 0 then
    return joined ~= '' and joined or '(no tool output)'
  end
  if not (type(entry) == 'table' and entry.supports_image) then
    return joined ~= '' and joined or '(see attached image)'
  end
  local output = {}
  if joined ~= '' then output[#output + 1] = {type = 'input_text', text = joined} end
  for _, url in ipairs(images) do output[#output + 1] = image_item(url) end
  return output
end

-- The transcript as `instructions` plus `input` items. This is wasm-agent's own message conversion -
-- it lived inside the JS bridge before this and is the same rule, not a redesign: system messages
-- become the instructions, an assistant message with a phase replayed as a completed message item
-- carrying that phase, a tool call as a function_call item, a tool result as a function_call_output.
function M.items(messages, entry)
  local instructions, items, tool_names = {}, {}, {}
  for _, message in ipairs(messages or {}) do
    local role = type(message) == 'table' and message.role or nil
    if role == 'system' then
      instructions[#instructions + 1] = flat_text(message.content)
    elseif role == 'assistant' then
      for _, item in ipairs(message.reasoning_items or {}) do
        if item.type=='reasoning' and item.wa_model==entry.id and type(item.encrypted_content)=='string' then
          items[#items+1]={type='reasoning',summary=item.summary,encrypted_content=item.encrypted_content}
        end
      end
      local content = flat_text(message.content)
      if content ~= '' then
        local phase = message.phase
        if phase ~= 'commentary' and phase ~= 'final_answer' then phase = nil end
        items[#items + 1] = {type = 'message', role = 'assistant', status = 'completed',
          id = M.response_message_id(message.id), phase = phase,
          content = {{type = 'output_text', text = content, annotations = {}}}}
      end
      for _, call in ipairs(message.tool_calls or {}) do
        local callee = call['function'] or {}
        local name = callee.name or ''
        tool_names[call.id] = name
        local call_id, item_id = M.tool_id_parts(call.id)
        local arguments = callee.arguments
        if type(arguments) ~= 'string' or arguments == '' then arguments = '{}' end
        items[#items + 1] = {type = 'function_call', id = item_id, call_id = call_id, name = name,
          arguments = arguments}
      end
    elseif role == 'tool' then
      local call_id = M.tool_id_parts(message.tool_call_id)
      items[#items + 1] = {type = 'function_call_output', call_id = call_id,
        output = M.tool_output(message.content, entry)}
    elseif role == 'user' then
      local content = user_content(message.content)
      if #content > 0 then items[#items + 1] = {role = 'user', content = content} end
    else
      error('subscription_message_role_unsupported: ' .. tostring(role))
    end
  end
  return table.concat(instructions, '\n\n'), items
end

-- The thinking levels this id honours, in pi's order. `off` is missing exactly where pi published
-- `off: null` (one id cannot turn reasoning off at all), and the two cases are not the same thing -
-- see `M.off_not_supported` in the catalogue.
function M.supported_levels(entry)
  if type(entry) ~= 'table' or not entry.reasoning then return {'off'} end
  local levels = {}
  local not_supported = catalogue.off_not_supported[tostring(entry.id)] == true
  for _, level in ipairs(M.THINKING_LEVELS) do
    local mapped = (entry.thinking_levels or {})[level]
    if level == 'off' and not_supported then
      -- The id publishes `off: null`: it does not honour this level at all.
    elseif (level == 'xhigh' or level == 'max' or level == 'ultra' or level == 'persistent') and mapped == nil then
      -- High-effort levels exist only where the id published one.
    else
      levels[#levels + 1] = level
    end
  end
  return levels
end

-- pi's rule: a level the id does not honour is moved up to the next level it does, then down, and
-- `off` when there is nothing to move to. Ported rather than simplified because the level that ends
-- up in `reasoning.effort` is the difference between a cheap call and an expensive one.
function M.clamp_level(entry, level)
  local available = M.supported_levels(entry)
  for _, candidate in ipairs(available) do
    if candidate == level then return level end
  end
  local requested
  for index, candidate in ipairs(M.THINKING_LEVELS) do
    if candidate == level then requested = index end
  end
  if not requested then return available[1] or 'off' end
  for index = requested, #M.THINKING_LEVELS do
    for _, candidate in ipairs(available) do
      if candidate == M.THINKING_LEVELS[index] then return candidate end
    end
  end
  for index = requested - 1, 1, -1 do
    for _, candidate in ipairs(available) do
      if candidate == M.THINKING_LEVELS[index] then return candidate end
    end
  end
  return available[1] or 'off'
end

-- The `reasoning` object for the body, or nil when the body must carry none at all. `selected` is
-- what the run asked for: `provider` means "let the route pick", `off` means "no reasoning", or a
-- level name. Known deviation, named here: pi omits `reasoning` entirely when the catalogue
-- published `off: null` for the id (gpt-6-astra), because its `null` and a missing key are
-- different values in JavaScript. We send `{effort = 'low'}` there instead - the level pi's own
-- clamp lands on for that id - which is a body the endpoint accepts for every id in the catalogue.
function M.reasoning_field(entry, selected)
  if not (type(entry) == 'table' and entry.reasoning) then return nil end
  if selected == nil then
    if catalogue.off_not_supported[tostring(entry.id)] then return nil end
    return {effort = (entry.thinking_levels or {}).off or 'none', summary = M.REASONING_SUMMARY}
  end
  local requested = selected
  if requested == 'provider' then requested = 'medium' end
  if requested == 'off' then requested = 'none' end
  local clamped = M.clamp_level(entry, requested)
  if clamped == 'off' then
    if catalogue.off_not_supported[tostring(entry.id)] then return nil end
    return {effort = (entry.thinking_levels or {}).off or 'none', summary = M.REASONING_SUMMARY}
  end
  local effort = (entry.thinking_levels or {})[clamped] or clamped
  return {effort = effort, summary = M.REASONING_SUMMARY}
end

-- The request body. Every field here is one pi builds for this route, with two named exceptions:
-- `max_output_tokens` (pi does not send it on this route and clamps against the model's own window
-- instead; we send the caller's cap when there is one, and the live check records that the endpoint
-- accepts it) and `strict` on tools (pi sends `strict: null`; we omit the key, which is the same
-- request as far as the endpoint's schema validation is concerned).
function M.body(model, messages, tools, opts, selected, entry)
  opts = opts or {}
  local instructions, items = M.items(messages, entry)
  local body = {
    model = model,
    store = false,
    stream = true,
    instructions = instructions ~= '' and instructions or M.DEFAULT_INSTRUCTIONS,
    input = items,
    text = {verbosity = M.TEXT_VERBOSITY},
    include = M.INCLUDE,
    tool_choice = 'auto',
    parallel_tool_calls = M.PARALLEL_TOOL_CALLS,
  }
  if opts.session_id and opts.session_id ~= '' then body.prompt_cache_key = opts.session_id end
  if tools and #tools > 0 then
    local converted = {}
    for _, tool in ipairs(tools) do
      local callee = tool['function'] or tool
      converted[#converted + 1] = {type = 'function', name = callee.name,
        description = callee.description, parameters = callee.parameters, strict=false}
    end
    body.tools = converted
  end
  if opts.max_output then body.max_output_tokens = opts.max_output end
  local reasoning = M.reasoning_field(entry, selected)
  if reasoning then body.reasoning = reasoning end
  if opts.fast_selection then
    body=dofile('lua/core/openai_sub_fast_policy.lua').request(body,opts.fast_selection)
  end
  return body
end

-- ---------------------------------------------------------------------------------------------
-- SSE framing
-- ---------------------------------------------------------------------------------------------

-- A Server-Sent-Events *frame* reader: feed it lines, get (event name, data payload) back.
--
-- The frame is not a line. A frame is one or more `data:` lines ended by a blank line, an event name
-- may precede them, and a line beginning with `:` is a comment (the endpoint sends keep-alives). A
-- reader that treats every `data:` line as an event loses every payload that spans lines, which is
-- how a JSON body split by the network turns into "the provider sent nothing".
function M.framing(on_event)
  local name, data = '', {}
  local function dispatch()
    if #data == 0 and name == '' then return end
    local payload = table.concat(data, '\n')
    local event_name = name
    name, data = '', {}
    if payload == '' and event_name == '' then return end
    on_event(event_name, payload)
  end
  return function(line)
    line = tostring(line or '')
    if line == '' then
      dispatch()
      return true -- between frames: a steering boundary, unless terminal or unsafe
    end
    if line:sub(1, 1) == ':' then return #data == 0 and name == '' end          -- a comment, e.g. a keep-alive
    local field, rest = line:match('^([^:]*):(.*)$')
    if not field then return end                      -- a bare field name has no value to read
    if rest:sub(1, 1) == ' ' then rest = rest:sub(2) end
    if field == 'event' then
      name = rest
    elseif field == 'data' then
      data[#data + 1] = rest
    end
    -- `id` and `retry` are framing the endpoint does not use here; they are read and ignored.
  end
end

-- ---------------------------------------------------------------------------------------------
-- The event mapping
-- ---------------------------------------------------------------------------------------------

-- One response, built from its events. Kept separate from the transport so the fixture test can
-- drive it with recorded bytes and no socket at all.
--
-- Explicit per-item phase is display authority: known commentary streams as `commentary_delta`,
-- known final text as `delta`. Only unknown text is provisional `pending_delta`, resolved by the
-- completed message item. Never classify with a response-global stop reason. Flattening the two would put a model's running commentary into the answer, and
-- the UI's commentary balloons, the reasoning fold and the tool-decision telemetry all read this.
-- Error codes are protocol data, never inferred from a traceback or error message.
-- Authentication, quota, context and unknown failures remain non-retryable.
local function transient_provider_failure(code)
  return code == 'server_error' or code == 'internal_server_error'
end

function M.session(opts)
  opts = opts or {}
  local stream_id = opts.stream_id or 'stream'
  local emit = opts.emit or function() end
  local state = {
    started = opts.started_ms or (host.monotonic_ms and host.monotonic_ms() or 0),
    events = {},
    slots = {},
    blocks = {},
    decisions = {},
    streamed_final = {},
    final_started = {},
    completed_items = {},
    commentary = {},
    commentary_ids = {},
    reasoning = {},
    reasoning_items = {},
    ttft = nil,
    request_id = nil,
    stop_reason = 'pending',
    status = nil,
    incomplete_reason = nil,
    usage = nil,
    terminal = false,
    finished = false,
    event_count = 0,
    last_event = '',
    phase_observation={version=1,message_items=0,known_at_added=0,missing_at_added=0,
      early_commentary_chunks=0,provisional_chunks=0},
  }
  state.time = function()
    if not host.monotonic_ms then return 0 end
    return host.monotonic_ms() - state.started
  end

  local function mark_first_token()
    if not state.ttft then state.ttft = state.time() end
  end

  local function publish_decision(decision, complete, previous_id)
    local text = (decision.preview or '') ..
      (decision.truncated and '\u{2026} [preview only; complete arguments in result]' or '')
    local event = {type = 'decision', call_id = decision.id, name = decision.name,
      arguments_text = text, complete = complete}
    if previous_id and previous_id ~= decision.id then event.previous_call_id = previous_id end
    if decision.truncated then event.arguments_truncated = true end
    emit(event)
  end

  local function apply_phase(item)
    if type(item) == 'table' and item.type == 'message' and item.phase == 'final_answer' then
      state.stop_reason = 'stop'
    end
  end

  local function create_slot(output_index, item, late)
    if type(item) ~= 'table' then return nil end
    if state.completed_items[output_index] then return nil end
    if state.slots[output_index] then return state.slots[output_index] end
    local slot
    if item.type == 'reasoning' then
      slot = {kind = 'thinking', text = ''}
      state.blocks[#state.blocks + 1] = {kind = 'thinking', text = ''}
    elseif item.type == 'message' then
      apply_phase(item)
      slot = {kind = 'text', text = '', phase = item.phase, item_id = item.id}
      local phase_stats=state.phase_observation
      phase_stats.message_items=phase_stats.message_items+1
      if not late and (item.phase=='commentary' or item.phase=='final_answer') then
        phase_stats.known_at_added=phase_stats.known_at_added+1
      else phase_stats.missing_at_added=phase_stats.missing_at_added+1 end
      state.blocks[#state.blocks + 1] = {kind = 'text', text = '', phase = nil}
    elseif item.type == 'function_call' or item.type == 'custom_tool_call' then
      local id = item.call_id and (tostring(item.call_id) .. '|' .. tostring(item.id or '')) or nil
      slot = {kind = 'tool', id = id, name = item.name or '', arguments = {}, partial_json = item.arguments or ''}
      state.blocks[#state.blocks + 1] = {kind = 'tool', id = id, name = item.name or '', arguments = {}}
    else
      state.recovery_unsafe = true
      state.recovery_blocker = state.recovery_blocker or
        {reason='unsupported_item',item_type=item.type}
      return nil
    end
    slot.index = #state.blocks
    slot.block = state.blocks[#state.blocks]
    state.slots[output_index] = slot
    if slot.phase == 'final_answer' and not state.final_started[output_index] then
      state.final_started[output_index] = true
      emit({type = 'final_answer_begin', run_id = opts.run_id, response_id = state.request_id,
        message_id = slot.item_id or (stream_id .. ':' .. slot.index),
        pending_id = stream_id .. ':' .. slot.index,
        source = late and 'responses.output_item.done' or 'responses.output_item.added',
        timing = late and 'late' or nil})
    end
    return slot
  end

  local function slot_for(output_index, kind, item)
    local slot = state.slots[output_index]
    if slot and slot.kind == kind then return slot end
    if slot then return nil end
    return create_slot(output_index, item)
  end

  local function text_delta(slot, delta)
    state.blocks[slot.index].text = state.blocks[slot.index].text .. delta
    if slot.phase == 'final_answer' then
      emit({type = 'delta', text = delta, message_id = slot.item_id})
      state.streamed_final[slot.index] = true
    elseif slot.phase == 'commentary' then
      state.phase_observation.early_commentary_chunks=state.phase_observation.early_commentary_chunks+1
      emit({type = 'commentary_delta', pending_id = stream_id .. ':' .. slot.index, text = delta})
    else
      state.phase_observation.provisional_chunks=state.phase_observation.provisional_chunks+1
      emit({type = 'pending_delta', pending_id = stream_id .. ':' .. slot.index, text = delta})
    end
  end

  local function tool_delta(slot, delta)
    -- The decision preview is cumulative, decorated and capped. Observe only
    -- fresh argument bytes, even after the preview stops updating.
    if opts.child_health and delta:find('%S') then opts.child_health({type='execution_delta'}) end
    state.blocks[slot.index].partial_json = (state.blocks[slot.index].partial_json or '') .. delta
    local decision = state.decisions[slot.index]
    if not decision then
      decision = {id = slot.id or ('wire-' .. slot.index), name = slot.name, preview = '',
        truncated = false, announced = false}
      state.decisions[slot.index] = decision
    end
    if slot.name and slot.name ~= '' then decision.name = slot.name end
    local room = M.DECISION_PREVIEW_CHARS - codepoints(decision.preview)
    decision.preview = decision.preview .. preview(delta, math.max(0, room))
    if codepoints(delta) > room then decision.truncated = true end
    if #delta > 0 and not decision.announced then
      decision.announced = true
      if decision.truncated then decision.truncation_announced = true end
      publish_decision(decision, false)
    elseif decision.truncated and not decision.truncation_announced then
      decision.truncation_announced = true
      publish_decision(decision, false)
    end
  end

  local function finalize(response)
    state.terminal = true
    state.service_tier = response and response.service_tier or nil
    state.status = response and response.status or nil
    state.incomplete_reason = response and response.incomplete_details
      and response.incomplete_details.reason or nil
    if response and response.id then state.request_id = response.id end
    local usage = response and response.usage
    if type(usage) == 'table' then
      local input_details = usage.input_tokens_details or {}
      local output_details = usage.output_tokens_details or {}
      state.usage = {
        prompt_tokens = usage.input_tokens,
        completion_tokens = usage.output_tokens,
        total_tokens = usage.total_tokens,
        prompt_tokens_details = {cached_tokens = input_details.cached_tokens},
        completion_tokens_details = {reasoning_tokens = output_details.reasoning_tokens},
      }
    end
    local status = state.status
    if status == nil or status == 'completed' or status == 'in_progress' or status == 'queued' then
      state.stop_reason = 'stop'
    elseif status == 'incomplete' then
      state.stop_reason = state.incomplete_reason == 'max_output_tokens' and 'length' or 'error'
      if state.stop_reason == 'error' then
        state.error_message = state.incomplete_reason and
          ('Response incomplete: ' .. tostring(state.incomplete_reason)) or
          'Response incomplete without a provider reason'
      end
    else
      -- 'failed' and 'cancelled'
      state.stop_reason = 'error'
    end
    local has_tool = false
    for _, block in ipairs(state.blocks) do
      if block.kind == 'tool' then has_tool = true end
    end
    if has_tool and state.stop_reason == 'stop' then state.stop_reason = 'toolUse' end
  end

  local function raise(code)
    error(code, 0)
  end

  local handlers = {
    ['response.created'] = function(event)
      if event.response and event.response.id then state.request_id = event.response.id end
    end,
    ['response.output_item.added'] = function(event)
      create_slot(event.output_index, event.item)
    end,
    ['response.output_text.delta'] = function(event)
      local slot = slot_for(event.output_index, 'text', event.item)
      if not slot then return end
      mark_first_token()
      text_delta(slot, event.delta or '')
    end,
    ['response.refusal.delta'] = function(event)
      local slot = slot_for(event.output_index, 'text', event.item)
      if not slot then return end
      mark_first_token()
      text_delta(slot, event.delta or '')
    end,
    ['response.reasoning_summary_text.delta'] = function(event)
      local slot = slot_for(event.output_index, 'thinking', event.item)
      if not slot then return end
      mark_first_token()
      local delta = event.delta or ''
      if slot.summary_index and event.summary_index and slot.summary_index ~= event.summary_index then
        delta = '\n\n' .. delta
      end
      state.subscription_summary = true
      slot.summary_index = event.summary_index
      state.blocks[slot.index].text = state.blocks[slot.index].text .. delta
      emit({type = 'reasoning', subscription_summary = true, text = delta, chars = codepoints(state.blocks[slot.index].text)})
    end,
    ['response.reasoning_text.delta'] = function(event)
      local slot = slot_for(event.output_index, 'thinking', event.item)
      if not slot then return end
      mark_first_token()
      state.blocks[slot.index].text = state.blocks[slot.index].text .. (event.delta or '')
      emit({type = 'reasoning', text = event.delta or '', chars = codepoints(state.blocks[slot.index].text)})
    end,
    ['response.reasoning_summary_part.done'] = function(event)
      local slot = slot_for(event.output_index, 'thinking', event.item)
      if not slot then return end
      -- A part boundary is a paragraph boundary in the reasoning fold; pi inserts the same two
      -- newlines, and the fold relies on them to separate two thoughts that are not one sentence.
      state.blocks[slot.index].text = state.blocks[slot.index].text .. '\n\n'
      emit({type = 'reasoning', subscription_summary = true, text = '\n\n', chars = codepoints(state.blocks[slot.index].text)})
    end,
    ['response.function_call_arguments.delta'] = function(event)
      local slot = slot_for(event.output_index, 'tool', event.item)
      if not slot then return end
      mark_first_token()
      local delta = event.delta or ''
      -- One scan of the new fragment, independent of the accumulated JSON. The
      -- greedy prefix ends at the last non-space byte; a blank chunk extends it.
      local last = delta:match('^.*%S()')
      slot.padding = last and (#delta - last + 1) or ((slot.padding or 0) + #delta)
      if slot.padding >= ARGUMENT_PADDING_LIMIT then
        state.padding_bytes = slot.padding
        raise('subscription_argument_padding: '..slot.padding..' consecutive whitespace bytes in unfinished tool arguments')
      end
      tool_delta(slot, delta)
    end,
    ['response.function_call_arguments.done'] = function(event)
      local slot = slot_for(event.output_index, 'tool', event.item)
      if not slot then return end
      local previous = state.blocks[slot.index].partial_json or ''
      local final = event.arguments or ''
      state.blocks[slot.index].partial_json = final
      -- Only the part that had not already streamed is a delta: re-emitting the whole payload on
      -- every argument event would be quadratic on the wire for one large tool call.
      if previous ~= '' and final:sub(1, #previous) == previous then
        tool_delta(slot, final:sub(#previous + 1))
      elseif previous == '' then
        tool_delta(slot, final)
      end
    end,
    ['response.output_item.done'] = function(event)
      local item = event.item
      if type(item) ~= 'table' then return end
      apply_phase(item)
      if state.completed_items[event.output_index] then return end
      local slot = state.slots[event.output_index] or create_slot(event.output_index, item, true)
      if slot and item.phase == 'final_answer' and not state.final_started[event.output_index] then
        state.final_started[event.output_index] = true
        emit({type='final_answer_begin', run_id=opts.run_id, response_id=state.request_id,
          message_id=item.id or (stream_id .. ':' .. slot.index),
          pending_id=stream_id .. ':' .. slot.index, source='responses.output_item.done', timing='late'})
      end
      state.completed_items[event.output_index] = true
      if not slot then return end
      if item.type == 'reasoning' and slot.kind == 'thinking' then
        -- Kept whole for replay: with store=false the endpoint remembers nothing, so the next round
        -- only has this reasoning if it is sent back. The id is left out on purpose (store=false
        -- cannot resolve item ids); the encrypted content is what carries the state.
        if type(item.encrypted_content) == 'string' and item.encrypted_content ~= '' then
          state.reasoning_items[#state.reasoning_items + 1] = {type = 'reasoning',
            summary = item.summary or {}, encrypted_content = item.encrypted_content}
        end
        local summary = {}
        for _, part in ipairs(item.summary or {}) do summary[#summary + 1] = part.text or '' end
        local content = {}
        for _, part in ipairs(item.content or {}) do content[#content + 1] = part.text or '' end
        local joined = table.concat(summary, '\n\n')
        if joined ~= "" then state.subscription_summary = true end
        if joined == '' then joined = table.concat(content, '\n\n') end
        if joined ~= '' then state.blocks[slot.index].text = joined end
        state.slots[event.output_index] = nil
      elseif item.type == 'message' and slot.kind == 'text' then
        local text = {}
        for _, part in ipairs(item.content or {}) do
          text[#text + 1] = part.type == 'output_text' and (part.text or '') or (part.refusal or '')
        end
        local joined = table.concat(text, '')
        local streamed = state.blocks[slot.index].text
        if joined ~= '' or streamed == '' then
          state.blocks[slot.index].text = joined
        end
        local phase = item.phase or slot.phase
        if phase ~= 'commentary' and phase ~= 'final_answer' then phase = '' end
        state.blocks[slot.index].phase = phase
        local pending_id = stream_id .. ':' .. slot.index
        if phase == 'commentary' then
          local message_id = opts.new_id and opts.new_id() or nil
          state.commentary_ids[slot.index] = message_id
          emit({type = 'commentary', pending_id = pending_id, message_id = message_id,
            text = state.blocks[slot.index].text})
        elseif not state.streamed_final[slot.index] then
          emit({type = 'delta', pending_id = pending_id, text = state.blocks[slot.index].text})
        elseif #joined > #streamed and joined:sub(1, #streamed) == streamed then
          -- A trailing note may first arrive in the completed item.
          emit({type = 'delta', text = joined:sub(#streamed + 1), message_id = slot.item_id})
        end
        state.streamed_final[slot.index] = nil
        state.slots[event.output_index] = nil
      elseif (item.type == 'function_call' or item.type == 'custom_tool_call') and slot.kind == 'tool' then
        mark_first_token()
        local text = item.arguments
        if text == nil or text == '' then text = state.blocks[slot.index].partial_json or '' end
        if text == '' then text = '{}' end
        local ok, arguments = pcall(json.decode, text)
        if not ok or type(arguments) ~= 'table' then
          raise('subscription_tool_arguments_unparseable: ' .. tostring(item.name or 'tool'))
        end
        state.blocks[slot.index].arguments = arguments
        state.blocks[slot.index].partial_json = nil
        state.blocks[slot.index].id = slot.id
        local previous_id = state.decisions[slot.index] and state.decisions[slot.index].id or nil
        local decision = state.decisions[slot.index] or
          {id = slot.id or ('wire-' .. slot.index), name = slot.name, preview = ''}
        decision.id = slot.id or decision.id
        decision.name = slot.name ~= '' and slot.name or decision.name
        local encoded = json.encode(arguments)
        decision.preview = preview(encoded, M.DECISION_PREVIEW_CHARS)
        decision.truncated = codepoints(encoded) > M.DECISION_PREVIEW_CHARS
        publish_decision(decision, true, previous_id)
        state.decisions[slot.index] = nil
        state.slots[event.output_index] = nil
      end
    end,
    ['response.completed'] = function(event) finalize(event.response) end,
    ['response.incomplete'] = function(event) finalize(event.response) end,
    ['response.failed'] = function(event)
      local response = event.response or {}
      local failure = response.error
      local details = response.incomplete_details
      local message
      if failure then
        message = tostring(failure.code or 'unknown') .. ': ' .. tostring(failure.message or 'no message')
      elseif details and details.reason then
        message = 'incomplete: ' .. tostring(details.reason)
      else
        message = 'Unknown error (no error details in response)'
      end
      state.terminal = true
      state.failure = {code = type(failure) == 'table' and failure.code or nil,
        request_id = response.id or state.request_id}
      raise('subscription_response_failed: ' .. message)
    end,
    ['error'] = function(event)
      state.terminal = true
      -- Codex can nest the same error fields under `error`. Losing that code hid
      -- context_length_exceeded from the agent's bounded compaction recovery.
      local failure = type(event.error) == 'table' and event.error or event
      local code = failure.code or event.code or (failure ~= event and failure.type) or 'unknown'
      state.failure = {code = code, request_id = event.request_id or state.request_id}
      local message = failure.message or event.message
      if type(message) ~= 'string' or message == '' then
        message = type(event.error) == 'string' and event.error or 'no error details in response'
      end
      raise('subscription_provider_error: Error Code ' .. tostring(code) .. ': ' ..
        dofile('lua/core/redact.lua').text(message))
    end,
  }

  local session = {}

  -- One event, already framed and JSON-decoded. Unparseable JSON is a protocol failure, not a
  -- skipped line: a stream whose one interesting event failed to parse looks exactly like a stream
  -- that never sent it, which is the confusion this route cannot afford.
  function session.event(name, data)
    if state.finished then return end
    local text = tostring(data or '')
    if text == '[DONE]' then return end
    local ok, event = pcall(json.decode, text)
    if not ok or type(event) ~= 'table' then
      raise('subscription_event_unparseable: the endpoint sent a frame that is not JSON')
    end
    state.event_count = state.event_count + 1
    local kind = type(event.type) == 'string' and event.type or name
    state.last_event = kind or ''
    local handler = handlers[kind or '']
    if kind == 'keepalive' then
      -- Known nonsemantic control frame, not an unknown application effect. Keep
      -- this narrow: only an object with optional type/sequence metadata is safe.
      -- Future payload fields refuse recovery rather than silently hiding effects.
      local valid = text:match('^%s*{') ~= nil and
        (event.type == nil or event.type == 'keepalive')
      for key,value in pairs(event) do
        if key ~= 'type' and not (key == 'sequence_number' and type(value) == 'number' and
          value >= 0 and value < math.huge and value % 1 == 0) then valid = false end
      end
      if not valid then
        state.recovery_unsafe = true
        state.recovery_blocker = state.recovery_blocker or
          {reason='invalid_keepalive',event=kind}
      end
    elseif handler then handler(event)
    elseif not ({['response.in_progress']=true,['response.queued']=true,
      ['response.content_part.added']=true,['response.content_part.done']=true,
      ['response.output_text.done']=true,['response.refusal.done']=true,
      ['response.reasoning_summary_text.done']=true,['response.reasoning_text.done']=true,
      ['response.reasoning_summary_part.added']=true})[kind or ''] then
      state.recovery_unsafe = true
      state.recovery_blocker = state.recovery_blocker or
        {reason='unsupported_event',event=kind}
    end
    state.events[#state.events + 1] = kind
  end

  session.line = M.framing(session.event)

  -- The protocol's terminal frame settles the response. Socket EOF is teardown,
  -- and waiting for it can discard a completed response or hang after completion.
  function session.terminal() return state.terminal end
  function session.can_yield() return not state.terminal and not state.recovery_unsafe end

  function session.recovery()
    local discarded={id=stream_id,reasoning='',texts={},decisions={},tools_executed=0,
      reasoning_items=state.reasoning_items,uncommitted_tools={}}
    local thoughts={}
    for index,block in ipairs(state.blocks) do
      if block.kind=='thinking' then thoughts[#thoughts+1]=block.text
      elseif block.kind=='text' then
        discarded.texts[#discarded.texts+1]={pending_id=stream_id..':'..index,
          text=block.text,phase=block.phase or ''}
      elseif block.kind=='tool' then
        local arguments=block.partial_json or json.encode(block.arguments or {})
        discarded.uncommitted_tools[#discarded.uncommitted_tools+1]={id=block.id,
          name=block.name,arguments_text=arguments}
        discarded.decisions[#discarded.decisions+1]={type='decision',call_id=block.id,
          name=block.name,arguments_text=preview(arguments,M.DECISION_PREVIEW_CHARS),
          complete=false,arguments_truncated=codepoints(arguments)>M.DECISION_PREVIEW_CHARS}
      end
    end
    discarded.reasoning=table.concat(thoughts,'\n\n')
    -- A failed response is terminal on the wire, but has committed no inference
    -- result or tools. Only explicitly transient failures may regenerate it.
    local retryable = state.failure and transient_provider_failure(state.failure.code)
    return not state.finished and (not state.terminal or retryable) and
      not state.recovery_unsafe,discarded,state.failure,
      {terminal=state.terminal,status=state.status,request_id=state.request_id,
        events=state.event_count,last_event=state.last_event,padding_bytes=state.padding_bytes,
        recovery_unsafe=state.recovery_unsafe==true,blocker=state.recovery_blocker}
  end

  -- The result, or a loud failure. A stream that ended without a terminal event is reported as a
  -- truncated stream and never as a short answer, whatever arrived before it.
  function session.result(model)
    if not state.terminal then
      error(string.format(
        'subscription_stream_truncated: the stream ended after %d event(s) (last: %s) with no ' ..
        'terminal response event; a partial answer is not an answer',
        state.event_count, state.last_event ~= '' and state.last_event or 'none'), 0)
    end
    if state.status == 'failed' or state.status == 'cancelled' then
      raise('subscription_response_' .. tostring(state.status))
    end
    for _,slot in pairs(state.slots) do
      if slot.kind=='tool' then raise('subscription_tool_incomplete: terminal response left a tool item uncommitted') end
    end
    if state.stop_reason == 'error' then
      raise('subscription_response_error: ' .. tostring(state.error_message or 'the provider ' ..
        'reported an error after the stream ended'))
    end
    local answer, commentary = {}, {}
    for index, block in ipairs(state.blocks) do
      if block.kind == 'text' then
        if block.phase == 'commentary' then
          commentary[#commentary + 1] = {content = block.text, id = state.commentary_ids[index],
            pending_id = stream_id .. ':' .. index}
        else
          answer[#answer + 1] = {phase = block.phase or '', text = block.text}
        end
      end
    end
    local tool_calls = {}
    for _, block in ipairs(state.blocks) do
      if block.kind == 'tool' then
        tool_calls[#tool_calls + 1] = {id = block.id or '', type = 'function',
          ['function'] = {name = block.name or '', arguments = json.encode(block.arguments or {})}}
      end
    end
    local finish = state.stop_reason == 'length' and 'length'
      or state.stop_reason == 'toolUse' and 'tool_calls' or 'stop'
    local phase = ''
    if #answer > 0 then phase = answer[#answer].phase end
    return {
      content = table.concat((function()
        local texts = {}
        for _, block in ipairs(answer) do texts[#texts + 1] = block.text end
        return texts
      end)(), ''),
      commentary = commentary,
      final_phase = phase,
      subscription_summary = state.subscription_summary,
      reasoning = (function()
        local texts = {}
        for _, block in ipairs(state.blocks) do
          if block.kind == 'thinking' then texts[#texts + 1] = block.text end
        end
        return table.concat(texts, '')
      end)(),
      tool_calls = tool_calls,
      reasoning_items = #state.reasoning_items > 0 and {model = model, items = state.reasoning_items} or nil,
      finish_reason = finish,
      stream_complete = true,
      model = model,
      request_id = state.request_id,
      ttft_ms = state.ttft,
      usage = state.usage,
      service_tier = state.service_tier,
    }, state
  end

  return session
end

-- ---------------------------------------------------------------------------------------------
-- The transport
-- ---------------------------------------------------------------------------------------------

-- One completion over `host.http_sse`. Same inputs and the same result contract as the pi-backed
-- path it replaces: `(model, messages, tools, stream, opts, reasoning)` in, the result table
-- provider.lua reads out.
local function complete_attempt(model, messages, tools, stream, opts, reasoning, recovery)
  opts = opts or {}
  local entry = catalogue.get(model)
  if not entry then
    error('subscription_model_unknown: this route\'s catalogue does not publish ' .. tostring(model) ..
      '; update lua/core/openai_sub_catalogue.lua', 0)
  end
  -- Both values from the seam. `absent` is the credential lane's taxonomy - `subscription_
  -- credentials_absent`, `refresh_rejected:<status>`, `locked`, `flow_expired` - and it is what the
  -- turn fails with, so the person reading the error is told which of the four happened instead of
  -- reading that a credential was `nil`. `error(..., 0)` keeps the code first in the text with no
  -- `file:line:` prepended: the code is the thing a caller greps and a human recognises.
  local credential, absent = M.credential_provider(opts)
  if not credential then
    local failure=absent or credential_failure('subscription_credential_missing',
      'the credential seam returned no credential and no failure of its own')
    if type(failure)=='table' and failure.code then
      error(tostring(failure.code)..(failure.message and ': '..tostring(failure.message) or ''),0)
    end
    error(tostring(failure),0)
  end
  local stream_id = opts.stream_id or (host.uuid and host.uuid() or 'stream')
  local timeout_ms = (tonumber(opts.timeout_seconds) or M.request_timeout()) * 1000
  -- `reasoning` is what the run asked for: a level name, or a table with `selected` (what
  -- provider.lua's request options carry).
  local selected = type(reasoning) == 'table' and reasoning.selected or reasoning
  local body = M.body(model, messages, tools, opts, selected, entry)
  local headers = M.headers(credential, opts.session_id)
  if opts.credential_generation and M.CREDENTIAL_MODULE == 'lua/core/vault.lua' then
    headers['X-Wa-Vault-Generation'] = opts.credential_generation
  end
  local next_probe = (host.monotonic_ms and host.monotonic_ms() or 0) + STEERING_QUIET_MS
  local emit = function(event)
    if host.monotonic_ms and ((event.text and event.text:find('%S')) or event.type=='decision') then
      next_probe = host.monotonic_ms() + STEERING_QUIET_MS
    end
    -- Unlike http_stream, http_sse installs no CLI forwarder. The server's
    -- run listener already calls host.stream; deliver to exactly one sink.
    if not stream then
      -- A child summary still streams on the wire. No summary text goes to
      -- the event journal or the health accumulator.
      if opts.child_health and event.text and event.text:find('%S') then
        opts.child_health({type='execution_delta'})
      end
      return
    end
    if opts.on_provider_event then opts.on_provider_event(event)
    else host.stream(json.encode(event)) end
  end
  local started = recovery.started
  local session = M.session({stream_id = stream_id, run_id = opts.run_id, emit = emit, started_ms = started,
    new_id = host.uuid, child_health = opts.child_health})
  recovery.session=session
  local line = session.line
  local counted = 0
  local observe = opts.on_line    -- a diagnostic/recording seam; nothing in the runtime path sets it
  -- The callback's own stop, remembered so it can be re-raised as itself. Raising inside the
  -- callback is what ends the read, but the transport reports a callback failure as
  -- `subscription_transport_line_callback_failed` with a Lua traceback that carries a local file
  -- path and line number - measured on a real request cut by `WASM_AGENT_SUBSCRIPTION_TIMEOUT=1`,
  -- which raised `.../subscription_wire.lua:897: subscription_timeout: ...` rather than the
  -- `subscription_timeout` this route documents. A caller matching on the documented name would
  -- not find it, so the two names are raised from here instead.
  local stopped_by = nil
  local encoded_body=json.encode(body)
  recovery.request_bytes=#encoded_body
  recovery.request_sha256=host.sha256 and host.sha256(encoded_body) or nil
  -- Local metadata only (not a request header). A vault placeholder cannot identify a login.
  local scope = credential.limit_scope
  local outcome = host.http_sse('POST', M.ENDPOINT, json.encode(headers), encoded_body,
    function(text)
      -- Cancellation and the deadline are checked here, on every line, because this is inside the
      -- read: raising from here is what ends a run that has been cancelled or has run out of budget,
      -- rather than letting it finish a stream nobody is waiting for.
      if host.run_cancelled then
        local cancelled = json.decode(host.run_cancelled())
        if cancelled.cancelled then stopped_by = 'run_cancelled'; error(stopped_by, 0) end
      end
      local now = host.monotonic_ms and host.monotonic_ms()
      if now and now - started > timeout_ms then
        stopped_by = string.format(
          'subscription_timeout: no completion within %ds (WASM_AGENT_SUBSCRIPTION_TIMEOUT); the ' ..
          'stream was stopped after %d line(s)', math.floor(timeout_ms / 1000), counted)
        error(stopped_by, 0)
      end
      counted = counted + 1
      if host.beat then host.beat() end
      if observe then observe(text) end
      local ok, between_frames = pcall(line, text)
      if not ok then stopped_by = between_frames; error(stopped_by, 0) end
      -- Give ordinary long work its full request deadline. Only a waiting reader
      -- can cut an otherwise live, quiet attempt. A terminal frame always wins.
      if between_frames and now and now >= next_probe and opts.steering_boundary and session.can_yield() then
        next_probe = now + 1000
        recovery.boundary = opts.steering_boundary()
        if recovery.boundary then
          stopped_by = 'subscription_steering: queued input while waiting for provider progress'
          error(stopped_by, 0)
        end
      end
      return not session.terminal()
    end, math.max(1,math.ceil((timeout_ms-((host.monotonic_ms and host.monotonic_ms() or started)-started))/1000)), scope)
  if stopped_by then error(stopped_by, 0) end
  local decoded = json.decode(outcome)
  recovery.outcome=decoded
  -- Compatibility with hosts/fixture peers that ignore callback return values:
  -- a read failure after a fully framed terminal still goes through result()
  -- validation. Incomplete tools and unsuccessful terminal responses stay errors.
  local completed_before_disconnect = decoded.status == 200 and
    decoded.termination == 'read_failed' and decoded.error ~= 'run_cancelled' and session.terminal()
  if decoded.error and not completed_before_disconnect then
    if decoded.error == 'run_cancelled' then error('run_cancelled', 0) end
    error(string.format('subscription_transport_%s: %s (after %s line(s))',
      tostring(decoded.termination or 'failed'), tostring(decoded.error),
      tostring(decoded.lines or counted)), 0)
  end
  if decoded.status ~= 200 then
    error(string.format('subscription_http_%s: %s', tostring(decoded.status),
      tostring(decoded.body or ''):sub(1, 240)), 0)
  end
  local result, state = session.result(model)
  if opts.fast_selection then
    result.fast_mode=dofile('lua/core/openai_sub_fast_policy.lua').observation(opts.fast_selection,result)
  end
  -- Streaming telemetry, so an incomplete stream can say how it ended rather than only that it did.
  result.commentary_streamed = stream and (#result.commentary > 0) or false
  result.transport = 'native-codex-responses'
  result.termination = completed_before_disconnect and 'response_complete' or decoded.termination
  result.lines = decoded.lines
  result.events = state.event_count
  result.saw_terminal_event = true
  result.phase_observation=state.phase_observation
  dofile('lua/core/telemetry.lua').event(opts.session_id,opts.run_id,stream_id,'subscription_transport','phase',
    {transport='native-codex-responses',phase_observation=state.phase_observation,
      termination=result.termination,lines=decoded.lines,
      teardown_error=completed_before_disconnect and
        dofile('lua/core/redact.lua').text(tostring(decoded.error)) or nil})
  return result
end

-- The observed gateway reply is a failed upstream retry buffer, not a generic
-- HTTP507 or model-context limit. Only an empty, safe parser may regenerate it.
local function retry_buffer_http(outcome,parser)
  if outcome.status~=507 or outcome.error or type(outcome.body)~='string'
      or not parser or parser.events~=0 or parser.terminal~=false
      or parser.recovery_unsafe~=false then return false end
  local text=outcome.body:gsub('^%s+',''):gsub('%s+$','')
  local known='exceeded request buffer limit while retrying upstream'
  return text==known or text==known..'.'
end

-- Regenerate inference only: no attempt returns tool calls until a terminal,
-- validated response. Earlier agent rounds and their durable effects are untouched.
function M.complete(model,messages,tools,stream,opts,reasoning)
  opts=opts or {}
  local limit=tonumber(host.getenv('WASM_AGENT_SUBSCRIPTION_TRANSPORT_RETRIES') or '10')
  if not limit or limit~=math.floor(limit) or limit<0 or limit>10 then
    error('invalid_subscription_transport_retries: expected integer 0..10',0)
  end
  local started=host.monotonic_ms and host.monotonic_ms() or 0
  local timeout=(tonumber(opts.timeout_seconds) or M.request_timeout())*1000
  local retry_id=opts.stream_id or (host.uuid and host.uuid() or 'native-recovery')
  local function elapsed() return (host.monotonic_ms and host.monotonic_ms() or started)-started end
  local function stop()
    if host.run_cancelled and json.decode(host.run_cancelled()).cancelled then error('run_cancelled',0) end
    if elapsed()>=timeout then error('subscription_timeout: original request deadline exhausted during recovery',0) end
  end
  local function progress(state,index,reason,discarded,wait,failure)
    local event={type='retry',retry_id=retry_id,index=index,limit=limit,cycle=1,
      state=state,reason=reason,elapsed_ms=elapsed(),window_ms=timeout,wait_ms=wait,
      discarded_attempt=discarded,provider_failure=failure}
    local diagnostic={state=state,index=index,limit=limit,elapsed_ms=elapsed(),
      reason=reason,upstream_usage='unknown',provider_failure=failure}
    dofile('lua/core/telemetry.lua').event(opts.session_id,opts.run_id,retry_id,
      'subscription_transport','retry',diagnostic)
    if opts.session_id and opts.session_id~='' then
      local memory=dofile('lua/core/memory.lua')
      if memory.session(opts.session_id) then
        local seq=memory.append_turn(opts.session_id,{role='retry',content=json.encode(event),ms=elapsed()})
        if stream then host.stream(json.encode({type='checkpoint',seq=seq})) end
      end
    end
    if stream then
      host.stream(json.encode(event))
    elseif opts.child_health and (state=='waiting' or state=='attempting') then
      opts.child_health({type='execution_retry', state=state, wait_ms=wait,
        elapsed_ms=event.elapsed_ms, window_ms=timeout})
    end
  end
  for attempt=0,limit do
    stop()
    local attempt_opts={}; for key,value in pairs(opts) do attempt_opts[key]=value end
    attempt_opts.stream_id=attempt==0 and (opts.stream_id or retry_id) or (retry_id..':attempt-'..attempt)
    local recovery={started=started}
    local ok,result=pcall(complete_attempt,model,messages,tools,stream,attempt_opts,reasoning,recovery)
    if ok then
      if attempt>0 then progress('recovered',attempt,'Provider response restored') end
      result.transport_failed_attempts=attempt
      return result
    end
    stop()
    local outcome=recovery.outcome or {}
    local safe,discarded,failure,parser=false,nil,nil,nil
    if recovery.session then safe,discarded,failure,parser=recovery.session.recovery() end
    local problem=tostring(result)
    local text=problem:lower()
    local network=outcome.termination=='eof' and text:find('subscription_stream_truncated:',1,true)
      or (outcome.termination=='read_failed' or outcome.termination=='request_failed') and
        (text:find('peer disconnected',1,true) or text:find('connection reset',1,true)
        or text:find('unexpected eof',1,true) or text:find('broken pipe',1,true)
        or text:find('connection closed',1,true) or text:find('timeout',1,true))
    local transient = failure and transient_provider_failure(failure.code)
    -- A rejected HTTP request has no parsed output and no tools to commit.
    local server_http = not outcome.error and (outcome.status == 500 or outcome.status == 502 or
      outcome.status == 503 or outcome.status == 504)
    local buffer_http=retry_buffer_http(outcome,parser)
    local padding=parser and parser.padding_bytes
    local retryable=network or transient or server_http or buffer_http or padding
    local boundary=recovery.boundary
    if safe and padding and opts.steering_boundary then boundary=opts.steering_boundary() end
    dofile('lua/core/telemetry.lua').event(opts.session_id,opts.run_id,attempt_opts.stream_id,
      'subscription_transport','attempt',{ok=false,attempt=attempt+1,limit=limit,
        termination=outcome.termination,status=outcome.status,lines=outcome.lines,
        retry_safe=safe,retryable=not not retryable,
        recovery_class=padding and 'argument_padding' or boundary and 'steering_boundary'
          or buffer_http and 'upstream_retry_buffer_overflow' or nil,
        request_bytes=recovery.request_bytes,request_sha256=recovery.request_sha256,
        response_bytes=type(outcome.body)=='string' and #outcome.body or nil,
        response_sha256=type(outcome.body)=='string' and host.sha256 and host.sha256(outcome.body) or nil,
        parser=parser,error=dofile('lua/core/redact.lua').text(problem)})
    if safe and (boundary or padding) and stream and opts.on_provider_event then
      local reason=padding and 'runaway whitespace in tool arguments' or 'no visible provider progress'
      opts.on_provider_event({type='replay',reason=reason,steering=boundary~=nil,
        exhausted=not boundary and attempt>=limit})
      opts.on_provider_event({type='status',text=reason..(boundary and ' - taking queued input'
        or attempt < limit and ' - retrying without running the call' or ' - discarded unfinished call')})
    end
    if safe and boundary then
      progress('interrupted',attempt,problem,discarded)
      error(boundary,0)
    end
    if limit==0 then error(result,0) end
    if not safe or not retryable then
      error('subscription_retry_suppressed: '..problem,0)
    end
    progress('interrupted',math.min(attempt+1,limit),dofile('lua/core/redact.lua').text(problem),discarded,nil,failure)
    if attempt==limit then
      progress('exhausted',attempt,'Provider reconnect limit exhausted')
      error('subscription_retry_exhausted: '..problem,0)
    end
    local wait=math.min(5000,500*2^attempt)
    progress('waiting',attempt+1,'Retrying provider request',nil,wait)
    local waited=0
    while waited<wait do
      stop(); local slice=math.min(100,wait-waited); host.sleep(slice); waited=waited+slice
    end
    stop(); progress('attempting',attempt+1,'Retrying provider request')
  end
end

-- ---------------------------------------------------------------------------------------------
-- The usage windows (the same credential, the other endpoint)
-- ---------------------------------------------------------------------------------------------

-- Rate-limit windows, in the shape the CLI already shows: `rolling`, `weekly`, `monthly`, each
-- `{status, percent, resetsAt}`. Ported from the bridge it replaces - same keys, same fallbacks,
-- same ISO-8601 instants - because the UI reads those names.
function M.limits()
  local credential, absent = M.credential_provider()
  -- Limits are display data, so an absent credential stays `{}` - the same answer this file already
  -- gives for an account with no id, and provider.lua's caller already treats as "nothing to show".
  -- The taxonomy leaves by the second return value instead of being swallowed, so a caller that
  -- prints it can say which of the four it was.
  if not credential then
    return {}, tostring(absent or credential_failure('subscription_credential_missing',
      'the credential seam returned no credential and no failure of its own'))
  end
  if not credential.account_id or credential.account_id == '' then return {} end
  local response = json.decode(host.http('GET', M.USAGE_ENDPOINT, json.encode({
    ['Accept'] = 'application/json',
    ['Authorization'] = 'Bearer ' .. credential.access,
    ['ChatGPT-Account-Id'] = tostring(credential.account_id),
    ['User-Agent'] = M.USER_AGENT,
  }), '', json.encode({seconds=5})))
  if response.error then error('subscription_limits_error: ' .. tostring(response.error)) end
  if response.status ~= 200 then
    error('subscription_limits_http_' .. tostring(response.status) .. ': ' ..
      tostring(response.body or ''):sub(1, 240))
  end
  local payload = json.decode(response.body or '{}')
  local root = payload.rate_limits or payload.rate_limit or {}
  local limits = {}
  local function add_window(window, fallback)
    if type(window) ~= 'table' then return end
    local percent = tonumber(window.used_percent)
    if not percent then return end
    local duration = tonumber(window.limit_window_seconds)
    local key = duration and
      (duration >= 2592000 and 'monthly' or duration >= 172800 and 'weekly' or 'rolling') or fallback
    local reset = tonumber(window.reset_at)
    limits[key] = {status = window.limit_reached and 'limited' or 'available', percent = percent,
      resetsAt = reset and os.date('!%Y-%m-%dT%H:%M:%S', reset) .. '.000Z' or nil}
  end
  add_window(root.primary_window or root.primary or root.five_hour, 'rolling')
  add_window(root.secondary_window or root.secondary or root.weekly, 'weekly')
  add_window(root.tertiary_window or root.tertiary or root.monthly_window or root.monthly, 'monthly')
  return limits, nil, credential.limit_scope
end

return M
