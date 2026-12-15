-- The Anthropic Messages adapter: POST /v1/messages, streamed or whole.
--
-- A different protocol, folded into the same record (lua/core/adapters/normalize.lua): content is a
-- LIST of blocks rather than one string, the thinking arrives as its own `thinking` block type,
-- a tool call is a `tool_use` block with an object for input, and the stop vocabulary is its own.
-- None of that reaches the core.
local normalize = dofile("lua/core/adapters/normalize.lua")
local json = dofile("lua/vendor/json.lua")

local M = {}
M.transport = "anthropic-messages"

-- Anthropic's stop reasons, mapped onto the record's. `end_turn` is this protocol's "stop";
-- `max_tokens` is a cut at the output cap; `tool_use` means the reply is a call. Anything else
-- (a refusal, a pause) stays unknown and the second return of M.normalize says so.
local FINISH = {
  ["end_turn"] = "stop",
  ["stop_sequence"] = "stop",
  ["max_tokens"] = "length",
  ["tool_use"] = "tool_calls",
  ["refusal"] = "content_filter",
}

function M.finish_of(reason)
  if reason == nil or reason == "" then return nil end
  return FINISH[tostring(reason)]
end

function M.usage_of(raw)
  if type(raw) ~= "table" then return nil end
  local read = tonumber(raw.cache_read_input_tokens) or 0
  local write = tonumber(raw.cache_creation_input_tokens) or 0
  return {
    -- This protocol's `input_tokens` counts only the uncached part; the record's input is the whole
    -- prompt (what telemetry.normalize reads, with the cached share inside it).
    input_tokens = (tonumber(raw.input_tokens) or 0) + read + write,
    output_tokens = tonumber(raw.output_tokens) or 0,
    cache_read_tokens = read,
    cache_write_tokens = write,
    reasoning_tokens = 0,
  }
end

-- Reads a list of content blocks into answer text, thinking and calls. Shared by the whole-body and
-- the streamed shapes, because this protocol sends the same blocks either way.
-- A thinking block as it must go back: the text and the signature exactly as they arrived (a block
-- without a signature is a cut one, and the API would refuse it), or a redacted block's opaque data.
local function thinking_item(kind, thinking, signature, data)
  if kind == "redacted_thinking" then
    if type(data) == "string" and data ~= "" then return { type = "redacted_thinking", data = data } end
    return nil
  end
  if type(signature) ~= "string" or signature == "" then return nil end
  return { type = "thinking", thinking = tostring(thinking or ""), signature = signature }
end

