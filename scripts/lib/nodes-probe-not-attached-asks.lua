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

local function ask(label)
  local started = host.now()
  -- probe = true: the allow-list a row opts into (nodes.lua M.list refuses to fan out in a script run).
  local list = nodes.list({ probe = true, wait_s = 0.5, keep_running = true })
  local elapsed_ms = math.floor((host.now() - started) * 1000)
  for _, row in ipairs(list) do
    if not row.local_node then
      print(string.format('%s reason=%s caps=%s elapsed_ms=%d', label, tostring(row.capabilities_reason),
        row.capabilities and table.concat(row.capabilities, ',') or 'nil', elapsed_ms))
    end
  end
end

ask('call1')
ask('call2')
