-- One approved, low-cardinality warning. Never copy telemetry, identifiers or peer prose.
local json = dofile('lua/vendor/json.lua')
local M = {}

local function valid(value)
  if value == 'warning' or value == 'no_open_incident' then return value end
end

local function local_sample()
  local info = json.decode(host.runtime_info())
  return valid(info.whatsapp_media_journal)
end

-- Peer reads are signed, owner-only, single hop. Unknown, old or unavailable peers
-- are not evidence of recovery. Do not forward failure text or identifiers.
function M.owner()
  local whatsapp = dofile('lua/core/whatsapp.lua')
  if whatsapp.holds_account() then return nil end
  local name = whatsapp.owner()
  if name and name ~= whatsapp.self_name() then return name end
end

function M.peer_sample(name, call)
  local ok, reply = pcall(function()
    return (call or dofile('lua/core/nodes.lua').remote_call)(name, 'journal', {view = 'incidents'})
  end)
  if ok and type(reply) == 'table' and not reply.error and reply.view == 'incidents'
      and type(reply.sources) == 'table' and reply.sources.wasi == 'available' then
    return valid(reply.whatsapp_media_journal)
  end
end

function M.read(args, scope)
  scope = scope or {}
  local view = args.view
  if view == nil then view = 'incidents' end
  if view == 'incidents' then
    local node, sample = 'local', nil
    local ok, value = pcall(local_sample)
    if ok then sample = value end
    if not sample and not scope.peer_call then
      local resolved, owner = pcall(M.owner)
      if resolved and owner then
        node, sample = owner, M.peer_sample(owner, scope.remote_call)
      end
    end
    local incidents = {}
    if sample == 'warning' then
      incidents[1] = {kind = 'whatsapp_media_storage_stalled', severity = 'warning', node = node,
        summary = 'Verified WhatsApp media could not be stored.', evidence = 'fleetview.whatsapp_media_journal'}
    end
    return {view = view, incidents = incidents, truncated = false, node = node,
      sources = {wasi = sample and 'available' or 'unknown'}, whatsapp_media_journal = sample,
      wasi_reason = not sample and 'incident_source_unavailable' or nil}
  elseif view == 'runs' and not scope.peer_call then
    local since = host.now() - 86400
    local rows = dofile('lua/core/sql_answer.lua').run('sql_query',
      [[SELECT COUNT(*) AS events FROM harness_events WHERE kind='run' AND phase='start' AND at>=?]], { since })
    local events = rows and rows[1] and tonumber(rows[1].events)
    if not events then
      return { view = view, status = 'unknown', reason = 'run_ledger_unavailable', since = since }
    end
    return { view = view, status = 'available', since = since, events = events }
  end
  return { error = 'journal_unknown_view', effect = 'none' }
end

return M
