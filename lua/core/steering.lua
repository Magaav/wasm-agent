-- Run-scoped durable control. Only the run's writer consumes into its transcript.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua')
local M={}
local function sql(method,s,p)
  local r=json.decode(host[method](s,json.encode(p or {})))
  if r.error then error(r.error) end
  return r
end
local function query(s,p) return sql('sql_query',s,p) end
local function exec(s,p) return sql('sql_exec',s,p) end
local function boot() return assert(json.decode(host.runtime_info()).boot_id,'steering_requires_boot_identity') end
-- How old a presence heartbeat may be and still mean "a process is serving this session". A run beats at
-- every context boundary, but a single tool call can legitimately occupy a run for many minutes
-- (`bash`, an `operation`, a subagent), so the tolerance is a tool call's, not a round's: too tight a
-- window would call a working run interrupted and defer notes that were about to be delivered.
local RECOVER_LIVE_SECONDS = 900
-- A steering message carries the same attachments a normal turn does. Text files are inlined by the
-- UI before submission; pictures are stored here through the one attachment store and the inbox
-- keeps only their references, exactly like `messages.images`.
local function decode_images(value)
  if type(value)=='table' then return value end
  if type(value)=='string' and value~='' then
    local ok,decoded=pcall(json.decode,value)
    if ok and type(decoded)=='table' then return decoded end
  end
  return {}
end
local function same_image(a,b)
  return tostring(a.sha256 or '')==tostring(b.sha256 or '') and tostring(a.mime or '')==tostring(b.mime or '')
end
local function same_images(a,b)
  a,b=decode_images(a),decode_images(b)
  if #a~=#b then return false end
  for i=1,#a do if not same_image(a[i],b[i]) then return false end end
  return true
end
local function store_images(entries)
  if entries==nil then return {} end
  if type(entries)~='table' then return nil,'invalid_steering_images' end
  local references={}
  for _,entry in ipairs(entries) do
    if type(entry)~='table' then return nil,'invalid_steering_image' end
    local reference,problem=memory.store_image(entry)
    if not reference then return nil,problem end
    references[#references+1]=reference
  end
  return references
end
-- The same liveness question for an observer, a steering writer and the fleet.
local function live(r, here)
  if not r or r.state~='active' then return false end
  if r.boot==here then return true end
  local presence=memory.presence_live and memory.presence_live(r.session_id,RECOVER_LIVE_SECONDS)
  return presence and tostring(presence.boot or '')==tostring(r.boot or '')
end
local function recover(owner,sid)
  local r=query('SELECT * FROM steering_runs WHERE owner=? AND session_id=?',{owner,sid})[1]
  if r and r.state=='active' and not live(r,boot()) then
    -- ANOTHER PROCESS IS SERVING THIS RUN - which is the ordinary case, not an interruption: every
    -- process has its own boot identity (`host.runtime_info().boot_id`), so a `wa steer` from a shell,
    -- a sentinel wake, or the window's node always sees a foreign boot. Treating that as "interrupted"
    -- made steering from outside the run's own process impossible (`no_active_steering_target` on a
    -- session that is plainly running, measured 2026-11-11).
    --
    -- So the question asked here is the one the project already asks before believing a claim: is the
    -- process that served this run still serving this session? `session_presence` is that fact (pid,
    -- boot and a heartbeat refreshed at every model request and every tool call,
    -- `lua/core/agent.lua`), and it is written by the SAME process that wrote the run row - so its
    -- `boot` must equal the run's. Only then, and only while the heartbeat is within a tool call's
    -- tolerance, is the run still active. A row from another process, no row at all, or a stale one is
    -- an interruption: the run is marked `unknown` and its queued notes are `deferred`, never replayed.
    exec("UPDATE steering_runs SET state='unknown' WHERE session_id=? AND boot=?",{sid,r.boot})
    exec("UPDATE steering_inbox SET state='deferred',detail='run interrupted; reconcile before resubmitting' WHERE owner=? AND session_id=? AND run_id=? AND state='queued'",{owner,sid,r.run_id})
    r.state='unknown'
  end
  return r
end
function M.begin(owner,sid,rid)
  return memory.transaction(function()
    recover(owner,sid)
    exec("INSERT INTO steering_runs(session_id,owner,run_id,boot,state,updated_at) VALUES(?,?,?,?,'active',?) ON CONFLICT(session_id) DO UPDATE SET owner=excluded.owner,run_id=excluded.run_id,boot=excluded.boot,state='active',updated_at=excluded.updated_at",{sid,owner,rid,boot(),host.now()})
    return true
  end)
end
function M.finish(owner,sid,rid,state)
  return memory.transaction(function()
    exec('UPDATE steering_runs SET state=?,updated_at=? WHERE owner=? AND session_id=? AND run_id=?',{state,host.now(),owner,sid,rid})
    exec("UPDATE steering_inbox SET state='deferred',detail='run settled before next context boundary' WHERE owner=? AND session_id=? AND run_id=? AND state='queued'",{owner,sid,rid})
    return true
  end)
