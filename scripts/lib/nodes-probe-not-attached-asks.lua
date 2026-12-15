-- THE TWO ASKS A TURN MAKES, in one process, for scripts/test-nodes-probe-not-attached.sh.
--
-- Exactly the call lua/core/tools.lua makes for the `nodes` tool: a bounded wait (0.5 s) that leaves a probe
-- child running rather than cancelling it. The first ask is the COLD WINDOW - no child has answered
-- anything yet - which is the one Victor tests ("it lists every node with its capabilities in about a
-- second, the first time").
--
--   WA_SCRIPT=scripts/lib/nodes-probe-not-attached-asks.lua wa --db <scratch>/t.db
if not host then error('this fixture runs under the node (WA_SCRIPT), not plain Lua') end

-- The scratch-home rule, first: this fixture starts probe children and writes a lease.
local why_home = dofile('scripts/lib/scratch-home.lua').guard('nodes-probe-not-attached-asks')
if why_home then print('REFUSED nodes-probe-not-attached-asks: ' .. why_home); os.exit(2) end

local nodes = dofile('lua/core/nodes.lua')

local function ask(label, wait_s)
  local started = host.now()
  -- probe = true: the allow-list a row opts into (nodes.lua M.list refuses to fan out in a script run).
  local list = nodes.list({ probe = true, wait_s = wait_s, keep_running = true })
  local elapsed_ms = math.floor((host.now() - started) * 1000)
  for _, row in ipairs(list) do
    if not row.local_node then
      print(string.format('%s reason=%s caps=%s elapsed_ms=%d', label, tostring(row.capabilities_reason),
        row.capabilities and table.concat(row.capabilities, ',') or 'nil', elapsed_ms))
    end
  end
end

-- call1 is exactly the tools path (0.5 s). call2 JOINS THE SAME CHILD and waits for its answer, bounded by the relay
-- hold (19 s < ATTACH_HOLD = 20 s) - factory-boring item 14. With 0.5 s it was a race against the child's start: the
-- probe child is a whole `wa` process (exec, Lua state, one /lookup): measured 354-781 ms for the child alone at load
-- average ~30 (14/12, 10 runs beside a cargo build), so under heavier load the two half-second asks together ended
-- before it answered and call2 read probe_pending (~625 ms, 13-14/12). What
-- call2 proves is unchanged - the second ask gets the child's answer, by name, without a relay hold - and it no
-- longer depends on how fast the machine starts a process.
ask('call1', 0.5)
ask('call2', 19)
