-- factory-boring item 30 (measured 13-14/12): a script read `notes_read().content` - the field is `text` -
-- got nothing, and wrote that nothing back with notes_write, which wiped the session's notes. This row pins
-- the fix in lua/core/selfloop.lua: an empty (or whitespace-only) body never replaces non-empty notes, the
-- refusal names the field to read, and nothing else about notes_write changed.
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local selfloop = dofile('lua/core/selfloop.lua'); selfloop.setup()

local checks = 0
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then error(label .. ': expected ' .. tostring(expected) .. ', got ' .. tostring(actual), 2) end
end

local session = memory.start_session('local', 'chat',
  { id = 'notes-empty-overwrite', user_id = 'master', node_id = 'test-node', title = 'notes' })
local ctx = { user_id = 'master', role = 'master', session_id = session }
local T0 = 1000000

-- An empty body on EMPTY notes is not a wipe: it is accepted as before.
eq(selfloop.notes_write({ text = '', now = T0 }, ctx).ok, true, 'an empty body on empty notes is accepted')

eq(selfloop.notes_write({ text = 'goal: ship\nnext: test', now = T0 + 1 }, ctx).ok, true, 'a real body is written')

-- The measured wipe: the body a script built from a field that does not exist.
local read = selfloop.notes_read({}, ctx)
local wiped = selfloop.notes_write({ text = tostring(read.content or ''), now = T0 + 2 }, ctx)
eq(wiped.error, 'notes_empty_overwrite_refused', 'an empty body over non-empty notes is refused by name')
eq(wiped.effect, 'none', 'the refusal says nothing ran')
eq(tostring(wiped.fix):find('`text`', 1, true) ~= nil, true, 'the refusal names the field notes_read answers')
eq(selfloop.notes_read({}, ctx).text, 'goal: ship\nnext: test', 'the notes are untouched')

local blank = selfloop.notes_write({ text = '  \n\t', now = T0 + 3 }, ctx)
eq(blank.error, 'notes_empty_overwrite_refused', 'a whitespace-only body is an empty body')
eq(selfloop.notes_read({}, ctx).text, 'goal: ship\nnext: test', 'still untouched')

-- Replacing with any real text still works, and archives the previous document.
local replaced = selfloop.notes_write({ text = 'done: shipped', now = T0 + 4 }, ctx)
eq(replaced.ok, true, 'a real replacement is accepted')
eq(replaced.replaced, true, 'and it says it replaced the previous document')
eq(selfloop.notes_read({}, ctx).text, 'done: shipped', 'the new document is stored')

print(json.encode({ ok = true, checks = checks }))
