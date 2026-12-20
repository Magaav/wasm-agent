-- Input is the production runtime_info projection from the composed Rust test.
local payload, expected = arg[1], arg[2]
host = { runtime_info = function() return payload end }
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
print('Fleetview: ' .. expected)
