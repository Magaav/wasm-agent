-- `/model` and `/reasoning` (alias `/thinking`) in `wa chat`: pick from what the active provider
-- serves and what the model supports, as a panel (Esc goes back) or, without a raw editor, as a
-- numbered question. A change is RECORDED at once and applies from the next request: a run pins its
-- model and its reasoning level at its start (`provider.pin`), so nothing already sent changes.
--
-- ONE PAGE, TWO RENDERERS (mission menus-open-mid-run, Victor 30/11: "/reasoning gets queued after
-- triggered, it should get queued after we open the menu, pick a different reasoning then select it").
-- Between runs this file walks its own page with `balloon.drive`; during a run the same page is
-- published to the client (`lua/core/local_views.lua` -> `host.local_view`), which draws it while this
-- interpreter is inside the model call. Its options then carry `run` lines, so a pick comes back as
-- `/reasoning high` - the line `chat.lua`'s mid-turn door applies at the round boundary. The labels,
-- the hints and the `current` mark are built here once; a second copy would be a second thing to keep
-- in step.
--
-- `io`: print(text), show(pages) -> answer, paint(text, role).
local provider = dofile("lua/core/provider.lua")
local state = dofile("lua/core/state.lua")
local M = {}

local DOT = "\226\143\186"
local function trim(text) return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function paint(io, text, role) return io.paint and io.paint(text, role) or text end
local function said(io, ok, text) io.print(paint(io, DOT, ok and "success" or "error") .. " " .. text) end

-- The commands this file answers, and the title of each one's page. A name not here is not a menu.
M.TITLES = { ["/model"] = "Select model", ["/reasoning"] = "Reasoning", ["/thinking"] = "Reasoning" }
M.REASONING = { ["/reasoning"] = true, ["/thinking"] = true }

-- One choice from `options` ({label, hint}): a 1-based index, or nil when the reader backs out.
--
-- Drawing is not this file's: the page goes to `lua/core/balloon.lua`, which opens the overlay in a
-- terminal and prints the same page in a pipe. The numbered fallback that lived here - a second way to
-- ask the same question, with its own list layout - is gone with it.
local balloon = dofile("lua/core/balloon.lua")

local function choose(io, page)
  local answer = balloon.drive(io, { page }, { start = page.selected or 1 })
  if type(answer) ~= "table" or answer.action ~= "select" then return nil end
  return tonumber(answer.index) or nil
end

-- The page a menu command opens, or nil and the reason there is none.
--
-- `opts.run` puts the choice ON the option (`run = "/reasoning high"`): that is the shape a published
-- page needs, because the client answers a pick by queueing that line. `opts.cached` forbids every
-- read that is not already in this process, which is the rule a snapshot taken mid-run lives by: it
-- may be a minute old and say so, and it may never hold a turn. Between runs both are off and the
-- walk below is exactly what it was.
function M.page(name, opts)
  opts = opts or {}
  local run = opts.run == true
  if name == "/model" then
    local settings = provider.settings()
    local models = provider.list_models(nil, { cached = opts.cached == true })
    if type(models) ~= "table" or #models == 0 then
      return nil, opts.cached and "the model list has not been read in this session yet"
        or "This provider lists no models."
    end
    local options, selected = {}, 1
    for n, model in ipairs(models) do
      local current = model == settings.model
      options[#options + 1] = { label = tostring(model), hint = current and "current" or "",
        run = run and ("/model " .. tostring(model)) or nil }
      if current then selected = n end
    end
    return balloon.page({ title = M.TITLES["/model"],
      lines = { "Provider: " .. tostring(settings.label or settings.provider),
        "Applies from the next request." },
      options = options, selected = selected })
  end
  if not M.REASONING[name] then return nil, "unknown_menu" end
  local model = provider.settings().model
  local info = provider.reasoning(model)
  if not info.supported then return nil, tostring(model) .. " has no reasoning levels to choose from." end
  local options, selected = {}, 1
  for n, level in ipairs(info.levels) do
    local current = level == info.selected
    options[#options + 1] = { label = tostring(level), hint = current and "current" or "",
      run = run and (name .. " " .. tostring(level)) or nil }
    if current then selected = n end
  end
  return balloon.page({ title = M.TITLES[name],
    lines = { "Model: " .. tostring(model),
      "How much the model thinks before it answers; applies from the next request." },
    options = options, selected = selected })
end

-- Record one choice and say so, in ONE sentence for both paths: the mid-run pick and the pick between
-- runs mean the same thing - the running request keeps what it started with, the next one carries this.
-- Answers whether the value is in force for the next request (true when it was already set, which is
-- the same outcome and queues nothing).
function M.apply(name, argument, io)
  name, argument = trim(name), trim(argument)
  if name == "/model" then
    local settings = provider.settings()
    if argument == "" then said(io, false, "usage: /model <name>"); return false end
    if argument == tostring(settings.model) then said(io, true, "model unchanged: " .. argument); return true end
    local ok, problem = provider.set_model(argument, state.revision())
    said(io, ok, ok and ("model: " .. argument .. " from the next request")
      or ("could not set the model: " .. tostring(problem)))
    return ok
  end
  if not M.REASONING[name] then said(io, false, "usage: /reasoning <level>"); return false end
  local model = provider.settings().model
  local info = provider.reasoning(model)
  if not info.supported then said(io, false, tostring(model) .. " has no reasoning levels to choose from."); return false end
  local known = false
  for _, level in ipairs(info.levels) do if level == argument then known = true end end
  if not known then
    said(io, false, string.format("reasoning: %q is not a level of %s (%s)", argument, tostring(model),
      table.concat(info.levels, ", ")))
    return false
  end
  if argument == info.selected then said(io, true, "reasoning unchanged: " .. argument); return true end
  local ok, problem = provider.set_reasoning(argument, state.revision())
  said(io, ok, ok and ("reasoning: " .. argument .. " from the next request")
    or ("could not set reasoning: " .. tostring(problem)))
  return ok
end

-- The menu between runs: the page, the walk, then the same `M.apply` above.
function M.model(io)
  local page, why = M.page("/model", {})
  if not page then said(io, false, tostring(why)); return false end
  local index = choose(io, page)
  if not index then return false end
  return M.apply("/model", page.options[index].label, io)
end

function M.reasoning(io)
  local name = "/reasoning"
  local page, why = M.page(name, {})
  if not page then said(io, false, tostring(why)); return false end
  local index = choose(io, page)
  if not index then return false end
  return M.apply(name, page.options[index].label, io)
end

-- What the REPL's arm calls: the line as typed. No argument opens the menu; an argument is a choice
-- (typed by hand, or the line a published page queued while a run held the interpreter) and is
-- recorded without drawing anything.
function M.run(line, io)
  local name, argument = tostring(line or ""):match("^(/%S+)%s*(.-)%s*$")
  name = trim(name)
  if not M.TITLES[name] then return false, "unknown_menu" end
  if argument ~= "" then return M.apply(name, argument, io) end
  -- Two returns, not `and`/`or`: a walk the reader escaped answers FALSE, and `a and b or c` would
  -- then open the OTHER menu over it (measured by scripts/test-reasoning-midrun-pty.mjs: Esc on
  -- /model opened the reasoning page, and the reader's next line went into a panel).
  if name == "/model" then return M.model(io) end
  return M.reasoning(io)
end

return M
