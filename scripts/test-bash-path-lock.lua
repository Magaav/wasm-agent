-- A `paths` LOCK IS REAL FOR `bash` (subagent redesign step 6, GOAL.md "Decisions" 3).
--
-- Until this step `paths` was enforced for `write` and `edit` and ADVISORY for `bash`: a child could hand a
-- shell any command, and the lock held nothing but its own text. Now a child that holds a `paths` lock runs
-- its shell inside a mount namespace in which the locked roots are the only writable places, so a write
-- outside them FAILS INSIDE THE COMMAND. This row measures the three cases that make the claim true, on
-- this machine, with the real node:
--
--   (a) a locked child writes INSIDE its root - it succeeds and the file is on the host;
--   (b) the same child writes OUTSIDE it - the command fails with the sandbox's own error, and nothing
--       appears on the host;
--   (c) a top-level session with NO lock writes outside - it still succeeds, unchanged: an ordinary session
--       pays nothing for a lock it does not hold;
--
-- and three that keep the honest part honest:
--
--   (d) `write` and `edit` are still refused outside the roots, exactly as before (the lock did not get
--       weaker while bash got stronger);
--   (e) when the sandbox CANNOT start (no bubblewrap, no user namespaces on another machine, a kernel that
--       refuses) the command is REFUSED BY NAME with the reason - a silent unconfined fallback is the bug
--       this step exists to remove. The seam is `containment.probe_override`, the way other rows fake
--       `host.subagent`;
--   (f) a locked root that is GONE is the same named refusal, with the root in it.
--
-- The `operation start` door is a shell too (an adopted `bash` call lands on it), so the row also reads the
-- command that door would launch: it carries the same sandbox. Nothing here calls a model.
local json = dofile('lua/vendor/json.lua')
local env = host.getenv
host.getenv = function(key) if key == 'WASM_AGENT_CODEMODE' then return nil end return env(key) end
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local containment = dofile('lua/core/bash_containment.lua')

local checks = 0
local function check(value, label) if not value then error('FAIL: ' .. label, 2) end checks = checks + 1 end
local function show(value) return json.encode(value == nil and 'nil' or value):sub(1, 500) end
local function exists(path)
  local handle = io.open(path, 'rb')
  if handle then handle:close() return true end
  return false
end

