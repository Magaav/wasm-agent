-- One refusal, one round: `edit_anchor_outside_read_page` must hand the caller its own position.
--
-- MEASURED 23/11 against 0d8657e5, through a real code-mode run block: a session read lines 1-10 of a
-- 3000-line file, then quoted an anchor from line 220 (looked at through `bash sed`, which is not a read
-- page). The refusal carried `anchor_line` and the served ranges in its own tool result - and the text the
-- model actually reads carried neither: `message` was the generic sentence, `fix` said "read the page that
-- holds the anchor (read with offset/column...)". So the caller had to (1) fetch the evidence file to
-- learn the line, (2) derive a read call, (3) read, (4) re-send the edit: three rounds after the refusal,
-- for a fact the refusal already knew. Eight worker notes cite it (notes 100, 140, 164, 224, 229, 242,
-- 254, 256).
--
-- What the fence is FOR is asserted here too, because the cheaper fix - accept any anchor that occurs
-- exactly once in the current bytes, wherever the caller saw it - was measured and rejected: it would
-- allow the mis-anchored quote in part 3 below, where a caller that read lines 1-10 of a file with two
-- similar blocks quotes from block two. That anchor IS unique in the current bytes; the only thing that
-- catches it is the page record, and the only thing that makes the refusal useful is the line it names.
--
-- Every read and edit here goes through a REAL run block (the path real use takes), never a direct call
-- into file_tools, and the home is a scratch one or the row refuses.
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local policy = dofile('lua/core/codemode_policy.lua')
local paths = dofile('lua/core/paths.lua')

local home = paths.home()
local operator_home = (host.getenv('HOME') or '') .. '/.wasm-agent'
assert(home ~= '' and home ~= operator_home,
  'this row needs a scratch WASM_AGENT_HOME, not the operator home: ' .. tostring(home))

local sid = memory.start_session('', 'edit anchor refusal', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master' }
policy.pin(memory, 'master', ctx)
local checks = 0
local function check(ok, label) assert(ok, label); checks = checks + 1 end
local function run(code) return tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx) end
-- The answer the MODEL reads: the refusal's own code, message, fix and input, never the evidence file.
local function refused(code)
  local result = run(code)
  assert(result.ok == false and result.error ~= nil, 'this call must be refused: ' .. tostring(result.value))
  return result
end
local root = paths.data() .. '/edit-anchor-refusal'

-- 3000 lines, and a block at line 20 that is identical to one at line 900: a mis-anchored quote is then
-- both unique in the current bytes and wrong.
local lines = {}
for i = 1, 3000 do lines[i] = string.format('line %04d %s', i, string.rep('x', 52)) end
lines[20] = 'return { ok = true, value = 41 }'
lines[900] = 'return { ok = true, value = 42 }'
local big_text = table.concat(lines, '\n') .. '\n'
local big = root .. '/big.txt'
assert(host.write_file(big, big_text), 'fixture big.txt')

-- 1. A partial page, then an anchor from a line that page did not hold: the refusal names the line, the
--    page the session had, and the call that shows the bytes.
local page = run('const r = await tools.read({path:' .. json.encode(big) .. ', limit:10}); return r.truncated;')
check(page.value == 'true', 'the fixture read is a partial page: ' .. tostring(page.value))
local anchor = lines[220]
local outside = refused('const r = await tools.edit({path:' .. json.encode(big)
  .. ', old_text:' .. json.encode(anchor) .. ', new_text:"CHANGED"}); return r;')
check(outside.code == 'edit_anchor_outside_read_page',
  'an anchor outside the served page is refused by name: ' .. tostring(outside.code))
check(tostring(outside.message):find('line 220', 1, true) ~= nil,
  'the model-facing message names the anchor\'s line: ' .. tostring(outside.message))
check(tostring(outside.message):find('lines 1-10', 1, true) ~= nil,
  'and the page the session was actually served: ' .. tostring(outside.message))
check(tostring(outside.fix):find('220', 1, true) ~= nil and tostring(outside.fix):find('limit', 1, true) ~= nil,
  'the fix carries the line and the read call to issue, so no evidence file has to be fetched: '
  .. tostring(outside.fix))
check(tostring(outside.fix):lower():find('nothing was written', 1, true) ~= nil,
  'and says the effect is none: ' .. tostring(outside.fix))
