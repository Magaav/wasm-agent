-- ONE CAPABILITY, ONE ENTRY POINT (subagent redesign step 6b, GOAL "Subagent is a capability, so it is
-- ONE module"). This row is the gate: it FAILS when a file outside the module reaches the module's internals.
--
-- WHY A GATE ROW AND NOT A CONVENTION. The redesign exists because a second copy of a child's state makes the
-- two copies disagree. Measured (phase 1): the child the CLI started was `unknown_subagent` to `wa serve`,
-- its completion arrived hours late or twice, and a runtime that had recovered the record kept the parent's
-- slot for ever. A caller that dofiles the implementation, the row store or `host.subagent` itself can start
-- that again without touching a line of the capability.
--
-- WHAT IT REFUSES, named (the row prints file:line and the reason for each):
--   1. `lua/core/subagents.lua` (the implementation) or `lua/core/child_state.lua` (the row store) named in
--      code outside the module. The one entry point is `lua/core/subagent.lua`.
--   2. `host.subagent` called outside the module: the runtime seam is the module's own, and `M.runtime` is
--      its only route out (the bulk owner-scoped snapshot, a receipt read that must not claim a delivery).
--   3. the implementation's internal names, dotted, outside the module: `.child_state`, `.from_row`,
--      `.merge_list`, `.never_unknown`, `.running_children`, `.slot_reservations`, `.slot_key`,
--      `.run_accounting`, `.mark_unadmitted`, `.derive_ctx`. A caller that names them is coupled to the
--      implementation instead of the surface, which is what this step removes.
--   4. the runtime loader naming the implementation by path: `core_source("lua/core/subagents.lua")` under
--      rust/. Every interpreter boots the CAPABILITY, so a fresh interpreter loads the door.
--
-- WHAT IT DOES NOT REFUSE, and why (every allowance here is a hole in the gate, so each one is named):
--   * COMMENTS. A comment naming the implementation is documentation. The scan strips comments with a real
--     stripper (short strings, long strings `[[...]]`/`[==[...]==]`, `--` to end of line, `--[[...]]`), not a
--     line filter: `--` inside a string is not a comment, and a path inside a comment is not a call.
--   * `scripts/`. A row that drives the implementation directly IS the proof of the implementation:
--     `test-child-session-state.lua`, `test-spawn-locks.lua` and `test-orchestration-mode.lua` pin its verbs
--     by name, deliberately. The gate covers the RUNTIME (`lua/`, `rust/`), which is where a second copy of
--     child state would live.
--   * THE MODULE ITSELF: `lua/core/subagent.lua` (the door), `lua/core/subagents.lua` (the implementation),
--     `lua/core/child_state.lua` (the row store), `rust/wa-capabilities/src/subagents.rs` and
--     `rust/wa-capabilities/src/subagents/session_row.rs` (the runtime behind `host.subagent`).
--
-- HOW IT ENUMERATES. `git ls-files` in the tree under test, so a NEW file is covered the day it is added; a
-- tree it cannot list is a REFUSAL (exit non-zero, no pass). Model-free, hermetic, starts nothing: it reads
-- sources and decides.
local json = dofile('lua/vendor/json.lua')

local checks = 0
local function check(value, label)
  assert(value, label)
  checks = checks + 1
end

-- The tree the row is checking: the one its own Lua root names (rows run with WASM_AGENT_LUA_ROOT=<tree>),
-- else the working directory - the same rule `dofile` follows for a module.
local root = host.getenv('WASM_AGENT_LUA_ROOT') or ''
local tree = root ~= '' and root or '.'
local function read(path)
  -- The same rule dofile follows: the tree the row is checking when it names one, else the working directory.
  return host.read_file(root ~= '' and (root .. '/' .. path) or path)
end
local function listing(what)
  local raw = host.exec("git -C '" .. tree:gsub("'", "'\\''") .. "' ls-files " .. what, '', 60)
  local ok, answer = pcall(json.decode, raw or '')
  if not ok or type(answer) ~= 'table' or tonumber(answer.code) ~= 0 or type(answer.stdout) ~= 'string' then
    error('subagent single module FAIL: cannot list the tree under test (' .. tostring(tree) .. '): '
      .. tostring(type(answer) == 'table' and (answer.stderr or answer.code) or raw), 0)
  end
  local files = {}
  for line in answer.stdout:gmatch('[^\r\n]+') do files[#files + 1] = line end
  return files
end

--------------------------------------------------------------------------- the module's own files
local MODULE_FILES = {
  ['lua/core/subagent.lua'] = true,      -- the one entry point
  ['lua/core/subagents.lua'] = true,     -- the implementation behind it
  ['lua/core/child_state.lua'] = true,   -- the child's lifecycle on its session row
  ['rust/wa-capabilities/src/subagents.rs'] = true,
  ['rust/wa-capabilities/src/subagents/session_row.rs'] = true,
}

--------------------------------------------------------------------------- the comment stripper
-- Comments become spaces, byte for byte, so every offset (and therefore every line number) is the one the
-- original file has. Strings are KEPT: a dofile path is a call, and it is exactly what this row must see.
local function strip_comments(text)
  local out, i, n = {}, 1, #text
  local function blank(from, to)
    for k = from, to do out[#out + 1] = text:sub(k, k) == '\n' and '\n' or ' ' end
  end
  while i <= n do
    local c = text:sub(i, i)
    if c == '-' and text:sub(i + 1, i + 1) == '-' then
      local equals = text:match('^%-%-%[(=*)%[', i)
      if equals then
        local _, last = text:find(']' .. equals .. ']', i, true)
        local stop = last or n
        blank(i, stop)
        i = stop + 1
      else
        local eol = text:find('\n', i, true)
        local stop = (eol and eol - 1) or n
        blank(i, stop)
        i = stop + 1
      end
    elseif c == '"' or c == "'" then
      local j = i + 1
      while j <= n do
        local d = text:sub(j, j)
        if d == '\\' then j = j + 2
        elseif d == c then j = j + 1 break
        elseif d == '\n' then break
        else j = j + 1 end
      end
      out[#out + 1] = text:sub(i, j - 1)
      i = j
    elseif c == '[' and text:match('^%[(=*)%[', i) then
      local equals = text:match('^%[(=*)%[', i)
      local _, last = text:find(']' .. equals .. ']', i, true)
      local stop = last or n
      out[#out + 1] = text:sub(i, stop)
      i = stop + 1
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  return table.concat(out)
end

local function line_of(text, position)
  local _, newlines = text:sub(1, position - 1):gsub('\n', '')
  return newlines + 1
end

--------------------------------------------------------------------------- the refusals, named
local LUA_RULES = {
  { token = 'lua/core/subagents.lua',
    why = 'names the implementation; the one entry point is lua/core/subagent.lua' },
  { token = 'lua/core/child_state.lua',
    why = 'names the row store; ask the door (subagent.row / result_of / claim_delivery)' },
  { token = 'host.subagent',
    why = 'calls the runtime seam; the module has one route out (M.runtime)' },
  { token = '.child_state',
    why = 'reaches the implementation accessor; the door exports the row reads themselves' },
  { token = '.from_row',
    why = 'reaches an internal of the implementation' },
  { token = '.merge_list',
    why = 'reaches an internal of the implementation' },
  { token = '.never_unknown',
    why = 'reaches an internal of the implementation' },
  { token = '.running_children',
    why = 'reaches an internal of the implementation' },
  { token = '.slot_reservations',
    why = 'reaches an internal of the implementation' },
  { token = '.slot_key',
    why = 'reaches an internal of the implementation' },
  { token = '.run_accounting',
    why = 'reaches an internal of the implementation' },
  { token = '.mark_unadmitted',
    why = 'reaches an internal of the implementation' },
  { token = '.derive_ctx',
    why = 'reaches an internal of the implementation' },
}
local RUST_RULES = {
  { token = 'core_source("lua/core/subagents.lua")',
    why = 'the interpreter loader names the implementation; it must load the capability (lua/core/subagent.lua)' },
}

local function violations_in(code, rules)
  local found = {}
  for _, rule in ipairs(rules) do
    local from = 1
    while true do
      local start = code:find(rule.token, from, true)
      if not start then break end
      found[#found + 1] = { line = line_of(code, start), token = rule.token, why = rule.why }
      from = start + 1
    end
  end
  table.sort(found, function(a, b) return a.line < b.line end)
  return found
end

--------------------------------------------------------------------------- the stripper and the scanner, proved on samples
-- A gate that cannot fire is not a gate, and a scanner with a broken stripper is one that fires on
-- documentation or never fires at all. Both directions are pinned here, in memory, before the tree is read.
do
  local sample = [[local a = dofile('lua/core/child_state.lua')]]
  check(#violations_in(strip_comments(sample), LUA_RULES) == 1, 'the scanner sees a real call to the row store')
  local commented = [[-- local a = dofile('lua/core/child_state.lua')]]
  check(#violations_in(strip_comments(commented), LUA_RULES) == 0, 'and not a comment that quotes one')
  local trailing = [[local x = 1 -- dofile('lua/core/subagents.lua')]]
  check(#violations_in(strip_comments(trailing), LUA_RULES) == 0, 'nor a trailing comment')
  local blockish = [==[--[[ dofile('lua/core/subagents.lua') ]] local y = 2]==]
  check(#violations_in(strip_comments(blockish), LUA_RULES) == 0, 'nor a block comment')
  local longok = [[local t = [==[ dofile('x') ]==] local ok = 1]]
  check(strip_comments(longok):find("dofile('x')", 1, true) ~= nil,
    'a long string is code, not a comment: a path passed as one is still seen')
  local seam = [[local ok, raw = pcall(host.subagent, "self", "{}")]]
  check(#violations_in(strip_comments(seam), LUA_RULES) == 1, 'a runtime-seam call is refused')
  local dash_in_string = [[local s = 'a -- b']] .. "\n" .. [[local z = dofile('lua/core/child_state.lua')]]
  local stripped = strip_comments(dash_in_string)
  check(#stripped == #dash_in_string, 'the stripper keeps every byte position (so line numbers are the file\'s)')
  check(#violations_in(stripped, LUA_RULES) == 1, 'and a -- inside a string does not swallow the code after it')
  local offsets = strip_comments("x\n" .. commented .. "\ny\n" .. sample)
  local hit = violations_in(offsets, LUA_RULES)[1]
  check(hit and hit.line == 4, 'the line it names is the line in the file')
end

--------------------------------------------------------------------------- the tree
-- Everything the runtime owns that is not the module itself: the Lua core and the Rust host. `git ls-files`
-- covers a file the day it is added, and a tree that cannot be listed is a refusal, never a pass.
local violations = {}
local lua_files = listing('lua')
check(#lua_files > 100, 'the tree under test lists its Lua runtime (' .. #lua_files .. ' files)')
for _, path in ipairs(lua_files) do
  if path:sub(-4) == '.lua' and not MODULE_FILES[path] then
    local source = read(path)
    check(type(source) == 'string', 'the row can read ' .. path)
    for _, hit in ipairs(violations_in(strip_comments(source), LUA_RULES)) do
      violations[#violations + 1] = path .. ':' .. hit.line .. ': ' .. hit.token .. ' - ' .. hit.why
    end
  end
end
local rust_files = listing('rust')
for _, path in ipairs(rust_files) do
  if path:sub(-3) == '.rs' and not MODULE_FILES[path] then
    local source = read(path)
    if type(source) == 'string' then
      for _, hit in ipairs(violations_in(strip_comments(source), RUST_RULES)) do
        violations[#violations + 1] = path .. ':' .. hit.line .. ': ' .. hit.token .. ' - ' .. hit.why
      end
    end
  end
end

--------------------------------------------------------------------------- the door: the surface, and the rule it names
-- A missing or thin door is a VIOLATION of the rule, not a crashed row: on a tree that has no door the row
-- must say that in its own words AND still report every other reference it found, because "the file is
-- missing" is a fact about the tree, not a reason for the check to stop looking.
local door = read('lua/core/subagent.lua')
if type(door) ~= 'string' or #door == 0 then
  violations[#violations + 1] = 'lua/core/subagent.lua: missing - the capability has no entry point, so every'
    .. ' caller reaches its internals instead'
else
  for _, verb in ipairs({
    'function M.spawn', 'function M.start', 'function M.control',
    "M.status = collect('status')", "M.await = collect('await')", "M.result = collect('result')",
    "M.list = collect('list')", "M.lookup_session = collect('lookup_session')",
    "M.cancel = collect('cancel')", "M.resume = collect('resume')",
    'function M.watch', 'function M.row', 'function M.claim_delivery', 'function M.renew_lease',
    'function M.runtime',
  }) do
    if door:find(verb, 1, true) then
      checks = checks + 1
    else
      violations[#violations + 1] = 'lua/core/subagent.lua: the one entry point does not expose ' .. verb
    end
  end
  -- What the capability deliberately does NOT own is written where a reader of the module finds it: the
  -- operator guards (deploy/install, Sentinel, the landing decision), so nobody grants one through a lock.
  for _, sentence in ipairs({ 'Sentinel', 'deploy', 'integrate' }) do
    if door:find(sentence, 1, true) then
      checks = checks + 1
    else
      violations[#violations + 1] = 'lua/core/subagent.lua: the header does not say what it does not own: ' .. sentence
    end
  end
end

if #violations > 0 then
  for _, line in ipairs(violations) do print('subagent single module: ' .. line) end
  error('subagent single module FAIL: ' .. #violations
    .. ' reference(s) to the subagent capability from outside its module (lua/core/subagent.lua is the one'
    .. ' entry point); the first is at ' .. violations[1], 0)
end

print('subagent single module ok (' .. #lua_files .. ' lua files, ' .. #rust_files .. ' rust files, ' .. checks .. ' checks)')

