-- THE RUNTIME TREE'S BRANCH IS THE ONE IT TRACKS, NOT ITS FOLDER NAME (03/12, the avell update rehearsal, blocker 1).
--
-- MEASURED: avell's runtime-worktree.txt names /home/victor/wasm-agent/checkout, a tree on main tracking origin/main.
-- lua/core/update.lua took the expected branch from the FOLDER ("wasm-agent" meant main, anything else named its own
-- branch), so `wa update` asked for a branch called `checkout`, git said "invalid reference: checkout", and the run
-- ended runtime_branch_mismatch with nothing queued. Real git, a scratch remote, nothing of the node's:
--   T1  a tree in a folder named `checkout`, on main tracking origin/main, behind by one: tracked_branch says main
--       and sync_source fast-forwards it (ok, synchronized);
--   T2  a tree in a folder named `checkout` on branch `side-local`, which TRACKS origin/main, with no local main: it
--       refuses runtime_branch_mismatch BY NAME and is never moved (no `git switch` guess creates main; HEAD and
--       branch unchanged - Fable 03/12: refuse, never move);
--   T3  the folder name no longer decides: a tree in a folder named `wasm-agent` on `side` tracking origin/side
--       is held to side, and a tree with no upstream is held to main.
--
--   WASM_AGENT_LUA_ROOT=<repo> WA_SCRIPT=scripts/test-update-tracked-branch.lua wa --db <scratch>
local root = host.getenv('WASM_AGENT_LUA_ROOT') or ''
if root == '' then
  print('SKIP test-update-tracked-branch: WASM_AGENT_LUA_ROOT is not set, so the host would run its embedded modules '
    .. 'and this row would judge the old tree instead of the branch')
  return
end
local json = dofile('lua/vendor/json.lua')
local update = dofile('lua/core/update.lua')
if type(update.tracked_branch) ~= 'function' then
  error('lua/core/update.lua has no tracked_branch: the expected branch still comes from the folder name')
end

local checks = 0
local function check(ok, message) assert(ok, message); checks = checks + 1 end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(command)
  local raw = host.exec(command .. ' 2>&1', '')
  local out = json.decode(raw)
  return out.code, tostring(out.stdout or '') .. tostring(out.stderr or '')
end
local function must(command)
  local code, out = sh(command)
  assert(code == 0, 'fixture step failed: ' .. command .. ': ' .. out)
  return out
end

local tmp = host.getenv('TMPDIR') or '/tmp'
local W = (must('mktemp -d ' .. q(tmp .. '/wa-tracked-branch-XXXXXX')):gsub('%s+$', ''))
local G = 'git -c user.email=fixture@invalid -c user.name=fixture -c init.defaultBranch=main -c advice.detachedHead=false '
local ok, err = pcall(function()
  -- the remote, with one commit on main and one on side
  must(G .. 'init -q ' .. q(W .. '/seed'))
  must(G .. '-C ' .. q(W .. '/seed') .. ' commit -q --allow-empty -m c1')
  must(G .. 'clone -q --bare ' .. q(W .. '/seed') .. ' ' .. q(W .. '/remote.git'))
  must(G .. '-C ' .. q(W .. '/seed') .. ' remote add origin ' .. q(W .. '/remote.git'))
  must(G .. '-C ' .. q(W .. '/seed') .. ' switch -q -c side')
  must(G .. '-C ' .. q(W .. '/seed') .. ' commit -q --allow-empty -m side1')
  must(G .. '-C ' .. q(W .. '/seed') .. ' push -q origin side')
  must(G .. '-C ' .. q(W .. '/seed') .. ' switch -q main')

  -- T1: folder "checkout", on main tracking origin/main, one commit behind
  local t1 = W .. '/one/checkout'
  must(G .. 'clone -q ' .. q(W .. '/remote.git') .. ' ' .. q(t1))
  must(G .. '-C ' .. q(W .. '/seed') .. ' commit -q --allow-empty -m c2')
  must(G .. '-C ' .. q(W .. '/seed') .. ' push -q origin main')
  check(update.tracked_branch(t1) == 'main', 'T1 a tree in a folder named checkout on main tracks main, got '
    .. tostring(update.tracked_branch(t1)))
  local synced = update.sync_source(t1, update.tracked_branch(t1))
  check(synced.ok == true and synced.branch == 'main' and synced.synchronized == true,
    'T1 the checkout tree syncs: ' .. json.encode(synced))

  -- T2: folder "checkout" on branch side-local that tracks origin/main, and NO local main. Before --no-guess, git
  -- switch created main from origin/main and moved the tree onto it; now it refuses by name and moves nothing.
  local t2 = W .. '/two/checkout'
  must(G .. 'clone -q ' .. q(W .. '/remote.git') .. ' ' .. q(t2))
  must(G .. '-C ' .. q(t2) .. ' switch -q -c side-local --track origin/main')
  must(G .. '-C ' .. q(t2) .. ' branch -q -D main')
  local head_before = must(G .. '-C ' .. q(t2) .. ' rev-parse HEAD')
  check(update.tracked_branch(t2) == 'main', 'T2 the tree tracks main, got ' .. tostring(update.tracked_branch(t2)))
  local refused = update.sync_source(t2, update.tracked_branch(t2))
  check(refused.ok == false and refused.error == 'runtime_branch_mismatch',
    'T2 a tree on another branch than the one it tracks refuses runtime_branch_mismatch: ' .. json.encode(refused))
  local want = 'this tree is on side-local, which tracks origin/main; wa update installs main and will not move your '
    .. 'branch: git switch main (or point the node at a tree on main)'
  check(refused.observed == want, 'T2 the refusal names the branch, what it tracks and the fix: ' .. tostring(refused.observed))
  check(must(G .. '-C ' .. q(t2) .. ' rev-parse HEAD') == head_before
    and must(G .. '-C ' .. q(t2) .. ' branch --show-current'):gsub('%s+$', '') == 'side-local',
    'T2 the tree was not moved: HEAD and branch are unchanged')
  local _, mainref = sh(G .. '-C ' .. q(t2) .. ' rev-parse --verify --quiet refs/heads/main')
  check(mainref:gsub('%s+$', '') == '', 'T2 and no local main was guessed into existence: ' .. mainref)

  -- T3: the folder name decides nothing
  local t3 = W .. '/three/wasm-agent'
  must(G .. 'clone -q -b side ' .. q(W .. '/remote.git') .. ' ' .. q(t3))
  check(update.tracked_branch(t3) == 'side', 'T3 a tree in a folder named wasm-agent tracking origin/side tracks side, got '
    .. tostring(update.tracked_branch(t3)))
  local t4 = W .. '/four/feature-x'
  must(G .. 'clone -q ' .. q(W .. '/remote.git') .. ' ' .. q(t4))
  must(G .. '-C ' .. q(t4) .. ' switch -q -c feature-x')
  check(update.tracked_branch(t4) == 'main', 'T3 a tree with no upstream is held to main (not its folder name), got '
    .. tostring(update.tracked_branch(t4)))
  local src = host.read_file(root .. '/lua/core/update.lua') or ''
  check(not src:find('== "wasm-agent" and "main"', 1, true), 'T3 update.lua no longer derives the branch from the folder name')
end)
sh('rm -rf ' .. q(W))
if not ok then error(err) end
print('test-update-tracked-branch: ok (' .. checks .. ' checks)')
