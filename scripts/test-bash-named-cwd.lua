-- A DIRECTORY THE CALL NAMED THAT IS NOT THERE STARTS NOTHING (mission bash-is-true; Victor's ruling 04/12).
--
-- Measured on v0.1.4 (c5f4bc159), one run block: `pwd` with cwd "/nope/none" answered "/home/victor", exit 0,
-- ok true, with a cwd_note; a relative `touch` under that cwd created its file in the operator's home. The same
-- for a cwd that is a file. A session's own recorded directory that is gone has been refused by name since
-- 24/11 (session_cwd_gone); a directory the caller typed was not. What this row pins:
--   1. a named directory that does not exist is refused before anything runs - on the direct call, in a
--      script, and on `operation start` - and the refusal names the directory and says nothing was started;
--   2. the same for a path that is a file;
--   3. NOTHING RAN: the command's own side effect is not there;
--   4. a directory that exists is used exactly as before;
--   5. no cwd at all is untouched (the session's own rule decides).
-- Hermetic: its own scratch home, local commands only, no peer, no model, no network.
if not host then error('this test runs under the node (WA_SCRIPT), not plain Lua') end
local json = dofile('lua/vendor/json.lua')

local function refuse(why) print('REFUSED test-bash-named-cwd: ' .. why); os.exit(2) end
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-bash-named-cwd')
if why_home then refuse(why_home) end

local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local checks = 0
local function check(value, label) assert(value, label); checks = checks + 1 end
local function has(text, needle) return type(text) == 'string' and text:find(needle, 1, true) ~= nil end

local home = host.getenv('WASM_AGENT_HOME')
local base = home .. '/named-cwd'
check(host.write_file(base .. '/there/marker.txt', 'in the named directory') == true, 'a directory that exists, with a marker in it')
check(host.write_file(base .. '/a-file', 'x') == true, 'a path that is a file')
local missing = base .. '/not-there'
check(host.path_kind(missing) == 'missing' and host.path_kind(base .. '/a-file') == 'file' and host.path_kind(base .. '/there') == 'dir',
  'the three fixtures are what they say')

local sid = memory.start_session('', 'bash named cwd', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master', role = 'master' }
local function dispatch(name, params) return tools.dispatch(memory, name, params, 'master', ctx) end
-- The supervisor itself (mission peer-is-local P2: the `operation` tool is retired; lua/core/tools.lua supervise).
local function supervise(params) return tools.supervise(memory, params, 'master', ctx) end
local function script(call)
  local code = 'try { const r = await ' .. call .. '; text(JSON.stringify({returned:r})); }'
    .. ' catch (e) { text(JSON.stringify({threw:String(e && e.message || e)})); }'
  local result = tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx)
  local item = type(result) == 'table' and result.items and result.items[1]
  check(type(item) == 'table' and type(item.text) == 'string', 'the run block answered: ' .. json.encode(result):sub(1, 400))
  return json.decode(item.text)
end

for _, case in ipairs({ { path = missing, code = 'cwd_missing', word = 'does not exist' },
    { path = base .. '/a-file', code = 'cwd_not_a_directory', word = 'is a file' } }) do
  local proof = base .. '/ran-' .. case.code
  local command = 'touch ' .. proof .. '; pwd'
  -- the direct call
  local direct = dispatch('bash', { command = command, cwd = case.path })
  check(type(direct) == 'table' and direct.error == case.code, case.code .. ': the direct call is refused by name: ' .. json.encode(direct):sub(1, 300))
  check(direct.effect == 'none' and direct.cwd == case.path, case.code .. ': it names the directory and says nothing was done')
  check(has(direct.note, case.word) and has(direct.note, 'nothing was started') and has(direct.note, case.path),
    case.code .. ': in words a caller can act on: ' .. tostring(direct.note))
  check(direct.stdout == nil and direct.code == nil, case.code .. ': there is no command output, because no command ran')
  check(host.path_kind(proof) == 'missing', case.code .. ': and NOTHING RAN - the command\'s own file is not there (direct)')
  -- a script's call
  local scripted = script('tools.bash({command:' .. json.encode(command) .. ', cwd:' .. json.encode(case.path) .. '})')
  check(scripted.threw ~= nil and has(scripted.threw, case.code), case.code .. ': a script\'s call is refused too: ' .. json.encode(scripted):sub(1, 400))
  check(has(scripted.threw, 'nothing was started'), case.code .. ': with the same sentence')
  check(host.path_kind(proof) == 'missing', case.code .. ': and nothing ran (script)')
  -- operation start
  local started = supervise({ action = 'start', command = command, cwd = case.path })
  check(type(started) == 'table' and started.error == case.code and started.operation_id == nil,
    case.code .. ': operation start is refused, and no operation exists: ' .. json.encode(started):sub(1, 300))
  check(host.path_kind(proof) == 'missing', case.code .. ': and nothing ran (operation start)')
end

-- 4. A directory that exists is used as before, on both paths.
local ok_direct = dispatch('bash', { command = 'cat marker.txt', cwd = base .. '/there' })
check(ok_direct.code == 0 and ok_direct.stdout == 'in the named directory' and ok_direct.cwd_source == 'explicit'
  and ok_direct.cwd_note == nil, 'a named directory that exists is where the command runs: ' .. json.encode(ok_direct):sub(1, 300))
local ok_script = script('tools.bash({command:"cat marker.txt", cwd:' .. json.encode(base .. '/there') .. '})')
check(type(ok_script.returned) == 'table' and ok_script.returned.stdout == 'in the named directory',
  'and in a script: ' .. json.encode(ok_script):sub(1, 300))
-- 5. No cwd: untouched by this rule.
local plain = dispatch('bash', { command = 'echo hi' })
check(plain.code == 0 and plain.stdout == 'hi\n' and plain.error == nil, 'a call that names no directory is not judged by this rule')

print(json.encode({ ok = true, checks = checks }))
