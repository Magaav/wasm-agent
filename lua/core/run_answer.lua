-- WHAT ONE RUN SCRIPT ANSWERS, in one place (mission run-never-answers-undefined, Victor 03/12).
--
-- The operator's screenshot: a script ended with
--   const r = await tools.remote({node:"nextcloud", capability:"bash", command:cmd, timeout_ms:300000});
--   console.log((r.stdout||r.output||"")+(r.stderr?("ERR: "+r.stderr.slice(0,400)):""));
-- the transcript drew `✓ remote · 3.8s` and then ONE row, `undefined`. Reproduced on v0.1.3 (the
-- installed binary, scratch home) and on main's lua tree, same bytes on both:
--
--   * the script's console.log text was NOT what the screen showed: lua/core/codemode_block.lua drew
--     the RETURN VALUE and nothing else, so the one thing the script said never reached the reader;
--   * the guest reports a script with no `return` as the JSON text `undefined` - the completion value
--     stringified - so the value of a script that answered nothing was the WORD, drawn as an answer;
--   * and for the model (lua/core/tool_output.lua) a result carrying printed items could not take the
--     plain header form, so the same script came back as a JSON envelope with `"returned":"undefined"`
--     inside it: the model read the word where the output belonged.
--
-- The rule this module is:
--   * what a script PRINTED is output: it comes first, in order (console.log, text(), a warning the
--     harness adds at the end), and the value it returned comes after it if there is one;
--   * a script that returned nothing and printed nothing answers ONE sentence (M.NOTHING), never the
--     word `undefined` - the guest's word for "no value" is absence, not an answer;
--   * a field the script READ that a result does not have is not silent either: the guest records the
--     read where it happens (lua/core/codemode_harness.lua, `missed`) and, when that left the script with
--     nothing to say, the answer names the fields the result DID have - one line, in the same round.
--
-- Both readers ask THIS module: the model's view (lua/core/tool_output.lua, M.project) and the run
-- block on screen (lua/core/codemode_block.lua). A second wording anywhere would be a second answer to
-- "what did this script say", which is the bug this file exists to remove.

local json = dofile('lua/vendor/json.lua')
local shapes = dofile('lua/core/return_shapes.lua')

local M = {}

-- The sentence a script that said nothing answers. This wording already existed (it was the body
-- lua/core/tool_output.lua printed for a nil returned value) and every reader keeps it byte for byte.
M.NOTHING = '(the script returned nothing)'
-- The guest's word for a completion value that is not there: the prelude stringifies the script's
-- return (lua/core/codemode.lua reads the same word off `done.writes`), so it is absence here.
M.ABSENT = 'undefined'

--- The script's returned value, AS THE GUEST SENT IT (raw JSON text), or nil when it returned nothing.
--- `return undefined`, no `return` at all and a value the prelude could not stringify all arrive as the
--- literal word `undefined`: leaving a script is a value or it is nothing, never the word.
function M.returned(result)
  local value = type(result) == 'table' and result.value or nil
  if value == nil then return nil end
  if type(value) == 'string' and value == M.ABSENT then return nil end
  return value
end

