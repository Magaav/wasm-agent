-- Agent-facing read projections. Neither journal's persistence is owned here.
local M = {}

local summaries = {
  operation_failed = 'An operation failed.',
  operation_unknown = 'An operation outcome is unknown.',
  operation_cancelled = 'An operation was cancelled.',
  resource_unknown = 'A resource claim is unresolved.',
}

function M.read(args, scope)
  local view = args.view
  if view == nil then view = 'incidents' end
  if view == 'incidents' then
    local fleetview = dofile('lua/core/fleetview.lua')
    -- Read only Fleetview's incident feed, not its node/work inventory or the lesson seeder.
    local ok, rows = pcall(fleetview.telemetry_incidents, scope)
    local incidents = {}
    if ok then
      for _, row in ipairs(rows) do
        local summary = summaries[row.kind]
        if summary then
          -- The original summary and ID may contain a resource key. Only export class and time.
          incidents[#incidents + 1] = { kind = row.kind, at = row.at, summary = summary }
        end
      end
      table.sort(incidents, function(a, b) return (a.at or 0) > (b.at or 0) end)
    end
    local truncated = #incidents > fleetview.MAX_INCIDENTS
    while #incidents > fleetview.MAX_INCIDENTS do table.remove(incidents) end
    return { view = view, incidents = incidents, truncated = truncated,
      sources = { fleetview = ok and 'best_effort' or 'unknown', wasi = 'unknown' },
      wasi_reason = 'incident_source_unavailable' }
  elseif view == 'runs' then
    local turnfeed = dofile('lua/core/turnfeed.lua')
    local since = host.now() - 86400
    local stats = turnfeed.gate_stats({ since = since })
    if not stats.available then
      return { view = view, status = 'unknown', reason = 'run_ledger_unavailable', since = since }
    end
    return { view = view, status = 'available', since = since,
      events = stats.events, state_changing_turns = stats.changed, done_checks = stats.called }
  end
  return { error = 'journal_unknown_view', effect = 'none' }
end

return M
