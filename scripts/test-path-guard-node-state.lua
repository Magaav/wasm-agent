-- factory-boring item 39 (measured 14/12 by slice E): wall two of the path guard missed COMPUTED paths under the
-- node state - its subtree arm was quoted whole (`'<state>/*'`), so the `*` was a literal and
-- `X=sessions; rm -rf "<state>/$X"` exited 0. This row pins lua/core/path_guard.lua: a delete whose RESOLVED
-- target (after the shell expanded it, symlinks followed) is inside the node state is refused, with the same
-- exceptions wall one has - the session's own allocated worktree (not its root or .git) and `<state>/tmp/<x>` -
-- and the refusal names the target and where it resolved. Hermetic: HOME is a scratch directory for the guard.
local json = dofile('lua/vendor/json.lua')
local checks = 0
local function check(ok, label) checks = checks + 1; if not ok then error(label, 2) end end

local tmp = (os.getenv('TMPDIR') or '/tmp'):gsub('/+$', '')
local home = tmp .. '/pg-state-' .. host.uuid()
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
local raw_exec = host.exec
local function sh(command) return json.decode(raw_exec(command, '', 30)) end
local function exists(path) return sh("test -e '" .. path .. "' && echo yes || echo no").stdout:find('yes', 1, true) ~= nil end
local function fresh()
  sh("mkdir -p '" .. own .. "/.git' '" .. own .. "/scratch/deep' '" .. state .. "/sessions/s1' '" .. state .. "/tmp/job/x' '"
    .. home .. "/work'")
end
local function wrapped(command) return guard.with_own(own, sh, guard.wrap(command, own)) end
local function refused(result) return tonumber(result.code) ~= 0 and tostring(result.stderr):find('path_guard: refusing', 1, true) ~= nil end
fresh()

-- 1. The measured gap: a computed path under the node state is refused, and the refusal names it.
local gap = wrapped('X=sessions; rm -rf "' .. state .. '/$X"')
check(refused(gap), 'computed node-state path refused: ' .. json.encode(gap):sub(1, 400))
check(exists(state .. '/sessions/s1'), 'and the node state is still there')
local stderr = tostring(gap.stderr)
check(stderr:find(state .. '/sessions', 1, true) and stderr:find('inside the node state ' .. state, 1, true),
  'the refusal names the target and the node state: ' .. stderr)
local gap_find = wrapped('X=sessions; find "' .. state .. '/$X" -delete')
check(refused(gap_find) and exists(state .. '/sessions/s1'), 'find -delete of a computed node-state path refused: ' .. json.encode(gap_find):sub(1, 300))
local gap_rmdir = wrapped('X=sessions/s1; rmdir "' .. state .. '/$X"')
check(refused(gap_rmdir) and exists(state .. '/sessions/s1'), 'rmdir of a computed node-state path refused')
local gap_cmd = wrapped('X=sessions; command rm -rf "' .. state .. '/$X"')
check(tonumber(gap_cmd.code) ~= 0 and exists(state .. '/sessions/s1'), '`command rm` of a computed node-state path refused')
local climb = wrapped('X=..; rm -rf "' .. own .. '/$X/sessions"')
check(refused(climb) and exists(state .. '/sessions/s1'), 'a computed path climbing out of the own worktree is judged where it lands')

-- 2. Literal node-state paths are still refused (wall one, before the shell; and wall two if it is reached).
local ok, why = guard.command('rm -rf ' .. state .. '/sessions', '', own)
check(ok == nil and tostring(why):find('node state', 1, true), 'wall one refuses a literal node-state path: ' .. tostring(why))
local literal = wrapped('rm -rf "' .. state .. '/sessions"')
check(refused(literal) and exists(state .. '/sessions/s1'), 'wall two refuses it too')
local whole = wrapped('X=.wasm-agent; rm -rf "' .. home .. '/$X"')
check(refused(whole) and exists(state), 'the node state root itself is refused when computed')
local tmp_root = wrapped('X=tmp; rm -rf "' .. state .. '/$X"')
check(refused(tmp_root) and exists(state .. '/tmp/job'), 'the scratch root <state>/tmp itself is refused')

-- 3. The exceptions still pass: the own worktree's scratch and <state>/tmp/<x>, computed or not.
local scratch = wrapped('X=scratch; rm -rf "' .. own .. '/$X"')
check(tonumber(scratch.code) == 0 and not exists(own .. '/scratch'), 'own-worktree scratch deletes: ' .. json.encode(scratch):sub(1, 300))
local job = wrapped('X=job; rm -rf "' .. state .. '/tmp/$X"')
check(tonumber(job.code) == 0 and not exists(state .. '/tmp/job'), '<state>/tmp/<x> deletes: ' .. json.encode(job):sub(1, 300))
local git = wrapped('X=.git; rm -rf "' .. own .. '/$X"')
check(refused(git) and exists(own .. '/.git'), 'the own worktree .git stays refused')
local outside = wrapped('X=work; rm -rf "' .. home .. '/$X"')
check(tonumber(outside.code) == 0 and not exists(home .. '/work'), 'a subdirectory of the home outside the node state deletes')
local other = guard.with_own(nil, sh, guard.wrap('X=wa-worktree-session-a/.git; rm -rf "' .. state .. '/$X"', nil))
check(refused(other), 'without the session, its worktree is node state again')

-- 4. A symlink pointing into the node state is judged by where it resolves.
fresh()
sh("ln -s '" .. state .. "/sessions' '" .. home .. "/link'")
local link = wrapped('L=' .. home .. '/link; rm -rf "$L/"')
check(refused(link) and exists(state .. '/sessions/s1'), 'a symlink into the node state is refused: ' .. json.encode(link):sub(1, 300))
check(tostring(link.stderr):find('resolves to ' .. state .. '/sessions', 1, true), 'and the refusal names where it resolved: ' .. tostring(link.stderr))

-- 5. Through the installed host.exec wrapper the refusal is labelled `blocked_by=path_guard`.
local fake = { exec = raw_exec }
guard.install(fake)
local labelled = json.decode(guard.with_own(own, fake.exec, 'X=sessions; rm -rf "' .. state .. '/$X"', '', 30))
check(labelled.blocked_by == 'path_guard' and tostring(labelled.blocked_reason):find('inside the node state', 1, true),
  'the runtime refusal is labelled: ' .. json.encode(labelled):sub(1, 300))
check(exists(state .. '/sessions/s1'), 'and nothing was deleted')

host.getenv = real_getenv
raw_exec("rm -rf '" .. home .. "'", '', 30)
print(json.encode({ ok = true, checks = checks }))
