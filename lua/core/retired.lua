-- The retired `*_many` tools, in one place (operator's decision, 12/11: "yes many can be retired as
-- naturally code mode can queue many"). Code mode IS the batch: `Promise.all(items.map(x => tools.<single>(x)))`
-- for reads, a serial loop for effects, and the pending handles (`wait`) for work that outlives a turn.
--
-- A `*_many` tool was a second way to queue the same calls, with a second contract - schema, 1-8 bound,
-- per-item guards, presentation - kept in step with the primitive it wrapped. Retiring it removes the
-- second contract, not the capability. This module holds the ONLY copy of the mapping and the ONLY
-- sentence, so the dispatcher, `tool_call`, a peer capability, `describeTool` inside a script and the
-- gate test cannot drift from each other: one name, one refusal, no working alias.
local M = {}

-- retired name -> the single tool that replaced it
M.NAMES = {
  read_many = 'read',
  write_many = 'write',
  edit_many = 'edit',
  grep_many = 'grep',
  session_many = 'session',
  search_messages_many = 'search_messages',
  symbol_source_many = 'graph',
}

-- The refusal, exactly (docs/BATCH-TOOLS.md quotes this string; scripts/test-retire-many.lua asserts it).
function M.text(name)
  local base = M.NAMES[name]
  if not base then return nil end
  return 'retired: batch in code mode - Promise.all(items.map(x => tools.' .. base .. '(x)))'
end

function M.list()
  local names = {}
  for name in pairs(M.NAMES) do names[#names + 1] = name end
  table.sort(names)
  return names
end

-- RETIRED CLI SPELLINGS, the same rule one layer up (EVOLUTION-PLAN.md section 5, 12/12: one path, no zombies).
-- A verb that had two spellings keeps one, and the old one is refused BY NAME with the new spelling in the
-- sentence - an old script fails loudly, and a reader of the failure is told the command that works. This list is
-- the ONLY copy: lua/core/init.lua refuses from it, and scripts/test-factory-one-spelling.lua asserts it.
M.VERBS = {
  -- RETIRED 12/12 (section 5): the cut had a second entry. wa factory release absorbs it: same machine
  -- (lua/core/land.lua), same arguments, one spelling.
  ["release cut"] = { use = "wa factory release", why = "one spelling per verb: wa factory release absorbs the cut" },
}

-- <argv> ({"release", "cut", ...}) -> the refusal sentence, or nil when argv names no retired spelling.
function M.verb_text(argv)
  if type(argv) ~= "table" then return nil end
  local name = tostring(argv[1] or "") .. " " .. tostring(argv[2] or "")
  local entry = M.VERBS[name]
  if not entry then return nil end
  return "wa " .. name .. ": retired - " .. entry.why
    .. "\n  use: " .. entry.use .. " [--commit <sha>]   (wa factory --help lists the seven verbs)"
end

-- A TOOL LEAVING THE MODEL'S LIST, WITH A WINDOW (law 21: a migration with an owner and a removal date beside it).
-- `operation` stays the node's - the operator, a peer's adoption of a long bash, fleetview and the pending layer
-- all dispatch it - but a model is given ONE command tool (bash contract step 5, Victor 29/11 + 15/12: measured
-- 29/11, 12,407 operation calls beside 71,957 bash calls, 283 of them an invented action). Until the window
-- closes a script that still writes tools.operation(...) is answered, with the one-line hint below; after it the
-- name is refused BY NAME with the same sentence (codemode's unknown-name answer and envelope's), and the
-- dispatcher - the node's own caller - is untouched either way. Owner of the model-side spelling:
-- lua/core/codemode_pending.lua (wait/read/cancel/pending). Removal date of the window: 2027-01-31.
M.WINDOW = {
  operation = { closes = '2027-01-31',
    use = 'bash({command, wait_s:0}) starts work; wait(op) waits for it, read(op, {offset}) pages its output, cancel(op) stops it, pending() lists it' },
}

local function today() return os.date('!%Y-%m-%d') end

-- Is <name> leaving the model's list and still answered? `now` (YYYY-MM-DD, UTC) is for a test.
function M.window_open(name, now)
  local entry = M.WINDOW[name]
  if not entry then return false end
  return tostring(now or today()) <= entry.closes
end

-- The one line a call made during the window carries, or nil.
function M.window_hint(name, now)
  if not M.window_open(name, now) then return nil end
  local entry = M.WINDOW[name]
  return 'tools.' .. name .. ' leaves the model\'s tools on ' .. entry.closes .. ': ' .. entry.use
end

-- The refusal once the window has closed, or nil (still open, or not a name with a window).
function M.window_closed_text(name, now)
  local entry = M.WINDOW[name]
  if not entry or M.window_open(name, now) then return nil end
  return 'retired: ' .. name .. ' left the model\'s tools on ' .. entry.closes .. ' - ' .. entry.use
end

return M
