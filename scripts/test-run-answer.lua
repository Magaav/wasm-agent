-- WHAT A RUN SCRIPT ANSWERS (mission run-never-answers-undefined, Victor 03/12).
--
-- The operator's screenshot: a script that ended in `console.log((r.stdout||r.output||"")+...)` with no
-- `return` drew `✓ remote · 3.8s` and then ONE row, `undefined`. Two things were true at once and each
-- has its own rows here:
--   * the block drew the script's VALUE and never what it PRINTED (row 1);
--   * the guest reports a script with no `return` as the literal word `undefined`, which reached both the
--     model's view and the screen as if it were an answer (rows 2, 3, 4);
--   * and a field the script guessed off a result that does not have it was silent, so the model spent
--     the next round guessing (rows 6, 7 - the recorded shape, on the answer, in the same round).
--
-- Rows 1-5, 8 and 9 are pure: they build the result object the loop produces and ask the two readers
-- (the model's view and the block) the same question. Row 6 and 7 use the node's own sandbox, because
-- "what the script SAW" is the guest's answer and cannot be fabricated; they skip by name on a build
-- without one, exactly as the other code-mode rows do.
local json=dofile('lua/vendor/json.lua')
local getenv=host.getenv
host.getenv=function(k) if k=='WASM_AGENT_CODEMODE' then return 'native' end return getenv(k) end
local memory=dofile('lua/core/memory.lua');memory.setup()
local tools=dofile('lua/core/tools.lua')
local output=dofile('lua/core/tool_output.lua')
local block=dofile('lua/core/codemode_block.lua')
local run_answer=dofile('lua/core/run_answer.lua')
local checks, skips = 0, 0
local function check(value,label)assert(value,label);checks=checks+1 end

-- One result as lua/core/codemode.lua builds it (the fields both readers use).
local function result(fields)
  local r={ok=true,backend='rust-wasmtime-quickjs-wasi',context_policy='only script output is model-facing; complete nested originals are retained by hash',items={},calls={},attempts={},unexecuted={}}
  for key,value in pairs(fields or {}) do r[key]=value end
  return r
end
local function model_view(r) return output.project('run',r) end

-- The view must not turn a JSON null into a hole, shorten an array, or silently drop a key.
-- Check the text, not a second ordinary Lua decode (which would lose the same values).
for _, value in ipairs({'[null,2]', '[1,null,3]', '[1,null]', '[null,null]',
    '{"a":null,"b":[{},[],false,null]}', 'null', 'false', '{}', '[]'}) do
  local shown=model_view(result({value=value}))
  check(shown:match('\n\n(.*)$')==value,'exact return shape: '..value..' in '..shown)
  check(json.encode(output.parse_view(shown).returned)==value,'transcript return shape: '..value)
  check(run_answer.value_text(value)==value,'shared answer shape: '..value)
end
local mixed=model_view(result({value='[null,{"state":"pending","op":"op-x","next":"resume","log_path":"omit"},null]'}))
check(mixed:find('[null,{',1,true) and mixed:find('},null]',1,true) and not mixed:find('log_path',1,true),
  'typed return values keep pending-handle filtering')
local failed_view=model_view(result({ok=false,error='example',summary='bash 500',value='{"field":null}'}))
check(failed_view:find('"returned":{"field":null}',1,true),'structured failures also retain nulls')

local function screen_rows(r)
  local model=block.new({code='...'},0)
  block.finish(model,r,1)
  local opts={encode=json.encode,clip=function(text) return text end,elapsed=function() return '' end}
  local rows=block.result_rows(model,80,opts)
  local texts={}
  for index=1,#rows do texts[index]=tostring(rows[index]) end
  return texts, model
end
local function has(text,needle) return type(text)=='string' and text:find(needle,1,true)~=nil end

local typed_rows=screen_rows(result{value='[null,{},1,null]'})
check(table.concat(typed_rows,''):gsub('%s','')=='[null,{},1,null]','CLI preserves nulls and empty objects')

-- 1. A SCRIPT THAT ONLY PRINTS ANSWERS WHAT IT PRINTED - on the model's view and on the screen.
local printed=result{items={{type='text',console=true,text='REMOTE-STDOUT\n[tail]'}},value='undefined'}
local view=model_view(printed)
check(has(view,'REMOTE-STDOUT') and has(view,'[tail]'),'the model reads what the script printed: '..tostring(view))
check(not has(view,'undefined'),'the model view never carries the guest\'s word: '..tostring(view))
local rows, model = screen_rows(printed)
check(#rows>=2 and rows[1]=='REMOTE-STDOUT' and rows[2]=='[tail]','the block draws the printed lines in order: '..table.concat(rows,'|'))
check(not has(table.concat(rows,'\n'),'undefined'),'the block never draws the guest\'s word: '..table.concat(rows,'|'))
check(block.result_text_of(model)=='REMOTE-STDOUT\n[tail]','the press/char count is the same text: '..tostring(block.result_text_of(model)))

-- 2. RETURNED AND LOGGED: BOTH, PRINTED FIRST (the order the script said them in).
local both=result{items={{type='text',console=true,text='printed'}},value='7'}
view=model_view(both)
check(view:match('\n\nprinted\n7$')~=nil,'the model reads the print then the value: '..tostring(view))
rows=screen_rows(both)
check(#rows==2 and rows[1]=='printed' and rows[2]=='7','the block draws the print then the value: '..table.concat(rows,'|'))

-- 3. NEITHER: ONE SENTENCE, never the word, and the same sentence on the screen and in the model view.
local silent=result{value='undefined'}
view=model_view(silent)
check(view:match('\n\n'..run_answer.NOTHING:gsub('(%p)','%%%1')..'$')~=nil,'the model reads the sentence: '..tostring(view))
rows=screen_rows(silent)
check(#rows==1 and rows[1]==run_answer.NOTHING,'the block reads the sentence: '..table.concat(rows,'|'))
check(not has(view,'undefined') and not has(table.concat(rows,'\n'),'undefined'),'no reader is told the word')

-- A large read must not bury the other file. The preview is explicitly partial and
-- points into the returned section, NOT into the original escaped script envelope.
do
  local a,b=string.rep('é\n"',7200),string.rep('中\\',6400)
  local reads={{name='read'},{name='bash',read_only=true},{name='read'}}
  local function view(data,calls)
    return model_view(result{value=json.encode(data),calls=calls or reads})
  end
  local function recover(page)
    check(page.partial and page.next.offset==#page.preview+1 and utf8.len(page.preview),'valid preview cursor')
    local text,at=page.preview,page.next.offset
    while at<=page.bytes do
      local reply=output.read(page.next.sha256,at,4000)
      check(reply.next_offset>at and utf8.len(reply.content),'page makes progress')
      text,at=text..reply.content,reply.next_offset
    end
    return text
  end
  local shown=view({a,b,'late answer'})
  check(#shown<=13*1024 and has(shown,'late answer') and has(shown,'tools.tool_result'),
    'all three sections share the read budget: '..#shown)
  local parts=json.decode(shown:match('\n\n(.*)$')).sections
  check(recover(parts[1])==a and recover(parts[2])==b and parts[3]=='late answer','exact independent pages')
  local obj=json.decode(view({first={path='one',content=a},last='warning'}):match('\n\n(.*)$')).sections
  check(obj.last=='warning' and obj.first.format=='json' and json.decode(recover(obj.first)).content==a,
    'named sections and structured reads recover')
  local joined=json.decode(view(a..b):match('\n\n(.*)$'))
  check(recover(joined.sections[1])==a..b,'joined text has a usable cursor too')
  local short_budget=output.MAX_BYTES
  output.MAX_BYTES=4096
  local bounded=view({a,b,'last'})
  output.MAX_BYTES=short_budget
  check(#bounded<=4096 and has(bounded,'last') and has(bounded,'partial'),'configured smaller budget wins')
  check(not has(view({'a','b'}),'partial'),'short bundles are untouched')
  for _,call in ipairs({{name='write'},{name='bash'},{name='tool_result'},{name='read',pending={op='p'}}}) do
    check(not has(view({a,b},{{name='read'},call}),'"sections"'),'no new cut for '..call.name)
  end
end

-- 4. A RETURNED VALUE ALONE IS STILL ITSELF (the shape the lean view has always carried), and an
--    OBJECT answers compact JSON, exactly as before this mission.
local returned=result{value='"x"'}
check(model_view(returned):match('\n\nx$')~=nil,'a text value is its own text: '..tostring(model_view(returned)))
rows=screen_rows(returned)
check(#rows==1 and rows[1]=='x','the block draws it as its own text')
local object=result{value='{"count":2,"first":"chat.lua"}'}
local object_view=model_view(object)
check(has(object_view,'"count":2') and has(object_view,'"first":"chat.lua"'),'an object value is compact JSON: '..tostring(object_view))
check(#screen_rows(object)>0 and has(table.concat(screen_rows(object),'\n'),'count'),'the block draws the object')

-- 5. A FAILED SCRIPT KEEPS ITS STRUCTURED ERROR (the plain form is for a healthy answer), and the
--    printed text of a failed script is still in its view - it may be the only clue.
local failed=result{ok=false,error='boom',items={{type='text',console=true,text='before the throw'}},value='undefined'}
view=model_view(failed)
check(has(view,'boom'),'a failure still says why: '..tostring(view))
check(not has(view,'"undefined"'),'the failed view does not carry the word as a value: '..tostring(view))
check(has(view,'before the throw'),'what it printed before failing is kept: '..tostring(view))

-- 6. A SILENT SCRIPT THAT MADE CALLS NAMES THE FIELDS ITS RESULTS HAD, in the same round - the rule that
--    a guessed field is not silent. The loop keeps each call's shape in its own state (lua/core/codemode.lua)
--    and the result carries them as DATA only when its answer is empty (run_answer.attach_shapes, Fable 03/12).
local shapes={'{code,ok,operation_id,stderr,stdout}','{code,ok,operation_id,stderr,stdout}','{code,node,ok,stderr,stdout}'}
local function three_calls()
  return {{id=1,name='bash',ok=true,evidence={sha256=('a'):rep(64),bytes=10}},
    {id=2,name='bash',ok=true,evidence={sha256=('b'):rep(64),bytes=11}},
    {id=3,name='remote',ok=true,evidence={sha256=('c'):rep(64),bytes=12}}}
end
-- A SCRIPT THAT SAID SOMETHING IS NOT TOUCHED: its whole result encodes to the same bytes with or without shapes.
local spoke=result{value='7'}; spoke.calls=three_calls()
local spoke_bytes=json.encode(spoke)
run_answer.attach_shapes(spoke,shapes)
check(spoke.call_shapes==nil and json.encode(spoke)==spoke_bytes,'a script that returned a value carries no call_shapes: '..json.encode(spoke))
local said=result{value='undefined',items={{type='text',text='hi'}}}; said.calls=three_calls()
local said_bytes=json.encode(said)
run_answer.attach_shapes(said,shapes)
check(said.call_shapes==nil and json.encode(said)==said_bytes,'a script that printed carries no call_shapes either')
-- THE EMPTY ANSWER CARRIES THEM, beside calls[] and never inside: calls[] encode to the same bytes.
local shaped=result{value='undefined'}
shaped.calls=three_calls()
local calls_bytes=json.encode(shaped.calls)
run_answer.attach_shapes(shaped,shapes)
check(type(shaped.call_shapes)=='table' and #shaped.call_shapes==2,'an empty answer carries one shape per different tool: '..json.encode(shaped.call_shapes or {}))
check(json.encode(shaped.calls)==calls_bytes and shaped.calls[1].shape==nil,'calls[] bytes are unchanged by the shapes: '..json.encode(shaped.calls))
shaped.summary='bash 200 and remote 200'
local shaped_view=model_view(shaped)
check(has(shaped_view,'calls: ') and has(shaped_view,'bash 200'),'a script with calls keeps its header: '..tostring(shaped_view))
check(has(shaped_view,run_answer.NOTHING) and has(shaped_view,'fields: bash '),'a silent script with calls names the fields: '..tostring(shaped_view))
check(has(shaped_view,'stdout') and select(2,shaped_view:gsub('fields: bash',''))==1,'the field it needed is named, once per tool: '..tostring(shaped_view))
check(not has(shaped_view,'undefined'),'and no reader is told the word: '..tostring(shaped_view))
check(not has(shaped_view,'call_shapes'),'call_shapes is never a field of the view: '..tostring(shaped_view))
-- THE SAME LINE FROM A FRESH PROCESS: the stored result read back (encode -> decode, no state carried) and
-- projected by a fresh load of both readers answers the same fields line.
local fresh_output=dofile('lua/core/tool_output.lua')
local fresh_view=fresh_output.project('run',json.decode(json.encode(shaped)))
local function fields_of(view) return view:match('fields: [^\n]*') end
check(fields_of(fresh_view)~=nil and fields_of(fresh_view)==fields_of(shaped_view),'a fresh process projects the same fields line: '..tostring(fresh_view))
-- AND THROUGH context_view's RE-PROJECTION (lua/core/tool_output.lua context_view): a stored row over
-- MAX_BYTES is re-projected from its full_result file, and the line comes back from that file.
local full_ref=output.store(json.encode(shaped))
local stored_row=json.encode({full_result={sha256=full_ref.sha256},pad=('x'):rep(output.MAX_BYTES+1)})
local reprojected=fresh_output.context_view('run',stored_row)
check(fields_of(reprojected)~=nil and fields_of(reprojected)==fields_of(shaped_view),'context_view re-projection names the same fields: '..tostring(reprojected):sub(1,400))
local parsed=output.parse_view(shaped_view)
check(type(parsed)=='table' and type(parsed.returned)=='string' and parsed.returned:find(run_answer.NOTHING,1,true)~=nil,'the stored view reads back the sentence: '..tostring(shaped_view))
check(type(parsed.calls)=='table' and #parsed.calls==3,'and its three call references read back')
-- 7. ONE OWNER: the sentence, the printed part and the value are asked of lua/core/run_answer.lua by
--    both readers, so neither can drift. A second copy of the wording anywhere is the bug.
check(run_answer.printed(printed)=='REMOTE-STDOUT\n[tail]','printed() answers the items in order')
check(run_answer.returned(silent)==nil,'the guest\'s word for no value is absence')
check(run_answer.answer(both).text=='printed\n7','answer() composes print then value')
check(run_answer.answer(silent).empty==true and run_answer.answer(silent).text==run_answer.NOTHING,'answer() answers the sentence')
check(run_answer.answer(shaped).text==run_answer.NOTHING..'\nfields: bash \226\134\146 {code,ok,operation_id,stderr,stdout} \194\183 remote \226\134\146 {code,node,ok,stderr,stdout}','answer() names the fields a silent script calls carried: '..tostring(run_answer.answer(shaped).text))
check(run_answer.shape_of({a=1})=='{a}','shape_of renders keys only: '..tostring(run_answer.shape_of({a=1})))
check(run_answer.shape_of('string')==nil,'a scalar answer has no fields to name')
local wide={stdout='x',stderr='',code=0,ok=true,node='n',operation_id='o',timeout_ms=1,stdout_bytes=1,stderr_bytes=0,a=1,b=2,c=3,d=4,e=5,f=6,g=7,h=8,i=9,j=10,k=11,l=12,m=13,n=14}
check(run_answer.shape_of(wide):find('stdout',1,true)~=nil,'a wide envelope still names its fields: '..tostring(run_answer.shape_of(wide)))
check(run_answer.answer(printed).text=='REMOTE-STDOUT\n[tail]','answer() is the printed text when nothing is returned')
check(run_answer.answer(failed).text=='before the throw','a failed script answers what it printed')

-- 8. OLDER TRANSCRIPTS: a result with no `value` key at all (a script that returned nothing on a build
--    that never sent the word) answers the sentence too, never an empty body.
local bare=result{items={}}
check(model_view(bare):match('\n\n'..run_answer.NOTHING:gsub('(%p)','%%%1')..'$')~=nil,'a missing value is the sentence: '..tostring(model_view(bare)))

-- 9. THE SCREENSHOT ITSELF, end to end on the node's own sandbox: a script that prints a command's
--    stdout and returns nothing answers that stdout, and the answer names the fields the call HAD
--    (the row the mission asks for: tools.remote bash's documented fields carry the command's stdout).
if type(host.quickjs)=='function' and tools.dispatch(memory,'run',{code='return 1;'},'master',{session_id=memory.start_session('','run-answer',{user_id='master'}),user_id='master',role='master'}).ok then
  local sid=memory.start_session('','run-answer',{user_id='master'})
  local ctx={session_id=sid,user_id='master',role='master'}
  local live=tools.dispatch(memory,'run',{code='const r=await tools.bash({command:"echo REMOTE-STDOUT"}); console.log((r.stdout||r.output||"")+"[tail]");'},'master',ctx)
  check(live.ok==true,'the live script ran: '..tostring(live.error))
  view=model_view(live)
  check(has(view,'REMOTE-STDOUT') and has(view,'[tail]'),'the live script\'s answer is what it printed: '..tostring(view))
  check(not has(view,'undefined'),'the live answer never carries the word: '..tostring(view))
  -- AND A FIELD THE RESULT DOES NOT CARRY IS NOT SILENT (the row the mission asks for): a script that
  -- reads a field the answer does not have, and says nothing else, answers the fields the result DOES
  -- carry - in the same round, never a bare word. `r.output` and `r.content` are not fields of a
  -- command's answer; `r.stdout` is, and it is what the guess had to reach.
  local guessed=tools.dispatch(memory,'run',{code='const r=await tools.bash({command:"echo REMOTE-STDOUT"}); console.log(r.output||r.content||"");'},'master',ctx)
  check(guessed.ok==true,'the guessing script ran: '..tostring(guessed.error))
  view=model_view(guessed)
  check(has(view,run_answer.NOTHING) and has(view,'fields: bash ') and has(view,'stdout'),'a guessed field is named with the fields the result has: '..tostring(view))
  check(has(view,'operation_id') and has(view,'code'),'the fields a command answers are all named: '..tostring(view))
  check(not has(view,'undefined'),'and the answer is not the word: '..tostring(view))
  rows=screen_rows(guessed)
  check(has(table.concat(rows,'\n'),'fields: bash '),'the block draws that answer too: '..table.concat(rows,'|'))
  rows=screen_rows(live)
  check(rows[1]=='REMOTE-STDOUT' and rows[2]=='[tail]','the block draws the live answer: '..table.concat(rows,'|'))
  -- and a script that returns nothing at all, on the same node, answers the sentence rather than a word
  local nothing=tools.dispatch(memory,'run',{code='const x=1;'},'master',ctx)
  view=model_view(nothing)
  check(view:match('\n\n'..run_answer.NOTHING:gsub('(%p)','%%%1')..'$')~=nil,'a live script that says nothing answers the sentence: '..tostring(view))
  rows=screen_rows(nothing)
  check(#rows==1 and rows[1]==run_answer.NOTHING,'and the block draws it as one row')
else
  skips=skips+1
  print('skip: this build has no code-mode sandbox; rows 9 skipped by name')
end

-- 10. ONE BOUND FOR WHAT A SCRIPT SAYS (amendment 03/12): printed text is new bytes in the model's view
--     and on the screen, so ~2 MB of console.log answers within the cap, with the marker and byte count;
--     printed + returned share ONE bound, printed first. The owner holds it (run_answer.fit).
local big=string.rep('0123456789abcdef\n',2*1024*1024//17):sub(1,-2)
local limit=output.MAX_BYTES
local huge=result{items={{type='text',console=true,text=big}},value='undefined'}
view=model_view(huge)
check(#view<=limit,'the model view of 2 MB printed is within the cap: '..#view)
check(has(view,'[cut at ')and has(view,' of '..#big..' bytes'),'the model view names the cut and the byte count: '..view:sub(-160))
rows,model=screen_rows(huge)
local screen_text=table.concat(rows,'\n')
check(#screen_text<=limit+256,'the screen rows of 2 MB printed are within the cap: '..#screen_text)
check(has(screen_text,'[cut at ')and has(screen_text,' of '..#big..' bytes'),'the screen names the cut and the byte count')
check(#block.result_text_of(model)<=limit+256 and has(block.result_text_of(model),'[cut at '),'the press/char count is bounded too')
-- printed + returned: ONE text, cut once, printed first; the value is what the cut takes, never the print
local mixed=result{items={{type='text',console=true,text=big}},value=json.encode('RETURNED-TAIL')}
view=model_view(mixed)
check(#view<=limit and has(view,'[cut at ') and has(view,' of '..(#big+1+#'RETURNED-TAIL')..' bytes'),'printed + returned count as one text: '..view:sub(-160))
check(view:find('0123456789abcdef',1,true)~=nil and not has(view,'RETURNED-TAIL'),'printed comes first, the returned tail is what the cut takes')
rows=screen_rows(mixed)
screen_text=table.concat(rows,'\n')
check(has(screen_text,' of '..(#big+1+#'RETURNED-TAIL')..' bytes') and not has(screen_text,'RETURNED-TAIL'),'the screen shares the same bound, printed first')
-- the owner, asked directly, with the same helper and limit
local fitted,was_cut=run_answer.fit(big)
check(was_cut and #fitted<=run_answer.MAX_BYTES+96 and run_answer.MAX_BYTES==limit,'the owner bound is the view\'s own budget')

print(json.encode({ok=true,checks=checks,skipped=skips}))