local function read_blocks(blocks, into)
  into = into or { text = {}, thinking = {}, calls = {}, items = {} }
  for _, block in ipairs(blocks or {}) do
    local kind = type(block) == "table" and tostring(block.type or "") or ""
    if kind == "text" then
      if type(block.text) == "string" then into.text[#into.text + 1] = block.text end
    elseif kind == "thinking" then
      if type(block.thinking) == "string" then into.thinking[#into.thinking + 1] = block.thinking end
      into.items[#into.items + 1] = thinking_item(kind, block.thinking, block.signature)
    elseif kind == "redacted_thinking" then
      -- Deliberately not read as reasoning: the provider redacted it, so it is not the model's words.
      -- It still goes back with the turn, opaque, as the API requires.
      into.items[#into.items + 1] = thinking_item(kind, nil, nil, block.data)
    elseif kind == "tool_use" then
      local input = block.input
      local arguments = type(input) == "string" and input or json.encode(type(input) == "table" and input or {})
      into.calls[#into.calls + 1] = { id = tostring(block.id or ("toolu_" .. #into.calls + 1)),
        type = "function", ["function"] = { name = tostring(block.name or ""), arguments = arguments } }
    end
  end
  return into
end

function M.from_payload(payload)
  payload = type(payload) == "table" and payload or {}
  if payload.error ~= nil then
    local error_ = type(payload.error) == "table" and (payload.error.message or json.encode(payload.error))
      or payload.error
    return nil, "provider_error: " .. tostring(error_)
  end
  local into = read_blocks(payload.content)
  local calls = #into.calls > 0 and into.calls or nil
  local record, problem = normalize.normalize({
    answer_text = table.concat(into.text),
    reasoning = table.concat(into.thinking),
    tool_calls = calls,
    finish_reason = M.finish_of(payload.stop_reason) or (calls and "tool_calls" or "stop"),
    usage = M.usage_of(payload.usage),
  })
  if not record then return nil, problem end
  record.model = payload.model
  record.request_id = payload.id
  record.reasoning_items = #into.items > 0 and into.items or nil
  return record
end

-- The streamed shape: `message_start`, `content_block_start`/`content_block_delta`/... and
-- `message_delta`, each a `data:` payload. Tool arguments arrive as `input_json_delta` fragments
-- keyed by the block index, and thinking as `thinking_delta`.
function M.from_stream(payloads)
  local into = { text = {}, thinking = {}, calls = {}, items = {} }
  local blocks, order = {}, {}
  local finish, usage, saw_event, saw_stop = nil, nil, false, false
  for _, data in ipairs(payloads or {}) do
    local body = tostring(data or "")
    if body ~= "" and body ~= "[DONE]" then
      local ok, payload = pcall(json.decode, body)
      if ok and type(payload) == "table" then
        saw_event = true
        local kind = tostring(payload.type or "")
        if payload.error ~= nil then
          local error_ = type(payload.error) == "table" and (payload.error.message or json.encode(payload.error))
            or payload.error
          return nil, "provider_error: " .. tostring(error_)
        end
        if kind == "message_start" then
          local message = type(payload.message) == "table" and payload.message or {}
          if type(message.usage) == "table" then usage = M.usage_of(message.usage) end
        elseif kind == "content_block_start" then
          local index = tonumber(payload.index) or 0
          local block = type(payload.content_block) == "table" and payload.content_block or {}
          blocks[index] = { kind = tostring(block.type or ""), id = tostring(block.id or ""),
            name = tostring(block.name or ""), args = {}, text = {},
            thinking = { type(block.thinking) == "string" and block.thinking or "" },
            signature = { type(block.signature) == "string" and block.signature or "" },
            data = block.data }
          order[#order + 1] = index
          if block.type == "text" and type(block.text) == "string" and block.text ~= "" then
            blocks[index].text[1] = block.text
          end
        elseif kind == "content_block_delta" then
          local index = tonumber(payload.index) or 0
          local delta = type(payload.delta) == "table" and payload.delta or {}
          local entry = blocks[index]
          if entry then
            if delta.type == "text_delta" and type(delta.text) == "string" then
              entry.text[#entry.text + 1] = delta.text
            elseif delta.type == "thinking_delta" and type(delta.thinking) == "string" then
              into.thinking[#into.thinking + 1] = delta.thinking
              entry.thinking[#entry.thinking + 1] = delta.thinking
            elseif delta.type == "signature_delta" and type(delta.signature) == "string" then
              -- The signature of the thinking block, which must go back with it unchanged.
              entry.signature[#entry.signature + 1] = delta.signature
            elseif delta.type == "input_json_delta" and type(delta.partial_json) == "string" then
              entry.args[#entry.args + 1] = delta.partial_json
            end
          end
        elseif kind == "message_delta" then
          local delta = type(payload.delta) == "table" and payload.delta or {}
          if M.finish_of(delta.stop_reason) then finish = M.finish_of(delta.stop_reason) end
          if type(payload.usage) == "table" then
            local merged = M.usage_of(payload.usage)
            if usage and merged then
              -- message_delta's usage carries the output counts; keep the merged view.
              merged.input_tokens = merged.input_tokens > 0 and merged.input_tokens or usage.input_tokens
              merged.cache_read_tokens = merged.cache_read_tokens > 0 and merged.cache_read_tokens or usage.cache_read_tokens
              merged.cache_write_tokens = merged.cache_write_tokens > 0 and merged.cache_write_tokens or usage.cache_write_tokens
            end
            usage = merged
          end
        elseif kind == "message_stop" then
          saw_stop = true
        end
      end
    end
  end
  for _, index in ipairs(order) do
    local entry = blocks[index]
    if entry and entry.kind == "text" then
      into.text[#into.text + 1] = table.concat(entry.text)
    elseif entry and (entry.kind == "thinking" or entry.kind == "redacted_thinking") then
      into.items[#into.items + 1] = thinking_item(entry.kind, table.concat(entry.thinking),
        table.concat(entry.signature), entry.data)
    elseif entry and entry.kind == "tool_use" then
      local arguments = table.concat(entry.args)
      into.calls[#into.calls + 1] = { id = entry.id, type = "function",
        ["function"] = { name = entry.name, arguments = arguments ~= "" and arguments or "{}" } }
    end
  end
  local calls = #into.calls > 0 and into.calls or nil
  local record, problem = normalize.normalize({
    answer_text = table.concat(into.text),
    reasoning = table.concat(into.thinking),
    tool_calls = calls,
    finish_reason = finish or (calls and "tool_calls" or "stop"),
    usage = usage,
  })
  if not record then return nil, problem end
  record.reasoning_items = #into.items > 0 and into.items or nil
  record.no_events = not saw_event
  record.cut = (not saw_stop) or finish == nil
  return record
end

-- ---------------------------------------------------------------- the request side
--
-- wa assembles every request in the OpenAI chat shape (a `system` message first, `tool_calls` on the
-- assistant, a `tool` role for results, `image_url` data parts). This folds that one shape onto
-- POST /v1/messages without adding, removing or rewording a byte of wa's own text: the system
-- message becomes `system`, each tool schema keeps its name, description and parameters (as
-- `input_schema`), and a tool result keeps its content.
local OBJECT = { __json_empty = "object" }

-- The Messages API version header. pi sends it through @anthropic-ai/sdk, whose default it is.
M.API_VERSION = "2023-06-01"

-- WHAT A CLAUDE SUBSCRIPTION (OAuth) REQUEST MUST CARRY, in one place, all of it from pi
-- (github.com/earendil-works/pi, formerly badlogic/pi-mono, commit 356d346e48a8,
-- packages/ai/src/api/anthropic-messages.ts):
--   * the two betas an OAuth token needs: line 1279, `features.push("claude-code-20250219", "oauth-2025-04-20")`;
--   * the client identity headers pi sends with an OAuth token: lines 1186-1191
--     (`accept: application/json`, `anthropic-dangerous-direct-browser-access: true`,
--     `user-agent: claude-cli/${claudeCodeVersion}`, `x-app: cli`), with claudeCodeVersion = "2.1.322" (line 110).
-- The Bearer token itself is NOT here: wa-vault sets `Authorization` on the way out (vault/wa_vault.py),
-- so this process only ever sends the placeholder.
M.SUBSCRIPTION_BETAS = { "claude-code-20250219", "oauth-2025-04-20" }
M.SUBSCRIPTION_HEADERS = {
  ["Accept"] = "application/json",
  ["anthropic-dangerous-direct-browser-access"] = "true",
  ["User-Agent"] = "claude-cli/2.1.322",
  ["x-app"] = "cli",
}

-- THE ONE PROMPT PREFIX (reported to the owner; delete this and the call in M.request to drop it).
-- pi, packages/ai/src/api/anthropic-messages.ts:1375-1381: "For OAuth tokens, we MUST include Claude Code
-- identity" (line 1375) - a first system block with exactly this text (line 1380), before the caller's own system prompt, which
-- follows unchanged as the second block. Applied only to Anthropic-subscription requests.
M.SUBSCRIPTION_SYSTEM_PREFIX = "You are Claude Code, Anthropic's official CLI for Claude."

-- THINKING, AS PI SENDS IT FOR THESE MODELS (github.com/earendil-works/pi @356d346e48a8,
-- packages/ai/src/api/anthropic-messages.ts). All four subscription models take per-message effort
-- (`supportsMidConvoEffort`, packages/ai/catalog/families/anthropic.ts), and for those pi sends:
--   * `thinking: {type: "adaptive", display: "summarized", block_binding: {prefix_mismatch_behavior:
--     "drop_block"}}` (:1430-1437) and a FIXED top-level `output_config: {effort: "low"}` (:1438-1441):
--     the top-level effort is part of the cached prompt, so it never changes;
--   * the level itself as an effort MARKER, `{role: "system", content: [], output_config: {effort}}`: one
--     before every earlier assistant message at the level that message was asked at, and one at the end
--     at the level asked now (:1717-1731, insertThinkingLevelMessages; levels recorded per reply at
--     :1645-1652). A level changed mid-session therefore changes nothing before the last marker - the
--     cached prefix survives a /reasoning change;
--   * two betas for it (:1289-1291; the names at :211-212).
-- A thinking block goes back in the assistant turn it came with, text and signature unchanged, and a
-- redacted one as its opaque data (:1594-1628). wa stores them with the reply (`reasoning_items`, below).
M.MANAGED_EFFORT_BETAS = { "mid-conversation-output-config-2026-07-01", "thinking-binding-controls-2026-08-01" }
M.MANAGED_TOP_EFFORT = "low"

-- The headers for one subscription request, added to the route's common ones. `opts.managed_effort`:
-- the request carries effort markers, so it names their betas too.
function M.subscription_headers(headers, opts)
  for name, value in pairs(M.SUBSCRIPTION_HEADERS) do headers[name] = value end
  headers["anthropic-version"] = M.API_VERSION
  local betas = {}
  for _, beta in ipairs(M.SUBSCRIPTION_BETAS) do betas[#betas + 1] = beta end
  if opts and opts.managed_effort then
    for _, beta in ipairs(M.MANAGED_EFFORT_BETAS) do betas[#betas + 1] = beta end
  end
  headers["anthropic-beta"] = table.concat(betas, ",")
  return headers
end

-- WHAT AN API-KEY REQUEST CARRIES: the version, and NOTHING of the subscription's (mission
-- anthropic-api-is-a-provider). An API key is not an OAuth session: the betas above exist so an OAuth token is
-- accepted, the client identity headers above claim to be Claude Code, and the system prefix above is that
-- client's own. None of them belongs on a request that spends a balance, and the live vault refuses one by
-- name when it sees anthropic-beta on this route (vault/wa_vault.py, vault_subscription_header). So the
-- api-key set is this: the version wa's adapter already sends (M.API_VERSION), the route's own headers, and
-- the key - which the vault sets upstream and this process never holds.
function M.api_key_headers(headers)
  headers["anthropic-version"] = M.API_VERSION
  headers["anthropic-beta"] = nil
  headers["x-app"] = nil
  headers["anthropic-dangerous-direct-browser-access"] = nil
  local agent = headers["User-Agent"]
  if type(agent) == "string" and agent:match("^claude%-cli/") then headers["User-Agent"] = nil end
  return headers
end

-- What a reply keeps for the requests after it: its thinking blocks, in order, and one `wa_turn` entry
-- naming the model and the effort it was asked at (the marker that goes before it later). The entry
-- is wa's own bookkeeping and is never sent as a block. Nil for a reply that carried nothing at all, so
-- an empty reply still reads as empty.
M.TURN_ITEM = "wa_turn"
function M.reply_items(result, model, effort)
  local items = {}
  for _, item in ipairs(type(result.reasoning_items) == "table" and result.reasoning_items or {}) do
    if type(item) == "table" and item.type ~= M.TURN_ITEM then items[#items + 1] = item end
  end
  local said = tostring(result.content or "") ~= "" or #(result.tool_calls or {}) > 0
  if #items == 0 and not said then return nil end
  if #items == 0 and not effort then return nil end
  items[#items + 1] = { type = M.TURN_ITEM, model = tostring(model or ""), effort = effort }
  return items
end

-- An earlier reply's items, read back for a request to `model`: the blocks to put first in that
-- assistant turn and the effort its marker carries. A reply from another model gives nothing back (its
-- signatures are that model's).
local function replayed(items, model)
  if type(items) ~= "table" then return {}, nil end
  local turn
  for _, item in ipairs(items) do if type(item) == "table" and item.type == M.TURN_ITEM then turn = item end end
  if not turn or tostring(turn.model or "") ~= tostring(model or "") then return {}, nil end
  local blocks = {}
  for _, item in ipairs(items) do
    if type(item) == "table" and item.type == "thinking" and type(item.signature) == "string" and item.signature ~= "" then
      blocks[#blocks + 1] = { type = "thinking", thinking = tostring(item.thinking or ""), signature = item.signature }
    elseif type(item) == "table" and item.type == "redacted_thinking" and type(item.data) == "string" then
      blocks[#blocks + 1] = { type = "redacted_thinking", data = item.data }
    end
  end
  return blocks, turn.effort
end

local function text_of(content)
  if type(content) == "string" then return content end
  local parts = {}
  for _, part in ipairs(type(content) == "table" and content or {}) do
    if type(part) == "table" and part.type == "text" and type(part.text) == "string" then parts[#parts + 1] = part.text end
  end
  return table.concat(parts, "\n")
end

-- One OpenAI content value as a list of Messages blocks: text stays text, a data-URL image becomes a
-- base64 image block. An empty string is no block at all (the API refuses an empty text block).
local function blocks_of(content)
  local out = {}
  if type(content) == "string" then
    if content ~= "" then out[1] = { type = "text", text = content } end
    return out
  end
  for _, part in ipairs(type(content) == "table" and content or {}) do
    if type(part) == "table" then
      if part.type == "text" and type(part.text) == "string" and part.text ~= "" then
        out[#out + 1] = { type = "text", text = part.text }
      elseif part.type == "image_url" then
        local url = type(part.image_url) == "table" and part.image_url.url or part.image_url
        local mime, data = tostring(url or ""):match("^data:([^;,]+);base64,(.*)$")
        if mime and data then
          out[#out + 1] = { type = "image", source = { type = "base64", media_type = mime, data = data } }
        end
      end
    end
  end
  return out
end

local function push(messages, role, blocks)
  if #blocks == 0 then return end
  local last = messages[#messages]
  -- Consecutive turns of one role are one message here (several tool results answer one assistant turn).
  -- TWO USER ROWS STAY TWO BLOCKS THE MODEL CAN TELL APART (measured 15/12): a wake's prompt and the
  -- `[session update]` note after it reached the model as "...on that no[session update] Automated node
  -- state..." - adjacent text blocks of one message are read as one run of text. A text block that follows a
  -- text block of the same merged message starts on its own paragraph.
  if last and last.role == role then
    for index, block in ipairs(blocks) do
      local before = last.content[#last.content]
      if index == 1 and block.type == "text" and type(before) == "table" and before.type == "text"
        and not block.text:match("^\n") and not tostring(before.text or ""):match("\n$") then
        block = { type = "text", text = "\n\n" .. block.text }
      end
      last.content[#last.content + 1] = block
    end
  else
    messages[#messages + 1] = { role = role, content = blocks }
  end
end

-- The Messages body for wa's request. `opts`: model, max_tokens, stream, subscription (bool), effort
-- (pi's effort name for the chosen level, or nil for no thinking), managed_effort (the model takes
-- per-message effort: pi's marker shape).
function M.request(messages, tools, opts)
  opts = opts or {}
  local system, out = {}, {}
  local levels = {}
  for index, message in ipairs(messages or {}) do
    local role = message.role
    if role == "system" and #out == 0 then
      system[#system + 1] = text_of(message.content)
    elseif role == "system" then
      -- A system note in the middle of a conversation has no place of its own in this protocol; its
      -- text goes to the model unchanged as user content.
      push(out, "user", blocks_of(message.content))
    elseif role == "assistant" then
      local blocks = blocks_of(message.content)
      local thought, effort = replayed(message.reasoning_items, opts.model)
      for at = #thought, 1, -1 do table.insert(blocks, 1, thought[at]) end
      for _, call in ipairs(message.tool_calls or {}) do
        local fn = type(call["function"]) == "table" and call["function"] or {}
        local ok, input = pcall(json.decode, fn.arguments or "{}")
        if not ok or type(input) ~= "table" or next(input) == nil then input = setmetatable({}, OBJECT) end
        blocks[#blocks + 1] = { type = "tool_use", id = tostring(call.id or ("toolu_" .. index)),
          name = tostring(fn.name or ""), input = input }
      end
      local before = #out
      push(out, "assistant", blocks)
      if #out > before and effort then levels[#out] = effort end
    elseif role == "tool" then
      local content = blocks_of(message.content)
      if #content == 0 then content = { { type = "text", text = "(no output)" } } end
      push(out, "user", { { type = "tool_result", tool_use_id = tostring(message.tool_call_id or ""), content = content } })
    else
      push(out, "user", blocks_of(message.content))
    end
  end
  local body = { model = opts.model, max_tokens = math.floor(tonumber(opts.max_tokens) or 32000), messages = out }
  local system_blocks = {}
  if opts.subscription then system_blocks[1] = { type = "text", text = M.SUBSCRIPTION_SYSTEM_PREFIX } end
  local system_text = table.concat(system, "\n\n")
  if system_text ~= "" then system_blocks[#system_blocks + 1] = { type = "text", text = system_text } end
  -- PROMPT CACHING, placed as pi places it (packages/ai/src/api/anthropic-messages.ts): Anthropic caches
  -- only up to a block that carries `cache_control`, so the request marks four breakpoints - each system
  -- block (:1381, :1388), the last tool definition (:1825) and the last block of the last message when it
  -- is the user's (:1682-1705). The last one moves forward every round, so each round reads the whole
  -- previous round from the cache. The marker is not part of the cached content, and nothing before it
  -- changes between rounds: the same messages fold to the same blocks, and the encoder sorts keys.
  if #system_blocks > 0 then
    for _, block in ipairs(system_blocks) do block.cache_control = { type = "ephemeral" } end
    body.system = system_blocks
  end
  local last = out[#out]
  if last and last.role == "user" and #last.content > 0 then last.content[#last.content].cache_control = { type = "ephemeral" } end
  if tools and #tools > 0 then
    body.tools = {}
    for _, tool in ipairs(tools) do
      local fn = type(tool["function"]) == "table" and tool["function"] or tool
      local schema = fn.parameters
      if type(schema) ~= "table" or next(schema) == nil then schema = { type = "object", properties = setmetatable({}, OBJECT) } end
      body.tools[#body.tools + 1] = { name = fn.name, description = fn.description, input_schema = schema }
    end
    body.tools[#body.tools].cache_control = { type = "ephemeral" }
    body.tool_choice = { type = "auto" }
  end
  if opts.effort and opts.managed_effort then
    body.thinking = { type = "adaptive", display = "summarized", block_binding = { prefix_mismatch_behavior = "drop_block" } }
    body.output_config = { effort = M.MANAGED_TOP_EFFORT }
    -- The markers go in after the cache breakpoint is placed, so it stays on the last user block.
    local marked = {}
    for index, message in ipairs(out) do
      if levels[index] then marked[#marked + 1] = { role = "system", content = {}, output_config = { effort = levels[index] } } end
      marked[#marked + 1] = message
    end
    marked[#marked + 1] = { role = "system", content = {}, output_config = { effort = opts.effort } }
    body.messages = marked
  elseif opts.effort then
    -- An adaptive-thinking model without per-message effort (pi :1442-1451): the level is top-level.
    body.thinking = { type = "adaptive", display = "summarized" }
    body.output_config = { effort = opts.effort }
  elseif opts.api_key_effort then
    -- AN API KEY, AS THE API'S OWN EXAMPLE SENDS IT (platform.claude.com/docs/en/build-with-claude/
    -- adaptive-thinking, read 02/12: thinking = {"type": "adaptive"}, output_config = {"effort": "low"}).
    -- No `display`, no effort MARKERS and no beta: the markers and the betas are the subscription client's,
    -- and a body field or header that client alone carries is exactly what this route must not send.
    body.thinking = { type = "adaptive" }
    body.output_config = { effort = opts.api_key_effort }
  end
  if opts.stream then body.stream = true end
  return body
end

return M
