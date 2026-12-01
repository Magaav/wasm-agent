-- The two facts the cross-process row (scripts/test-deploy-child.sh) can only learn from the node's own
-- stores: WHICH session a subagent child wrote, and whether the parent was ever told its child settled.
--
-- Run as its own process against the scratch node's ledger, because the whole point of the row is that the pause
-- and the resume cross processes: a `wa serve` node, a child on its own thread, a deploy request, the sentinel, and
-- the node's own placement tick are five different processes reading and writing one home.
--
--   DC_MODE=children   one line per child session: child=<id> parent=<id>
--   DC_MODE=has        DC_SESSION=<id> DC_NEEDLE=<text>: found=<how many rows of that transcript carry it>
--   DC_MODE=delivery   the child-completion outbox: child=<id> state=<state>
--
-- The stores are the product's own: `memory.setup()` creates them exactly as the node does, and nothing here
-- writes. A read is through the same seam `lua/core/memory.lua` uses (`host.sql_rows`), so this sees what the node
-- wrote and not a copy of it.
local json = dofile("lua/vendor/json.lua")
local mode = host.getenv("DC_MODE") or ""
local memory = dofile("lua/core/memory.lua")
memory.setup()

local function rows(sql, params)
  if type(host.sql_rows) == "function" then
    local answer = host.sql_rows(sql, json.encode(params or {}))
    if answer == nil then error("sql_rows refused: " .. sql, 2) end
    return answer
  end
  return json.decode(host.sql_query(sql, json.encode(params or {}))) or {}
end

if mode == "children" then
  -- `objective = 'subagent'` is how `lua/core/subagents.lua` writes a child's session (M.start,
  -- memory.start_session(node, "subagent", ...)), so this reads the product's own mark rather than a name guessed
  -- from a title.
  for _, row in ipairs(rows("SELECT id, parent_session_id, title FROM sessions WHERE objective='subagent' ORDER BY started_at", {})) do
    print(string.format("child=%s parent=%s", tostring(row.id), tostring(row.parent_session_id)))
  end
  return
end

if mode == "has" then
  local session = host.getenv("DC_SESSION") or ""
  local needle = host.getenv("DC_NEEDLE") or ""
  if session == "" or needle == "" then error("DC_SESSION and DC_NEEDLE are both required") end
  local found = rows("SELECT count(*) AS n FROM messages WHERE session_id=? AND content LIKE ?", { session, "%" .. needle .. "%" })
  print("found=" .. tostring(tonumber(found[1] and found[1].n) or 0))
  return
end

if mode == "delivery" then
  for _, row in ipairs(rows("SELECT child_id, target_id, parent_session, state FROM child_completions ORDER BY rowid", {})) do
    print(string.format("child=%s target=%s parent=%s state=%s",
      tostring(row.child_id), tostring(row.target_id), tostring(row.parent_session), tostring(row.state)))
  end
  return
end

error("unknown DC_MODE: " .. mode)
