-- Rust supplies the real runtime_info payload; the standalone Factory row uses fixtures.
local function check(payload, expected)
  host = host or {}; host.runtime_info = function() return payload end
  local fleetview = dofile('lua/core/fleetview.lua')
  local row = fleetview.assemble({fleetview.local_observation()}, {now_ms = 1000}).nodes[1]
  local missing = false
  for _, field in ipairs(row.missing or {}) do
    if field == 'whatsapp_media_journal' then missing = true end
  end
  if expected == 'missing' then
    assert(row.whatsapp_media_journal == nil and missing)
  else
    assert(row.whatsapp_media_journal == expected and not missing)
  end
  local result = dofile('lua/core/journal.lua').read({}, {peer_call=true})
  assert(result.sources.wasi == (missing and 'unknown' or 'available'))
  assert(#result.incidents == (expected == 'warning' and 1 or 0))
  print('Fleetview + Journal: ' .. expected)
end

if arg and arg[1] then
  check(arg[1], assert(arg[2]))
else
  check('{}', 'missing')
  check('{"whatsapp_media_journal":"warning"}', 'warning')
  check('{"whatsapp_media_journal":"no_open_incident"}', 'no_open_incident')
end
