-- EXECUTION CONTAINMENT FOR A `paths` LOCK (subagent redesign step 6, GOAL.md "Decisions" 3).
--
-- WHY A MOUNT NAMESPACE AND NOT A CHECK. `paths` was enforced for `write` and `edit` only, because both go
-- through one Lua function that compares the target with the locked roots. A shell does not: it hands a
-- command line to the kernel, and no check on the text can hold a program that was never told about the
-- roots. The boundary therefore has to be the one the kernel enforces - a mount namespace in which the
-- locked roots are the only writable places - so a write outside them FAILS INSIDE THE COMMAND instead of
-- being noticed afterwards.
--
-- MEASURED ON THIS NODE (11/12, bubblewrap 0.13.1, `unshare --user --map-root-user true` exits 0, and the
-- wrapper below is the one that was measured):
--   * a write inside a bind-mounted root succeeds and is visible on the host;
--   * a write outside it answers the sandbox's own error, `Read-only file system`, and nothing appears on
--     the host; a write to $HOME answers the same;
--   * `mount --bind` INSIDE the sandbox is refused (`must be superuser`): the user namespace maps this uid
--     to itself, so the command holds no CAP_SYS_ADMIN over the mounts it can see;
--   * `/dev/shm` exists and is writable and the private `/tmp` is writable, so an ordinary command still has
--     a temp directory;
--   * `cargo metadata --offline` runs green with `$CARGO_HOME` read-only.
--
-- WHAT IT IS, AND WHAT IT IS NOT - said precisely, because an overclaimed sandbox is worse than an honest
-- one:
--   * it IS a boundary on WRITES: the locked roots are the only paths a command can change, and every write
--     it makes elsewhere fails in the command itself;
--   * it is NOT a read boundary. `--ro-bind / /` keeps the node's files READABLE (read is the `tools`
--     lock's business, not `paths`), so a determined command can still read what this user can read;
--   * it is NOT a chroot against a determined command, and not a security boundary: a path that is bound
--     read-only is still reachable through whatever is not a file - an open socket of a service this node
--     runs (they are visible under /run and could ask that service to write), a peer reached over the
--     network, or a setuid helper the node carries;
--   * it covers the doors that run ONE COMMAND ON THIS NODE: the `bash` tool and the `operation start` a
--     `bash` call is adopted into (both go through tools.dispatch). A `bash` call made from inside a
--     code-mode script reaches that same branch with the same context, because lua/core/codemode.lua passes
--     the caller's ctx to dispatch - read there, not measured here. It does NOT cover a `remote` shell on
--     another node, an MCP server, `spell_run`, or work the node starts by itself - those are other tools'
--     surfaces, and a paths lock says nothing about a command that is not this child's own;
--   * it costs one `bwrap` exec per call (the probe below is cached once per process). A TOP-LEVEL SESSION
--     WITH NO `paths` LOCK PAYS NOTHING: M.command returns its text unchanged, byte for byte.
--
-- AND WHEN THE SANDBOX CANNOT START, THE CALL IS REFUSED BY NAME - `bash_path_lock_unavailable`, with the
-- reason the node gave (no bubblewrap, a kernel that refuses unprivileged user namespaces on some other
-- machine, a locked root that is gone, a platform with no mount namespace at all). Running the command
-- unconfined instead is the silent fallback this step exists to remove.
-- ONE INSTANCE PER PROCESS, because this module carries the probe's answer and the seam a row measures with:
-- dofile returns a fresh table every call, so the cache lives in package.loaded (the precedent is
-- lua/core/refusal.lua's redact module).
local cached = package.loaded['bash_containment']
if type(cached) == 'table' then return cached end
local M = {}
package.loaded['bash_containment'] = M

M.MECHANISM = 'bwrap:mount-namespace'
M.CODE = 'bash_path_lock_unavailable'
-- The probe's own words, so a machine that cannot start the sandbox says so before anything is wrapped. It
-- starts a private /tmp and a user namespace because that is the shape the wrapper uses; a version string
-- would prove the binary is installed and nothing about whether a namespace can start on this kernel.
local PROBE_MARK = '__wa_path_lock_probe__'
local PROBE_TIMEOUT = 30

-- A row measures the refusal its own machine cannot produce by setting this (lua/core/bash_containment.lua
-- is dofile'd, so the seam is a plain field, the same way a row fakes host.subagent).
M.probe_override = nil
local probe_cache

local function shell_name()
  local ok, platform = pcall(dofile, 'lua/core/platform.lua')
  local name = ok and type(platform) == 'table' and platform.shell and platform.shell() or nil
  return tostring(name or '')
end

-- A non-posix platform has no mount namespace to offer, and its shell is not the one this wraps.
local function posix()
  local text = shell_name():lower()
  if text == '' then return true end
  local program = text:match('^(%S+)') or ''
  local base = program:match('([^/]+)$') or program
  return base == 'sh' or base == 'bash' or base == 'zsh' or base == 'dash' or base == 'ksh' or base == 'posix'
end

-- THE SHELL THE NODE USES FOR A TOOL CALL - and it answers the whole command line, `platform.shell()` being
-- "/bin/bash -c" here - split into program and flags so the sandbox runs the SAME shell the `bash` tool
-- documents, with the command as its last argument.
local function shell_argv(inner)
  local tokens = {}
  for token in tostring(shell_name()):gmatch('%S+') do tokens[#tokens + 1] = token end
  if #tokens == 0 then tokens = { '/bin/sh', '-c' } end
  local has_c = false
  for _, token in ipairs(tokens) do if token == '-c' then has_c = true end end
  if not has_c then tokens[#tokens + 1] = '-c' end
  tokens[#tokens + 1] = inner
  return tokens
end

local function quote(text)
  return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

local function exists(path)
  if type(host) ~= 'table' or type(host.canonical_path) ~= 'function' then return true end
  local ok, real = pcall(host.canonical_path, path)
  return ok and real ~= nil
end

local function env(name)
  local ok, value = pcall(host.getenv, name)
  if ok and type(value) == 'string' and value ~= '' then return value end
  return nil
end

-- THE ROOTS THE CALLER'S SESSION HOLDS: the `paths` lock travels on the child's own context, exactly as
-- write/edit read it (lua/core/tools.lua, path_lock_refusal). No lock = nil, and nothing is wrapped.
function M.roots(ctx)
  local locks = type(ctx) == 'table' and type(ctx.subagent) == 'table' and ctx.subagent.paths or nil
  if type(locks) ~= 'table' or #locks == 0 then return nil end
  local list = {}
  for _, root in ipairs(locks) do
    if type(root) == 'string' and root ~= '' then list[#list + 1] = root end
  end
  if #list == 0 then return nil end
  return list
end

-- One real bwrap run, cached for the life of the process.
function M.probe(refresh)
  if type(M.probe_override) == 'function' then return M.probe_override() end
  if not refresh and probe_cache then return probe_cache.ok, probe_cache.reason end
  local function answer(ok, reason)
    probe_cache = { ok = ok, reason = reason }
    return ok, reason
  end
  if not posix() then return answer(false, 'this platform has no POSIX shell to contain (' .. shell_name() .. ')') end
  if type(host) ~= 'table' or type(host.exec) ~= 'function' then
    return answer(false, 'this node has no shell to start the sandbox with (host.exec is not available)')
  end
  local argv = { 'bwrap', '--ro-bind', '/', '/', '--proc', '/proc', '--dev', '/dev', '--tmpfs', '/tmp',
    '--unshare-user', '--unshare-pid', '--unshare-ipc', '--unshare-uts', '--die-with-parent' }
  for _, token in ipairs(shell_argv('echo ' .. PROBE_MARK)) do argv[#argv + 1] = token end
  local text = {}
  for _, arg in ipairs(argv) do text[#text + 1] = quote(arg) end
  local called, raw = pcall(host.exec, table.concat(text, ' '), '', PROBE_TIMEOUT, '{"tool":"bash_path_lock"}')
  if not called then return answer(false, 'the sandbox probe could not run: ' .. tostring(raw)) end
  local json = dofile('lua/vendor/json.lua')
  local decoded_ok, decoded = pcall(json.decode, raw or '')
  local seen = decoded_ok and type(decoded) == 'table' and decoded or {}
  local out = tostring(seen.stdout or '')
  local err = tostring(seen.stderr or '')
  local code = seen.code or seen.process_exit_code
  if out:find(PROBE_MARK, 1, true) and (code == 0 or code == nil) then return answer(true, nil) end
  local reason = err ~= '' and (err:gsub('%s+$', '')) or tostring(seen.error or '')
  if reason:find('bwrap', 1, true) and (reason:find('not found', 1, true) or code == 127) then
    reason = 'bubblewrap (bwrap) is not installed on this node'
  elseif reason == '' then
    reason = 'the sandbox exited ' .. tostring(code) .. ' without a word'
  end
  return answer(false, reason)
end

-- The refusal: the command did not run, and the answer says why, instead of a shell that was never held.
local function refusal(roots, reason)
  local list = table.concat(roots, ', ')
  return { error = 'bash_path_lock_unavailable', effect = 'none', not_started = true, lock = 'paths',
    roots = list, mechanism = M.MECHANISM, detail = tostring(reason or ''),
    message = 'this session holds a paths lock (' .. list .. ') and the shell that would keep it cannot be '
      .. 'started on this node: ' .. tostring(reason or 'no reason given')
      .. '. The command was NOT run: an unconfined shell under a paths lock is the fallback this lock exists to remove.',
    fix = 'nothing ran and nothing changed. Ask your parent to lift the paths lock (a shell without one is '
      .. 'unconfined), or have the operator make the sandbox available on this node: install bubblewrap '
      .. '(`bwrap --version`) and allow unprivileged user namespaces (`unshare --user --map-root-user true` '
      .. 'must exit 0).' }
end
M.refusal = refusal

-- THE ARGV OF THE SANDBOX, built as data so a row can read it and so the order (read-only world, private
-- /tmp, the read-only places the command needs, THEN the writable roots) is visible instead of implied.
function M.argv(roots, inner, cwd)
  local argv = { 'bwrap', '--ro-bind', '/', '/', '--proc', '/proc', '--dev', '/dev', '--tmpfs', '/tmp' }
  local function bind(flag, path)
    if type(path) ~= 'string' or path == '' or path == '/' then return end
    if not exists(path) then return end
    argv[#argv + 1] = flag
    argv[#argv + 1] = path
    argv[#argv + 1] = path
  end
  -- The session's own directory, so the shell can chdir into it, and $HOME, so a tool that reads its
  -- config still finds it: both READ-ONLY, and both before the roots so a root that contains them wins.
  bind('--ro-bind', cwd)
  bind('--ro-bind', env('HOME'))
  for _, root in ipairs(roots or {}) do bind('--bind', root) end
  argv[#argv + 1] = '--unshare-user'
  argv[#argv + 1] = '--unshare-pid'
  argv[#argv + 1] = '--unshare-ipc'
  argv[#argv + 1] = '--unshare-uts'
  argv[#argv + 1] = '--die-with-parent'
  -- What the command may write is not a secret from the command: it is in the environment, and a model that
  -- reads it sees the same roots its parent granted.
  argv[#argv + 1] = '--setenv'
  argv[#argv + 1] = 'WA_BASH_PATH_LOCK'
  argv[#argv + 1] = table.concat(roots or {}, ':')
  -- The private /tmp is the temp directory, so mktemp and a compiler write somewhere that reaches nothing.
  argv[#argv + 1] = '--setenv'
  argv[#argv + 1] = 'TMPDIR'
  argv[#argv + 1] = '/tmp'
  for _, token in ipairs(shell_argv(inner)) do argv[#argv + 1] = token end
  return argv
end

-- THE ONE ENTRY POINT: the command text to run, or (nil, refusal). `text` is the command as the shell should
-- read it - the caller has already applied path_guard.wrap, so wall two is INSIDE the sandbox.
function M.command(text, ctx, cwd)
  local roots = M.roots(ctx)
  if not roots then return tostring(text or '') end
  local ok, reason = M.probe()
  if not ok then return nil, refusal(roots, reason) end
  local missing = {}
  for _, root in ipairs(roots) do if not exists(root) then missing[#missing + 1] = root end end
  if #missing > 0 then
    return nil, refusal(roots, 'the locked root does not exist on this node: ' .. table.concat(missing, ', '))
  end
  local argv = M.argv(roots, tostring(text or ''), cwd)
  local parts = { 'exec' }
  for _, arg in ipairs(argv) do parts[#parts + 1] = quote(arg) end
  return table.concat(parts, ' ')
end

return M
