-- Executed in separate real processes by test-selection-state.cjs.
local json=dofile('lua/vendor/json.lua')
local provider=dofile('lua/core/provider.lua')
local phase=assert(host.getenv('WA_SELECTION_PHASE'))
local root=assert(host.getenv('WA_SELECTION_FIXTURE'))
local function revision() return provider.selection_revision() end
if phase=='init' then
  assert(provider.set_provider('opencode-go'))
  assert(provider.set_model('fixture-model'))
  print(json.encode({revision=revision(),provider=provider.settings().provider}))
elseif phase=='hold' then
  provider.pin()
  local selected=provider.settings()
  local rev=revision()
  assert(host.write_file(root..'/pinned',tostring(rev)))
  local started=host.monotonic_ms()
  while not host.read_file(root..'/release') do
    assert(host.monotonic_ms()-started<10000,'pin fixture timed out')
    host.sleep(10)
  end
  assert(provider.settings().provider==selected.provider,'in-flight provider changed')
  assert(provider.settings().model==selected.model,'in-flight model changed')
  assert(revision()==rev,'in-flight revision changed')
  provider.unpin()
  assert(provider.settings().model=='deepseek-v4.1-flash','independent interpreter missed switch')
  print('pin held; next run sees new provider')
elseif phase=='switch' then
  local old=revision()
  assert(provider.set_provider('opencode-go',old))
  assert(provider.set_model('deepseek-v4.1-flash',revision()))
  local ok,err=provider.set_model('cas-model-b',old)
  assert(not ok and err=='settings_conflict','stale revision was applied')
  print(json.encode({revision=revision(),provider=provider.settings().provider,model=provider.settings().model}))
elseif phase=='cas' then
  local expected=tonumber(assert(host.getenv('WA_SELECTION_REVISION')))
  local ok,err=provider.set_model(assert(host.getenv('WA_SELECTION_MODEL')),expected)
  print(json.encode({ok=ok,error=err or '',revision=revision()}))
elseif phase=='read' then
  print(provider.with_selection(function()
    return json.encode({revision=revision(),provider=provider.settings().provider,model=provider.settings().model,reasoning=provider.reasoning().selected})
  end))
elseif phase=='session' then
  -- One session's view, in its own process: pin (a run), set (a /model) or read (a status).
  local sid=assert(host.getenv('WA_SELECTION_SESSION'))
  local op=assert(host.getenv('WA_SELECTION_OP'))
  local before=revision()
  if op=='pin' then
    local values=nil
    local child_model=host.getenv('WA_SELECTION_CHILD_MODEL')
    if child_model and child_model~='' then values={provider='opencode-go',['model.opencode-go']=child_model} end
    provider.pin({session_id=sid,parent_session_id=host.getenv('WA_SELECTION_PARENT'),selection=values})
    local pinned=provider.settings()
    provider.unpin()
    assert(dofile('lua/core/state.lua').scope()==nil,'unpin left a session scoped')
    -- A second instance of the module (the /model picker loads its own) must see the SAME scope.
    local other=dofile('lua/core/state.lua'); local kept=other.set_scope(sid)
    assert(dofile('lua/core/state.lua').scope()==sid,'the scope is not shared between module instances')
    other.set_scope(kept)
    print(json.encode({provider=pinned.provider,model=pinned.model,moved=revision()~=before,owned=provider.session_owns_selection(sid)}))
  elseif op=='set' then
    local ok,err=provider.with_session(sid,function() return provider.set_model(assert(host.getenv('WA_SELECTION_MODEL')),before) end)
    print(json.encode({ok=ok,error=err or '',moved=revision()~=before}))
  elseif op=='read' then
    local seen=provider.with_session(sid,function() return provider.settings() end)
    print(json.encode({provider=seen.provider,model=seen.model,owned=provider.session_owns_selection(sid)}))
  else error('unknown session op') end
else error('unknown phase') end
