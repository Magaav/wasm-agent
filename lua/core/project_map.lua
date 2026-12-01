-- WHERE A PEER'S CALL RUNS (mission remote-bash-runs-in-the-project, 30/11).
--
-- MEASURED on the base of this branch (4b1b3d31a), three real wa_peer_dispatch rows in a scratch home:
--   1. bash {command:"pwd"} with no cwd ran in the PEER's own directory and said cwd_source = "node". Right
--      for that node, useless for a project whose tests live somewhere else on the machine.
--   2. bash {command:"pwd", cwd=<this session's directory>, cwd_source:"caller_session"} - exactly what
--      lua/core/tools.lua's peer_args_with_cwd sent - was REFUSED by the peer with
--      peer_bash_field_not_adoptable: "unknown field cwd_source", because the adoption path forwards only
--      operation start's declared fields. The one mechanism that tried to carry a directory across the wire
--      never ran a command at all.
--   3. bash {command:"pwd", cwd:"/no/such/place"} was used as given, the launch failed, and the operation
--      layer substituted a different directory (cwd_substitution, recorded_starting_directory_missing) and
--      ran there. So this node's path, on another machine, either refused or ran somewhere else - and the
--      answer the caller read did not even carry effective_cwd (lua/core/bash_result.lua).
--
-- THE RULE, one sentence, the same on both sides: an explicit cwd is used as given on the peer; without one,
-- the peer runs the call in ITS copy of the directory the caller means - this node's mapping of that project
-- when it has one, a directory at the same path when that exists here - and otherwise in this node's own
-- default directory, saying which in effective_cwd and cwd_source and naming both fixes in cwd_note. This
-- node's path is never applied to another machine blind: the peer asks its own disk, and a path that exists
-- only on the caller is not a directory here at all.
--
-- THE MAPPING IS A FILE THE OPERATOR WRITES, not a new tool: <data>/projects.json, one JSON object from the
-- directory the CALLER means to the directory THIS node has -
--   {"/home/victor/Work/colmeio": "/srv/colmeio"}
-- A node that has the project at the same path needs no mapping at all (rule two above), which is the case a
-- caller can rely on without setting anything up. A mapping nobody can read is a mapping nobody has: an
-- absent, unparseable or non-object file answers no mappings, never a crash and never a silent default.
local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")

local M = {}

M.FILE = "projects.json"

-- One spelling of a directory for the whole module: forward slashes, no trailing separator, so the key a
-- mapping is written under and the key a call looks up are the same string. The root itself keeps its slash.
function M.trimmed(path)
  local raw = tostring(path or "")
  if raw == "" then return "" end
  local value = raw:gsub("\\\\", "/")
  local cut = value:gsub("/+$", "")
  if cut == "" then return "/" end
  return cut
end

function M.file() return tostring(paths.data()) .. "/" .. M.FILE end

-- THE PEER'S OWN DISK, asked through the host: path_kind is a stat, so a resolution costs no process and no
-- directory listing. Anything this node cannot see is missing - the honest answer for a path that belongs to
-- another machine. A host without path_kind falls back to a listing and answers the same way.
function M.exists(path)
  if type(path) ~= "string" or path == "" then return false end
  if type(host.path_kind) == "function" then
    local ok, kind = pcall(host.path_kind, path)
    if ok and type(kind) == "string" then return kind == "dir" end
  end
  if type(host.list_dir) == "function" then
    local ok, raw = pcall(host.list_dir, path)
    if not ok or type(raw) ~= "string" then return false end
    local good, decoded = pcall(json.decode, raw)
    return good and type(decoded) == "table" and decoded.error == nil
  end
  return false
end

-- The mappings this node holds, as a table keyed by the directory the CALLER means.
function M.mappings()
  local answer = {}
  local ok, raw = pcall(host.read_file, M.file())
  if not ok or type(raw) ~= "string" or raw == "" then return answer end
  local good, decoded = pcall(json.decode, raw)
  if not good or type(decoded) ~= "table" then return answer end
  for key, value in pairs(decoded) do
    if type(key) == "string" and type(value) == "string" and key ~= "" and value ~= "" then
      answer[M.trimmed(key)] = M.trimmed(value)
    end
  end
  return answer
end

-- The caller's word about where the call means to run: the directory itself, or nothing (a session with no
-- directory says nothing and the peer keeps its own default).
function M.describe(dir)
  local wanted = M.trimmed(dir)
  if wanted == "" then return nil end
  return wanted
end

-- Resolve the caller's directory on THIS node. Answers {cwd, source} when this node knows where that call
-- runs - project_map for the operator's mapping, project_path for the same path that exists here - and
-- {why, note} when it does not, in which case the call runs in this node's own default directory.
-- The order is fixed and stated: a mapping is a statement, the same path is evidence, nothing else counts.
function M.resolve(root)
  local wanted = M.trimmed(root)
  if wanted == "" then return {} end
  local mapped = M.mappings()[wanted]
  if mapped then
    if M.exists(mapped) then return { cwd = mapped, source = "project_map" } end
    return { why = "mapping_points_nowhere", mapped = mapped, note = M.note(wanted, "mapping_points_nowhere") }
  end
  if M.exists(wanted) then return { cwd = wanted, source = "project_path" } end
  return { why = "no_such_directory_here", note = M.note(wanted, "no_such_directory_here") }
end

-- THE REFUSAL A CALLER CAN ACT ON (law: a refusal names the call that works). Two fixes, because there are
-- two: hand over a path that exists on this node, or write the mapping for this node. The sentence names the
-- file, the key and the shape, so it can be followed without reading this module.
function M.note(root, why)
  local wanted = M.trimmed(root)
  local middle = ", which is not a directory on this node"
  if why == "mapping_points_nowhere" then
    middle = ", which this node maps to " .. tostring(M.mappings()[wanted])
      .. " and that mapped directory is not there any more"
  end
  return "this call meant the project directory " .. wanted .. middle
    .. ", so it ran in this node's own directory instead - effective_cwd in this answer says which. "
    .. M.fix(wanted)
end

function M.fix(root)
  local wanted = M.trimmed(root)
  return "pass cwd with a path that exists on that node, or map the project on it: put one pair in "
    .. M.file() .. " there - \"" .. wanted .. "\" as the key and that node's directory as the value, in "
    .. "one JSON object - then send the call again."
end

return M
