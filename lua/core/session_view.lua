-- Explicit bounded inspection; originals remain in memory and are never rewritten.
local json = dofile('lua/vendor/json.lua')
local output = dofile('lua/core/pure.lua')('lua/core/tool_output.lua')
local evidence = dofile('lua/core/evidence_view.lua')
local M = {}

function M.tool_calls(row,task)
  local value={}
  for _,key in ipairs({'id','seq','session_id','role','phase','tool_name','tool_call_id','tool_calls','ok','ms','created_at'}) do value[key]=row[key] end
  if row.role=='tool' then value.content=row.content end
  value.view='tool_calls';value.omitted_fields={'non_tool_prose','reasoning','reasoning_items','trace','images','changes','accounting'}
  value.evidence={tool='session',session_id=row.session_id,message_id=row.id,view='full',byte_offset=1}
  if task then value.evidence={tool='subagent',action='session',id=task.subagent_id,message_id=row.id,view='full',byte_offset=1} end
  return value
end
local function presented(row,args,task)
  if args.view=='tool_calls' then return M.tool_calls(row,task) end
  return args.view=='compact' and evidence.message(row) or row
end
function M.exact(row,args,task)
  local selected=presented(row,args,task)
  if args.byte_offset == nil then
    return {message=selected}
  end
  local maximum=output.MAX_BYTES-2048
  local offset,limit=tonumber(args.byte_offset),tonumber(args.byte_limit) or maximum
  if not offset or offset<1 or offset%1~=0 or limit<4 or limit>maximum or limit%1~=0 then
    return {error='invalid_message_range'}
  end
  local encoded=json.encode(args.view=='tool_calls' and selected or row)
  local version=host.sha256(encoded)
  if offset>#encoded+1 then return {error='message_range_out_of_bounds'} end
  if offset<=#encoded and encoded:byte(offset)>=128 and encoded:byte(offset)<192 then return {error='offset_inside_utf8'} end
  if args.message_version and args.message_version~=version then return {error='message_changed',message_version=version} end
  while true do
    local content,next_offset=output.slice(encoded,offset,limit)
    local page={content=content,encoding=args.view=='tool_calls' and 'tool_calls_message_json' or 'exact_message_json',message_id=row.id,message_version=version,
      next_offset=next_offset,bytes=#encoded,eof=next_offset>#encoded}
    if #json.encode(page)<=output.MAX_BYTES or limit<=4 then return page end
    limit=math.max(4,math.floor(limit*0.75))
  end
end

local function reference(row,sid,id,view)
  local address={session_id=sid,message_id=row.id,byte_offset=1,view=view=='tool_calls' and 'tool_calls' or 'full'}
  if id then address.tool='subagent';address.action='session';address.id=id else address.tool='session' end
  return {id=row.id,seq=row.seq,role=row.role,tool_name=row.tool_name,ok=row.ok,ms=row.ms,
    created_at=row.created_at,failure=evidence.failure(row),
    content='[Oversized message: retrieve the original using evidence.]',omitted=true,evidence=address}
end

local function bounded_rows(rows,sid,args,task,mode)
  local bytes=tonumber(args.byte_limit) or math.min(16000,output.MAX_BYTES-2048)
  if bytes<2048 or bytes>output.MAX_BYTES-2048 or bytes%1~=0 then return {error='invalid_session_byte_limit'} end
  local page={session_id=sid,messages={},view=args.view or 'full',mode=mode,returned=0,
    note='Originals unchanged. Oversized rows have exact-retrieval evidence.'}
  for _,row in ipairs(rows) do
    local item=presented(row,args,task)
    page.messages[#page.messages+1]=item;page.returned=#page.messages
    if #json.encode(page)>bytes then
      page.messages[#page.messages]=reference(row,sid,task and (args.id or task.subagent_id),args.view)
      if #json.encode(page)>bytes then return {error='session_batch_budget_too_small',requested=#rows} end
    end
  end
  return page
end

-- THE STATE VIEW (session-control A2, Victor 16/12): what another session needs to decide whether to take this one
-- over, in one read and without its transcript - the notes, the pending wakes and ops, the children, the last
-- run, the hold, the unread inbox, and one `next:` line. Read-only; every fact is its owner's answer (selfloop,
-- handle_wake, memory, session_inbox), and a fact that could not be read says so instead of reading as empty.
local HEAD=160
local function head(text,limit)
  text=tostring(text or ''):gsub('%s+',' ')
  limit=limit or HEAD
  if #text<=limit then return text end
  local cut=limit
  while cut>0 and (text:byte(cut+1) or 0)>=0x80 and (text:byte(cut+1) or 0)<0xC0 do cut=cut-1 end
  return text:sub(1,cut)..'...'
end
local function read(fn,...)
  local ok,value=pcall(fn,...)
  if ok then return value end
  return nil,tostring(value)
end
function M.state(memory,sid)
  local session=memory.session(sid)
  if not session then return {error='unknown_session',session_id=sid} end
  local selfloop=dofile('lua/core/selfloop.lua')
  local now=tonumber(host.now()) or 0
  local out={session_id=sid,view='state',title=session.title,unreadable={}}
  local function failed(name,why) out.unreadable[#out.unreadable+1]=name..': '..tostring(why) end
  local notes,why=read(selfloop.notes_fact,sid)
  if notes then out.notes=notes else failed('notes',why) end
  local wakes;wakes,why=read(selfloop.pending_wakes,sid,20)
  if wakes then out.wakes=wakes else failed('wakes',why) end
  local ops;ops,why=read(function() return dofile('lua/core/handle_wake.lua').pending_for(sid) end)
  if ops then
    out.ops={}
    for _,op in ipairs(ops) do out.ops[#out.ops+1]={op=op.op,tool=op.tool,state=op.state,age_s=op.age_s} end
  else failed('ops',why) end
  local children;children,why=read(memory.children_of,sid,{limit=24})
  if children then
    out.children={}
    for _,child in ipairs(children) do
      local row=memory.session(child.session_id) or {}
      out.children[#out.children+1]={subagent_id=child.id,session_id=child.session_id,title=row.title,state=child.state}
    end
  else failed('children',why) end
  local last;last,why=read(function()
    local raw=host.sql_query("SELECT content, ok, created_at FROM messages WHERE session_id=? AND role='assistant' ORDER BY seq DESC LIMIT 1",json.encode({sid}))
    local rows=type(raw)=='string' and json.decode(raw) or raw
    return type(rows)=='table' and rows[1] or false
  end)
  if last then
    local text=tostring(last.content or '')
    local outcome=(tonumber(last.ok)==0 or last.ok==false) and (text:find('run_cancelled',1,true) and 'cancelled' or 'failed') or 'answered'
    out.last_run={outcome=outcome,ended_at=tonumber(last.created_at),answer=head(text)}
  elseif last==nil then failed('last_run',why) end
  local hold;hold,why=read(selfloop.hold,sid)
  if hold then out.hold={kind=hold.kind,by=hold.by,reason=hold.reason,since=hold.since}
  elseif why then failed('hold',why) end
  local unread,notes_waiting=dofile('lua/core/session_inbox.lua').waiting(sid)
  out.inbox_unread=unread;out.inbox_notes=notes_waiting
  local running=0
  for _,child in ipairs(out.children or {}) do
    if child.state=='running' or child.state=='queued' then running=running+1 end
  end
  local driving=#(out.wakes or {})>0 or #(out.ops or {})>0
  if out.hold and out.hold.kind=='park' then
    out.next='parked'..((out.hold.by or '')~='' and (' by '..out.hold.by) or '')..': a user message, wa chat --resume '..sid..' or session_handover lifts it'
  elseif out.hold and out.hold.kind=='end' then
    out.next='ended: wa session release '..sid..' opens it again'
  elseif out.hold then
    out.next='held by an interrupted run: a user message resumes it'
  elseif out.notes and out.notes.waiting_on_operator then
    out.next='waits on the operator: send it a message'
  elseif driving then
    out.next='has pending '..(#(out.wakes or {})>0 and 'wakes' or 'ops')..' and is driving work: session_handover to take it over'
  elseif running>0 then
    out.next='drives '..running..' running subagent(s): session_handover takes over its schedule, not the children'
  else
    out.next='idle: a message starts its next turn'
  end
  if #out.unreadable==0 then out.unreadable=nil end
  out.at=now
  return out
end

-- The same facts as lines, for `wa session status <id>` (lua/core/session_park.lua).
function M.state_lines(state)
  local lines={}
  if type(state)~='table' or state.error then return lines end
  local function when(t) return t and os.date('%Y-%m-%d %H:%M',math.floor(t)) or '?' end
  local notes=state.notes or {}
  lines[#lines+1]='  notes: '..(tostring(notes.text or '')=='' and 'none' or (#notes.text..' bytes, updated '..when(notes.updated_at)
    ..(notes.waiting_on_operator and ', waiting on the operator' or '')..': '..head(notes.text,100)))
  for _,wake in ipairs(state.wakes or {}) do
    lines[#lines+1]='  wake '..tostring(wake.id)..' due '..(wake.due_at and when(wake.due_at) or 'on event')..': '..head(wake.prompt~='' and wake.prompt or wake.reason,80)
  end
  for _,op in ipairs(state.ops or {}) do
    lines[#lines+1]='  op '..tostring(op.op)..' ('..tostring(op.tool)..', '..tostring(op.state)..', '..tostring(op.age_s)..'s)'
  end
  for _,child in ipairs(state.children or {}) do
    lines[#lines+1]='  child '..tostring(child.subagent_id)..' '..tostring(child.state)..(child.title and (': '..head(child.title,60)) or '')
  end
  if state.last_run then
    lines[#lines+1]='  last run: '..state.last_run.outcome..' at '..when(state.last_run.ended_at)..': '..head(state.last_run.answer,100)
  end
  if state.hold then
    lines[#lines+1]='  hold: '..tostring(state.hold.kind)..((state.hold.by or '')~='' and (' by '..state.hold.by) or '')
      ..' since '..when(state.hold.since)..((state.hold.reason or '')~='' and (' ('..state.hold.reason..')') or '')
  end
  lines[#lines+1]='  inbox: '..tostring(state.inbox_unread or 0)..' unread'
  for _,line in ipairs(state.unreadable or {}) do lines[#lines+1]='  unreadable '..line end
  lines[#lines+1]='  next: '..tostring(state.next)
  return lines
end

function M.get(memory,sid,args,task)
  args=args or {}
  if args.view~=nil and args.view~='full' and args.view~='compact' and args.view~='tool_calls' then return {error='invalid_view'} end
  local modes=(args.message_id and 1 or 0)+(args.message_ids and 1 or 0)+(args.around_seq~=nil and 1 or 0)
  if modes>1 or (modes>0 and (args.before_seq~=nil or args.after_seq~=nil)) or
      ((args.message_ids or args.around_seq~=nil) and (args.byte_offset~=nil or args.message_version~=nil)) then return {error='session_cursor_conflict'} end
  if args.around_seq==nil and (args.before~=nil or args.after~=nil) then return {error='session_window_anchor_required'} end
  if args.message_ids then
    local ids=args.message_ids
    if type(ids)~='table' or #ids<1 or #ids>20 then return {error='invalid_message_ids'} end
    for key,id in pairs(ids) do
      if type(key)~='number' or key%1~=0 or key<1 or key>#ids or type(id)~='string' then return {error='invalid_message_ids'} end
    end
    local rows,seen={},{}
    for _,id in ipairs(ids) do
      if seen[id] then return {error='duplicate_message_id'} end
      seen[id]=true
      local row=memory.message(id,{view=args.view})
      if not row or row.session_id~=sid then return {error='unknown_message'} end
      rows[#rows+1]=row
    end
    table.sort(rows,function(a,b)return a.seq<b.seq end)
    return bounded_rows(rows,sid,args,task,'batch')
  end
  if args.around_seq~=nil then
    local seq,before,after=tonumber(args.around_seq),args.before or 2,args.after or 2
    if not seq or seq<1 or seq%1~=0 or type(before)~='number' or before<0 or before>20 or before%1~=0 or type(after)~='number' or after<0 or after>20 or after%1~=0 then return {error='invalid_session_window'} end
    local rows=memory.session_messages(sid,{around_seq=seq,before=before,after=after,view=args.view})
    local found=false;for _,row in ipairs(rows) do if row.seq==seq then found=true end end
    if not found then return {error='unknown_message'} end
    local page=bounded_rows(rows,sid,args,task,'around')
    if not page.error then
      page.around_seq=seq
      local bounds=memory.session_message_bounds(sid)
      local first,last=rows[1].seq,rows[#rows].seq
      page.has_more_before=first>bounds.first_seq;page.has_more_after=last<bounds.last_seq
      page.next_before_seq=page.has_more_before and first or nil
      page.next_after_seq=page.has_more_after and last or nil
      -- Include cursor overhead in the same encoded bound.
      if #json.encode(page)>(args.byte_limit or math.min(16000,output.MAX_BYTES-2048)) then return {error='session_batch_budget_too_small',requested=#rows} end
    end
    return page
  end
  if args.message_id then
    local row=memory.message(args.message_id,{view=args.view})
    if not row or row.session_id~=sid then return {error='unknown_message'} end
    return M.exact(row,args,task)
  end
  local limit=tonumber(args.limit) or 8
  local bytes=tonumber(args.byte_limit) or math.min(16000,output.MAX_BYTES-2048)
  if limit<1 or limit>1000 or limit%1~=0 then return {error='invalid_session_page_limit'} end
  if bytes<1024 or bytes>output.MAX_BYTES-2048 or bytes%1~=0 then return {error='invalid_session_byte_limit'} end
  if args.before_seq~=nil and args.after_seq~=nil then return {error='session_cursor_conflict'} end
  local before,after=tonumber(args.before_seq),tonumber(args.after_seq)
  if (args.before_seq~=nil and (not before or before<1 or before%1~=0)) or
     (args.after_seq~=nil and (not after or after<0 or after%1~=0)) then return {error='invalid_session_cursor'} end
  local bounds=memory.session_message_bounds(sid)
  local rows=memory.session_messages(sid,{limit=limit,before_seq=before,after_seq=after,forward_after_seq=after~=nil,view=args.view})
  local page={session_id=sid,messages={},view=args.view or 'full',returned=0,
    steering=task and dofile('lua/core/steering.lua').view(sid) or nil,
    note='Bounded inspection only; original transcript unchanged. Oversized rows have exact-retrieval evidence.'}
  if task then page.task={subagent_id=task.subagent_id,session_id=sid,state=task.state,settled=task.settled,
    profile=task.profile,model=task.model,reasoning=task.reasoning} end
  if page.steering then
    while #page.steering>0 and #json.encode(page)>math.floor(bytes/2) do
      table.remove(page.steering);page.steering_more=true
    end
  end
  local function frame()
    local first=page.messages[1] and page.messages[1].seq
    local last=page.messages[#page.messages] and page.messages[#page.messages].seq
    page.returned=#page.messages
    page.has_more_before=first~=nil and bounds.first_seq~=nil and first>bounds.first_seq or false
    page.has_more_after=last~=nil and bounds.last_seq~=nil and last<bounds.last_seq or false
    page.next_before_seq=page.has_more_before and first or nil
    page.next_after_seq=page.has_more_after and last or nil
  end
  -- Latest/backward pages choose nearest rows first but always return chronological order.
  for n=1,#rows do
    local row=rows[after~=nil and n or (#rows-n+1)]
    local item=presented(row,args,task)
    local position=after~=nil and (#page.messages+1) or 1
    table.insert(page.messages,position,item);frame()
    if #json.encode(page)>bytes then
      page.messages[position]=reference(row,sid,task and (args.id or task.subagent_id),args.view);frame()
      if #json.encode(page)>bytes then
        table.remove(page.messages,position);frame()
        if #page.messages==0 then return {error='session_page_budget_too_small',minimum_bytes=2048} end
        break
      end
    end
  end
  frame()
  return page
end
return M
