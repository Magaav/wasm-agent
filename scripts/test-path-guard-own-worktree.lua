-- factory-boring item 32 (measured 13-14/12): four children could not delete the scratch they made in their own
-- worktree - a managed worktree lives at `<home>/.wasm-agent/wa-worktree-<id>`, inside the node state the path
-- guard refuses as a subtree. And a refused delete inside a call of several commands did not say which part
-- was refused. This row pins lua/core/path_guard.lua: the session's own allocated worktree (never its root,
-- never its .git) is deletable on both walls, everything else under the node state is still refused, and
-- wall one names the refused part. Hermetic: HOME is a scratch directory for the guard.
local json = dofile('lua/vendor/json.lua')
local checks = 0
local function check(ok, label) checks = checks + 1; if not ok then error(label, 2) end end

local tmp = (os.getenv('TMPDIR') or '/tmp'):gsub('/+$', '')
local home = tmp .. '/pg-own-' .. host.uuid()
assert(home:sub(1, #tmp) == tmp and #tmp > 1, 'scratch home under TMPDIR')
local real_getenv = host.getenv
host.getenv = function(name)
  if name == 'HOME' then return home end
  if name == 'USERPROFILE' then return nil end
  return real_getenv(name)
end
local guard = dofile('lua/core/path_guard.lua')
local state = home .. '/.wasm-agent'
local own = state .. '/wa-worktree-session-a'
local other = state .. '/wa-worktree-session-b'
local raw_exec = host.exec
local function sh(command) return json.decode(raw_exec(command, '', 30)) end
sh("mkdir -p '" .. own .. "/.git' '" .. own .. "/scratch/deep' '" .. other .. "/scratch' '" .. state .. "/sessions'")

-- 1. The exemption is exactly the session's own managed worktree.
check(guard.own_worktree(own) == own, 'a wa-worktree-<id> directly under the node state is a managed worktree')
check(guard.own_worktree(home .. '/project') == nil, 'a directory of another shape is not')
check(guard.own_worktree(state) == nil, 'the node state itself is not')
check(guard.refusal(own .. '/scratch', own) == nil, 'scratch inside the own worktree may be deleted')
check(guard.refusal(own .. '/scratch') ~= nil, 'without the session, the same path is still refused (node state)')
check(guard.refusal(own, own) ~= nil, 'the worktree root itself is refused')
check(guard.refusal(own .. '/.git', own) ~= nil, 'its .git is refused')
check(guard.refusal(own .. '/.git/config', own) ~= nil, 'and anything in .git')
check(guard.refusal(other .. '/scratch', own) ~= nil, 'another session\'s worktree is refused')
check(guard.refusal(state .. '/sessions', own) ~= nil, 'node state is refused')
check(guard.refusal(own .. '/../sessions', own) ~= nil, 'a path that climbs out of the worktree is judged where it lands')

-- 2. Wall one: the command text, and the refused part named in a call of several commands.
check(guard.command('rm -rf ' .. own .. '/scratch', '', own) == true, 'wall one passes a delete in the own worktree')
check(guard.command('rm -rf scratch', own, own) == true, 'and a relative one from the worktree')
local ok, why, part = guard.command('echo a; rm -rf ' .. state .. '/sessions; echo b', own, own)
check(ok == nil and tostring(why):find('node state', 1, true) ~= nil, 'node state still refused: ' .. tostring(why))
check(part == 'rm -rf ' .. state .. '/sessions', 'the refused part is returned: ' .. tostring(part))
check(tostring(why):find('refused part: `rm -rf ' .. state .. '/sessions`', 1, true) ~= nil
  and tostring(why):find('nothing in this call ran', 1, true) ~= nil, 'and named in the reason: ' .. tostring(why))
local _, single = guard.command('rm -rf ' .. state .. '/sessions', own, own)
check(tostring(single):find('refused part', 1, true) == nil, 'a one-command call is not annotated: ' .. tostring(single))

-- 3. Wall two: the shell prelude, on real directories.
local function wrapped(command) return guard.with_own(own, sh, guard.wrap(command, own)) end
local done = wrapped('rm -rf "' .. own .. '/scratch"')
check(done.code == 0, 'wall two deletes the own scratch: ' .. json.encode(done):sub(1, 300))
check(sh("test -e '" .. own .. "/scratch' && echo yes || echo no").stdout:find('no', 1, true), 'and it is gone')
local git = wrapped('X=.git; rm -rf "' .. own .. '/$X"')
check(git.code ~= 0 and tostring(git.stderr):find('path_guard', 1, true), 'wall two refuses .git: ' .. json.encode(git):sub(1, 300))
-- NOT pinned here, and reported (14/12): wall two's node-state subtree arm is quoted whole (`'<state>/*'`), so
-- its `*` is a literal and a COMPUTED path under the node state is not refused by wall two on the base either
-- (measured: `X=sessions; rm -rf "<state>/$X"` exits 0 with the base path_guard). Fixing that needs the
-- `<state>/tmp/` scratch exception in wall two too and changes what every command may delete - a separate item.
check(rawget(host, '__path_guard_own') == nil, 'the session\'s worktree is not left set after the call')

-- 4. Through the bash tool: a session whose ALLOCATED worktree is `own` (the session record, as session_worktree
-- writes it) deletes its scratch; a refused part of a multi-command call is named on the answer.
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local sid = memory.start_session('', 'own worktree', { user_id = 'master' })
sh("git init -q '" .. own .. "' 2>/dev/null; mkdir -p '" .. own .. "/scratch2'")
memory.set_session_workspace(sid, { worktree = own, required = true, state = 'allocated', branch = 'change/x' })
local ctx = { session_id = sid, user_id = 'master' }
local removed = tools.dispatch(memory, 'bash', { command = 'rm -rf ' .. own .. '/scratch2' }, 'master', ctx)
check(removed.blocked_by == nil and tonumber(removed.code) == 0, 'the bash tool deletes the own worktree scratch: ' .. json.encode(removed):sub(1, 400))
check(sh("test -e '" .. own .. "/scratch2' && echo yes || echo no").stdout:find('no', 1, true), 'and it is gone')
local multi = tools.dispatch(memory, 'bash', { command = 'echo one && rm -rf ' .. state .. '/sessions' }, 'master', ctx)
check(multi.blocked_by == 'path_guard' and multi.refused_part == 'rm -rf ' .. state .. '/sessions',
  'a refused part is named on the bash answer: ' .. json.encode(multi):sub(1, 400))

host.getenv = real_getenv
raw_exec("rm -rf '" .. home .. "'", '', 30)
print(json.encode({ ok = true, checks = checks }))
