local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua')
memory.setup()
local view=dofile('lua/core/session_view.lua')
local sid=memory.start_session('','bounded',{user_id='owner'})
for i=1,24 do memory.append_turn(sid,{role='user',content=i==23 and string.rep('é\\"',30000) or ('row '..i)}) end
local task={subagent_id='child',session_id=sid,state='completed',settled=true}
local function page(args)
  local p=view.get(memory,sid,args,task)
  assert(not p.error,json.encode(p))
  assert(#json.encode(p)<=(args.byte_limit or 16000),'encoded page bound')
  for i=2,#p.messages do assert(p.messages[i].seq>p.messages[i-1].seq,'chronological order') end
  return p
end
local p=page({limit=8,byte_limit=2048})
assert(p.messages[#p.messages].seq==24 and p.next_before_seq,'latest page keeps newest row and cursor')
local seen={}
repeat
  for _,row in ipairs(p.messages) do assert(not seen[row.seq],'no duplicate');seen[row.seq]=true end
  if not p.next_before_seq then break end
  p=page({before_seq=p.next_before_seq,limit=8,byte_limit=2048})
until false
for i=1,24 do assert(seen[i],'backward cursor skipped '..i) end
local after=0;seen={}
repeat
  p=page({after_seq=after,limit=5,byte_limit=2048})
  for _,row in ipairs(p.messages) do assert(row.seq==after+1,'forward cursor skipped');after=row.seq;seen[after]=true end
  if not p.has_more_after then break end
until false
assert(after==24,'forward traversal complete')
p=page({before_seq=24,limit=1,byte_limit=2048})
local ref=p.messages[1].evidence
assert(ref and ref.message_id and ref.tool=='subagent','exact child evidence pointer')
local parts,offset,version={},1,nil
repeat
  local r=view.get(memory,sid,{message_id=ref.message_id,byte_offset=offset,message_version=version,byte_limit=2048},task)
  assert(not r.error and r.next_offset>offset,'exact page advances')
  parts[#parts+1]=r.content;offset=r.next_offset;version=r.message_version
  if r.eof then break end
until false
assert(table.concat(parts)==json.encode(memory.message(ref.message_id)),'byte exact recovery')
assert(memory.message_count(sid)==24,'no transcript modification')
assert(view.get(memory,sid,{after_seq='bad'},task).error=='invalid_session_cursor')
assert(view.get(memory,sid,{after_seq=0,before_seq=3},task).error=='session_cursor_conflict')
assert(view.get(memory,'other',{message_id=ref.message_id},task).error=='unknown_message')
-- Regression: an enormous compact failure used to lose its entire trace when
-- replaced by the oversized envelope (observed production seq829).
local failure_sid=memory.start_session('','failure-envelope',{user_id='owner'})
local trace={}
for n=1,60 do trace[#trace+1]={kind='model_call',model='fixture',ms=1000,ok=true,round=n}end
trace[#trace+1]={kind='model_call',model='fixture',ms=111236,ok=false,error='UND_ERR_SOCKET: other side closed'}
memory.append_turn(failure_sid,{role='assistant',content=string.rep('large output',3000),ok=false,trace=trace})
local failed_id=memory.session_messages(failure_sid,{limit=1})[1].id
local original=json.encode(memory.message(failed_id))
for _,mode in ipairs({'compact','full'})do
 local preview=view.get(memory,failure_sid,{limit=1,byte_limit=2048,view=mode})
 assert(not preview.error and #json.encode(preview)<=2048,'failure page bound')
 local failed=preview.messages[1]
 assert(failed.omitted and failed.ok==0 and failed.failure and failed.failure.error=='UND_ERR_SOCKET: other side closed','oversized row retains exact failure')
 assert(failed.failure.ms==111236 and failed.failure.model=='fixture' and failed.failure.scope=='last_failed_span_excerpt','failure timing and scope')
 assert(failed.evidence.message_id==failed_id and failed.evidence.byte_offset==1,'full original address retained')
end
local large_error=string.rep('é\\"',1000)
local ev=dofile('lua/core/evidence_view.lua').failure({trace={{ok=false,error=large_error}}})
assert(ev.error_truncated and ev.error_bytes==#large_error and utf8.len(ev.error),'long errors are explicit UTF8 excerpts')
assert(json.encode(memory.message(failed_id))==original,'original trace/content unchanged')
local steering=dofile('lua/core/steering.lua');steering.begin('owner',sid,'view-test')
for i=1,32 do steering.control({session_id=sid,text='private text',idempotency_key='view-'..i},{user_id='owner'})end
local bounded=page({limit=8,byte_limit=2048})
assert(bounded.steering_more and #bounded.steering<32 and bounded.messages[1],'pending metadata keeps encoded session budget and messages, omission explicit')
assert(not json.encode(bounded.steering):find('private text',1,true),'queued view does not duplicate text')
-- The request in the middle of a long tool run belongs on the first dialogue
-- page. A short answer with opaque metadata is NOT a long answer.
local long=memory.start_session('','chat',{user_id='owner'})
local question,answer=host.uuid(),host.uuid()
memory.transaction(function()
  for i=1,1478 do
    local r={role='tool',tool_name='bash',content='irrelevant tool result'}
    if i==1 then r={role='user',phase='session_update',content='[session update] Automated node state'}
    elseif i==581 then r={id=question,role='user',content='Can you check the result?',images={'fixture'}}
    elseif i==600 then r={role='assistant',phase='commentary',content='checking'}
    elseif i==700 then r={role='assistant',tool_calls={{id='call'}},content='looking up'}
    elseif i==780 then r={role='user',content='[self-wake · task]\nDo the task'}
    elseif i==1478 then r={id=answer,role='assistant',content='A short final report.',reasoning_items=string.rep('x',84000),
      trace={{kind='model_call',ok=true,model='actual'},{kind='model_call',ok=false,model='failed'}}} end
    memory.append_turn(long,r)
  end
end)
local before=json.encode(memory.message(answer))
local dialogue=view.get(memory,long,{view='dialogue',byte_limit=2048})
assert(#json.encode(dialogue)<=2048 and dialogue.returned==2 and not dialogue.has_more_before and not dialogue.has_more_after)
assert(dialogue.messages[1].seq==581 and dialogue.messages[1].image_count==1 and dialogue.messages[1].at_local)
assert(dialogue.messages[2].content=='A short final report.' and dialogue.messages[2].model=='actual')
assert(not dialogue.messages[2].content_truncated and dialogue.messages[2].evidence.message_id==answer)
local projected=memory.session_messages(long,{view='dialogue',limit=1})[1]
assert(not projected.trace and not projected.reasoning_items and not projected.tool_calls and not projected.images)
local fallback=view.get(memory,long,{limit=1,byte_limit=2048}).messages[1]
assert(fallback.omitted and not fallback.content_truncated and fallback.content=='A short final report.')
local operators=view.get(memory,long,{view='operator',after_seq=0,limit=1})
assert(operators.returned==1 and operators.messages[1].seq==581 and not operators.has_more_after)
assert(view.get(memory,long,{view='operator',message_id=answer}).error=='unknown_message')
assert(view.get(memory,long,{view='dialogue',around_seq=600}).error=='unknown_message')
local anchored=view.get(memory,long,{view='dialogue',around_seq=581,before=0,after=1})
assert(anchored.returned==2 and anchored.messages[2].id==answer,'neighbours selected after filtering')
local first=view.get(memory,long,{view='dialogue',after_seq=0,limit=1})
local last=view.get(memory,long,{view='dialogue',after_seq=first.next_after_seq,limit=1})
assert(first.next_after_seq==581 and last.messages[1].seq==1478 and last.next_before_seq==1478 and not last.next_after_seq)
local tight=view.get(memory,long,{around_seq=581,before=20,after=20,byte_limit=2048})
assert(tight.returned>0 and tight.returned<41 and tight.requested==41 and #json.encode(tight)<=2048)
assert(tight.next_before_seq<=581 and tight.next_after_seq>=581 and tight.messages[582-tight.next_before_seq].id==question)
assert(json.encode(memory.message(answer))==before,'dialogue did not change the stored reply')
local huge=page({view='dialogue',before_seq=24,limit=1,byte_limit=1024}).messages[1]
assert(huge.omitted and huge.content_truncated and huge.content_bytes==120000 and utf8.len(huge.content)>0)
assert(huge.evidence.tool=='subagent' and huge.evidence.view=='full' and huge.evidence.id=='child')
local chunk=view.get(memory,long,{view='dialogue',message_id=answer,byte_offset=1,byte_limit=64})
assert(chunk.encoding=='dialogue_message_json' and chunk.next_offset>1)
assert(view.get(memory,long,{message_id=answer,byte_offset=1,message_version=chunk.message_version}).error=='message_changed')
local ids={};for _,r in ipairs(memory.session_messages(sid,{limit=20})) do table.insert(ids,1,r.id) end
local next_seq=5
repeat
  local batch=page({message_ids=ids,byte_limit=2048})
  assert(batch.returned>0 and batch.requested==#ids)
  for _,row in ipairs(batch.messages) do assert(row.seq==next_seq);next_seq=next_seq+1 end
  ids=batch.remaining_message_ids
until not ids
assert(next_seq==25,'continued batch has neither holes nor duplicates')
print('session view ok')
