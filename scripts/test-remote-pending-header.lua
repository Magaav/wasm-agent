-- The header of lua/core/codemode_pending.lua says what a remote call IS (mission
-- remote-waiting-costs-no-turns, item 0). It used to say "a remote/peer call has no executor yet", which
-- is false: M.EXECUTORS["remote"] adopts a bash command that outlives its budget. Fails on 807383b05.
--
--   WASM_AGENT_LUA_ROOT=$PWD WASM_AGENT_HOME=<scratch> WA_SCRIPT=scripts/test-remote-pending-header.lua \
--     wa --db <scratch>/t.db
local src = host.read_file("lua/core/codemode_pending.lua") or ""
assert(src ~= "", "codemode_pending.lua could not be read from the lua root")
assert(not src:find("has no executor yet", 1, true),
  "the header still says a remote/peer call has no executor yet")
assert(src:find('M.EXECUTORS["remote"]', 1, true) ~= nil,
  "the header does not name the remote executor that exists")
print("PASS remote-pending header names the executor that exists")
