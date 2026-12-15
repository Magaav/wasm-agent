-- factory-boring item 25 (measured 13/12): host.exec's stdout view is bounded (~24 KiB, head and tail), and a
-- caller that parsed the view as a document answered "not JSON" for a document that was fine. The one reader of
-- a whole stdout is lua/core/exec_stdout.lua (`full`). This lint refuses, in every tracked Lua file, a
-- `json.decode` of an exec's `.stdout` that does not go through it - and proves on fixtures that it can fail.
local json = dofile('lua/vendor/json.lua')
local exec_stdout = dofile('lua/core/exec_stdout.lua')

local checks = 0
local function check(value, label) checks = checks + 1; if not value then error(label, 2) end end

-- A decode whose argument is `<name>.stdout` (optionally inside tostring(...)), called directly or through pcall.
local PATTERNS = {
  'decode%s*%(%s*tostring%s*%(%s*[%w_%.%[%]\'"]+%.stdout',
  'decode%s*%(%s*[%w_%.%[%]\'"]+%.stdout',
  'decode%s*,%s*tostring%s*%(%s*[%w_%.%[%]\'"]+%.stdout',
  'decode%s*,%s*[%w_%.%[%]\'"]+%.stdout',
}
local function offends(line)
  if line:match('^%s*%-%-') then return false end
  for _, pattern in ipairs(PATTERNS) do if line:find(pattern) then return true end end
  return false
end

-- The lint can fail: each measured shape is refused, and the fixed shape passes.
check(offends('local doc = json.decode(result.stdout)'), 'a direct decode of .stdout is refused')
check(offends("local ok, doc = pcall(json.decode, wrapper.stdout or '')"), 'a pcall decode of .stdout is refused')
check(offends("local doc = json.decode(tostring(as_json.stdout or ''))"), 'a tostring-wrapped decode is refused')
check(not offends("local doc = json.decode(exec_stdout.full(result) or '')"), 'the helper passes')
check(not offends('-- json.decode(result.stdout) in a comment'), 'a comment is not code')

-- The helper itself: an unclipped view is the text; a clipped one is the file at stdout_path, or nil + why.
check(exec_stdout.full({ stdout = '{"a":1}' }) == '{"a":1}', 'an unclipped view is the whole stdout')
local scratch = (os.getenv('TMPDIR') or '/tmp') .. '/full-stdout-' .. host.uuid() .. '.txt'
assert(host.write_file(scratch, '{"whole":true}'))
check(exec_stdout.full({ stdout = '{"wh', stdout_truncated = true, stdout_path = scratch }) == '{"whole":true}',
  'a clipped view is read from stdout_path')
local none, why = exec_stdout.full({ stdout = 'x [12 bytes elided by the host] y' })
check(none == nil and tostring(why):find('truncated', 1, true) ~= nil, 'a clip with no copy says truncated: ' .. tostring(why))

-- The tree: every tracked Lua file under lua/ and scripts/ (reviews/ holds frozen evidence copies). The listing itself is read through the helper (it is past 24 KiB).
local raw = host.exec("git ls-files -- 'lua/*.lua' 'scripts/*.lua'", '', 60)
local listing = assert(exec_stdout.full(json.decode(raw), 'git ls-files'))
local offenders, scanned = {}, 0
for path in listing:gmatch('[^\n]+') do
  if path ~= 'scripts/test-full-stdout-lint.lua' and not path:match('^lua/vendor/') then
    local text = host.read_file(path)
    if type(text) == 'string' then
      scanned = scanned + 1
      local number = 0
      for line in (text .. '\n'):gmatch('([^\n]*)\n') do
        number = number + 1
        if offends(line) then offenders[#offenders + 1] = path .. ':' .. number .. ': ' .. line:gsub('^%s+', ''):sub(1, 140) end
      end
    end
  end
end
check(scanned > 100, 'the lint read the tree (' .. scanned .. ' files)')
check(#offenders == 0, 'parse an exec\'s stdout through dofile("lua/core/exec_stdout.lua").full(result), never the bounded view:\n'
  .. table.concat(offenders, '\n'))

os.remove(scratch)
print(json.encode({ ok = true, checks = checks, scanned = scanned }))