end
function M.control(args,ctx,target,closed)
  local owner,sid=ctx.user_id,tostring(args.session_id or '')
  local session=memory.session(sid)
  if not session or session.user_id~=owner then return {error='forbidden_steering_session'} end
  local stored_images,image_problem
  if args.action~='steering_status' then
    stored_images,image_problem=store_images(args.images)
    if not stored_images then return {error=image_problem} end
  end
  return memory.transaction(function()
    if ctx.subagent then
      local current=memory.session(sid)
      if not current or current.user_id~=owner or current.parent_session_id~=ctx.session_id then
        return {error='forbidden_steering_session'}
      end
    end
    local active=recover(owner,sid)
    if args.action=='steering_status' then
      return {target=active,receipts=query('SELECT id,ordinal,run_id,state,created_at,read_at,message_seq,detail FROM steering_inbox WHERE owner=? AND session_id=? AND ordinal>? ORDER BY ordinal LIMIT 100',{owner,sid,tonumber(args.after) or 0}),note='read means durable context, not verified compliance'}
    end
    local key,text=tostring(args.idempotency_key or ''),tostring(args.text or '')
    if key=='' or #key>200 then return {error='idempotency_key_required'} end
    if text:match('^%s*$') or #text>32768 then return {error='steering_text_required_or_too_large'} end
    local old=query('SELECT * FROM steering_inbox WHERE owner=? AND session_id=? AND request_key=?',{owner,sid,key})[1]
    if old then
      if old.text~=text or (args.run_id and old.run_id~=args.run_id)
        or not same_images(old.images,stored_images) then return {error='idempotency_conflict'} end
      old.deduplicated=true;return old
    end
    if closed then return {error='no_active_steering_target',target=active} end
    local rid=target or (active and active.state=='active' and active.run_id)
    if target and active and active.run_id==target and active.state~='active' then
      return {error='no_active_steering_target',target=active}
    end
    if not rid then return {error='no_active_steering_target',target=active} end
    if args.run_id and args.run_id~=rid then return {error='steering_target_changed'} end
    if query("SELECT COUNT(*) AS n FROM steering_inbox WHERE owner=? AND session_id=? AND state='queued'",{owner,sid})[1].n>=128 then return {error='steering_inbox_full'} end
    local id=host.uuid()
    exec('INSERT INTO steering_inbox(id,owner,session_id,run_id,request_key,text,images,attribution,created_at) VALUES(?,?,?,?,?,?,?,?,?)',{id,owner,sid,rid,key,text,json.encode(stored_images),tostring(ctx.session_id or ''),host.now()})
    return query('SELECT * FROM steering_inbox WHERE id=?',{id})[1]
  end)
end
-- Bounded view for existing session reads; no consumption or recovery effect.
function M.view(sid)
  return query([[SELECT inbox.id,inbox.run_id,inbox.state,inbox.message_seq AS seq
    FROM steering_inbox AS inbox JOIN steering_runs AS run
    ON inbox.owner=run.owner AND inbox.session_id=run.session_id AND inbox.run_id=run.run_id
    WHERE run.session_id=? AND inbox.state<>'read'
    ORDER BY inbox.ordinal LIMIT 128]],{sid})
end
-- THE RUN IN FLIGHT FOR A SESSION, READ WITHOUT JUDGING IT (the prompt's question, lua/core/chat.lua
-- live_foreign_run). `control` answers the same question through `recover`, which WRITES its verdict: a run it
-- finds dead becomes `unknown` and its queued notes `deferred`. That is right for a caller about to queue a note
-- and wrong for one that is only looking - a reader pressing Enter must not be able to settle another process's
-- run. Same rule, no write: the row when it is `active` and either this process's own or served by a process whose
-- presence heartbeat is within the tolerance and carries the run's boot; nil otherwise.
function M.live_target(owner,sid)
  local r=query('SELECT * FROM steering_runs WHERE owner=? AND session_id=?',{owner,tostring(sid or '')})[1]
  if live(r, boot()) then return r end
end

-- Start at active runs, not the newest N conversations: an old busy thread must
-- not disappear behind newer idle ones. Return no messages, prompts or receipts.
function M.running_sessions()
  local here, rows = boot(), {}
  for _,r in ipairs(query([[SELECT r.session_id,r.state,r.boot,s.title,s.objective
    FROM steering_runs r JOIN sessions s ON s.id=r.session_id
    WHERE r.state='active' ORDER BY s.started_at DESC,s.id]],{})) do
    if live(r,here) then
      rows[#rows+1]={id=r.session_id,title=r.title,objective=r.objective}
    end
  end
  return rows
end
function M.pending(owner,sid,rid)
  return query("SELECT id FROM steering_inbox WHERE owner=? AND session_id=? AND run_id=? AND state='queued' LIMIT 1",{owner,sid,rid})[1]~=nil
end
-- Submission committed before admission fences dispatch. After admission, the
-- call is in flight: steering cannot undo it or promise to cancel its effects.
function M.admit(owner,sid,rid)
  return memory.transaction(function()
    return not M.pending(owner,sid,rid)
  end)
end
function M.consume(owner,sid,rid)
  return memory.transaction(function()
    local rows=query("SELECT * FROM steering_inbox WHERE owner=? AND session_id=? AND run_id=? AND state='queued' ORDER BY ordinal",{owner,sid,rid})
    for _,row in ipairs(rows) do
      row.message_seq=memory.append_turn_in_transaction(sid,{id=row.id,role='user',content=row.text,images=decode_images(row.images),
        trace={{kind='steering',version=1,id=row.id,run_id=rid,state='read'}}})
      exec("UPDATE steering_inbox SET state='read',read_at=?,message_seq=? WHERE id=?",{host.now(),row.message_seq,row.id})
      row.state='read'
    end
    return rows
  end)
end
return M
