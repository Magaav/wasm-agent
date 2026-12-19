-- THE DEPLOY VERDICT OF ONE SETTLED CHILD, measured once, at settlement, by the completion outbox.
--
-- The outbox (lua/core/completions.lua) is the ONE owner of "tell the parent a child settled" (operator decision,
-- Victor 13/12/2026). It absorbed the deterministic half of the retired `onSubagentReturn` hook: the question
-- "does what this child left behind change what a deploy installs?". The answer is a measurement, so it is
-- computed once here, stored in the completion packet and printed in the [Child completion notice] - never
-- re-derived by the model that reads it.
--
-- Three values: `deploy required`, `no install impact`, `cannot be computed` - with the shipped paths named.
--
-- THE THREE WAYS THIS MUST NOT LIE. "no install impact" is a claim about a measurement, so it is only said
-- when every part of the measurement was taken:
--
--   * the shipped set is `scripts/deploy-shipped.json` - the declaration scripts/check-deploy-shipped.mjs keeps
--     honest against the installers - read from the child checkout's own integration ref (the main a wave's
--     deploy installs from; the same source lua/core/wave_autoflush.lua's `capture` reads). A manifest that
--     cannot be read or is malformed is `cannot be computed`, never "nothing is shipped";
--   * the diff is taken from the merge base with `origin/main` (`refs/heads/main` only when the checkout has no
--     origin/main). No merge base - an unrelated history, a shallow clone - is `cannot be computed`: a whole-tree
--     two-dot diff answers a different question and once answered it "no install impact";
--   * the uncommitted half counts: a shipped path that is modified or untracked in the worktree is install
--     impact, and a worktree whose uncommitted state cannot be measured (status failed, or its listing could not
--     be read whole) is `cannot be computed`.
--
-- No model, no network: git in the child's own recorded worktree, nothing else.
local json=dofile('lua/vendor/json.lua')
local command_output=dofile('lua/core/command_output.lua')
local platform=dofile('lua/core/platform.lua')
local M={}
M.REQUIRED='deploy required'
M.NONE='no install impact'
M.UNKNOWN='cannot be computed'
M.MANIFEST='scripts/deploy-shipped.json'
M.MAX_PATHS=200

local function quote(value)
  value=tostring(value or '')
  local shell=tostring(platform.shell_name() or ''):lower()
  if shell:find('cmd',1,true) then
    if value:find('[&|<>^%%!"\r\n]') then return nil end
    return '"'..value:gsub('/','\\')..'"'
  elseif shell:find('powershell',1,true) then
    return "'"..value:gsub("'","''").."'"
  end
  return "'"..value:gsub("'","'\\''").."'"
end

local function normalize(path)
  return (tostring(path or ''):gsub('\\','/'):gsub('^%./',''))
end