--- What the script PRINTED, in order, as one text: its console.log/text() items (a warning the harness
--- adds at the end of a script is one of them), blank items dropped. nil when it printed nothing.
function M.printed(result)
  local items = type(result) == 'table' and result.items or nil
  local texts = {}
  for _, item in ipairs(type(items) == 'table' and items or {}) do
    local text = type(item) == 'table' and item.text or nil
    if type(text) == 'string' and text ~= '' then texts[#texts + 1] = text end
  end
  if #texts == 0 then return nil end
  return table.concat(texts, '\n')
end

--- One returned value as the text a reader gets: a JSON string is read back to its own text, an object
--- or an array is compact JSON (the bytes the view has always carried), anything unparsable is itself.
--- Pure JSON, no pretty printing: the screen pretty-prints a table on its own (codemode_block.pretty),
--- and one answer must not be two different texts in two places.
function M.value_text(raw)
  if raw == nil then return nil end
  if type(raw) ~= 'string' then
    local encoded_ok, encoded = pcall(json.encode, raw)
    if encoded_ok and type(encoded) == 'string' then return encoded end
    return tostring(raw)
  end
  local parsed_ok, parsed = pcall(json.decode, raw)
  if parsed_ok and parsed ~= nil then
    if type(parsed) == 'string' then return parsed end
    local encoded_ok, encoded = pcall(json.encode, parsed)
    if encoded_ok and type(encoded) == 'string' then return encoded end
  end
  return raw
end

--- The whole answer, as the one owner composes it: what it printed, then what it returned, or the
--- sentence when it did neither. `printed` and `value` are nil when there is no such part, so a reader
--- that wants to know WHY the answer is what it is (the block's fold, the view's header) can ask.
-- How many DIFFERENT tools name their fields on one answer, how many keys one may name, and how long
-- that line may be: a wide command envelope carries about eighteen fields and the one the script
-- guessed is as likely to sort LAST as first, so this line asks for more keys than the index's twelve.
M.SHAPE_TOOLS = 3
M.SHAPE_KEYS = 24
M.SHAPE_CAP = 260

--- WHAT EACH RESULT HAD, once per different tool: `bash \226\134\146 {code,node,ok,stderr,stdout,...}`.
--- Read from the shapes the loop remembers BESIDE its call records (lua/core/codemode.lua calls `remember`
--- where the value is in hand; never a field of the record, which is model-read on every run), so this is the shape the SCRIPT saw - after the allow-list that slims a command's envelope
--- (lua/core/bash_result.lua) and after a connector's own data unwrap. nil when no call answered a table.
function M.shape_line(result)
  local calls = type(result) == 'table' and result.calls or nil
  local order, seen = {}, {}
  for _, call in ipairs(type(calls) == 'table' and calls or {}) do
    if type(call) == 'table' then
      local name, shape = call.name, M.shape_for(call)
      if type(name) == 'string' and type(shape) == 'string' and shape ~= '' and not seen[name] then
        seen[name] = true
        order[#order + 1] = name .. ' \226\134\146 ' .. shape
        if #order >= M.SHAPE_TOOLS then break end
      end
    end
  end
  if #order == 0 then return nil end
  return 'fields: ' .. table.concat(order, ' \194\183 ')
end

--- The shape of ONE settled value (lua/core/codemode.lua remembers it beside the call record).
function M.shape_of(value)
  if type(value) ~= 'table' then return nil end
  local ok, text = pcall(shapes.render, shapes.tree(value, M.SHAPE_KEYS), M.SHAPE_CAP)
  if not ok or type(text) ~= 'string' or text == '' then return nil end
  return text
end

--- The whole answer: what it printed, then what it returned; and when it said NOTHING AT ALL, the one
--- sentence plus - if it made calls - the fields those results carried. That last line is the rule that a
--- guessed field is not silent: a script that read `r.output` off an answer that keeps its text in
--- `stdout` printed nothing, so the only thing that can name the way out is the result's own shape.
--- The shapes, kept BESIDE the call records, keyed by the result's own content hash (the record's
--- `evidence.sha256`). Beside the record, not in it: a field on the record would be serialised into every
--- run's `calls` - model-read bytes that only the empty answer's `fields:` line may spend (Fable 03/12,
--- scripts/test-codemode-seam-bytes.lua). Keyed by content, not by the table: the readers (the model
--- view, the stored view) see the record after it has been copied or re-read, and the same bytes have the
--- same shape. Bounded: past SHAPE_MEMO entries the memo starts again (a miss costs only the hint).
-- ONE memo per process, not per load: this file is loaded by more than one reader (lua/core/codemode.lua
-- with dofile, lua/core/tool_output.lua through lua/core/pure.lua), and each load is its own table, so the
-- memo lives where every load finds it (the same pattern as lua/core/hooks.lua's __wa_hooks_state).
M.SHAPE_MEMO = 512
local SHAPES = '__wa_run_answer_shapes'
local function memo()
  local m = rawget(_G, SHAPES)
  if type(m) ~= 'table' then m = { by = {}, count = 0 }; rawset(_G, SHAPES, m) end
  return m
end
local function evidence_key(record)
  local evidence = type(record) == 'table' and record.evidence or nil
  local key = type(evidence) == 'table' and evidence.sha256 or nil
  return type(key) == 'string' and key ~= '' and key or nil
end
function M.remember(record, value)
  local key = evidence_key(record)
  if not key then return end
  local shape = M.shape_of(value)
  if shape == nil then return end
  local m = memo()
  if m.by[key] == nil then
    if m.count >= M.SHAPE_MEMO then m.by, m.count = {}, 0 end
    m.count = m.count + 1
  end
  m.by[key] = shape
end
function M.shape_for(record)
  local key = evidence_key(record)
  return key and memo().by[key] or nil
end

function M.answer(result, limit, pointer)
  local printed = M.printed(result)
  local value = M.value_text(M.returned(result))
  local parts = {}
  if printed then parts[#parts + 1] = printed end
  if value then parts[#parts + 1] = value end
  if #parts > 0 then
    local text, cut = M.fit(table.concat(parts, '\n'), limit, pointer)
    return { text = text, printed = printed, value = value, empty = false, shapes = nil, cut = cut }
  end
  local line = M.shape_line(result)
  return { text = line and (M.NOTHING .. '\n' .. line) or M.NOTHING, printed = nil, value = nil, empty = true, shapes = line }
end

-- ONE BOUND FOR THE ANSWER, IN THE OWNER (amendment 03/12: printed text is NEW bytes in the model's
-- view, so it passes the same budget a returned value always did - and printed and returned are ONE
-- text, cut once, printed first). 50 KiB is the model view's own budget (lua/core/tool_output.lua,
-- MAX_BYTES, the number an operator may tighten); a reader with a tighter budget passes it in. A
-- reader that cut its own copy would be a second answer to how much of this fits.
M.MAX_BYTES = 50 * 1024
M.CUT = '\n[cut at %d of %d bytes%s]'

--- `text` within `limit` bytes, cut at a UTF-8 boundary with the marker and the byte count it was - the
--- same elision the view has always printed, with `pointer` naming where the whole result is, when the
--- reader can name it. Returns the text and whether it was cut.
function M.fit(text, limit, pointer)
  text = tostring(text or '')
  limit = math.max(1, math.floor(tonumber(limit) or M.MAX_BYTES))
  if #text <= limit then return text, false end
  local cut = text:sub(1, limit)
  while #cut > 0 and (cut:byte(#cut) or 0) >= 128 and (cut:byte(#cut) or 0) < 192 do cut = cut:sub(1, #cut - 1) end
  return cut .. string.format(M.CUT, #cut, #text, pointer and (': the whole result is ' .. pointer) or ''), true
end

--- The text a reader is shown, with a returned value already transformed by the caller (the model view
--- reads a pending handle back as its advice, `tool_output.handle_views`). `printed` comes first, in
--- the order the script said it. One sentence when neither part exists. The two parts are ONE text and
--- pass ONE bound (`limit`, M.MAX_BYTES when the reader names none) - see M.fit.
function M.join(printed, value_text, limit, pointer)
  local parts = {}
  if type(printed) == 'string' and printed ~= '' then parts[#parts + 1] = printed end
  if type(value_text) == 'string' and value_text ~= '' then parts[#parts + 1] = value_text end
  if #parts == 0 then return M.NOTHING end
  local text = M.fit(table.concat(parts, '\n'), limit, pointer)
  return text
end

return M
