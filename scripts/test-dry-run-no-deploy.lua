-- BUG D: --no-deploy must agree in the dry-run plan and command list.
local land = dofile('lua/core/land.lua')
local function plan()
  return {files=1,category='lua',counts={lua=1},classifier='fixture',checks={'lua'},rows={},expected_seconds=1,
    steps={deploy={action='run',why='install on the ring'},canaries={action='run',why='prove the install'},
      artifacts={action='run',why='lua tree',kind='lua-tree'}}}
end

-- This module instance is private to the test. Stub node state, and forbid command execution.
local stubs = {repo=function() return '/nonexistent/repo' end,incoming=function() return 'incoming' end,
  origin=function() return 'origin' end,weight=function() return '' end,journal_path=function() return '/dev/null' end,
  plan_preview=function() return plan(),{} end,signer=function() return nil end,review_binary=function() return 'wa' end,
  ring=function() return {} end,deploy_waves=function() return {waves={{{node='canary-node',mode='binary'}}}} end,
  run_dir=function() return '/nonexistent/run' end,exec=function(cmd) error('unexpected command: '..cmd) end}
for name, stub in pairs(stubs) do land[name] = stub end

-- Count exit, plan and command per preview, plus the copy contract.
local checks = 0
local function dry(options)
  local out, real_print = {}, print
  print = function(line) out[#out+1] = line end -- dry_run prints one string per call
  local ok, code = pcall(land.dry_run, {id='fixture',journal={}}, options)
  print = real_print
  assert(ok, code)
  assert(code == 0, 'dry_run must return 0, got '..tostring(code))
  checks = checks + 1
  return table.concat(out, '\n')
end

-- Match by step, not by action, so a second, contradictory line cannot pass.
local function expect_one(out, matches, expected)
  local found
  for line in out:gmatch('[^\n]+') do
    if matches(line) then
      assert(not found, 'duplicate for '..expected..':\n'..out)
      found = line
    end
  end
  assert(found and found:sub(1, #expected) == expected, 'expected '..expected..':\n'..out)
end

for _, options in ipairs({{no_deploy=true,branches={'change/x'}}, {branches={'change/x'}}}) do
  local no_deploy = options.no_deploy
  local action = no_deploy and 'skip' or 'run'
  local out = dry(options)
  for _, step in ipairs({'deploy', 'canaries', 'artifacts'}) do
    local decision = no_deploy and step ~= 'artifacts' and 'skip --no-deploy' or 'run '
    expect_one(out, function(line) return line:match('^land:%s+'..step..'%s') end,
      ('land:   %-9s %s'):format(step, decision))
  end
  checks = checks + 1
  expect_one(out, function(line)
    local step = line:match('^%s*%w+%s+(%w+)%s')
    return step == 'deploy' or step == 'canaries' or line:find('wa update ', 1, true)
  end, ('  %-4s      deploy       wa update canary-node '):format(action))
  checks = checks + 1
end

local p = plan()
local originals = {deploy=p.steps.deploy, canaries=p.steps.canaries}
land.no_deploy_plan(p, {no_deploy=true})
for name, why in pairs({deploy='install on the ring', canaries='prove the install'}) do
  local before, after = originals[name], p.steps[name]
  assert(before ~= after and before.action == 'run' and before.why == why and after.action == 'skip',
    name..': no_deploy_plan must skip a copy and leave the original intact')
end
checks = checks + 1
print('dry run no-deploy ok ('..checks..' checks)')