-- A SCRATCH TREE OF ITS OWN, under the runner's root when there is one: the row writes real files and must
-- never write into the tree it is judging.
local base = (env('WA_TEST_ROOT') or env('TMPDIR') or '/tmp') .. '/wa-bash-path-lock-' .. tostring(os.time())
local root = base .. '/lock'
local outside = base .. '/outside'
local sid = memory.start_session('', 'bash path lock', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master', role = 'master' }
local locked = { session_id = sid, user_id = 'master', role = 'master',
  subagent = { id = 'orchestration-worker', allowed = { bash = true, write = true, edit = true, operation = true },
    allowed_tools = { 'bash', 'write', 'edit', 'operation' }, depth = 1,
    limits = { timeout_seconds = 120, max_tokens = 4000 }, paths = { root } } }
local function shell(command, cwd, who)
  return tools.dispatch(memory, 'bash', { command = command, cwd = cwd }, 'master', who or ctx)
end

-- ============================================================ (0) THE MECHANISM, AND WHAT NO LOCK COSTS
check(containment.MECHANISM == 'bwrap:mount-namespace', 'the mechanism is a mount namespace per command: ' .. tostring(containment.MECHANISM))
check(containment.CODE == 'bash_path_lock_unavailable', 'the refusal it raises has its own name: ' .. tostring(containment.CODE))
check(containment.roots(ctx) == nil, 'a session with no paths lock holds no roots')
local roots = containment.roots(locked)
check(type(roots) == 'table' and #roots == 1 and roots[1] == root, 'a locked child holds exactly its root: ' .. show(roots))
local plain = 'echo hi'
check(containment.command(plain, ctx, outside) == plain,
  'WITH NO LOCK the command comes back byte for byte: no sandbox, no overhead, nothing to slow ordinary work')

-- The scratch tree, made through the ordinary, unlocked shell: exactly what a session without a lock has.
local made = shell('mkdir -p ' .. root .. ' ' .. outside, nil)
check(type(made) == 'table' and made.code == 0, 'the row makes its own scratch tree: ' .. show({ code = made and made.code, stderr = made and made.stderr }))

-- ============================================================ (d) write AND edit still refuse outside the roots
local wrote = tools.dispatch(memory, 'write', { path = outside .. '/w.txt', content = 'x' }, 'master', locked)
check(wrote.error == 'path_lock_outside' and wrote.effect == 'none', 'a write outside the roots is refused, as before: ' .. show(wrote))
check(not exists(outside .. '/w.txt'), 'and nothing was written')
local inner_write = tools.dispatch(memory, 'write', { path = root .. '/w.txt', content = 'x' }, 'master', locked)
check(inner_write.error ~= 'path_lock_outside' and exists(root .. '/w.txt'), 'a write inside them is not refused by the lock: ' .. show(inner_write))
local edited = tools.dispatch(memory, 'edit', { path = outside .. '/w.txt', old_text = 'x', new_text = 'y' }, 'master', locked)
check(edited.error == 'path_lock_outside', 'edit keeps the same refusal: ' .. show(edited))
local unlocked_write = tools.dispatch(memory, 'write', { path = outside .. '/unlocked.txt', content = 'x' }, 'master', ctx)
check(unlocked_write.error ~= 'path_lock_outside' and exists(outside .. '/unlocked.txt'),
  'and a session with no lock writes there as it always could: ' .. show(unlocked_write))

-- ============================================================ (a) (b) (c): THE THREE CASES, MEASURED
local ready, why = containment.probe()
check(type(ready) == 'boolean', 'the probe answers a boolean')
if ready then
  local inside = shell('echo inside > ' .. root .. '/a.txt; cat ' .. root .. '/a.txt', root, locked)
  check(type(inside) == 'table' and inside.code == 0 and tostring(inside.stdout):find('inside', 1, true) ~= nil,
    '(a) a locked child writes INSIDE its root: ' .. show({ code = inside and inside.code, stdout = inside and inside.stdout, stderr = inside and inside.stderr }))
  check(exists(root .. '/a.txt'), '(a) and the file is on the host')

  local escaped = shell('echo escaped > ' .. outside .. '/b.txt', outside, locked)
  local stderr = tostring(escaped and escaped.stderr or '')
  check(type(escaped) == 'table' and (escaped.code or 0) ~= 0 and stderr:find('Read%-only file system') ~= nil,
    '(b) a locked child writes OUTSIDE it, and the SANDBOX refuses inside the command: ' .. show({ code = escaped and escaped.code, stderr = escaped and escaped.stderr }))
  check(not exists(outside .. '/b.txt'), '(b) and nothing reached the host')

  local free = shell('echo free > ' .. outside .. '/c.txt; cat ' .. outside .. '/c.txt', outside, ctx)
  check(type(free) == 'table' and free.code == 0 and exists(outside .. '/c.txt'),
    '(c) a session with NO lock writes outside and it still works: ' .. show({ code = free and free.code, stderr = free and free.stderr }))
else
  -- THE MACHINE CANNOT START A SANDBOX: the lock must still refuse, never run the command unconfined.
  local denied = shell('echo never > ' .. outside .. '/unconfined.txt', outside, locked)
  check(type(denied) == 'table' and denied.error == 'bash_path_lock_unavailable' and denied.effect == 'none',
    'without a sandbox the locked command is REFUSED, not run unconfined: ' .. show(denied))
  check(not exists(outside .. '/unconfined.txt'), 'and it did not run')
  print('bash path lock: this node cannot start the sandbox (' .. tostring(why) .. '); the refusal is what was proved')
end

-- ============================================================ (e) NO SANDBOX = A NAMED REFUSAL, NOT A FALLBACK
-- The reason a machine without user namespaces would give, injected the way this suite fakes any other host:
-- the command must NOT run, and the answer must name the lock, the reason and the fix.
containment.probe_override = function() return false, 'fixture: no unprivileged user namespaces on this node' end
local refused = shell('echo never > ' .. outside .. '/e.txt', outside, locked)
check(type(refused) == 'table' and refused.error == 'bash_path_lock_unavailable',
  '(e) a sandbox that cannot start refuses the command by name: ' .. show(refused))
check(refused.effect == 'none' and refused.not_started == true, '(e) and says it never ran: ' .. show(refused))
check(tostring(refused.message):find('paths lock', 1, true) ~= nil
  and tostring(refused.message):find('no unprivileged user namespaces', 1, true) ~= nil,
  '(e) the refusal carries the reason the node gave: ' .. tostring(refused.message))
check(tostring(refused.fix):find('bwrap', 1, true) ~= nil,
  '(e) and a fix that names what the operator has to make available: ' .. tostring(refused.fix))
check(not exists(outside .. '/e.txt'), '(e) and the command never ran')
containment.probe_override = nil

-- ============================================================ (f) A LOCKED ROOT THAT IS GONE
local gone = { session_id = sid, user_id = 'master', role = 'master',
  subagent = { id = 'orchestration-worker', allowed = { bash = true }, allowed_tools = { 'bash' },
    paths = { root .. '/not-there' } } }
local missing = shell('echo x', outside, gone)
check(type(missing) == 'table' and missing.error == 'bash_path_lock_unavailable'
  and tostring(missing.detail):find(root .. '/not-there', 1, true) ~= nil,
  '(f) a locked root that does not exist is the same named refusal, with the root in it: ' .. show(missing))

-- ============================================================ THE SECOND DOOR: `operation start` IS A SHELL
-- An adopted `bash` call lands on this arm, so a lock that stopped at the plain call would let the same
-- command out through it. The runner is faked so the command it WOULD launch can be read back.
local real_operation = host.operation
local launches = {}
host.operation = function(action, payload)
  local args = json.decode(payload or '{}')
  if action == 'start' then launches[#launches + 1] = tostring(args.command or '') end
  return json.encode({ id = 'op-fixture', state = 'running', settled = false })
end
local started = tools.dispatch(memory, 'operation', { action = 'start', command = 'echo x > ' .. root .. '/op.txt', cwd = root }, 'master', locked)
local started_free = tools.dispatch(memory, 'operation', { action = 'start', command = 'echo x > ' .. outside .. '/op-free.txt', cwd = outside }, 'master', ctx)
host.operation = real_operation
check(type(started) == 'table' and type(started_free) == 'table' and #launches == 2,
  'both operation starts reached the runner door: ' .. show({ locked = started, freed = started_free, launches = launches }))
if ready then
  check(launches[1]:find('bwrap', 1, true) ~= nil and launches[1]:find(root, 1, true) ~= nil,
    'a locked child\'s `operation start` carries the same sandbox: ' .. tostring(launches[1]):sub(1, 240))
else
  check(started.error == 'bash_path_lock_unavailable',
    'a locked `operation start` is refused when no sandbox can start: ' .. show(started))
end
check(launches[2] == 'echo x > ' .. outside .. '/op-free.txt',
  'and a session with no lock launches its command unchanged: ' .. tostring(launches[2]))

-- The row cleans up after itself, through the same unlocked shell that made the tree.
shell('rm -rf ' .. base, nil)
print('bash path lock ok (' .. checks .. ' checks; ' .. containment.MECHANISM .. ')')
