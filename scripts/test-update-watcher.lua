-- `/update` must not report a request as queued when no watcher can perform it.
--
-- The live shape this exists for: a deploy request sat in the sentinel's box for over an hour while the
-- installed app stayed on the old commit, because no watcher was running - and `/update` had already
-- answered that the sentinel would deploy the tree. `wa-sentinel request` writes a file and returns;
-- the *watcher* is what performs it, so the pre-queue path has to prove there is one before it says
-- queued, and it must not answer "queued" for a request nothing can claim.
--
-- Runs without building anything, and reads nothing of this machine's: a stub host answers the same
-- shell questions the module would ask, over an in-memory file system, so the real install, config
-- directory and request box are never touched. Every shell command the module issues is recorded, which
-- is how "nothing was queued" and "no watcher was started" are checked rather than assumed.
--
--   WA_SCRIPT=scripts/test-update-watcher.lua wa --db /tmp/wa-update-watcher.db
--
-- Prints `update watcher decision ok`; a failed check raises, so the gate reads a verdict and not a
-- summary.

local home = "fixture:/home"
local install = home .. "/install"
local sentinel_dir = home .. "/.wasm-agent/sentinel"
local sentinel = install .. "/wa-sentinel.exe"
local tree = home .. "/tree"

-- ---- the host the module is given ------------------------------------------

local vfs, issued, alive = {}, {}, {}
local verified_lock = true
local inventory_verified = true
local head
local request_answer   -- nil: the stub sentinel accepts. A table: a scripted answer.

local function escaped(text)
  return (tostring(text or ""):gsub("\\", "\\\\"):gsub("\"", "\\\""):gsub("\r", "\\r"):gsub("\n", "\\n"))
end

-- The operation wrapper `host.exec` returns, as JSON: `code` says whether the command succeeded.
local function wrapper(code, stdout, stderr)
  return '{"code":' .. tostring(code) .. ',"stdout":"' .. escaped(stdout) .. '","stderr":"' .. escaped(stderr) .. '"}'
end

