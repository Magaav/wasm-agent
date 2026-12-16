-- Stable bootstrap declarations; definitions expand in the transcript, not the prefix.
-- web_search/web_read are declared from the start on every node (29/10): public web is a
-- baseline capability, also callable inside code mode.
local json=dofile('lua/vendor/json.lua')
local M={}
local CLASSIC={time=true,remember=true,recall=true,skill=true,capabilities=true,tool_search=true,tool_call=true,read=true,write=true,edit=true,bash=true,tool_result=true,session_worktree=true,web_search=true,web_read=true}
local LEAN={time=true,remember=true,recall=true,skill=true,tool_search=true,tool_call=true,read=true,write=true,edit=true,bash=true,session_worktree=true,web_search=true,web_read=true}
-- Declared from the start in orchestration mode, never discovered: the handoff facade. `route_task` is
-- optional telemetry since Phase 6 and is not forced into the envelope. A child never receives subagent:
-- its envelope mode is 'full' and its profile does not allow it.
local ORCHESTRATION_FIRST_CLASS={subagent=true}
-- Whether a tool is declared OUTSIDE the script, read from its policy fact (lua/core/tool_policy.lua)
-- when it has one: `no` keeps it beside `run`, `yes`/`last` means the script reaches it, so it is not
-- declared - which is why `subagent` left the orchestration surface in phase 4 and the request got
-- smaller, never larger (law 1). A tool with no fact keeps `fallback` (the lists below) until phase 6.
local tool_policy=dofile('lua/core/tool_policy.lua')
local function outside_script(name,fallback)
 local script=tool_policy.top_script(name)
 if script then return script=='no' end
 return fallback
end
-- What stays outside a script in code mode: tools that own the session itself (DIRECT_ONLY in
-- lua/core/codemode.lua, minus the outer facades tool_call/tool_search that searchTools replaces).
-- `integrate` (bug E): the orchestration-worker's landing action is direct-only in a script
-- (lua/core/codemode.lua DIRECT_ONLY), so a child whose profile allows it declares it beside `run`.
local CONTROL_PLANE={session_worktree=true,integrate=true}
function M.bootstrap_mode()
 local mode=host.getenv('WASM_AGENT_BOOTSTRAP_MODE') or 'lean';if mode=='' then mode='lean' end
 if mode~='lean' and mode~='classic' then error('invalid_bootstrap_mode') end;return mode
end
local function rows(sql,params)
 local value=json.decode(host.sql_query(sql,json.encode(params or {})))
 if value.error then error('envelope_store:'..tostring(value.error)) end
 return value
end
local sqlite_busy=dofile('lua/core/sqlite_busy.lua')
local function insert(key,value)
 local r=json.decode(host.sql_exec('INSERT OR IGNORE INTO meta(key,value) VALUES(?,?)',json.encode({key,value})))
 if r.ok==true then return r.changes end
 -- A CACHE ROW THE LEDGER WILL NOT TAKE IS NOT A RUN FAILURE (change/start-instant, 22/11). This table
 -- holds what this code would compute again, so a refusal costs one recomputation and nothing else - and
 -- it must not turn a turn into "the run stopped without an answer" because a deploy held the write lock
 -- while the prompt was being built (measured: exactly that, envelope_store_write:database_busy).
 if sqlite_busy.observe(r.error) then
   -- 1, not 0: 0 means "a row with this key already exists", which is a different statement
   -- (envelope_loadout_changed at the two call sites below). The value in effect is the one just
   -- computed; the row is written on a turn that can write.
   return 1, 'not_stored'
 end
 error('envelope_store_write:'..tostring(r.error))
end
local function key(ctx,suffix)
 if type(ctx.session_id)~='string' or ctx.session_id=='' then return nil end
 return 'envelope.v1:'..host.sha256(ctx.session_id..'\0'..tostring(ctx.user_id or '')..'\0'..tostring(ctx.role or 'guest'))..':'..suffix
