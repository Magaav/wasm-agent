-- THE PROCESS THAT SERVES A TURN HOLDS THE SESSION'S PRESENCE (06/12).
--
-- MEASURED on avell 06/12, session cc092340: there is ONE presence row per session and the last process to OPEN the
-- session holds it. `wa serve` had opened this one; every turn after that was served by the terminal's own process,
-- whose heartbeat is "UPDATE ... WHERE pid = mine" - it matched nothing, said nothing, and the heartbeat stood
-- still while the session worked. The landing lane read a 953 s old heartbeat as owner_ended, rejected two proved
-- branches and stopped itself twice, each time waiting for the operator.
--
-- What this row holds, with no model, provider or node:
--   * a beat from the process that holds the row moves the heartbeat (as before);
--   * a beat from a process that OPENED the session and lost the row to another takes it back, with the lease
--     and role it claimed, and the heartbeat is now;
--   * a beat for a session this process never opened takes nothing: presence is a claim made by opening;
--   * after presence_end this process has no claim, and its beat takes nothing.
--
-- Run from the repo root:  WA_SCRIPT=scripts/test-presence-beat-claims.lua wa --db /tmp/x.db
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()

local checks = 0
local function check(value, label)
  checks = checks + 1
  if not value then error(label, 2) end
end
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then error(label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end
local function rows(sql, params)
  local raw = host.sql_query(sql, json.encode(params or {}))
  if type(raw) == "string" then return json.decode(raw) end
  return raw
end
local function exec(sql, params) host.sql_exec(sql, json.encode(params or {})) end
local function row(session) return rows("SELECT pid,boot,role,lease,heartbeat_at FROM session_presence WHERE session_id=?", { session })[1] end

local me = memory.process_identity()
check(me.pid ~= 0, "this process knows its own pid")

-- 1. the holder's own beat moves the heartbeat
local mine = "presence-beat-mine"
check(memory.presence_begin(mine, { role = "run", lease = "lease-1" }), "the session is opened by this process")
exec("UPDATE session_presence SET heartbeat_at=? WHERE session_id=?", { 5, mine })
check(memory.presence_beat(mine), "the beat answers")
check(tonumber(row(mine).heartbeat_at) > 5, "the holder's beat moves the heartbeat")
eq(tonumber(row(mine).pid), me.pid, "and the row is still this process's")

-- 2. another process took the row (it opened the session after us); our next beat takes it back
exec("UPDATE session_presence SET pid=?, boot=?, role=?, lease=?, heartbeat_at=? WHERE session_id=?",
  { me.pid + 1, "another-boot", "reads", "", 7, mine })
eq(tonumber(row(mine).pid), me.pid + 1, "the row names the other process")
check(memory.presence_beat(mine), "the beat answers")
local back = row(mine)
eq(tonumber(back.pid), me.pid, "the process serving the turn holds the row again")
eq(tostring(back.boot), me.boot, "under its own boot")
eq(tostring(back.lease), "lease-1", "with the lease it claimed when it opened the session")
eq(tostring(back.role), "run", "and its role")
check(tonumber(back.heartbeat_at) > 7, "and the heartbeat is now, not the other process's")

-- 3. a session this process never opened: its beat is not a claim
local theirs = "presence-beat-theirs"
exec("INSERT INTO session_presence(session_id,pid,boot,role,lease,started_at,heartbeat_at) VALUES(?,?,?,?,?,?,?)",
  { theirs, me.pid + 2, "their-boot", "run", "their-lease", 9, 9 })
memory.presence_beat(theirs)
local kept = row(theirs)
eq(tonumber(kept.pid), me.pid + 2, "a session this process never opened keeps its holder")
eq(tonumber(kept.heartbeat_at), 9, "and its heartbeat is not moved by a stranger")

-- 4. after presence_end there is no claim left to take the row back with
local ended = "presence-beat-ended"
check(memory.presence_begin(ended, { role = "run", lease = "lease-2" }), "opened")
check(memory.presence_end(ended), "and ended by this process")
eq(row(ended), nil, "the row is gone")
exec("INSERT INTO session_presence(session_id,pid,boot,role,lease,started_at,heartbeat_at) VALUES(?,?,?,?,?,?,?)",
  { ended, me.pid + 3, "next-boot", "run", "next-lease", 11, 11 })
memory.presence_beat(ended)
eq(tonumber(row(ended).pid), me.pid + 3, "a process that ended its presence does not take the next holder's row")

print(string.format("ok test-presence-beat-claims: %d checks", checks))
