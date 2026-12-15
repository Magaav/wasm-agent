-- A search miss must not end in nothing: `searchTools("wait")` answers the sandbox global `wait`, its
-- exact form, and the fact that it is called without `tools.`.
--
-- MEASURED 23/11 against 0d8657e5, through real run blocks: `await tools.wait("op-1")` answered
-- `TypeError: tools.wait is not a tool here. searchTools("wait") finds tools by words.` - the one hint
-- the model is given - and `await searchTools("wait")` then answered `[]`: the hint led to a dead end,
-- and the only way on was to remember that `wait` is a global (measured in lua/core/codemode.lua:739,
-- handled at :284-288, and named in the pending handle's own hint). The same miss for a misspelt TOOL
-- answered no names at all, while `unknown_tool` had carried `suggestions` all along.
--
-- The names this row pins are asked of the SANDBOX (`typeof`), not read from the table that lists them: a
-- global that the answer describes and the sandbox does not have is the failure being fixed.
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local policy = dofile('lua/core/codemode_policy.lua')
local paths = dofile('lua/core/paths.lua')

local home = paths.home()
local operator_home = (host.getenv('HOME') or '') .. '/.wasm-agent'
assert(home ~= '' and home ~= operator_home,
  'this row needs a scratch WASM_AGENT_HOME, not the operator home: ' .. tostring(home))
local sid = memory.start_session('', 'tool search globals', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master' }
policy.pin(memory, 'master', ctx)
local checks = 0
local function check(ok, label) assert(ok, label); checks = checks + 1 end
local function run(code) return tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx) end
local function value(result)
  assert(result.ok ~= false and type(result.value) == 'string',
    'the run block answered, not a refusal: ' .. json.encode(result):sub(1, 600))
  return json.decode(result.value)
end

-- 1. Every global the answer describes is a real global of this sandbox, asked through a run block.
local names = { 'wait', 'cancel', 'pending', 'sleep', 'searchTools', 'results', 'describeTool',
  'showCall', 'capabilities', 'describe' }
for _, name in ipairs(names) do
  local kind = run('return typeof ' .. name .. ';')
  -- `results` is the one object in the set (it holds handles); every other name is a callable.
  local want = name == 'results' and '"object"' or '"function"'
  check(kind.value == want, '`' .. name .. '` is a global of this sandbox, typeof ' .. want
    .. ': ' .. tostring(kind.value))
end
-- ...and `tools.<global>` (factory-boring item 26, 14/12) is the same function as the global: the measured
-- spelling `tools.wait(op)` resumes exactly as `wait(op)` does, so it no longer costs a round on a TypeError.
local typed = run('try { return await tools.wait("op-1"); } catch (e) { return String(e && e.message || e); }')
check(typed.ok ~= false and tostring(typed.value):find('unknown_op', 1, true) ~= nil,
  'tools.wait is the wait global, answering an unknown handle as wait does: ' .. tostring(typed.value))

-- 2. The miss names the global, the form it is called in, and where the `tools.` goes.
for _, name in ipairs({ 'wait', 'cancel', 'pending', 'sleep' }) do
  local found = value(run('const r = await searchTools(' .. json.encode(name) .. '); return r;'))
  local miss = found[1] or {}
  check(miss.global == true, 'searchTools("' .. name .. '") says this is a global, not a tool: '
    .. json.encode(miss))
  check(type(miss.form) == 'string' and miss.form:find(name, 1, true) ~= nil,
    'and spells the call: ' .. tostring(miss.form))
  check(tostring(miss.reason):find('without', 1, true) ~= nil
    and tostring(miss.reason):find('tools.', 1, true) ~= nil,
    'and says the call carries no `tools.` prefix: ' .. tostring(miss.reason))
  check(miss.found == false and miss.missing == true,
    'and it is still a miss, so a caller that branches on `found` is not fooled')
end

-- 3. The form the answer gives is one a script can run: `wait` on an unknown handle is refused by the
--    global itself (not by a TypeError about a missing member), which is what "it exists" means here.
local waited = run('try { return await wait("op-000000000000", {wait_s:1}); } catch (e) { return {refused:String(e && e.message || e)}; }')
check(waited.ok ~= false, 'wait is callable: ' .. tostring(waited.message or waited.value))

-- 4. A miss on a TOOL still answers its own reason, the installed program, and the nearest names.
local near = value(run('const r = await searchTools("editt"); return r;'))
check(near[1] and near[1].found == false, 'a misspelt tool is a miss: ' .. json.encode(near[1]))
check(near[1] and type(near[1].suggestions) == 'table' and near[1].suggestions[1] ~= nil,
  'and it names the names it is near: ' .. json.encode(near[1] and near[1].suggestions))
local flat = json.encode(near[1] and near[1].suggestions)
check(flat:find('edit', 1, true) ~= nil, 'the nearest name to "editt" is `edit`: ' .. flat)
local github = value(run('const r = await searchTools("github"); return r;'))
check(github[1] and tostring(github[1].reason):find('no tool', 1, true) ~= nil,
  'a miss still answers WHY it is a miss: ' .. json.encode(github[1]))

-- 5. The listing and the word search are unchanged by this: a global is only named when one is asked for.
local hits = tonumber(value(run('const r = await searchTools("read"); return r.length;')))
check(hits and hits > 0, 'a word search still finds tools: ' .. tostring(hits))
local listing = tonumber(value(run('const r = await searchTools("*", {limit:5}); return r.length;')))
check(listing == 5, 'the listing is still a page: ' .. tostring(listing))
-- ...and a global named in a word search is the FIRST entry even when tools match the word, without
-- pushing the page past the limit the caller asked for.
local ordered = value(run('const r = await searchTools("wait", {limit:3}); return {first:r[0], count:r.length};'))
check(type(ordered) == 'table' and ordered.count == 3, 'the page size is the limit asked for: ' .. json.encode(ordered and ordered.count))
check(type(ordered) == 'table' and type(ordered.first) == 'table' and ordered.first.global == true,
  'the global is answered first: ' .. json.encode(ordered and ordered.first))

print('tool search globals: ' .. checks .. ' checks')
return checks
