-- The release door and its lane must agree, even when a journal changes between them.
local M = {}

-- The lane is global. The journal is about ONE tree, not whatever origin/main points at when
-- the reader arrives. Linux itself can advance main while fresh and Windows are still pending.
local function cut_target(j)
  local start = j.start or {}
  if type(start) ~= "table" or j.landing or start.landing or j.release == false or start.release == false then return nil end
  local sha = j.tree_commit or j.base or j.main_sha or start.release_commit
  if type(sha) ~= "string" or #sha ~= 40 or not sha:match("^%x+$") then return nil end
  for _, key in ipairs({ "base", "main_sha", "tree_commit" }) do
    if j[key] ~= nil and j[key] ~= sha then return nil end
  end
  for _, key in ipairs({ "publish", "linux", "fresh", "windows" }) do
    local receipt = j[key]
    if receipt ~= nil and (type(receipt) ~= "table" or (receipt.commit and receipt.commit ~= sha)) then return nil end
  end
  local wanted = start.release_commit
  if wanted and (type(wanted) ~= "string" or #wanted < 7 or sha:sub(1, #wanted) ~= wanted) then return nil end
  return sha
end

local function published(receipt)
  return type(receipt) == "table" and receipt.signed ~= false
    and (receipt.state == "published" or receipt.state == "already_present")
end

-- A modern node receipt must positively identify the signed tag for this tree.
local function node_published(j)
  return published(j.publish) and (not j.schema or (j.publish.signed == true and j.tree_commit
    and j.publish.tag == "node-" .. j.tree_commit:sub(1, 12)))
end

local function channel_proved(j)
  return published(j.linux) and type(j.fresh) == "table" and j.fresh.state == "proved"
    and type(j.windows) == "table" and j.windows.state == "published"
    and (not j.schema or (j.fresh.commit == j.tree_commit and j.windows.commit == j.tree_commit
      and type(j.linux.tag) == "string" and j.linux.tag:match("^v%d+%.%d+%.%d+$") and j.fresh.channel == j.linux.tag))
end

-- The publisher checks components before upload. New errors, lost responses and
-- failed readbacks do not establish that a remote write never happened.
local BEFORE_UPLOAD = { linux_channel_not_signed = true, linux_channel_component_release_incomplete = true }

-- Only a known, settled prefix may be skipped. Failure before an explicit boundary
-- remains a bounded operation. Merely specifying a boundary never authorizes a retry
-- of an ambiguous write.
function M.resumable(j, land, boundary)
  -- A stop is not a handoff while its writer is still rendering the report.
  if j.finalizing_stop then return false end
  if j.schema ~= 1 or j.release ~= true or type(j.start) ~= "table" or j.start.release ~= true
    or not j.tree_commit or not cut_target(j) or type(j.steps) ~= "table" then return false end
  if boundary and not land.step_index(boundary) then return false end
  if (j.until_step or j.start.until_step) and not boundary then return false end
  local intentional = j.result == "stopped_at_until" and boundary ~= nil
  if not intentional and j.result ~= "stopped" then return false end
  local stop = land.step_index(j.stopped_at)
  if not stop then return false end
  for i, name in ipairs(land.STEPS) do
    local step = j.steps[name] or {}
    if type(step) ~= "table" then return false end
    if i < stop or (i == stop and intentional) then
      if step.state ~= "done" and step.state ~= "skipped" then return false end
      if (name == "collect" or name == "plan" or name == "gate" or name == "sign") and step.state ~= "done" then return false end
    elseif i == stop then
      if step.state ~= "failed" and step.state ~= "flaky" then return false end
      if step.error == "step_crashed" or (name == "linux" and not BEFORE_UPLOAD[step.error]) then return false end
    elseif step.state and step.state ~= "pending" and not (name == "report" and step.state == "done") then return false end
  end
  local next_step = intentional and stop + 1 or stop
  for _, name in ipairs({ "publish", "linux", "fresh", "windows" }) do
    if next_step <= land.step_index(name) and j[name] then return false end
  end
  if next_step > land.step_index("artifacts") and j.steps.artifacts.state ~= "done" then return false end
  if next_step > land.step_index("publish") and not (node_published(j) and j.steps.publish.state == "done") then return false end
  if next_step > land.step_index("linux") and not (published(j.linux) and j.steps.linux.state == "done") then return false end
  if next_step > land.step_index("windows") and not channel_proved(j) then return false end
  return intentional or j.stopped_at == "artifacts" or j.stopped_at == "gate" or j.stopped_at == "linux"
    or j.stopped_at == "fresh" or j.stopped_at == "report"
end

local function completed(j, land)
  if j.stopped_at or (j.publish and not published(j.publish)) then return false end
  -- A legacy publish receipt without a step ledger is only useful with independent
  -- download proof. A modern journal cannot opt out of its own acceptance steps.
  if not j.steps then return not j.schema and (j.result == "done" or (not j.result and published(j.publish))) end
  if j.result ~= "done" or type(j.steps) ~= "table" then return false end
  for _, step in pairs(j.steps) do
    if type(step) ~= "table" or (step.state ~= "done" and step.state ~= "skipped") then return false end
  end
  if j.schema then
    if j.schema ~= 1 or not j.tree_commit or j.release ~= true or not j.start or j.start.release ~= true then return false end
    for _, name in ipairs(land.STEPS) do if not j.steps[name] then return false end end
    for _, name in ipairs({ "collect", "plan", "gate", "artifacts", "sign", "report" }) do
      if j.steps[name].state ~= "done" then return false end
    end
  end
  if type(j.plan) == "table" and j.plan.lua_only and not j.publish then
    return j.steps.sign and j.steps.sign.state == "done"
  end
  for _, name in ipairs({ "publish", "linux", "fresh", "windows" }) do
    if not j.steps[name] or j.steps[name].state ~= "done" then return false end
  end
  return node_published(j) and channel_proved(j)
end

M.target, M.published, M.completed = cut_target, published, completed
return M