check(#tostring(outside.message) <= 300 and #tostring(outside.fix) <= 300,
  'both stay inside the refusal bounds: ' .. #tostring(outside.message) .. ' / ' .. #tostring(outside.fix))

-- 2. The call the refusal names is a call that works, and the very same edit lands after it.
local evidence = outside.calls and outside.calls[1] and outside.calls[1].evidence
  and outside.calls[1].evidence.path
local written = evidence and host.read_file(evidence)
check(type(written) == 'string', 'the refusal kept its own result for the record')
local parsed = written and json.decode(written) or nil
check(type(parsed) == 'table' and type(parsed.next) == 'table' and type(parsed.next.read) == 'table',
  'the refusal carries the read as a call: ' .. tostring(written))
local next_read = parsed and parsed.next and parsed.next.read or {}
check(next_read.path == big and next_read.offset == 220,
  'and the call names this file and this line, in the field `read` takes: ' .. json.encode(next_read))
check(type(next_read.limit) == 'number' and next_read.limit >= 12,
  'with a limit that covers the anchor, not just the line: ' .. tostring(next_read.limit))
check(parsed.served == 'lines 1-10', 'and the page the session was served: ' .. tostring(parsed.served))
check(tostring(outside.fix):find('offset', 1, true) ~= nil,
  'and names the field `read` actually takes: ' .. tostring(outside.fix))
local call = 'const r = await tools.read({path:' .. json.encode(next_read.path)
  .. ', offset:' .. tostring(next_read.offset) .. ', limit:' .. tostring(next_read.limit)
  .. '}); return {content:r.content, truncated:r.truncated};'
local ok_read = run(call)
check(ok_read.ok ~= false and tostring(ok_read.value):find('line 0220', 1, true) ~= nil,
  'the call the fix names returns the anchor\'s own line: ' .. tostring(ok_read.value):sub(1, 240))
local retried = run('const r = await tools.edit({path:' .. json.encode(big) .. ', old_text:'
  .. json.encode(anchor) .. ', new_text:"CHANGED"}); return {ok:r.ok, edits:r.edits};')
check(retried.ok ~= false, 'and the same edit then lands: ' .. tostring(retried.message or retried.value))
local after = host.read_file(big) or ''
check(after:find('\nline 0219 ', 1, true) ~= nil and after:find('\nCHANGED\nline 0221 ', 1, true) ~= nil,
  'the file carries the edit on line 220 and nowhere else')

-- 3. What the fence still protects, measured: a quote from block two by a caller that only ever saw
--    lines 1-10. The anchor is unique in the current bytes, so a uniqueness rule would apply it; the
--    refusal names line 900 - a line this session was never shown - which is the whole evidence that the
--    caller is quoting from somewhere it has not looked.
-- The edit above changed the file, and a page record belongs to a version: read a partial page of the
-- NEW version first, or there is no page at this version and nothing to fence.
local fresh = run('const r = await tools.read({path:' .. json.encode(big) .. ', limit:10}); return r.truncated;')
check(fresh.value == 'true', 'the re-read is a partial page of the edited file: ' .. tostring(fresh.value))
local mis = refused('const r = await tools.edit({path:' .. json.encode(big)
  .. ', old_text:' .. json.encode(lines[900]) .. ', new_text:"MISPLACED"}); return r;')
check(mis.code == 'edit_anchor_outside_read_page', 'a unique anchor from an unread block is refused too')
check(tostring(mis.message):find('line 900', 1, true) ~= nil,
  'and the line it names is the proof the caller mis-anchored: ' .. tostring(mis.message))
check((host.read_file(big) or ''):find('MISPLACED', 1, true) == nil, 'nothing was written by the refused edit')

-- 4. The schema's own claim, checked where a miss really happens: `old_text` that is in no line returns
--    the nearest region instead of an empty answer (tools.lua, the `edit` schema).
local missed = refused('const r = await tools.edit({path:' .. json.encode(big)
  .. ', old_text:"line 0220 with the wrong bytes at the end zzz", new_text:"x"}); return r;')
check(missed.code == 'old_text_not_found', 'a misquote is refused by its own name: ' .. tostring(missed.code))
local missed_written = missed.calls and missed.calls[1] and missed.calls[1].evidence
  and host.read_file(missed.calls[1].evidence.path)
local nearest = missed_written and json.decode(missed_written) or {}
check(type(nearest.nearest) == 'table' and type(nearest.nearest.line) == 'number',
  'a miss returns the nearest region, as the schema says: ' .. tostring(missed_written))
check(nearest.nearest and nearest.nearest.line >= 215 and nearest.nearest.line <= 225,
  'and the region it returns is the right one: ' .. json.encode(nearest.nearest))

print('edit anchor refusal: ' .. checks .. ' checks, one round to the answer')
return checks
