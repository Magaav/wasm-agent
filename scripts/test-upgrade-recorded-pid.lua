-- WHICH PID A SUPERVISED UPGRADE RECORDS AFTER ITS OWN RESTART (06/12).
--
-- WHAT WAS WRONG, measured 06/12 08:22 local: a full build of ff317a2c1 installed and the node came back as pid
-- 595794. upgrade.sh compared that listener with `sentinel_node_pid`, which reads <sentinel>/node.json - and the
-- sentinel's own stop CLEARS that file (rust/wa-sentinel/src/main.rs:1140 -> instance::clear_record), because a
-- node the unit manager starts is no longer its child. So on exactly the restart the script had just asked for the
-- record was empty, the comparison could not hold, and a good install was rolled back to c5942982.
--
-- This row drives the decision alone: upgrade_recorded_pid, extracted from upgrade.sh between its own markers, with
-- the two readers stubbed. The sentinel's record is the first answer; with no record the answer is the one every
-- other reader uses (scripts/lib/service-target.sh: the unit MainPID, else the process holding the port).
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end

local checks, failed = 0, 0
local function ok(what, condition, detail)
  checks = checks + 1
  if condition then print("  ok   " .. what) else
    failed = failed + 1
    print("  FAIL " .. what .. (detail and ("\n       " .. tostring(detail)) or ""))
  end
end

local function read(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local body = f:read("*a"); f:close(); return body
end

local src = read("scripts/upgrade.sh")
ok("scripts/upgrade.sh is readable from the tree root", src ~= nil)
if not src then print("\ntest-upgrade-recorded-pid: " .. checks .. " checks, " .. failed .. " failed\n"); error("no upgrade.sh") end

local block = src:match("# wa%-upgrade%-recorded%-pid: begin\n(.-)# wa%-upgrade%-recorded%-pid: end")
ok("upgrade.sh carries the wa-upgrade-recorded-pid block", block ~= nil and block ~= "")
ok("the block defines upgrade_recorded_pid", block ~= nil and block:find("upgrade_recorded_pid%(%)%s*{") ~= nil)
if failed > 0 then print("\ntest-upgrade-recorded-pid: " .. checks .. " checks, " .. failed .. " failed\n"); error("the block is missing") end

-- THE CALL, NOT ONLY THE DEFINITION. A row that proves a function nobody calls is decoration: measured 06/12, the
-- first draft of this row stayed green while the comparison could have been reverted to the inline read in one line.
local listener = src:match('LISTENER="%$%(pid_on_port%)"(.-)if %[ %-n "%$LISTENER" %]')
ok("the LISTENER comparison exists", listener ~= nil)
ok("it asks upgrade_recorded_pid", listener ~= nil and listener:find('RECORDED="%$%(upgrade_recorded_pid%)%"') ~= nil)
ok("and no longer reads the sentinel record itself", listener ~= nil and listener:find("sentinel_node_pid") == nil)
if failed > 0 then print("\ntest-upgrade-recorded-pid: " .. checks .. " checks, " .. failed .. " failed\n"); error("the call is missing") end

local temp = os.tmpname()
local function answer(supervised, sentinel, unit)
  local script = table.concat({
    "set -u",
    "sentinel_node_pid() { printf '%s' \"$STUB_SENTINEL\"; }",
    "wa_read_node_pid() { WA_NODE_PID=\"$STUB_UNIT\"; }",
    block,
    "SUPERVISED=" .. supervised .. " STUB_SENTINEL='" .. sentinel .. "' STUB_UNIT='" .. unit .. "' upgrade_recorded_pid",
  }, "\n")
  local f = assert(io.open(temp, "wb")); f:write(script); f:close()
  local p = io.popen("bash " .. temp .. " 2>&1")
  if not p then return nil end
  local got = p:read("*a"); p:close()
  return got
end

-- 1. a record that exists is the answer, and it is asked first.
local a = answer("1", "4242", "999")
ok("a supervised run with the sentinel's record answers the record's pid", a == "4242", "got " .. tostring(a))

-- 2. THE MEASURED CASE: the sentinel cleared its record during the restart, so the one answer is the unit's pid.
local b = answer("1", "", "999")
ok("a supervised run with no sentinel record falls back to the unit's pid", b == "999", "got " .. tostring(b))
ok("the fallback is not the empty record it replaced", b ~= "", "the answer is empty: the comparison in upgrade.sh could not hold")

-- 3. an unsupervised run never reads the sentinel's record at all.
local c = answer("0", "4242", "999")
ok("an unsupervised run answers the unit's pid, never the record", c == "999", "got " .. tostring(c))

os.remove(temp)
print("\ntest-upgrade-recorded-pid: " .. checks .. " checks, " .. failed .. " failed\n")
assert(failed == 0, failed .. " check(s) failed")
