-- /plugins: the UX plugins, each switched on or off where the reader sees it (Victor 29/11: "a plugin toggled
-- from a new /plugins page"). The switches are the host's (rust/wa-capabilities/src/ux_plugins.rs, one file):
-- this page asks `host.ux_plugins` what exists and flips one with `host.ux_plugin`, so the page and the code
-- that obeys a switch read the same answer. Enter flips the row the reader is on and the page stays open,
-- saying what changed; Esc closes.

local balloon = reload.require("lua/core/balloon.lua")
local json = dofile("lua/vendor/json.lua")

local M = {}

-- Every plugin this build knows: { name, about, on }. Empty when the host has no switches (a stub).
function M.list()
  if type(host) ~= "table" or type(host.ux_plugins) ~= "function" then return {} end
  local ok, raw = pcall(host.ux_plugins)
  if not ok or type(raw) ~= "string" then return {} end
  local decoded_ok, rows = pcall(json.decode, raw)
  return decoded_ok and type(rows) == "table" and rows or {}
end

-- Flip one: true, or the host's refusal in words.
function M.set(name, on)
  if type(host) ~= "table" or type(host.ux_plugin) ~= "function" then return "no plugin switches in this binary" end
  local ok, answer = pcall(host.ux_plugin, name, on and "on" or "off")
  if not ok then return tostring(answer) end
  return answer
end

function M.page(opts)
  opts = opts or {}
  local rows = M.list()
  local lines, options = {}, {}
  if opts.notice then lines[#lines + 1] = opts.notice; lines[#lines + 1] = "" end
  if #rows == 0 then lines[#lines + 1] = "No UX plugins in this build." end
  for index, row in ipairs(rows) do
    local name = tostring(row.name)
    lines[#lines + 1] = string.format("%s: %s", name, tostring(row.about or ""))
    options[#options + 1] = {
      label = string.format("%s %-12s %s", row.on and "\u{25cf}" or "\u{25cb}", name, row.on and "on" or "off"),
      plugin = name,
      act = function()
        local answer = M.set(name, not row.on)
        local notice = answer == true
          and string.format("\u{2713} %s is %s", name, row.on and "off" or "on")
          or ("\u{2717} " .. tostring(answer))
        return M.page({ notice = notice, selected = index })
      end,
    }
  end
  return balloon.page({
    title = "Plugins", lines = lines, options = options, numbered = false,
    selected = opts.selected or 1,
    hint = "Enter turns the plugin on or off \u{00b7} Esc closes",
  })
end

function M.run(io)
  local page = M.page()
  if io and io.show then return io.show({ page }) end
  if io and io.print then
    for _, row in ipairs(M.list()) do io.print(string.format("%s  %s", row.name, row.on and "on" or "off")) end
  end
end

return M
