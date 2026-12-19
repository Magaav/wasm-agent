-- A child may be placed on another route this node holds a credential for (06/12).
--
-- The old rule refused every route but the node's active one (`provider_route_unavailable`), because a
-- child's route could only be the node's single shared selection: placing a child elsewhere would have
-- moved every session. A session now owns its selection (lua/core/state.lua), so the child's route is
-- the child's row. What must still hold, and is asserted here: a route with NO credential is refused by
-- name, an unservable pair is refused before a session exists, and nothing is ever substituted.
--
-- No model, no child, no network: only the admission rule (subagents.selection) with a mocked provider.
dofile("lua/core/memory.lua")
local original_dofile = dofile
local checks = 0
local function check(ok, label) if not ok then error("FAIL: " .. label, 0) end; checks = checks + 1 end

local asked_route
local mock_provider = {
  active = function() return { id = "anthropic", base_url = "https://a", api_key = "k" } end,
  providers = function() return {
    { id = "anthropic", base_url = "https://a", api_key = "k" },
    { id = "opencode-go", base_url = "https://o", api_key = "k" },
    { id = "no-key", base_url = "https://n", api_key = "" },
  } end,
  list_models = function(id)
    if id=='opencode-go' then return {'deepseek-v4.1-flash'} end
    return {'claude-fable-5-2'}
  end,
  settings = function() return { model = "claude-fable-5-2" } end,
  unservable = function(model, route)
    asked_route = route and route.id or nil
    if model == "deepseek-v4.1-flash" and asked_route ~= "opencode-go" then return "model_not_servable" end
    return nil
  end,
  reasoning = function() return { supported = false, levels = {} } end,
}
dofile = function(path)
  if path == "lua/core/provider.lua" then return mock_provider end
  return original_dofile(path)
end
local api = dofile("lua/core/subagents.lua")
dofile = original_dofile

local ctx = { user_id = "route-owner", role = "master", session_id = "parent", run_id = "parent-run", model = "claude-fable-5-2" }
local profile = {}

-- 1. Nothing asked: the caller's model on the active route, exactly as before.
local selected, problem = api.selection({}, ctx, profile)
check(selected and selected.provider == "anthropic" and selected.model == "claude-fable-5-2", "omitted route and model inherit the caller's: " .. tostring(problem))

-- 2. Another CONFIGURED route with a model it serves: admitted, and servability was asked of THAT route.
selected, problem = api.selection({ provider = "opencode-go", model = "deepseek-v4.1-flash" }, ctx, profile)
check(selected ~= nil, "a configured route must be admitted for a child: " .. tostring(problem))
check(selected and selected.provider == "opencode-go" and selected.model == "deepseek-v4.1-flash", "the child is placed on the route and model it asked for")
check(asked_route == "opencode-go", "servability must be judged on the child's route, not the node's active one (asked " .. tostring(asked_route) .. ")")

-- 3. The same model on the ACTIVE route, which cannot serve it: refused, nothing substituted.
selected, problem = api.selection({ model = "deepseek-v4.1-flash" }, ctx, profile)
check(selected == nil and problem == "model_not_servable", "an unservable pair is refused before a session exists (got " .. tostring(problem) .. ")")

-- 4. A route with no credential here, and a route nobody declared: refused by name.
selected, problem = api.selection({ provider = "no-key" }, ctx, profile)
check(selected == nil and problem == "provider_route_unavailable:no-key", "a route with no credential is refused (got " .. tostring(problem) .. ")")
selected, problem = api.selection({ provider = "nowhere" }, ctx, profile)
check(selected == nil and problem == "provider_route_unavailable:nowhere", "an undeclared route is refused (got " .. tostring(problem) .. ")")

-- 5. Approval is still its own rule: a model nobody approved is refused whatever the route.
selected, problem = api.selection({ provider = "opencode-go", model = "unapproved-model" }, ctx, profile)
check(selected == nil and problem == "model_not_approved:unapproved-model", "an unapproved model is refused (got " .. tostring(problem) .. ")")

print("subagent route ok (" .. checks .. " checks, 0 skipped)")
