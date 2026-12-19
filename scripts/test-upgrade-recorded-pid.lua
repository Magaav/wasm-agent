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

local checks = 0
local function ok(what, condition, detail)
  assert(condition, what .. (detail and (": " .. detail) or ""))
  checks = checks + 1
  print("  ok   " .. what)
end

local src = host.read_file("scripts/upgrade.sh")
ok("scripts/upgrade.sh is readable from the tree root", type(src) == "string")
local block = src:match("# wa%-upgrade%-recorded%-pid: begin\n(.-)# wa%-upgrade%-recorded%-pid: end")
ok("upgrade.sh carries the wa-upgrade-recorded-pid block", block and block ~= "")
ok("the block defines upgrade_recorded_pid", block:match("^upgrade_recorded_pid%(%)%s*{\n.-\n}\n$")
  and not block:find("\n}\n."))

-- Check the call site too: reverting the listener to an inline read must fail this row.
local listener = src:match('LISTENER="%$%(pid_on_port%)"(.-)if %[ %-n "%$LISTENER" %]')
ok("the LISTENER comparison exists", listener)
ok("it asks upgrade_recorded_pid", listener:match('\n%s*RECORDED="%$%(upgrade_recorded_pid%)"%s*\n'))
ok("and no longer reads the sentinel record itself", not listener:find("sentinel_node_pid"))

-- One Bash launch, no shared temp file. The two streams carry exact answers and reader
-- order respectively. A delimiter after each call preserves stray newlines in the PID.
local script = [[
set -eu
: "${BASH_VERSION:?Bash required}"
sentinel_node_pid() { printf S >&2; printf '%s' "$STUB_SENTINEL"; }
wa_read_node_pid() { printf U >&2; WA_NODE_PID=$STUB_UNIT; }
]] .. block .. [[
probe() {
  local SUPERVISED=$1 STUB_SENTINEL=$2 STUB_UNIT=$3
  local WA_NODE_PID WA_NODE_PID_SOURCE WA_NODE_PID_CLAIM WA_NODE_UNIT
  upgrade_recorded_pid
  printf '|'
  printf '|' >&2
}
probe 1 4242 999
probe 1 '' 999
probe 0 4242 999
]]
local result = dofile('lua/vendor/json.lua').decode(host.exec(script))
assert(result.code == 0, ('PID probes failed (%s): %s'):format(tostring(result.code), result.error or result.stderr or ''))
assert(not result.output_truncated, 'output_truncated_requires_bounded_command')
local a, b, c = result.stdout:match('^([^|]*)|([^|]*)|([^|]*)|$')
ok("a supervised run with the sentinel's record answers the record's pid", a == "4242", result.stdout)
ok("a supervised run with no sentinel record falls back to the unit's pid", b == "999", result.stdout)
ok("the fallback is not the empty record it replaced", b ~= "")
ok("an unsupervised run answers the unit's pid, never the record", c == "999", result.stdout)
assert(result.stderr == 'S|SU|U|', 'wrong PID reader order: ' .. tostring(result.stderr))
print("\ntest-upgrade-recorded-pid: " .. checks .. " checks, 0 failed\n")