local function listing(dir)
  local names = {}
  local prefix = dir .. "/"
  for path in pairs(vfs) do
    if path:sub(1, #prefix) == prefix then
      local name = path:sub(#prefix + 1)
      if name ~= "" and not name:find("/", 1, true) then names[#names + 1] = name end
    end
  end
  table.sort(names)
  return table.concat(names, "\n")
end

local real_host = host

-- The module is loaded through the *real* host, before the stub below exists. `scripts/test.sh` exports
-- WASM_AGENT_LUA_ROOT so that the gate tests the tree and not the copy embedded in the binary, and the
-- host resolves `dofile` through `host.read_file`: a stub whose file system is an empty table would
-- make the module unloadable (`lua_root_unreadable`) - and the checks would then run against the
-- embedded copy, passing while proving nothing about the file under test.
local real_dofile = dofile
local pre_deploy, hook_calls = nil, 0
dofile = function(path)
  if path ~= "lua/core/hooks.lua" then return real_dofile(path) end
  return { fire = function(event, payload)
    if event ~= "PreDeploy" then return {} end
    hook_calls = hook_calls + 1
    return pre_deploy and pre_deploy(payload) or {}
  end }
end
local update = dofile("lua/core/update.lua")
dofile = real_dofile
local json = dofile("lua/vendor/json.lua")

host = {
  platform = function()
    return { os = "windows", arch = "x86_64", shell = "sh -c", pathSeparator = "/", cwd = home }
  end,
  paths = function()
    return { home = home, config = home .. "/.wasm-agent", data = home, cache = home .. "/cache", temp = home }
  end,
  getenv = function(name)
    if name == "WASM_AGENT_PROVENANCE" then return nil end -- this fixture models a coordinator
    return os.getenv(name)
  end,
  now = function() return os.time() end,
  read_file = function(path) return vfs[path] end,
  write_file = function(path, text) vfs[path] = text; return true end,
  exec = function(command)
    issued[#issued + 1] = command
    local path = command:match('^test %-s "(.*)"$')
    if path then
      return wrapper((vfs[path] ~= nil and #vfs[path] > 0) and 0 or 1, "", "")
    end
    if command:find(" preflight", 1, true) then
      local pid = (vfs[sentinel_dir .. "/sentinel.pid"] or ""):match("(%d+)")
      local pending = {}
      for path,text in pairs(vfs) do
        if path:find(sentinel_dir .. "/requests/",1,true) == 1 or path:find(sentinel_dir .. "/claimed/",1,true) == 1 then
          local ok, request = pcall(json.decode,text)
          if ok and request.verb == "deploy" then pending[#pending+1]=path:sub(#sentinel_dir+2) end
        end
      end
      return wrapper(0,json.encode({schema=1,watcher=alive[pid] and (verified_lock and "running" or "unverified") or "not_running",
        watcher_pid=tonumber(pid),ownership="watcher_lifetime_lock",stop_file=vfs[sentinel_dir .. "/stop"] ~= nil,
        pending_deploys=pending,inventory_verified=inventory_verified,inventory_error=not inventory_verified and "unknown_inventory: fixture claimed record" or nil,capabilities={health_free=true,atomic_deploy_dedupe=true}}),"")
    end
    local dir = command:match("^ls %-1 %-%- '(.*)' 2>/dev/null$")
    if dir then return wrapper(0, listing(dir), "") end
    if head and command:find("rev-parse HEAD", 1, true) then return wrapper(0, head, "") end
    if head and command:find("rev-parse --short HEAD", 1, true) then return wrapper(0, head:sub(1, 7), "") end
    if command:find("request deploy", 1, true) then
      if request_answer then return request_answer() end
      return wrapper(0, "  requested deploy: " .. sentinel_dir .. "/requests/1700000000-99.json\n", "")
    end
    return wrapper(1, "", "this test scripts no answer for: " .. command)
  end,
}
-- Anything this test does not script (the host's own bookkeeping around a script) still comes from the
-- real host, so the stub cannot turn a missing field into a failure of the test itself.
setmetatable(host, { __index = function(_, key) return real_host[key] end })

-- ---- the fixture ----------------------------------------------------------

vfs[install .. "/runtime-worktree.txt"] = tree .. "\n"
vfs[install .. "/installed.txt"] = "commit=abc1234\n"
vfs[sentinel] = "#!/bin/sh - the fixture's sentinel\n"

local function ask()
  -- One case's evidence only: what was issued while *this* question was answered.
  issued = {}
  -- skip_backup: this fixture stubs the host's filesystem; the pre-update backup has its own test.
  return update.run({ install = install, sentinel_dir = sentinel_dir, skip_source_sync = true,
                      skip_backup = true, reason = "the watcher test" })
end

local function queued(fragment)
  local found = 0
  for _, command in ipairs(issued) do
    if command:find(fragment, 1, true) then found = found + 1 end
  end
  return found
end

local checks = 0
local function ok(condition, label, detail)
  checks = checks + 1
  if not condition then error("FAIL " .. label .. (detail and (" - " .. tostring(detail)) or ""), 2) end
  print("  ok: " .. label)
end

-- 1. No watcher at all: two refusals that must not read as a queue.
vfs[sentinel_dir .. "/sentinel.pid"] = "4242\n"
local report = ask()
ok(report.ok == false and report.error == "no_watcher", "a stale watcher pid is refused, got " .. tostring(report.error))
ok(not report.queued and report.status == "no_watcher", "and it is not reported as queued")
ok(report.message:find("was not queued", 1, true) ~= nil, "the answer says the request was not queued")
ok(report.observed:find("sentinel.pid", 1, true) ~= nil, "the refusal names the file it looked at", report.observed)
ok(report.next:find(sentinel .. " start", 1, true) ~= nil, "and the command that starts a watcher", report.next)
-- THE FIX COMES FIRST (Fable 26/11, work): there `wa update` answered "inspect the watcher/service outside this node"
-- while the whole fix was one command the line named LAST, after a sentence that sent the operator elsewhere.
ok(report.next:find(sentinel .. " start", 1, true) == 1,
  "and it names that command FIRST, not after a sentence that sends the operator elsewhere", report.next)
ok(report.next:find("install the current sentinel", 1, true) == nil,
  "and a node that HAS a sentinel is not told to install one", report.next)
ok(report.next:find("one command that fixes this", 1, true) ~= nil,
  "it says the command is the fix, so the next move is not a guess", report.next)
-- THE OTHER SHAPE: an install directory with no sentinel has nothing to start, so there the installer IS the answer -
-- named once, and the refusal still says what is missing.
vfs[sentinel] = nil
report = ask()
ok(report.error == "no_watcher", "a node with no sentinel at all is refused the same way, got " .. tostring(report.error))
ok(report.next:find("no sentinel to start", 1, true) ~= nil,
  "and its answer names what is missing: there is nothing to start", report.next)
ok(report.next:find("install the current sentinel", 1, true) ~= nil,
  "so the installer is named - for this shape only", report.next)
vfs[sentinel] = "#!/bin/sh - the fixture's sentinel\n"
-- The assertions below are the ORIGINAL ones for this case and they read the shape where the sentinel exists, so the
-- answer is taken again rather than left on the case just probed (measured: the first version left `report` on the
-- no-sentinel answer and the next assertion failed for the wrong reason).
report = ask()
ok(report.next:find("schtasks /Run /TN wasm-agent-sentinel", 1, true) ~= nil,
  "and the registered Windows task, which is what survives a logoff")
ok(queued("request deploy") == 0, "no request was written for it")
ok(queued(" start") == 0, "/update did not start a watcher itself")

-- 2. No pid file at all is the same answer: the sentinel's own rule for "not running".
vfs[sentinel_dir .. "/sentinel.pid"] = nil
report = ask()
ok(report.error == "no_watcher", "a missing pid file is refused the same way, got " .. tostring(report.error))
ok(queued("request deploy") == 0, "and nothing was written for it")

-- 3. A watcher that IS running, with nothing pending: the request is written, once, and no second
--    watcher is started beside it.
alive["4242"] = true
vfs[sentinel_dir .. "/sentinel.pid"] = "4242\n"
report = ask()
ok(report.queued == true and report.status == "queue", "a running watcher still queues, got " .. tostring(report.status))
ok(report.observed:find("a watcher is running (pid 4242)", 1, true) ~= nil,
  "and the answer says which watcher will perform it", report.observed)
ok(queued("request deploy") == 1, "exactly one request was written")
ok(queued(" start") == 0, "and no second watcher was started")

-- 4. A deploy already in the box: not a second one.
vfs[sentinel_dir .. "/requests/1700000000-98.json"] = '{"verb":"deploy","reason":"/update: the first ask"}'
report = ask()
ok(report.ok == false and report.error == "already_pending",
  "a pending deploy is not duplicated, got " .. tostring(report.error))
ok(report.message:find("wrote nothing", 1, true) ~= nil, "the answer says nothing new was written")
ok(report.pending == "requests/1700000000-98.json", "and names the request that is already waiting", report.pending)
ok(queued("request deploy") == 0, "no second request was written")

-- 5. A pending request of another verb is not a duplicate deploy.
vfs[sentinel_dir .. "/requests/1700000000-98.json"] = '{"verb":"restart","reason":"something else"}'
report = ask()
ok(report.queued == true, "a pending restart does not block a deploy, got " .. tostring(report.status))
ok(queued("request deploy") == 1, "and the deploy was written")

-- 6. A claimed deploy is being performed, so it counts as pending too.
vfs[sentinel_dir .. "/requests/1700000000-98.json"] = nil
vfs[sentinel_dir .. "/claimed/1700000000-97.json"] = '{"verb":"deploy","reason":"/update: the first ask"}'
report = ask()
ok(report.error == "already_pending", "a deploy being performed is not duplicated, got " .. tostring(report.error))
vfs[sentinel_dir .. "/claimed/1700000000-97.json"] = nil

-- 7. An intentional stop is never reversed. The stop file is the operator's, so this refuses - and
--    does not remove it, start a watcher, or queue anything the stop would strand.
vfs[sentinel_dir .. "/stop"] = "1700000000\n"
report = ask()
ok(report.ok == false and report.error == "sentinel_stopped",
  "a stopped sentinel is refused, got " .. tostring(report.error))
ok(report.next:find("does not clear a stop you made", 1, true) ~= nil,
  "and the answer says the stop is left alone", report.next)
ok(queued(" start") == 0, "nothing started it")
ok(queued("request deploy") == 0, "and nothing was queued for it")
ok(vfs[sentinel_dir .. "/stop"] ~= nil, "the stop file is still there")
vfs[sentinel_dir .. "/stop"] = nil

-- 8. The refusals below the new check still work: a sentinel that refuses, and one that cannot be run.
request_answer = function() return wrapper(2, "", "unknown verb \"deploy\"") end
report = ask()
ok(report.error == "sentinel_refused" and not report.queued, "a refusing sentinel is not a success")
request_answer = function() return "not JSON at all" end
report = ask()
ok(report.error == "sentinel_unreachable" and not report.queued, "a sentinel that answers nothing is not a success")
request_answer = function() return wrapper(0,"existing deploy request: /fixture/claimed/concurrent.json\n","") end
report = ask()
ok(report.error == "already_pending" and not report.queued,"atomic concurrent duplicate is reported without a new queue")
request_answer = function() return wrapper(0,"","") end
report = ask()
ok(report.error == "sentinel_unverifiable" and not report.queued,"exit zero without durable request evidence is refused")
-- ... and that refusal now carries the sentinel's own words and its box, because the 11/11 record on
-- `work` said only "exited successfully without naming a durable request" and could not be diagnosed.
ok(report.evidence and report.evidence.code == 0, "the refusal carries the sentinel's exit code", json.encode(report.evidence))
ok(tostring(report.evidence.sentinel_dir):find("sentinel", 1, true) ~= nil, "and its box", json.encode(report.evidence))
ok(tostring(report.observed):find("stdout was empty", 1, true) ~= nil, "and says stdout said nothing", tostring(report.observed))

-- 9. THE REGRESSION CASE (11/11, `work`): the sentinel exits 0 and prints no request line, but a
--    request DID appear in its box during the call. The file is the fact; a node that can see the box
--    must not answer "unverifiable" for a request it can point at.
request_answer = function()
  vfs[sentinel_dir .. "/requests/1700000000-99.json"] = '{"verb":"deploy","reason":"the watcher test"}'
  return wrapper(0, "", "")
end
report = ask()
ok(report.queued == true and report.status == "queue", "a request that appeared is a queue even with no line, got " .. tostring(report.status))
ok(tostring(report.request):find("1700000000%-99.json") ~= nil, "and the request the box holds is the one named: " .. tostring(report.request))
ok(tostring(report.observed):find("printed no request line", 1, true) ~= nil, "the answer says the line was missing", tostring(report.observed))
vfs[sentinel_dir .. "/requests/1700000000-99.json"] = nil

-- 10. The negative control for that: a file that was ALREADY in the box is not this call's request.
--     Only what appeared during the call counts, so a stale request cannot be claimed as a new one.
vfs[sentinel_dir .. "/requests/1700000000-95.json"] = '{"verb":"restart","reason":"earlier work"}'
request_answer = function() return wrapper(0, "", "") end
report = ask()
ok(report.error == "sentinel_unverifiable" and not report.queued, "a file that was already there is not a new request, got " .. tostring(report.error))
ok(report.evidence and report.evidence.requests_appeared == 0, "and the evidence counts what appeared, not what is there", json.encode(report.evidence))
vfs[sentinel_dir .. "/requests/1700000000-95.json"] = nil

-- 11. A refusal the sentinel printed on stderr is quoted back, not replaced by a word of ours.
request_answer = function() return wrapper(0, "", "sentinel: the request box is on another mount") end
report = ask()
ok(report.error == "sentinel_unverifiable", "a silent exit is still a refusal")
ok(tostring(report.observed):find("another mount", 1, true) ~= nil, "and the sentinel's own stderr is in the answer", tostring(report.observed))
request_answer = nil
inventory_verified = false
report = ask()
ok(report.error == "unknown_inventory" and not report.queued,"unknown claimed inventory refuses new deployment")
ok(queued("request deploy") == 0,"unverifiable inventory never writes a request")
inventory_verified = true
verified_lock = false
report = ask()
ok(report.error == "no_watcher" and not report.queued,"a live recycled/legacy pid without a lifetime lock is refused")
ok(queued("request deploy") == 0,"unverified watcher never writes a request")
ok(queued("/health") == 0 and queued(sentinel .. "' status") == 0,"preflight never calls node health or sentinel status")

-- 12. ONE LINE PER PHASE (factory-boring item 18, 13/12): `wa update --detach` printed nothing for a 14-19 min
--     backup. The slow path says each phase as it starts - the backup store by store, the ask, and the id of the
--     request it queued - through options.progress, which `wa update` prints.
verified_lock = true
local said = {}
local saved_backup = update.backup_module
local backup_calls = 0
local move_during_backup
update.backup_module = function()
  return { run = function(label, opts)
    backup_calls = backup_calls + 1
    if move_during_backup then head = move_during_backup end
    for index = 1, 3 do opts.progress(index, 3, "/store/dir/store" .. index .. ".db") end
    return { ok = true, dir = "fixture:/backups/pre-update", stores = { {}, {}, {} }, skipped = {} }
  end }
end
local function backed_update(commit)
  issued, hook_calls = {}, 0
  return update.run({ install = install, sentinel_dir = sentinel_dir, skip_source_sync = true,
    expected_commit = commit, reason = "the watcher test" })
end
pre_deploy = function() return { blocked = true, blocked_by = "fixture", reason = "not now" } end
report = backed_update()
ok(report.error == "deploy_refused_by_hook" and not report.queued, "hook veto is visible")
ok(hook_calls == 1 and backup_calls == 0 and queued("request deploy") == 0,
  "hook veto runs once and skips backup and enqueue")

head = string.rep("a", 40)
local expected = head
report = backed_update(string.rep("d", 40))
ok(report.error == "source_moved" and not report.queued, "an exact request for another commit is refused")
ok(hook_calls == 0 and backup_calls == 0 and queued("request deploy") == 0,
  "initial exact check refuses before hook, backup, or enqueue")
pre_deploy = function() head = string.rep("b", 40); return {} end
report = backed_update(expected)
ok(report.error == "source_moved" and not report.queued, "HEAD moved by a hook refuses an exact update")
ok(hook_calls == 1 and backup_calls == 1 and queued("request deploy") == 0,
  "final exact HEAD check never replays the hook or enqueues another commit")
head, backup_calls = expected, 0
local approved
pre_deploy = function(payload) approved = payload.commit; return {} end
move_during_backup = string.rep("c", 40)
report = backed_update()
ok(approved == expected:sub(1, 7), "local hook receives the observed short commit")
ok(report.error == "source_moved" and not report.queued and report.backup == "fixture:/backups/pre-update",
  "HEAD moved during backup refuses a local update and reports the completed backup")
ok(hook_calls == 1 and backup_calls == 1 and queued("request deploy") == 0,
  "final local HEAD check never replays the hook or enqueues another commit")
move_during_backup = nil
head, pre_deploy, hook_calls, backup_calls = expected, nil, 0, 0
issued = {}
report = update.run({ install = install, sentinel_dir = sentinel_dir, skip_source_sync = true,
  reason = "the watcher test", progress = function(line) said[#said + 1] = line end })
update.backup_module = saved_backup
ok(hook_calls == 1 and backup_calls == 1 and queued("request deploy --if-no-pending") == 1,
  "allowed deploy runs hook and backup once and retains atomic Sentinel admission")
local spoken = table.concat(said, "\n")
ok(report.queued == true, "the phase-line case queues a request", tostring(report.error) .. " " .. tostring(report.observed))
ok(spoken:find("backup: store 1 of 3 (store1.db)", 1, true) ~= nil, "the backup says store 1 of 3 as it starts", spoken)
ok(spoken:find("backup: store 3 of 3 (store3.db)", 1, true) ~= nil, "and store 3 of 3", spoken)
local id = update.request_id(report.request)
ok(id ~= "" and not id:find("/", 1, true) and not id:find("%.json$"), "the request id is the file name without .json", id)
ok(said[#said] == "queued request " .. id, "the last phase line names the queued request", spoken)
local first_backup, asked_at = nil, nil
for index, line in ipairs(said) do
  if not first_backup and line:find("^backup: store") then first_backup = index end
  if line:find("^asking the sentinel") then asked_at = index end
end
ok(first_backup and asked_at and first_backup < asked_at, "the lines come in the order the phases run", spoken)
head = nil
said = {}
report = update.run({ install = install, sentinel_dir = sentinel_dir, skip_source_sync = true, skip_backup = true,
  reason = "the watcher test" })
ok(report.queued == true, "source path without Git facts or a progress callback still queues")

print("update watcher decision ok (" .. checks .. " checks)")
host = real_host
