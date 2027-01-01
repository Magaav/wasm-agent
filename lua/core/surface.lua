-- Surface v1: a bounded, data-only scene. No desktop imports at catalogue time.
-- See docs/SURFACE.md. The presenter, not the model, owns the frame clock.
local M = {}
local json = dofile('lua/vendor/json.lua')
local actions = { 'inspect', 'draw', 'halo', 'targets', 'status', 'cancel', 'circles' }
local kinds = { 'ink', 'arrow', 'circle', 'box', 'spot', 'label', 'mesh' }
local function pair(lo, hi)
  return {type='array',minItems=2,maxItems=2,items={type='number',minimum=lo,maximum=hi}}
end
local fields = {
  action={type='string',enum=actions},
  target={type='string',enum={'active'},description='Only at user request: instead of desktop, draw in this turn’s opted-in WA window. Requires view; static circle/box/arrow/ink only.'},
  ms={type='integer',minimum=500,maximum=60000,description='Auto-clear after this many ms (default 8000).'},
  op={type='string',description='Only for circles/status/cancel: the returned Surface op in this session.'},
  monitor={type='string',description='Draw only: connector from inspect. Default: focused output (or sole output).'},
  view=pair(64,16384),
  layers={type='array',minItems=1,maxItems=64,items={type='object',required={'kind'},additionalProperties=false,properties={
    kind={type='string',enum=kinds}, at=pair(0,16384), to=pair(0,16384),
    points={type='array',minItems=2,maxItems=512,items=pair(0,16384)},
    text={type='string',maxLength=96}, color={type='string',description='Hex color #RRGGBB'},
    width={type='number',minimum=1,maximum=32},radius={type='number',minimum=1,maximum=16384},
    camera={type='number',minimum=2.5,maximum=7,description='Mesh camera distance (default 3).'},
    light={type='number',minimum=-180,maximum=180,description='Mesh light azimuth in degrees (default -40).'},
    spin={type='integer',minimum=600,maximum=60000,description='Mesh: one turn over this many ms (default static).'},
    dim={type='number',minimum=0,maximum=0.6},start={type='integer'},draw={type='integer'},['end']={type='integer'}
  }}}
}
fields.view.description='Draw coordinates [width,height], top-left origin, scaled to one monitor. Default: logical pixels.'
function M.schema(schema)
  return schema('surface', 'Show temporary, click-through visual guidance on this local desktop at the user’s request. inspect lists outputs and support. halo follows the pointer; targets adds live hover hints (Hyprland layout estimates, not recognition). draw takes layers: ink points:[[x,y],...]; arrow/box at:[x,y] to:[x,y]; circle/spot at + radius; label at + text; one lit 3D crystal mesh at + radius (optional camera, light, spin ms). One spot dims the background (visual only, NOT redaction). Optional color #RRGGBB, stroke width, start/end ms, draw ms for progressive ink/arrow. Returns after first paint or a pending start; status/cancel by op. circles appends layers (only kind:circle, at, radius) to a live draw op; queued, not painted. No capture or input.', fields, {'action'})
end

local function range(n, lo, hi)
  return type(n)=='number' and n>=lo and n<=hi
