-- A FAILING COMMAND IN A SCRIPT THROWS; AN EXPECTED "NO" DOES NOT (brief bash-fails-loudly, Victor 30/11;
-- bash contract item D).
--
-- Measured on origin/main fa17c48d7 before this change, one run block: `ls /missing && tar ...` with
-- `return r.stdout` answered ok:true and "" - the exit and the stderr reached the model only as a summary
-- fragment and a one-line note, and the brief's what-hurt note re-ran the command twice. What this row pins:
--   1. a failing chain whose script returns only stdout: the run's answer names the exit and the stderr tail;
--   2. grep/rg/egrep/fgrep, diff, test, [, find, git diff, git grep exiting 1 return code 1, no throw;
--      the same tools exiting 2, or followed by another command, still throw;
--   3. nothrow:true returns the failing result as before; try/catch receives code, stdout, stderr, command;
--   4. a peer's bash that exits 2 throws the same fields, and a secret-shaped stderr is redacted in the error;
--   5. Promise.all rejects on one failing call, Promise.allSettled keeps both answers;
--   6. a timeout keeps its own code; nothrow on a tool that is not a command is refused by name;
--   7. the list itself (lua/core/bash_fails.lua) by entry.
-- Hermetic: its own scratch home, local commands, the peer call is a stub; no network, no model.
if not host then error('this test runs under the node (WA_SCRIPT), not plain Lua') end
local json = dofile('lua/vendor/json.lua')
local function refuse(why) print('REFUSED test-bash-fails-loudly: ' .. why); os.exit(2) end
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-bash-fails-loudly')
if why_home then refuse(why_home) end

local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local policy = dofile('lua/core/codemode_policy.lua')
local output_view = dofile('lua/core/tool_output.lua')
local sid = memory.start_session('', 'bash fails loudly', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master', role = 'master' }
policy.pin(memory, 'master', ctx)
local checks, failed = 0, 0
local function check(ok, label)
  if ok then checks = checks + 1 else failed = failed + 1; print('FAIL ' .. label) end
end
local function has(text, needle) return type(text) == 'string' and text:find(needle, 1, true) ~= nil end

local SECRET = 'sk-ant-' .. string.rep('Q7x', 12)
local real_dispatch = tools.dispatch
-- P3 (mission peer-is-local): a peer's bash is tools.at(node).bash - the dispatcher's call with the node (8th argument).
tools.dispatch = function(memory_arg, name, args, role, ctx_arg, cwd, same, where)
  if name == 'bash' and type(where) == 'table' and where.node == 'scratch-peer' then
    return { status = 200, ok = true, node = 'scratch-peer', capability = 'bash',
      stdout = 'half\n', stderr = 'fatal: token ' .. SECRET .. ' rejected\n', process_exit_code = 2 }
  end
  return real_dispatch(memory_arg, name, args, role, ctx_arg, cwd, same, where)
end
local function run(code) return real_dispatch(memory, 'codemode', { code = code }, 'master', ctx) end
local function text_of(result)
  local item = type(result) == 'table' and result.items and result.items[1]
  return type(item) == 'table' and item.text or nil
end
-- A script that reports what happened to ONE call: returned (with its code) or threw (with its fields).
local function probe(call)
  local code = 'try { const r = await ' .. call .. '; text(JSON.stringify({returned:true, code:r.code, success:r.success, stdout:r.stdout, stderr:r.stderr})); }'
    .. ' catch (e) { text(JSON.stringify({threw:true, code:e.code, success:e.success, stdout:e.stdout, stderr:e.stderr, command:e.command,'
    .. ' message:String(e && e.message || e)})); }'
  local result = run(code)
  local ok, decoded = pcall(json.decode, text_of(result) or '')
  return ok and type(decoded) == 'table' and decoded or { unreadable = json.encode(result):sub(1, 600) }
end

local dir = (host.getenv('WASM_AGENT_HOME') or '/tmp') .. '/bfl'
host.exec('mkdir -p ' .. dir .. ' && printf "alpha\\n" > ' .. dir .. '/a && printf "beta\\n" > ' .. dir .. '/b'
  .. ' && cd ' .. dir .. ' && git init -q repo && cd repo && printf "x\\n" > f && git add f && git -c user.email=t@t -c user.name=t commit -qm x', '', 30)

-- 1. THE MEASURED SCRIPT: a failing chain, and the script returns only stdout.
local chain = run('const r = await tools.bash({command:"ls ' .. dir .. '/missing-archive && tar xf ' .. dir .. '/missing-archive"}); return r.stdout;')
local shown = output_view.project('codemode', chain) or ''
check(chain.ok == false, '1: the run does not answer success for a failed chain: ' .. json.encode(chain):sub(1, 300))
check(has(shown, 'exited 2'), '1: the answer names the exit: ' .. shown:sub(1, 600))
check(has(shown, 'No such file'), '1: and the stderr tail: ' .. shown:sub(1, 600))
check(has(shown, 'nothrow'), '1: and the way to get the result back: ' .. shown:sub(1, 900))
check(type(chain.calls) == 'table' and #chain.calls == 1, '1: one call, nothing re-run')

-- 2. AN EXPECTED "NO" RETURNS code 1.
for _, case in ipairs({
  { 'grep', 'grep zzz ' .. dir .. '/a' },
  { 'grep in a pipe', 'cat ' .. dir .. '/a | grep -q zzz' },
  { 'rg', 'command -v rg >/dev/null || exit 1; rg zzz ' .. dir .. '/a' },
  { 'egrep', 'grep -E zzz ' .. dir .. '/a; egrep zzz ' .. dir .. '/a 2>/dev/null' },
  { 'fgrep', 'fgrep zzz ' .. dir .. '/a 2>/dev/null' },
  { 'diff', 'diff ' .. dir .. '/a ' .. dir .. '/b' },
  { 'test', 'test -f ' .. dir .. '/missing' },
  { '[', '[ -f ' .. dir .. '/missing ]' },
  { 'find', 'find ' .. dir .. '/missing' },
  { 'git diff', 'cd ' .. dir .. ' && git diff --no-index a b' },
  { 'git grep', 'git -C ' .. dir .. '/repo grep zzz' } }) do
  local got = probe('tools.bash({command:' .. json.encode(case[2]) .. '})')
  check(got.returned == true and got.code == 1 and got.success == false, '2: ' .. case[1] .. ' exit 1 returns: ' .. json.encode(got):sub(1, 400))
end
local grep2 = probe('tools.bash({command:"grep zzz ' .. dir .. '/no-such-file"})')
check(grep2.threw == true and grep2.code == 2, '2: grep exit 2 (an error, not a no) throws: ' .. json.encode(grep2):sub(1, 300))
local notlast = probe('tools.bash({command:"grep zzz ' .. dir .. '/a; false"})')
check(notlast.threw == true and notlast.code == 1, '2: exit 1 from a command after the grep throws: ' .. json.encode(notlast):sub(1, 300))
local ok0 = probe('tools.bash({command:"echo fine"})')
check(ok0.returned == true and ok0.code == 0 and has(ok0.stdout, 'fine'), '2: exit 0 is as before: ' .. json.encode(ok0):sub(1, 300))

-- A wait collects the shell's answer; it did not time out. A final search can be skipped by &&.
local function collected(command, opts)
  return probe('wait((await tools.bash({command:' .. json.encode('sleep 0.2; ' .. command)
    .. ',wait_s:0})).op,' .. (opts or '{}') .. ')')
end
local one = collected('echo diagnostic >&2; exit 1')
check(one.threw and one.code == 1 and one.success == false and has(one.stderr, 'diagnostic') and has(one.message, 'exited 1'),
  'wait preserves a settled exit 1 and its stderr: ' .. json.encode(one):sub(1, 400))
local skipped = collected('echo precondition >&2; false && grep alpha ' .. dir .. '/a')
check(skipped.threw and skipped.code == 1 and has(skipped.stderr, 'precondition'),
  'a skipped search cannot turn an earlier failure into no matches: ' .. json.encode(skipped):sub(1, 400))
local quiet_one = collected('echo diagnostic >&2; exit 1', '{nothrow:true}')
check(quiet_one.returned and quiet_one.code == 1 and quiet_one.success == false and has(quiet_one.stderr, 'diagnostic'),
  'nothrow keeps both facts: ' .. json.encode(quiet_one):sub(1, 400))
local success = collected('false; echo last-ok')
check(success.returned and success.code == 0 and success.success == true and has(success.stdout, 'last-ok'),
  'a successful last command still reports its own exit: ' .. json.encode(success):sub(1, 400))
local no = collected('grep nonmatching ' .. dir .. '/a')
check(no.returned and no.code == 1, 'a real no-match still returns through wait: ' .. json.encode(no):sub(1, 400))

-- 3. nothrow AND THE CAUGHT FIELDS.
local quiet = probe('tools.bash({command:"echo out; echo err >&2; exit 3", nothrow:true})')
check(quiet.returned == true and quiet.code == 3 and has(quiet.stdout, 'out'), '3: nothrow returns the failing result: ' .. json.encode(quiet):sub(1, 300))
local caught = probe('tools.bash({command:"echo out; echo err >&2; exit 3"})')
check(caught.threw == true and caught.code == 3 and caught.success == false, '3: it throws with the code: ' .. json.encode(caught):sub(1, 400))
check(has(caught.stdout, 'out') and has(caught.stderr, 'err'), '3: and the streams')
check(has(caught.command, 'exit 3'), '3: and the command')
local bad = probe('tools.bash({command:"false", nothrow:"yes"})')
check(bad.threw == true and has(bad.message, 'invalid_nothrow'), '3: a nothrow that is not a boolean is refused by name: ' .. json.encode(bad):sub(1, 300))

-- 4. A PEER'S BASH: the same throw, the same fields, the secret redacted.
local peer = probe('tools.at("scratch-peer").bash({command:"deploy-thing"})')
check(peer.threw == true and peer.code == 2, '4: a remote exit 2 throws: ' .. json.encode(peer):sub(1, 400))
check(has(peer.stdout, 'half') and has(peer.stderr, 'rejected'), '4: with its streams')
check(not has(json.encode(peer), SECRET), '4: the secret is not in the caught error')
local peer_run = run('const r = await tools.at("scratch-peer").bash({command:"deploy-thing"}); return r.stdout;')
local peer_shown = output_view.project('codemode', peer_run) or ''
check(has(peer_shown, 'exited 2') and has(peer_shown, 'rejected'), '4: uncaught, the run names the exit and the stderr: ' .. peer_shown:sub(1, 600))
-- The run's own message is redacted here; the whole answer is redacted again at the model boundary (lua/core/redact.lua).
check(not has(peer_run.message, SECRET) and not has(peer_run.error, SECRET), '4: and its message carries no secret: ' .. tostring(peer_run.message):sub(1, 300))
local peer_quiet = probe('tools.at("scratch-peer").bash({command:"x", nothrow:true})')
check(peer_quiet.returned == true and peer_quiet.code == 2 and peer_quiet.success == false, '4: nothrow on a peer returns: ' .. json.encode(peer_quiet):sub(1, 300))

-- 5. FAN-OUT.
local all = run('try { await Promise.all([tools.bash({command:"echo a"}), tools.bash({command:"exit 4"})]); text("no"); } catch (e) { text("rejected " + e.code); }')
check(text_of(all) == 'rejected 4', '5: Promise.all rejects with the failing call: ' .. tostring(text_of(all)))
local settled = run('const s = await Promise.allSettled([tools.bash({command:"echo a"}), tools.bash({command:"exit 4"})]); text(s.map(x => x.status).join(","));')
check(text_of(settled) == 'fulfilled,rejected', '5: allSettled keeps both: ' .. tostring(text_of(settled)))

-- 6. TIMEOUT AND OTHER TOOLS KEEP THEIR MEANING.
local late = probe('tools.bash({command:"sleep 5", timeout_seconds:1, nothrow:true})')
check(late.threw == true and has(late.message, 'deadline_exceeded'), '6: a timeout still raises its own code, nothrow or not: ' .. json.encode(late):sub(1, 300))
local other = probe('tools.read({path:"' .. dir .. '/a", nothrow:true})')
check(other.threw == true and has(other.message, 'nothrow'), '6: nothrow on a tool that is not a command is refused: ' .. json.encode(other):sub(1, 300))

-- 7. THE LIST, BY ENTRY.
local ok_mod, fails = pcall(dofile, 'lua/core/bash_fails.lua')
check(ok_mod and type(fails) == 'table', '7: lua/core/bash_fails.lua exists')
if ok_mod and type(fails) == 'table' then
  for line, want in pairs({ ['grep x f'] = 'grep', ['FOO=1 /usr/bin/rg x'] = 'rg', ['a && b | egrep q'] = 'egrep',
    ['fgrep q f'] = 'fgrep', ['diff a b'] = 'diff', ['test -f x'] = 'test', ['[ -f x ]'] = '[', ['find . -name q'] = 'find',
    ['git -C r diff --quiet'] = 'git diff', ['git grep q'] = 'git grep', ['echo "a; grep" ; ls'] = 'ls',
    ['grep q f; true'] = 'true', ['git status'] = 'git status' }) do
    check(fails.last_command(line) == want, '7: last command of `' .. line .. '` is ' .. want .. ': ' .. tostring(fails.last_command(line)))
  end
  check(fails.expected_no('echo "a && b"; grep q f', 1, 'warning')
      and fails.expected_no('false && true; grep q f', 1, 'warning')
      and fails.expected_no('cd dir && git diff --quiet', 1, '')
      and not fails.expected_no('build && cat log | grep q', 1, 'build failed'),
    '7: only a diagnostic in a conditional final list makes a no-match ambiguous')
  local n = 0; for _ in pairs(fails.EXPECTED_NO) do n = n + 1 end
  check(n == 10, '7: the list holds exactly the ten names the contract rules: ' .. n)
  check(fails.expected_no('grep q f', 1) and not fails.expected_no('grep q f', 2) and not fails.expected_no('ls x', 1),
    '7: only exit 1, only from a listed command')
end

print(('bash fails loudly: %d check(s), %d failed'):format(checks, failed))
if failed > 0 then os.exit(1) end
