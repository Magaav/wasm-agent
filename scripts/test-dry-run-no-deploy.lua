-- BUG D: `wa land --dry-run --no-deploy` printed deploy and canaries as `run` in its plan, while the real
-- round skips both under --no-deploy (lua/core/land.lua step loop). The dry run now shows them skipped.
local checks=0;local function check(v,label) assert(v,label);checks=checks+1 end
local land=dofile('lua/core/land.lua')
local function plan()
  return {files=1,category='lua',counts={lua=1},classifier='fixture',checks={'lua'},rows={},expected_seconds=1,
    steps={deploy={action='run',why='install on the ring'},canaries={action='run',why='prove the install'},
      artifacts={action='run',why='lua tree',kind='lua-tree'}}}
end
-- Capture the dry run's print, with every source of node state stubbed: no repo, no fetch, no ring read.
local function dry(options)
  local saved={}
  local stubs={repo=function() return '/nonexistent/repo' end,incoming=function() return 'incoming' end,
    origin=function() return 'origin' end,weight=function() return '' end,journal_path=function() return '/dev/null' end,
    plan_preview=function() return plan(),{} end,signer=function() return nil end,review_binary=function() return 'wa' end,
    ring=function() return {} end,deploy_waves=function() return {waves={{{node='canary-node',mode='binary'}}}} end,
    run_dir=function() return '/nonexistent/run' end}
  for k,v in pairs(stubs) do saved[k]=land[k];land[k]=v end
  local out={};local real=print
  print=function(...) local parts={} for i=1,select('#',...) do parts[#parts+1]=tostring(select(i,...)) end out[#out+1]=table.concat(parts,'\t') end
  local ok,err=pcall(land.dry_run,{id='fixture',journal={}},options)
  print=real
  for k,v in pairs(saved) do land[k]=v end
  assert(ok,tostring(err))
  return table.concat(out,'\n')
end
local skipped=dry({no_deploy=true,branches={'change/x'}})
check(skipped:find('land:   deploy    skip --no-deploy',1,true),'the plan table shows deploy skipped:\n'..skipped)
check(skipped:find('land:   canaries  skip --no-deploy',1,true),'the plan table shows canaries skipped:\n'..skipped)
check(skipped:find('skip      deploy       wa update canary-node',1,true),'the deploy command line is prefixed skip:\n'..skipped)
check(skipped:find('land:   artifacts run',1,true),'other steps are untouched')
local normal=dry({branches={'change/x'}})
check(normal:find('land:   deploy    run',1,true) and normal:find('land:   canaries  run',1,true),'without --no-deploy both still run:\n'..normal)
check(normal:find('run       deploy       wa update canary-node',1,true),'and the deploy line reads run')
-- The helper never touches a plan without the flag, and copies the step it changes.
local p=plan();local before=p.steps.deploy
land.no_deploy_plan(p,{no_deploy=true})
check(before.action=='run' and p.steps.deploy.action=='skip','the original step table is not mutated')
print('dry run no-deploy ok ('..checks..' checks)')
