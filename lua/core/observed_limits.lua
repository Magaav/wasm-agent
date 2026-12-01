-- THE WINDOWS A SUBSCRIPTION REPORTS ON ITS OWN REPLIES (29/11, Victor: `/status` said "limits: not reported" for
-- anthropic and drew nothing under claude-cli). MEASURED the same day: every Claude-subscription reply through the
-- vault carries anthropic-ratelimit-unified-5h-* / -7d-* headers (utilization 0.01 / 0.05, epoch resets), and the
-- official CLI's stream says the same in rate_limit_event.rate_limit_info.unifiedWindows. Neither needs a request of
-- its own, so the reading is the last reply's, kept per route in the node home (a restart, or /status in another
-- process, still draws it with its age).
--
-- One shape in: `{["5h-utilization"]="0.01", ["5h-reset"]="1796002200", ["5h-status"]="allowed", ["7d-..."]}` - the
-- host's limit_headers (lua/core/provider.lua) as they come, and the CLI's windows folded into the same names.
-- One shape out: the panel's `{rolling={percent, resetsAt, status}, weekly={...}}` (lua/core/status.lua limit_block).
local json = dofile("lua/vendor/json.lua")
local M = {}

local function path_of(route)
  local ok, data = pcall(function() return dofile("lua/core/paths.lua").data() end)
  if not ok or type(data) ~= "string" then return nil end
  return data .. "/limits-" .. tostring(route):gsub("[^%w_-]", "") .. ".json"
end

function M.from_headers(headers)
  if type(headers) ~= "table" then return nil end
  local usage = {}
  for key, window in pairs({ ["5h"] = "rolling", ["7d"] = "weekly" }) do
    local fraction = tonumber(headers[key .. "-utilization"])
    if fraction then
      usage[window] = { percent = math.floor(fraction * 1000 + 0.5) / 10, resetsAt = tonumber(headers[key .. "-reset"]),
        status = headers[key .. "-status"] }
    end
  end
  if next(usage) == nil then return nil end
  return usage
end

-- The CLI's `unifiedWindows` ({five_hour={utilization, resetsAt, status}, seven_day={...}}) in the header names.
function M.headers_from_cli(windows)
  if type(windows) ~= "table" then return nil end
  local headers = {}
  for name, key in pairs({ five_hour = "5h", seven_day = "7d" }) do
    local w = windows[name]
    if type(w) == "table" then
      headers[key .. "-utilization"] = w.utilization
      headers[key .. "-reset"] = w.resetsAt
      headers[key .. "-status"] = w.status
    end
  end
  return next(headers) and headers or nil
end

function M.observe(route, headers, now)
  local usage = M.from_headers(headers)
  if not usage then return nil end
  local path = path_of(route)
  if path then pcall(host.write_file, path, json.encode({ at = now or host.now(), usage = usage })) end
  return usage
end

-- usage, problem, age (s), state - the shape provider.limits answers.
function M.read(route, now)
  local path = path_of(route)
  local ok, text = pcall(host.read_file, path or "")
  local held = ok and type(text) == "string" and text ~= "" and json.decode(text) or nil
  if type(held) == "table" and type(held.usage) == "table" then
    local t = now or host.now()
    return held.usage, nil, math.max(0, t - (tonumber(held.at) or t)), "ready"
  end
  return {}, "shown after its first reply", nil, "failed"
end

return M