end
local function millis(n, lo, hi) return range(n,lo,hi) and n%1==0 end
local function list(t, lo, hi)
  if type(t)~='table' or #t<lo or #t>hi then return false end
  local count=0
  for k in pairs(t) do
    if not range(k,1,#t) or k%1~=0 then return false end
    count=count+1
  end
  return count==#t
end
local function point(p, view)
  return list(p,2,2) and range(p[1],0,view[1]) and range(p[2],0,view[2])
end
local function literal(s, max)
  return type(s)=='string' and not s:find('%c') and s:find('%S') and #s<=4*max and (utf8.len(s) or math.huge)<=max
end
local function only(t, allowed)
  for k in pairs(t) do if not allowed[k] then return false end end
  return true
end
local shape = {
  ink={points=true,width=true,draw=true}, arrow={at=true,to=true,width=true,draw=true},
  circle={at=true,radius=true,width=true}, box={at=true,to=true,width=true},
  spot={at=true,radius=true,dim=true,width=true}, label={at=true,text=true},
  mesh={at=true,radius=true,camera=true,light=true,spin=true}
}
local function check_layer(l, view, ms)
  local spec=type(l)=='table' and shape[l.kind]
  if not spec then return 'kind' end
  local allowed={kind=true,color=true,start=true,['end']=true}
  for k in pairs(spec) do allowed[k]=true end
  if not only(l,allowed) then return 'unexpected field for '..l.kind end
  if l.color~=nil and (type(l.color)~='string' or not l.color:match('^#%x%x%x%x%x%x$')) then return 'color' end
  if l.width~=nil and not range(l.width,1,32) then return 'width' end
  if l.dim~=nil and not range(l.dim,0,0.6) then return 'dim' end
  if spec.at and not point(l.at,view) then return 'at' end
  if spec.radius and not range(l.radius,1,math.max(view[1],view[2])) then return 'radius' end
  if spec.to then
    if not point(l.to,view) then return 'to' end
    local dx,dy=l.to[1]-l.at[1],l.to[2]-l.at[2]
    if (dx==0 and dy==0) or (l.kind=='box' and (dx==0 or dy==0)) then return 'empty geometry' end
  end
  if spec.text and not literal(l.text,96) then return 'text' end
  if spec.points then
    if not list(l.points,2,512) then return 'points' end
    local different=false
    for _,p in ipairs(l.points) do
      if not point(p,view) then return 'point' end
      if p[1]~=l.points[1][1] or p[2]~=l.points[1][2] then different=true end
    end
    if not different then return 'empty stroke' end
  end
  local a,b=l.start or 0,l['end'] or ms
  if l.start==false or l['end']==false or not millis(a,0,ms-1) or not millis(b,a+1,ms) then return 'start/end' end
  if l.camera~=nil and not range(l.camera,2.5,7) then return 'camera' end
  if l.light~=nil and not range(l.light,-180,180) then return 'light' end
  if l.spin~=nil and not millis(l.spin,600,b-a) then return 'spin' end
  if l.draw~=nil and not millis(l.draw,1,b-a) then return 'draw' end
end

function M.validate(a)
  local action=a.action
  if action=='status' or action=='cancel' or action=='circles' then
    if not only(a,{action=true,op=true,layers=action=='circles'}) or type(a.op)~='string' or #a.op>128 or not a.op:match('^op%-%w[%w%-]*$') then return 'op' end
    if action=='circles' then
      if not list(a.layers,1,63) then return 'layers' end
      for i,l in ipairs(a.layers) do
        if type(l)~='table' or l.kind~='circle' or not only(l,{kind=true,at=true,radius=true})
          or check_layer(l,{16384,16384},8000) then return 'layers['..i..']' end
      end
      if #json.encode(a.layers)>8192 then return 'layers' end
    end
    return
  end
  if action=='inspect' then
    if not only(a,{action=true}) then return 'inspect takes no options' end
    return
  end
  if action~='draw' and action~='targets' and action~='halo' then return 'action' end
  if a.ms~=nil and not millis(a.ms,500,60000) then return 'ms' end
  if action~='draw' then
    if not only(a,{action=true,ms=true}) then return 'only ms is optional for '..action end
    return
  end
  if not only(a,fields) or a.op~=nil then return 'unexpected draw option' end
  if a.target~=nil and (a.target~='active' or a.monitor~=nil or a.view==nil) then return 'target' end
  if a.monitor~=nil and not literal(a.monitor,96) then return 'monitor' end
  if a.view~=nil and not (list(a.view,2,2) and range(a.view[1],64,16384) and range(a.view[2],64,16384)) then return 'view' end
  if not list(a.layers,1,64) then return 'layers' end
  local points,spots,meshes=0,0,0
  for i,l in ipairs(a.layers) do
    local why=check_layer(l,a.view or {16384,16384},a.ms or 8000)
    if why then return 'layers['..i..'].'..why end
    if a.target and ((l.kind~='circle' and l.kind~='box' and l.kind~='arrow' and l.kind~='ink')
      or l.start or l['end'] or l.draw) then return 'active requires static geometry' end
    points=points+(l.points and #l.points or 0)
    meshes=meshes+(l.kind=='mesh' and 1 or 0)
    spots=spots+(l.kind=='spot' and 1 or 0)
  end
  if points>2048 then return 'at most 2048 points' end
  if meshes>1 then return 'at most one mesh' end
  if spots>1 then return 'at most one spot' end
end

-- The runner checks the session. Its task owner is run:<id> inside a turn,
-- shared with bash, and replaces our owner hint. Keep the last 128 Surface
-- launch IDs per session (plus channel draw bounds and lifetime), across turns and Lua workers. One
-- atomic append so concurrent inspections cannot lose each other's receipts.
local function receipts(session) return 'surface.ops.v1:'..session end
local function remember(session,id,draw)
  local item=json.encode(draw and {id=id,ms=draw.ms or 8000,view=draw.view or {16384,16384}} or id)
  local ok,raw=pcall(host.sql_exec,[[
    INSERT INTO meta(key,value) VALUES(?,json_array(json(?)))
    ON CONFLICT(key) DO UPDATE SET value=json_insert(
      CASE WHEN json_array_length(value)>=128 THEN json_remove(value,'$[0]') ELSE value END,
      '$[#]',json(?))]],json.encode({receipts(session),item,item}))
  local decoded,row=pcall(json.decode,ok and raw or '')
  return decoded and type(row)=='table' and row.ok==true and row.changes==1
end

local function issued(session,id)
  local ok,raw=pcall(host.sql_query,[[
    SELECT op.type AS kind, op.value AS receipt FROM meta, json_each(meta.value) AS op
    WHERE meta.key=? AND CASE WHEN op.type='object' THEN json_extract(op.value,'$.id') ELSE op.value END=? LIMIT 1]],json.encode({receipts(session),id}))
  local decoded,rows=pcall(json.decode,ok and raw or '')
  return decoded and type(rows)=='table' and rows[1]
end

local function call(action,args,session)
  args.session=session
  args.owner='surface:'..session
  local ok,raw=pcall(host.operation,action,json.encode(args))
  if ok then
    local decoded,v=pcall(json.decode,raw)
    if decoded and type(v)=='table' then return v end
  end
  return {error='surface_operation_unavailable'}
end

local function queue(a,session)
  local id=a.op
  local function refuse(error) return {error=error,op=id,effect='none'} end
  local row=issued(session,id)
  if not row or row.kind~='object' then return refuse('surface_not_owned') end
  local ok,r=pcall(json.decode,row.receipt)
  if not ok or type(r)~='table' or r.id~=id or not millis(r.ms,500,60000)
    or not list(r.view,2,2) or not range(r.view[1],64,16384) or not range(r.view[2],64,16384) then
    return refuse('surface_not_owned')
  end
  for _,l in ipairs(a.layers) do
    if check_layer(l,r.view,r.ms) then return refuse('surface_invalid') end
  end
  local state=call('status',{id=id},session)
  if state.error then return refuse(state.error) end
  if state.session~=session or state.operation_id~=id then return refuse('surface_not_owned') end
  -- The supervisor rechecks both deadlines and cancellation atomically with send.
  if state.settled~=false or state.state~='running' or not range(state.elapsed_ms,0,r.ms)
    or state.elapsed_ms>=r.ms or state.overdue or state.remaining_ms==0 then return refuse('surface_closed') end
  local result=call('surface_circles',{id=id,layers=a.layers},session)
  if result.error=='surface_closed' or result.error=='surface_invalid_circles' then return refuse(result.error) end
  if result.error or result.queued~=true or result.operation_id~=id then
    return {op=id,error=result.error or 'surface_delivery_unknown'}
  end
  return {op=id,queued=true}
end

local function observe(id,session,action)
  local state=call('status',{id=id},session)
  if state.error then return {error=state.error,op=id} end
  if state.session~=session or not issued(session,id) then
    return {error='surface_not_owned',op=id}
  end
  if action=='cancel' and not state.settled then
    local result=call('cancel',{id=id},session)
    if result.error then return {error=result.error,op=id} end
    state=call('wait',{id=id,wait_ms=500,tool='surface'},session)
  end
  local page=call('read',{id=id,stream='stdout',limit=8192,offset=0},session)
  if page.error then return {error=page.error,op=id} end
  local report={state='starting'}
  for line in (page.content or ''):gmatch('([^\n]+)\n') do
    local ok,row=pcall(json.decode,line)
    if ok and type(row)=='table' then report=row end
  end
  report.op=id
  report.settled=state.settled==true
  if state.settled and not report.error then
    if state.state=='cancelled' then report.state='cancelled'
    elseif state.ok~=true or (report.state~='finished' and report.state~='inspected') then
      report.error='surface_presenter_failed'
      report.operation_state=state.state
    end
  elseif action=='cancel' and not report.error then
    report.state='cancelling'
  end
  return report
end

function M.call(a,ctx)
  local invalid=M.validate(a)
  if invalid then return {error='surface_invalid',field=invalid,effect='none'} end
  local session=ctx.session_id
  if type(session)~='string' or session=='' then return {error='surface_session_required',effect='none'} end
  if a.target then
    if ctx.role~='master' or ctx.peer_call or ctx.subagent or not ctx.surface_send then
      return {error='surface_client_unavailable',effect='none'}
    end
    return ctx.surface_send(ctx,{view=a.view,ms=a.ms or 8000,layers=a.layers})
  end
  if dofile('lua/core/platform.lua').os()~='linux' then return {error='surface_unsupported_platform',effect='none'} end
  if not host.operation then return {error='surface_operation_unavailable',effect='none'} end
  if a.action=='circles' then return queue(a,session) end
  if a.op then return observe(a.op,session,a.action) end
  -- No shell, path lookup, user Python environment, or desktop files. Only the
  -- fixed presenter sees these process-local GTK settings. No runtime downloads.
  local source=dofile('lua/core/surface_wayland.lua')
  if a.action=='draw' then
    for _,layer in ipairs(a.layers) do
      if layer.kind=='mesh' then
        source=dofile('lua/core/surface_mesh.lua')..source
        break
      end
    end
  end
  local request={program='/usr/bin/env',args={'LD_PRELOAD=libgtk4-layer-shell.so.0',
    'GDK_BACKEND=wayland','GSK_RENDERER=cairo','GTK_A11Y=none','/usr/bin/python3','-I','-B','-c',source},
    cwd='/',stdin=json.encode(a),timeout_seconds=5+math.ceil((a.ms or 8000)/1000),background=false}
  local launched=call(a.action=='draw' and 'surface_start' or 'start',request,session)
  local draw=a.action=='draw' and a
  -- Only an explicit pre-launch refusal permits the original static draw path.
  if draw and launched.error=='unknown_operation_action' and not launched.operation_id then
    draw=nil
    launched=call('start',request,session)
  end
  local id=launched.operation_id
  if not id then return {error=launched.error or 'surface_start_failed'} end
  if not remember(session,id,draw) then
    -- This is the supervisor's fresh launch ID, never a caller-supplied op.
    local stopped=call('cancel',{id=id},session)
    return {error='surface_operation_unavailable',detail='could not record Surface launch',
      op=id,cancel_error=stopped.error}
  end
  -- A launch is not a paint. Never wait out the scene or relaunch on a slow start.
  for _=1,12 do
    local state=call('wait',{id=id,wait_ms=50,tool='surface'},session)
    if state.error or state.settled or (state.output_bytes or 0)>0 then
      local r=observe(id,session,a.action)
      if r.error or r.state~='starting' then return r end
    end
  end
  return observe(id,session,a.action)
end

return M
