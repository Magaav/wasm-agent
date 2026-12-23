-- One fixture across the provider boundary, the native editor writes and replay.
local json = dofile('lua/vendor/json.lua')
local getenv = host.getenv
local env = {WASM_AGENT_LLM_API_KEY='fixture-context-topics', WASM_AGENT_PROVIDER='opencode-go',
  WASM_AGENT_LLM_MODEL='deepseek-v4.1-flash', WASM_AGENT_CONTEXT_BUDGET='0', WASM_AGENT_PROVIDER_TRANSIENT_RETRIES='0'}
host.getenv = function(k) return env[k] or getenv(k) end
local file = dofile('lua/core/paths.lua').temp()..'/context-'..host.uuid()..'/AGENTS.md'
env.WASM_AGENT_AGENTS_MD = file
assert(host.write_file(file,'fixture rule α'))
local memory = dofile('lua/core/memory.lua'); memory.setup()
local agent = dofile('lua/core/agent.lua')
local topics = dofile('lua/core/context_topics.lua')
local cli = dofile('lua/core/cli_view.lua')
local sid = memory.start_session('', 'context', {user_id='master'})
local ctx = {session_id=sid, user_id='master', role='master'}
local checks = 0
local function check(ok,why) assert(ok,why); checks=checks+1 end
local function has(s,part) return s:find(part,1,true) ~= nil end
local function plain(s) return (s:gsub('\27%[[%d;]*m','')) end
local requests, statuses = {}, {}
host.http = function() error('unexpected network') end
host.http_stream = function(_,_,_,payload)
  requests[#requests+1] = json.decode(payload)
  return json.encode({status=200,content='answered',stream_complete=true,finish_reason='stop',tool_calls={},
    usage={prompt_tokens=3210,completion_tokens=20,total_tokens=3230}})
end
local function capture()
  local rows, marker = {}, nil
  host.transcript_block = function() end
  host.transcript_expand = function(value) marker = json.decode(value)[1]; return true end
  host.transcript_write = function(value)
    if marker then
      check(marker.at==1,'expandable detail line')
      rows[#rows+1] = {closed=plain(value), full=plain(marker.text), styled=value}
      marker = nil
    end
  end
  local v=cli.new({live=true, stdout=true, limit=100, out=function()end})
  v.screen=cli.screen_rows(24,true);v.editor=true;v.editor_ready=true
  return v,rows
end
local view,rows=capture()
local bot=agent.new(sid,function(event)
  if event.type=='status' then statuses[#statuses+1]=event.text end
  check(event.type~='context','private payload is not a server event')
end,'master','master','')
bot.show_context=function(e) view:context_event(e) end
bot.tui=true
local function turn(text)
  local ok,err=pcall(bot.run,bot,text); assert(ok,tostring(err))
end
local function panel(scope) return table.concat(topics.pages(scope or ctx)[1].lines,'\n') end
-- The shared /nodes refresh also builds /context before any session is attached.
check(has(panel({user_id='master',role='master'}),'No request'),'no session at startup')
check(has(panel(),'No request'),'no fabricated total on a new session')
turn('my request')
check(#rows==1 and has(rows[1].closed,'[session_start]'),'one start topic')
check(has(rows[1].full,'fixture rule α') and has(rows[1].full,'Tool definitions'),'inspect prefix and schemas')
assert(host.write_file(file,'fixture rule β'))
local inbox = dofile('lua/core/session_inbox.lua')
check(inbox.note(sid,'note é🙂',{by='test'}).ok,'note written')
turn('second')
check(#rows==3 and has(rows[2].closed,'[inbox]') and has(rows[2].full,'note é🙂'),'quiet note appears just once')
local update = rows[3]
check(has(update.closed,'[session_update] · instructions') and not has(update.closed,'bytes'), 'trigger named, no byte counts')
check(not has(update.closed,'tokens') and not has(update.closed,'rules changed'),'no estimates or body when folded')
check(has(update.styled,cli.paint('[session_update]','muted',true):match('^\27%[[%d;]*m')), 'muted color')
check(not has(table.concat(statuses,' '),'session update appended'),'no yellow status')
local input=requests[2].messages
local note=input[#input].content
check(has(note,'[session update]') and has(update.full,'project instruction files changed'),'real content expanded')
check(has(update.closed,topics.number(utf8.len(note))..' chars'),'count the model string')
check(not has(json.encode(input),'appended to context') and not has(json.encode(input),'session_update'), 'no display data enters the request')
check(has(panel(),'3,210 input tokens') and has(panel(),'Session updates') and has(panel(),'Notes'), 'scoped breakdown and exact provider total')
check(not has(panel({session_id=sid,user_id='other',role='master'}),'3,210'),'snapshot scoped to reader')
local wake='[self-wake · tests]\nReview.\n\nYour notes for this session, saved by you. Re-read them, keep them true, and update them before you stop:\n你好✓\n\nYour probe ran before this wake and reported:\nok'
turn(wake)
check(#rows==4 and has(rows[4].closed,'[self_wake] · tests') and has(rows[4].full,'你好✓'),'wake inspectable, no prefix or history duplicates')
local replay,history=capture()
local stored=memory.session_messages(sid,{all=true})
replay:replay(stored,{rule=false})
check(#history==3 and history[2].closed==update.closed and history[2].full==update.full,'history retains trigger and text, not user bubbles')
local sample={{role='system',content='abcd'},{role='user',content=wake},{role='tool',content='✓é🙂'},
  {role='assistant',content='ok',reasoning_items={{encrypted_content='do not count'}}},
  {role='user',content={{type='text',text='Hi'},{type='image_url',image_url={url='skip'}}}}}
local snapshot=topics.measure(sample,{})
check(snapshot.groups.Notes==3 and snapshot.groups['Self wakes']==utf8.len(wake)-3,'no double count for notes')
check(snapshot.total==utf8.len(wake)+11,'Unicode, no images or opaque items')
topics.remember(bot,sample,{}, {known=false,prompt=123})
check(not has(panel(),'tokens') and has(panel(),'█') and has(panel(),'%'),'bars without estimated tokens')
-- No shared fallback key: a sessionless writer must not leak totals to another reader.
topics.remember({user='master',role='master'},sample,{}, {known=true,prompt=111})
topics.remember({session_id='',user='master',role='master'},sample,{}, {known=true,prompt=111})
check(has(panel({}),'No request') and has(panel({session_id=''}),'No request'),'no unscoped snapshot')
check(has(panel(),'Self wakes') and not has(panel(),'111 input tokens'),'session snapshot still intact')
local last=#history
replay:context_event({name='session_update',text='é✓🙂',detail='policy'})
check(has(history[last+1].closed,'3 chars'),'Unicode counts characters not bytes')
replay:context_event({name='inbox',text='\27[2Jfixture-context-topics'})
check(not has(history[last+2].full,'\27') and not has(history[last+2].full,'fixture-context-topics'),'control sequences and secrets removed')
replay:replay({{role='summary',content='new summary',trace={{kind='compact', chars_before=20000, chars_after=5000}}}}, {rule=false})
local summary=history[#history]
check(has(summary.closed,'replaced context · 20,000 → 5,000 chars · −75.0%') and has(summary.full,'new summary'),'compaction delta and summary')
local chart = panel()
check(has(chart,'Self wakes      ') and has(chart,'93.0%'), 'preserve the aligned chart in the balloon')
local event = topics.row({role='user',phase='session_update',content='test',
  trace={{kind='session_update',reasons={'policy'},parts={'guidelines'}}}})
check(event.detail=='policy (guidelines)', 'the policy change names its source')
-- Bootstrap is visible before the first turn, including after /new. Restrict the
-- catalogue to the fixtures so the host's installed skills cannot mask a miss.
env.WASM_AGENT_CLI_VIEW, env.WA_SKIP_UPDATE_CHECK = 'live', '1'
env.WASM_AGENT_CLI_OPENING, env.WASM_AGENT_CLI_FRAME = 'on', 'on'
env.TERM, env.NO_COLOR = 'xterm-256color', ''
local root = 'fixture-skills'
env.WASM_AGENT_SKILLS = root
local dirs, files = {}, {}
local function skill(name, description, hidden)
  dirs[#dirs+1] = {name=name,kind='dir'}
  files[root..'/'..name..'/SKILL.md'] = '---\nname: '..name..'\ndescription: '..description..'\n'
    .. (hidden and 'disable-model-invocation: true\n' or '') .. '---\nPRIVATE BODY\n'
end
local read_file = host.read_file
host.read_file = function(path, ...) return files[path] or read_file(path, ...) end
host.list_dir = function(path)
  if path==root then return json.encode({entries=dirs}) end
  if files[path..'/SKILL.md'] then return '{"entries":[{"name":"SKILL.md","kind":"file"}]}' end
  return '{"entries":[]}'
end
skill('fixture-hidden', 'not discoverable', true)
check(topics.skills().caption=='0 skills available','hidden-only catalogue is empty')
skill('fixture-9', 'Procedure 9')
check(topics.skills().caption=='1 skill available','singular count')
for i=8,1,-1 do skill('fixture-'..i, 'Procedure '..i) end
local _, boot = capture()
local before = #requests
host.isatty = function() return true end
host.terminal_size = function() return '{"columns":100,"rows":30}' end
host.terminal_write = function() return true end
host.input_start = function() return '{"started":true,"editor":true}' end
host.input_editor = function() return true end
host.input_stop = function() end
host.operation = function() return '{"ok":false,"error":"fixture offline"}' end
host.opening_start = function() return '{"started":true}' end
local opening
host.opening_header = function(raw) opening = plain(table.concat(json.decode(raw).lines,'\n')); return true end
local sent_new = false
host.input_take = function()
  if sent_new then return '{"lines":[],"eof":true}' end
  sent_new = true
  skill('fixture-added', 'New é🙂\27[2J fixture-context-topics')
  return '{"lines":["/new","/exit"],"eof":true}'
end
local chat=dofile('lua/core/chat.lua')
check(chat.run({'chat'})==0,'new chat processes /new and exits')
check(#boot==2 and has(boot[1].closed,'[skills]') and has(boot[2].closed,'[skills]'),'one skills topic per new session')
check(has(boot[1].closed,'9 skills available') and not has(boot[1].closed,'fixture-')
  and not has(boot[1].closed,'appended to context'),'compact skills count, not an injection')
check(opening and has(opening,boot[1].closed:sub(1,-2)), 'opening hands off the folded topic')
check(has(boot[1].full,'fixture-1 — Procedure 1') and has(boot[1].full,'fixture-9 — Procedure 9')
  and not has(boot[1].full,'fixture-added'),'entire visible catalogue, beyond one discovery page')
check(not has(boot[1].full,'fixture-hidden') and not has(boot[1].full,'PRIVATE BODY') and not has(boot[1].full,root),'metadata only')
check(has(boot[2].closed,'10 skills available') and has(boot[2].full,'fixture-added — New é🙂')
  and not has(boot[2].full,'\27') and not has(boot[2].full,'fixture-context-topics'),'/new refreshes and sanitizes skills')
check(chat.run({'chat','--session',sid})==0,'resume exits at fixture EOF')
for i=3,#boot do check(not has(boot[i].closed,'[skills]'),'resume does not invent a new bootstrap') end
local fallback = capture()
local output = ''
host.transcript_expand = function() return false end
host.transcript_write = function(text) output=output..text end
fallback:skills_topic()
check(has(output,'10 skills available') and not has(output,'fixture-'), 'no catalogue dump if expansion is refused')
check(#requests==before,'bootstrap makes no model request')
print(boot[1].closed)
print(update.closed..summary.closed..chart)
print('context topics ok ('..checks..' checks)')
