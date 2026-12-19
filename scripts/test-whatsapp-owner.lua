-- The WhatsApp account is served by exactly one node. A node that runs no wa-whatsapp component
-- answers `whatsapp_component_absent` naming the owner, and the question is asked there instead of
-- waiting on a queue nobody consumes (2026-11-09: a caller spent 14 minutes discovering that the
-- "component has not answered yet" answer was really "this node has no component").
--
-- The forwarder lives in the one surface now (`lua/core/whatsapp.lua`, `M.forward`, #118); this row keeps
-- its original contract, which the surface must not quietly change.
local whatsapp = dofile('lua/core/whatsapp.lua')
local checks = 0
local function ok(value, label) checks = checks + 1; assert(value, label) end

-- Check the call outside the callback: forward turns a thrown assertion into an unreachable owner.
local owner, search = 'openclaw', 'mcp_whatsapp_search'
local function ask(name, args, reply)
local expected = args.q
  local calls, node, tool, query = 0
  local answer = whatsapp.forward(owner, name, args, function(n, t, a)
    calls, node, tool, query = calls + 1, n, t, a.q
    return reply()
  end)
  ok(calls == 1 and node == owner and tool == name and query == expected, name .. ': ask the owner once, unchanged')
  return answer
end

local served = ask(search, { q = 'fernanda' }, function() return { ok = true, hits = {} } end)
ok(served.ok == true and served.served_by == owner and served.asked_owner == owner,
  'the answer names the node that served it and records the hop')

local function unreachable(reason, reply)
  local answer = ask(search, {}, reply)
  ok(answer.error == 'whatsapp_owner_unreachable' and answer.owner == owner and answer.effect == 'none'
    and answer.served_by == nil and answer.asked_owner == nil, reason .. ': named refusal, not a served answer')
end
unreachable('no route', function() error('no route') end)
unreachable('malformed reply', function() return 'not a table' end)

local refused = ask('mcp_whatsapp_read', {}, function() return { error = 'remote_refused', effect = 'none' } end)
ok(refused.error == 'remote_refused' and refused.effect == 'none' and refused.served_by == nil
  and refused.asked_owner == nil, 'the owner refusal passes through unchanged, without a success stamp')

print('whatsapp owner routing: ' .. checks .. ' checks passed')
