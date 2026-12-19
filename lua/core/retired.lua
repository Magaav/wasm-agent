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
  if M.TOOLS[name] then return M.TOOLS[name] end
  local peer_text = M.peer_text(name)
  if peer_text then return peer_text end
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

-- A TOOL RETIRED WITH NO TOOL OF ITS OWN SHAPE (mission peer-is-local P2; Victor 16/12: "operation is legacy, we will only
-- have bash, so remove legacy code, no zombies"). One line per name, refused BY NAME by every reader of M.text (the
-- dispatcher, a peer capability, a script's tools.<name>, the envelope): nothing runs and nothing is unknown. Kept out
-- of M.NAMES on purpose - that table is the batch tools' (every key there is a word no code may spell, and the
-- supervisor's own host function is still called `operation`).
M.TOOLS = {
  operation = 'retired: operation - bash({command, wait_s:0}) starts work; wait(op) waits for it, read(op, {offset}) pages its output, cancel(op) stops it, pending() lists it',
  -- P3 (Victor 16/12: "tools.at yes, retire remote yes"): a call on a peer is the local call with one argument more.
  remote = 'retired: remote - tools.at(node).<tool>(args) runs that tool on that node, with its own arguments and answer: tools.at("openclaw").bash({command: "uname -a"})',
}

-- THE FEDERATED SPELLING, retired with remote (P3): a peer's connector was `peer_<node>__<tool>`; it is the tool's own
-- name on its node now. One sentence, built from the name it refuses; the template is also what the code-mode harness
-- says for `tools.peer_<node>__<tool>` (lua/core/codemode_harness.lua reads M.PEER_TEMPLATE, never a copy of it).
M.PEER_TEMPLATE = "retired: {name} - a peer's tool keeps its own name on its node: tools.at(\"{node}\").{tool}(args)"
function M.peer_text(name)
  if type(name) ~= 'string' then return nil end
  local node, tool = name:match('^peer_(.-)__(.+)$')
  if not node then return nil end
  return (M.PEER_TEMPLATE:gsub('{name}', function() return name end):gsub('{node}', function() return node end)
    :gsub('{tool}', function() return tool end))
end

return M