-- The deploy's own rule shape (the predicate the retired hook carried, unchanged): a directory is a prefix, a
-- file is exact, a wave-closure file is exact, and a glob is ONE `*` standing for a file name inside one
-- directory - `scripts/lib/*` does not cover `scripts/lib/nested/x`, matching the installer.
function M.ships(candidate,manifest)
  local file=normalize(candidate)
  if file=='' or type(manifest)~='table' then return false end
  for _,directory in ipairs(manifest.directories or {}) do
    local d=normalize(directory)
    if d~='' and file:sub(1,#d)==d then return true end
  end
  for _,field in ipairs({'files','wave_closure_files'}) do
    for _,entry in ipairs(manifest[field] or {}) do if file==normalize(entry) then return true end end
  end
  for _,glob in ipairs(manifest.globs or {}) do
    local pattern=normalize(glob)
    local star=pattern:find('*',1,true)
    if not star then
      if file==pattern then return true end
    elseif star==#pattern then
      local head=pattern:sub(1,star-1)
      local rest=file:sub(#head+1)
      if file:sub(1,#head)==head and rest~='' and not rest:find('/',1,true) then return true end
    end
  end
  return false
end

local function valid_manifest(manifest)
  return type(manifest)=='table' and manifest.schema==1 and type(manifest.directories)=='table'
    and type(manifest.files)=='table' and type(manifest.globs)=='table'
end

local function unknown(reason,extra)
  local verdict={verdict=M.UNKNOWN,reason=reason,shipped={},shipped_count=0}
  for k,v in pairs(extra or {}) do verdict[k]=v end
  return verdict
end

-- Pure: the verdict of a measured path set against a manifest. `paths` must be the COMPLETE set (committed since
-- the merge base plus uncommitted); the caller that could not measure one of them never reaches this.
function M.decide(paths,manifest)
  if not valid_manifest(manifest) then return unknown('shipped_manifest_malformed') end
  local shipped={}
  for _,path in ipairs(paths or {}) do
    if M.ships(path,manifest) then shipped[#shipped+1]=normalize(path) end
  end
  local named={}
  for i=1,math.min(#shipped,M.MAX_PATHS) do named[i]=shipped[i] end
  return {verdict=#shipped>0 and M.REQUIRED or M.NONE,shipped=named,shipped_count=#shipped,paths=#(paths or {})}
end

-- `git status --porcelain -z`: "XY path\0", and a rename/copy is followed by its ORIGINAL path as one more
-- record. Both names count: a renamed-away shipped file is install impact too.
local function status_paths(text)
  local out,expect_origin={},false
  for record in tostring(text or ''):gmatch('[^%z]+') do
    if expect_origin then
      out[#out+1]=record;expect_origin=false
    else
      local x=record:sub(1,1)
      local path=record:sub(4)
      if path~='' then out[#out+1]=path end
      expect_origin=(x=='R' or x=='C')
    end
  end
  return out
end

-- Measure a checkout. `worktree` is the child's recorded worktree, `tip` the head it recorded (HEAD when absent).
-- `opts.manifest` (a decoded table) or `opts.manifest_error` replace the read of the manifest - for a caller that
-- already holds one, and for the rows that prove an unreadable one is `cannot be computed`.
function M.measure(worktree,tip,opts)
  opts=opts or {}
  worktree=tostring(worktree or '')
  if worktree=='' then return unknown('no_worktree_recorded') end
  local destination=quote(worktree)
  if not destination then return unknown('worktree_path_unquotable') end
  local function git(args)
    local result,why=command_output.run('git -C '..destination..' '..args,'',120)
    if not result then return nil,tostring(why) end
    if tonumber(result.code)~=0 or result.ok==false then
      return nil,tostring(result.stderr or result.error or result.stdout or 'git failed'):gsub('%s+$',''):sub(1,200)
    end
    return result
  end
  local function fact(args)
    local result,why=git(args)
    if not result then return nil,why end
    if command_output.truncated(result) then return nil,'clipped' end
    local value=command_output.preview(result):gsub('%s+$','')
    if value=='' then return nil,'empty' end
    return value
  end
  local target=tostring(tip or '')
  if target=='' or target:find('[^%x]') then target='HEAD' end
  local main_ref='refs/remotes/origin/main'
  if not fact('rev-parse --verify --quiet '..main_ref) then
    main_ref='refs/heads/main'
    if not fact('rev-parse --verify --quiet '..main_ref) then return unknown('no_main_ref_in_child_worktree') end
  end
  local measured={main_ref=main_ref,tip=target}
  -- 1. the shipped set, from the integration ref the change lands on
  local manifest=opts.manifest
  if opts.manifest_error then return unknown('shipped_manifest_unreadable: '..tostring(opts.manifest_error),measured) end
  if manifest==nil then
    local shown,why=git('show '..main_ref..':'..M.MANIFEST)
    if not shown then return unknown('shipped_manifest_unreadable: '..M.MANIFEST..' at '..main_ref..': '..tostring(why),measured) end
    local ok,text=pcall(command_output.complete,shown,M.MANIFEST)
    if not ok then return unknown('shipped_manifest_unreadable: '..tostring(text),measured) end
    local decoded,value=pcall(json.decode,text)
    if not decoded then return unknown('shipped_manifest_unreadable: '..M.MANIFEST..' is not JSON',measured) end
    manifest=value
  end
  if not valid_manifest(manifest) then return unknown('shipped_manifest_malformed: '..M.MANIFEST,measured) end
  -- 2. the merge base: no base, no diff to stand on
  local base=fact('merge-base '..main_ref..' '..target)
  if not base then return unknown('no_merge_base_with_origin_main',measured) end
  measured.merge_base=base
  local committed,diff_error=git('diff --name-only -z '..base..' '..target)
  if not committed then return unknown('git_diff_failed: '..tostring(diff_error),measured) end
  local ok_diff,diff_text=pcall(command_output.complete,committed,'changed path set')
  if not ok_diff then return unknown('changed_paths_unreadable: '..tostring(diff_text),measured) end
  -- 3. the uncommitted half, read whole or not at all
  local status,status_error=git('status --porcelain -z --untracked-files=all')
  if not status then return unknown('uncommitted_unmeasured: '..tostring(status_error),measured) end
  local ok_status,status_text=pcall(command_output.complete,status,'uncommitted path set')
  if not ok_status then return unknown('uncommitted_unmeasured: '..tostring(status_text),measured) end
  local seen,paths,uncommitted={},{},{}
  for path in diff_text:gmatch('[^%z]+') do
    if not seen[path] then seen[path]=true;paths[#paths+1]=path end
  end
  for _,path in ipairs(status_paths(status_text)) do
    uncommitted[#uncommitted+1]=path
    if not seen[path] then seen[path]=true;paths[#paths+1]=path end
  end
  local verdict=M.decide(paths,manifest)
  for k,v in pairs(measured) do verdict[k]=v end
  verdict.uncommitted=#uncommitted
  return verdict
end

-- The verdict for one evaluation packet's artifact facts (lua/core/completions.lua `evaluation_packet`). A
-- checkout nobody could read, or a child with no managed worktree, has no measurement: `cannot be computed`.
function M.for_artifacts(artifacts,opts)
  if type(artifacts)~='table' then return unknown('artifacts_not_reported') end
  if artifacts.available==false then return unknown('artifacts_unreadable: '..tostring(artifacts.reason or 'no reason reported')) end
  if artifacts.managed~=true or tostring(artifacts.worktree or '')=='' then
    return unknown('no_worktree_recorded')
  end
  local ok,verdict=pcall(M.measure,artifacts.worktree,artifacts.head,opts)
  if not ok then return unknown('verdict_measurement_failed: '..tostring(verdict)) end
  return verdict
end

-- The one line the notice prints. A packet without a verdict (a row written before this existed) is
-- `cannot be computed`, never a clean result.
function M.line(verdict)
  if type(verdict)~='table' or type(verdict.verdict)~='string' then
    return M.UNKNOWN..' (no verdict recorded at settlement)'
  end
  if verdict.verdict==M.REQUIRED then
    local shown={}
    for i=1,math.min(#(verdict.shipped or {}),20) do shown[i]=verdict.shipped[i] end
    local more=(tonumber(verdict.shipped_count) or #shown)-#shown
    return M.REQUIRED..' - shipped paths: '..table.concat(shown,', ')..(more>0 and (', ... +'..more..' more') or '')
  end
  if verdict.verdict==M.NONE then
    return M.NONE..' (measured: '..tostring(verdict.paths or 0)..' changed path(s) since the merge base with '
      ..tostring(verdict.main_ref or 'main')..', none shipped)'
  end
  return M.UNKNOWN..' ('..tostring(verdict.reason or 'no reason recorded')..')'
end

return M