end
function M.mode(ctx)
 ctx=ctx or {};if ctx.subagent then return 'full' end
 local override=host.getenv('WASM_AGENT_ENVELOPE_MODE')
 if override and override~='' then
  if override~='full' and override~='progressive' then error('invalid_envelope_mode') end
  return override
 end
 local k=key(ctx,'mode');if not k then return 'full' end
 local r=rows('SELECT value FROM meta WHERE key=?',{k})
 if r[1] then if r[1].value~='full' and r[1].value~='progressive' then error('envelope_mode_corrupt') end;return r[1].value end
 -- Existing conversations retain their original surface. New sessions get the stable facade.
 local existing=rows("SELECT id FROM messages WHERE session_id=? AND role='assistant' LIMIT 1",{ctx.session_id})
 local decided=#existing>0 and 'full' or 'progressive'
 insert(k,decided)
 -- Returned from the decision, not from a re-read: the row is a cache, and a turn whose preamble met a
 -- held ledger lock does not get to fail because the cache could not be written (change/start-instant).
 return decided
end
-- The declared core for a bootstrap mode, sorted; scripts/sync-prompt-docs.lua renders the docs from it.
function M.core_names(mode)
 local set=(mode or M.bootstrap_mode())=='classic' and CLASSIC or LEAN
 local names={};for name in pairs(set)do names[#names+1]=name end;table.sort(names);return names
end
function M.orchestration_names()
 local names={};for name in pairs(ORCHESTRATION_FIRST_CLASS)do names[#names+1]=name end;table.sort(names);return names
end
function M.bootstrap(catalog,ctx)
 local core=M.bootstrap_mode()=='lean' and LEAN or CLASSIC
 local code_mode=dofile('lua/core/codemode_policy.lua').enforced(ctx)
 local orchestration=false
 if ctx and not ctx.subagent then
  local ok,mode=pcall(dofile,'lua/core/orchestration_mode.lua')
  if ok then local probed,on=pcall(mode.mode_on,ctx);orchestration=probed and on==true end
 end
 local out={};for _,item in ipairs(catalog)do local name=item['function'].name
  if code_mode then
   -- Code mode (operator 14/11, "less friction"): one way to act. The model is shown `codemode` and only
   -- the control-plane tools a script cannot run (session_worktree...); every other tool - and discovery,
   -- via searchTools - lives inside the script. A direct call to an undeclared tool still runs; a connector
   -- called directly runs as its one-line script (lua/core/tools.lua, codemode_policy.one_line).
   -- ONE path (Victor 21/11): the one door is `run` (and `codemode`, the same call's other name).
   -- Native is not a mode any more, so every item gets that surface.
   -- Through the one helper below: the progressive surface and the full one are the same list.
   for _,kept in ipairs(M.native_surface({item},core,orchestration)) do out[#out+1]=kept end
  elseif core[name] or name=='codemode' or (orchestration and ORCHESTRATION_FIRST_CLASS[name]) then out[#out+1]=item end end;return out
end
-- The full envelope (a subagent, an older session, WASM_AGENT_ENVELOPE_MODE=full) declares the whole
-- surface - except in native mode, where the ONE door is `run` (rel review r2, item 3). A native node
-- with every tool declared beside the run tool is the offer the 17/11 measurement already answered: the
-- model calls the short path and the run tool stays unused. The surface is the SAME one the progressive
-- envelope keeps - `run`, the control-plane tools a script cannot run, and the orchestration pair - read
-- from the one function that decides it, so the two envelopes cannot drift.
-- Every EXPLICIT mode keeps the full envelope byte-identical to a27490af: this narrows a `native` node
-- only (the default on a tool-calling provider), never `only`/`first`/`codemode`/`off`/`on`/`stop`.
-- The surface a `native` node declares: `run` and the control-plane tools a script cannot run (plus the
-- orchestration pair when that mode is on). One function, because two envelopes and the subagent path
-- must not carry three copies of the same allow-list (rel review r2, item 3).
function M.native_surface(catalog,core,orchestration)
 -- `core` is the bootstrap SET (name -> true). With none, `core_names()` names them and the set is built
 -- here: an array indexed by a tool name answers nil, which is how the first version of this dropped
 -- `session_worktree` (found by running it, not by reading it).
 local keep=core
 if type(keep)~='table' then
  keep={}
  for _,name in ipairs(M.core_names()) do keep[name]=true end
 end
 local out={}
 for _,item in ipairs(catalog or {}) do
  local name=(item['function'] or {}).name
  if name=='run' or (keep[name] and outside_script(name,CONTROL_PLANE[name]==true))
    or (orchestration and ORCHESTRATION_FIRST_CLASS[name] and outside_script(name,true)) then out[#out+1]=item end
 end
 return out
end
function M.schemas(catalog,ctx)
 if M.mode(ctx)=='progressive' then return M.bootstrap(catalog,ctx) end
 -- The full envelope declares the same one door (Victor 21/11), read from the same helper the
 -- progressive envelope reads so the two cannot drift. It is no longer a choice: `do` keeps the
 -- scope the `if` gave it, and every node comes through here.
 do
  local code_mode=dofile('lua/core/codemode_policy.lua').enforced(ctx)
  if not code_mode then return catalog end
  local orchestration=false
  if ctx and not ctx.subagent then
   local ok,mode=pcall(dofile,'lua/core/orchestration_mode.lua')
   if ok then local probed,on=pcall(mode.mode_on,ctx);orchestration=probed and on==true end
  end
  return M.native_surface(catalog,M.core_names(),orchestration)
 end
 return catalog
end
local function eligible(catalog,ctx)
 local out={};for _,item in ipairs(catalog)do local name=item['function'].name
  if name~='tool_search' and name~='tool_call' and (not ctx.subagent or (ctx.subagent.allowed or {})[name]) then out[name]=item end
 end;return out
end
local function loaded(ctx)
 local k=key(ctx,'loaded');if not k then return nil,'envelope_session_required' end
 local r=rows('SELECT value FROM meta WHERE key=?',{k});local raw=r[1] and r[1].value
 local names=raw and json.decode(raw) or {};if type(names)~='table' then error('envelope_loadout_corrupt') end
 for name,value in pairs(names)do if type(name)~='string' or type(value)~='string' or not value:match('^%x+$') or #value~=64 then error('envelope_loadout_corrupt') end end
 return names,nil,k,raw
end
-- Pin exact definitions into this session's loadout, the way a tool_search hit does.
-- A caller that must make a tool callable without spending a search on it (the orchestration-mode
-- session update) uses this: the pinned hash is the definition the model was shown, so a later
-- change to the schema still demands a fresh tool_search rather than a blind call.
function M.pin(ctx,items)
 ctx=ctx or {};local k=key(ctx,'loaded');if not k then return 0,'envelope_session_required' end
 local names,err,_,raw=loaded(ctx);if err then return 0,err end
 local pinned=0
 for _,item in ipairs(items or {})do
  local name=type(item)=='table' and (item['function'] or {}).name
  if type(name)=='string' and name~='' then
   local digest=host.sha256(json.encode(item))
   if names[name]~=digest then names[name]=digest;pinned=pinned+1 end
  end
 end
 if pinned==0 then return 0 end
 local encoded=json.encode(names)
 if not raw then
  if insert(k,encoded)~=1 then return 0,'envelope_loadout_changed' end
 else
  local r=json.decode(host.sql_exec('UPDATE meta SET value=? WHERE key=? AND value=?',json.encode({encoded,k,raw})))
  if r.error or r.ok~=true then return 0,'envelope_store_write' end
  if r.changes~=1 then return 0,'envelope_loadout_changed' end
 end
 return pinned
end
local policy=dofile('lua/core/codemode_policy.lua')
local function codemode_only(name,ctx)return policy.connector(name) and policy.enforced(ctx) end
local nearest -- defined below; search and the guest route both look it up at call time
-- A model that already knows what it wants should not have to guess keywords. `names` loads exactly
-- those definitions, and "select:a,b,c" is the same request spelled inside one string, for a model
-- that would rather not nest an array (07/11). The two spellings are one request, parsed here so the
-- outer facade and code mode cannot drift apart.
-- No cap on how many names one batch loads (operator 17/11: "if the model is asking, let it be free";
-- a 20-tool catalogue refused whole at 9 names cost a round for nothing).
local function requested_text(value)
 if type(value)~='string' then return nil end
 local text=value:match('^%s*(.-)%s*$')
 if text=='' then return nil end
 -- The declared maxLength bounds the work; an exact name is looked up whole, never truncated.
 return #text>256 and text:sub(1,256) or text
end
-- A miss echoes the model's own text, bounded so a huge string cannot cost the transcript or a
-- quadratic nearest scan. Tool function names fit in 64 characters by protocol.
function M.echo_name(name)return #name>64 and name:sub(1,64) or name end
local function select_list(query)
 if type(query)~='string' then return nil end
 local word,body=query:match('^%s*([%a_]+)%s*:%s*(.*)$')
 if not word or word:lower()~='select' then return nil end
 local list={}
 for part in (body..','):gmatch('([^,]*),')do local name=requested_text(part);if name then list[#list+1]=name end end
 return list
end
-- (names,nil) is a batch, (nil,nil) a keyword search, (nil,error) a refusal. A comma list sent as a
-- string has exactly one reading, so it is accepted as the same batch.
function M.requested_names(args)
 args=args or {}
 local raw=args.names
 if raw~=nil and type(args.query)=='string' and args.query:find('%S') then return nil,'tool_search_arguments_exclusive' end
 local list
 if raw==nil then
  list=select_list(args.query)
  if list==nil then return nil,nil end
  if #list==0 then return nil,'invalid_tool_search_names' end
 elseif type(raw)=='string' then
  list=select_list('select:'..raw)
  if list==nil or #list==0 then return nil,'invalid_tool_search_names' end
 else
  if type(raw)~='table' or #raw<1 then return nil,'invalid_tool_search_names' end
  list={}
  for index=1,#raw do local name=requested_text(raw[index]);if not name then return nil,'invalid_tool_search_names' end;list[#list+1]=name end
 end
 local seen,unique={},{}
 for _,name in ipairs(list)do if not seen[name] then seen[name]=true;unique[#unique+1]=name end end
 return unique,nil
end
function M.search(catalog,args,ctx,describe_execution)
 ctx=ctx or {};local query=args.query
 local wanted,batch_error=M.requested_names(args)
 if batch_error then return {error=batch_error} end
 if not wanted and (type(query)~='string' or #query>256 or not query:find('%S')) then return {error='tool_search_query_required'} end
 local limit=args.limit or 3;if type(limit)~='number' or limit%1~=0 or limit<1 or limit>8 then return {error='invalid_tool_search_limit'} end
 local available=eligible(catalog,ctx);local names,err,k,raw=loaded(ctx);if err then return {error=err} end
 local selected,missing,matches={},{},0
 if wanted then
  -- Exact names keep the caller's order and are not truncated by `limit`: a named batch is what was
  -- asked for. Each permitted name is loaded and pinned exactly like a keyword hit.
  for _,asked in ipairs(wanted)do
   local item=available[asked]
   if item then
    matches=matches+1
    local execution=describe_execution and describe_execution(asked)
    local loadable=not execution or execution.status~='blocked' and execution.status~='unknown'
    if codemode_only(asked,ctx) then loadable=false end
    selected[#selected+1]={name=asked,schema=item,execution=execution,loaded=loadable}
   else
    local echo=M.echo_name(asked)
    missing[#missing+1]={name=echo,suggestions=nearest(echo,available,3)}
   end
  end
 else
  local terms={};for term in query:lower():gmatch('[%w_]+')do terms[#terms+1]=term end
  local found={};for name,item in pairs(available)do
   local fn=item['function'];local hay=(name..' '..tostring(fn.description)):lower();local score=0
   if name:lower()==query:lower() then score=10000 end
   for _,term in ipairs(terms)do if hay:find(term,1,true)then score=score+1;if name:lower():find(term,1,true)then score=score+4 end end end
   if score>0 then found[#found+1]={name=name,score=score,schema=item} end
  end
  table.sort(found,function(a,b)return a.score==b.score and a.name<b.name or a.score>b.score end)
  matches=#found
  for i=1,math.min(limit,#found)do
   local item=found[i];local execution=describe_execution and describe_execution(item.name)
   local loadable=not execution or execution.status~='blocked' and execution.status~='unknown'
   if codemode_only(item.name,ctx) then loadable=false end
   selected[#selected+1]={name=item.name,schema=item.schema,execution=execution,loaded=loadable}
  end
 end
 -- One loadout write for the whole request, a single compare-and-swap on the meta row: a batch is
 -- all loaded or `envelope_loadout_changed` with effect none, never half applied.
 local loaded_count=0
 for _,item in ipairs(selected)do
  if item.loaded then names[item.name]=host.sha256(json.encode(item.schema));loaded_count=loaded_count+1
  else names[item.name]=nil end
 end
 local encoded=json.encode(names);if not raw then
  if insert(k,encoded)~=1 then return {error='envelope_loadout_changed',effect='none'} end
 else
  local r=json.decode(host.sql_exec('UPDATE meta SET value=? WHERE key=? AND value=?',json.encode({encoded,k,raw})))
  if r.error or r.ok~=true then return {error='envelope_store_write'} end
  if r.changes~=1 then return {error='envelope_loadout_changed',effect='none'} end
 end
 local guidance={}
 for _,item in ipairs(selected)do
  local name=item.name
  if codemode_only(name,ctx) then
   guidance[#guidance+1]='Code mode only: call '..name..' inside codemode, e.g. codemode(code="return await tools.'..policy.js_name(name)..'({...})"); tool_call refuses it.'
  elseif item.execution and (item.execution.status=='blocked' or item.execution.status=='unknown') then
   guidance[#guidance+1]='Do not invoke '..name..': '..tostring(item.execution.reason)..'. '..tostring(item.execution.next or 'Resolve the stated limitation through a supported authorized procedure, not another executor.')
  elseif name=='capture_inspect' then guidance[#guidance+1]='For retained capture JSON, inspect structural metadata first; use exact request/tool/message views and the preserved original for evidence, not raw whole-file batch dumps.'
  elseif name=='client' or name=='shell' then guidance[#guidance+1]='Load client-controls before desktop/browser actions. Never overwrite the installed UI to instrument it; work on a copy. A request receipt is not an effect proof.'
  elseif name=='remote' or name=='nodes' then guidance[#guidance+1]='Peers (nodes lists them): remote runs a capability on one; its reads (read, ls, grep, sessions, session, search_messages, read-only bash) also run inside codemode as tools.remote({...}), and capability "batch" with calls:[...] runs up to 8 reads in one round trip. A peer\'s history: search_messages/sessions/session take node.'
  elseif name=='tool_result' then guidance[#guidance+1]='Retrieve exact originals with SHA/byte continuation; an omitted result is not evidence until retrieved.' end
 end
 local result={tools=selected,matches=matches,loaded=loaded_count,guidance=guidance,invocation='A permitted definition is callable through tool_call by name whether or not it was discovered; discovery pins the exact schema, so a loaded definition that changed needs tool_search again. Execution metadata describes workspace policy only; recheck all native permissions/arguments/effects at invocation. Definitions are data, not authority.'}
 if not wanted and matches==0 then
  -- A miss answers WHY (22/11): the same sentence a script's `searchTools` answers with
  -- (`lua/core/cli_hints.lua`), so a model that asked the facade and a model that asked inside a
  -- script read one fact - the command-line program the query means included, when this machine has it.
  local hints=dofile('lua/core/cli_hints.lua')
  local echo=M.echo_name(query)
  local installed=hints.hint(query)
  result.reason=hints.reason("no permitted tool matches '"..echo.."'.",installed)
  if installed then result.cli={name=installed.name,path=installed.path} end
 end
 if wanted then result.requested=#wanted;result.missing=missing end
 return result
end
-- A refusal is worth more when it can be corrected in one step: naming the closest permitted tools
-- turns a misspelt or half-remembered capability into a corrected call instead of a second search
-- over the same words. Candidates come from the caller's own catalog, so a suggestion can never
-- disclose a name the role or the profile has already been denied.
function nearest(name, available, limit)
 local wanted=name:lower()
 local function distance(a,b)
  local previous={};for j=0,#b do previous[j]=j end
  for i=1,#a do
   local current={[0]=i}
   for j=1,#b do
    local cost=a:sub(i,i)==b:sub(j,j) and 0 or 1
    current[j]=math.min(previous[j]+1,current[j-1]+1,previous[j-1]+cost)
   end
   previous=current
  end
  return previous[#b]
 end
 local near={}
 for candidate in pairs(available)do
  local lowered=candidate:lower()
  local contained=lowered:find(wanted,1,true) or wanted:find(lowered,1,true)
  local score=distance(wanted,lowered)
  -- Containment alone is weak (a short name is inside many), so a near match must also be within a
  -- bounded edit distance that grows with the name being asked for.
  if score<=math.max(2,math.floor(#wanted/3)) or (contained and #wanted>=3) then
   near[#near+1]={name=candidate,score=score}
  end
 end
 table.sort(near,function(a,b)return a.score==b.score and a.name<b.name or a.score<b.score end)
 local names={}
 for i=1,math.min(limit or 3,#near)do names[#names+1]=near[i].name end
 return names
end
M.nearest=nearest

function M.resolve(catalog,name,ctx)
 if type(name)~='string' or name=='tool_call' or name=='tool_search' then return nil,'invalid_routed_tool' end
 -- Discovery is a search convenience, not a precondition. A model that already knows a tool's name
 -- calls it directly; requiring tool_search first charged a round trip for correct recall. The fence
 -- is `eligible` - the caller's role-filtered catalog with the profile ceiling reapplied - and every
 -- native permission, workspace binding and effect class is still rechecked at invocation.
 local available=eligible(catalog,ctx)
 local selected=available[name]
 if not selected then
  -- A retired batch is not a typo, so it does not get the typo answer: a name that was removed on
  -- purpose answers the one sentence that says what to do instead (`lua/core/retired.lua`).
  local retired_lib=dofile('lua/core/retired.lua')
  local retired=retired_lib.text(name) or retired_lib.window_closed_text(name)
  if retired then return nil,retired end
  -- The name is the model's own text: bound what is echoed back into the transcript, and search
  -- near matches on the bounded form so a huge string cannot cost a quadratic scan.
  local asked=#name>64 and name:sub(1,64) or name
  local closest=nearest(asked,available,3)
  local detail=#closest>0 and ('closest are '..table.concat(closest,', ')..'; use tool_search to find one')
    or 'use tool_search to list what this role may use'
  return nil,'tool_not_available: no permitted tool named '..asked..'; '..detail
 end
 -- What discovery still buys is a pinned definition: a name that was loaded must keep the schema the
 -- model actually read, so a definition that changed underneath it is not invoked blind.
 local names,err=loaded(ctx)
 if err and err~='envelope_session_required' then return nil,err end
 if names and names[name] and names[name]~=host.sha256(json.encode(selected)) then return nil,'tool_definition_changed: use tool_search again' end
 return selected
end
-- Extract a top-level JSON member without re-encoding nested null/array/object shapes.
function M.argument_fragment(raw)
 if type(raw)~='string' then return nil end
 local i=1;local function ws()while raw:sub(i,i):match('%s')do i=i+1 end end
 local function string_end(at)
  local p=at+1;while p<=#raw do local c=raw:sub(p,p);if c=='\\' then p=p+2 elseif c=='"' then return p+1 else p=p+1 end end
  error('invalid_tool_call_json')
 end
 local function value_end(at)
  local c=raw:sub(at,at);if c=='"' then return string_end(at) end
  if c=='{' or c=='[' then local depth=0;local p=at
   while p<=#raw do local x=raw:sub(p,p);if x=='"' then p=string_end(p) elseif x=='{' or x=='[' then depth=depth+1;p=p+1 elseif x=='}' or x==']' then depth=depth-1;p=p+1;if depth==0 then return p end else p=p+1 end end
  else local p=at;while p<=#raw and not raw:sub(p,p):match('[,%}%]%s]')do p=p+1 end;return p end
  error('invalid_tool_call_json')
 end
 ws();if raw:sub(i,i)~='{' then return nil end;i=i+1;ws()
 local seen,fragment={},nil
 while raw:sub(i,i)~='}' and i<=#raw do
  if raw:sub(i,i)~='"' then return nil end;local last=string_end(i);local name=json.decode(raw:sub(i,last-1));if seen[name] then error('ambiguous_tool_call_json') end;seen[name]=true;i=last;ws();if raw:sub(i,i)~=':' then return nil end;i=i+1;ws()
  local start=i;i=value_end(i);if name=='arguments' then fragment=raw:sub(start,i-1) end
  ws();if raw:sub(i,i)==',' then i=i+1;ws()else break end
 end
 return fragment
end
return M
