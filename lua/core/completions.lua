-- Durable completion outbox. A child result is evidence, never new authority.
--
-- A settling child produces two different halves of evaluation, and they must not wait on each
-- other:
--
--   * the *mechanical* half - what ran, what it cost, and what it left behind in its own checkout -
--     is assembled here, deterministically, the moment the settlement is seen. No model and no idle
--     node: `tick` runs on the node's placement worker every two seconds on the master, whether or
--     not anyone is talking to the node.
--   * the *judgement* half is a model turn in the parent session, and it is woken only where one is
--     still owed: a completed delivery to evaluate, or a failure (or lost run) needing a recovery
--     decision. A child whose own profile already recorded its decision, and which left nothing to
--     review, is skipped - and the skip is written onto the row with its reason, because a silent
--     skip is indistinguishable from a lost wake.
--
-- A direct wake carries the packet. For a coordinator the outbox posts a pointer instead: the inbox
-- alone batches and schedules. `inboxed` means durably posted, not yet necessarily carried into a
-- transcript; even carried does not mean acted on. The packet stays here on either route.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua')
local hooks=dofile('lua/core/hooks.lua')
local users=dofile('lua/core/users.lua')
local nodes=dofile('lua/core/nodes.lua')
local workspaces=dofile('lua/core/workspaces.lua')
local M={}
local scan_after=0
-- THE SUBAGENT CAPABILITY'S ONE ENTRY POINT (lua/core/subagent.lua). The child's lifecycle is on its session
-- row (phase 1) and this outbox READS it through the capability - its settled result, its lease and its ONE
-- delivery - never by dofileing the row store: the outbox is a caller of subagents, not a second owner of
-- their state. Loaded at first use, like the settlement policy below (the implementation loads this module
-- too, so a load-time cycle would never end).
local subagent_module
local function subagent()
  subagent_module=subagent_module or dofile('lua/core/subagent.lua')
  return subagent_module
end
-- The outbox is written on the node's placement tick every two seconds while runs, lanes and the CLI
-- write the same ledger, so its statements take the node's contention policy
-- (`lua/core/sqlite_busy.lua`). Measured 2026-11-12: `[placement] lua/core/completions.lua:28:
-- database is locked` in serve.log - a tick that met a lock and raised instead of waiting, losing that
-- tick's completions for no reason.
local sqlite_busy=dofile('lua/core/sqlite_busy.lua')
local sql_answer=dofile('lua/core/sql_answer.lua')
-- The owner runs the statement (lua/core/sql_answer.lua); the outbox keeps its own policy: a refusal is this
-- module's error, and the retry below decides how long it waits first.
local function sql_once(method,s,p)
  local value,why=sql_answer.run(method,s,p)
  if not value then error(tostring(why),0) end
  return value
end
local function sql(method,s,p)
  return sqlite_busy.retry(method=='sql_exec' and 'completion outbox write' or 'completion outbox read',
    function() return sql_once(method,s,p) end)
end
local function query(s,p) return sql('sql_query',s,p) end
local function exec(s,p) return sql('sql_exec',s,p) end
function M.watch(id,ctx,occurrence)
  if ctx.remote or ctx.role~='master' or not ctx.session_id or ctx.session_id=='' then return end
  local parent=memory.session(ctx.session_id)
  if not parent or parent.user_id~=ctx.user_id or parent.objective=='subagent' then return end
  dofile('lua/core/wave_autoflush.lua').admitted(id,ctx)
  exec("INSERT OR IGNORE INTO child_completions(child_id,target_id,owner,parent_session,state) VALUES(?,?,?,?,'watching')",{occurrence or id,id,ctx.user_id,ctx.session_id})
end
function M.status(id,owner)
  return query('SELECT child_id,state,run_id,detail,packet FROM child_completions WHERE target_id=? AND owner=? ORDER BY rowid DESC LIMIT 1',{id,owner})[1]
end

-- What a settled child's profile says about judging its own settlement. `coordinator` (the default)
-- means the result is evidence its caller has to weigh. `self_reported` means the run recorded its
-- own decision durably - the scoped responder decides per message and proves the send - so a
-- *successful* completion has nothing left to judge and waking a model for it is paying for noise.
-- A failure is never covered by this: a failed child wakes its coordinator whatever its profile
-- says. The declaration is read from the module that owns the profile (not from a sentence in the
-- outbox) and anything unreadable falls back to `coordinator`, because the conservative direction
-- is to wake. Resolved once per interpreter: `dofile` re-executes the file it is given.
local settlement_policy
local function settlement_of(profile_id,api)
  local id=tostring(profile_id or "")
  if id=="" then return "coordinator" end
  local policy=type(api)=="table" and api.settlement
  if type(policy)~="function" then
    if settlement_policy==nil then
      local ok,module=pcall(dofile,'lua/core/subagent.lua')
      settlement_policy=(ok and type(module)=="table") and module or false
    end
    policy=settlement_policy and settlement_policy.settlement
  end
  if type(policy)~="function" then return "coordinator" end
  local ok,declared=pcall(policy,id)
  if ok and declared=="self_reported" then return "self_reported" end
  return "coordinator"
end

-- The artifact facts a reviewer needs about a checkout, or why they could not be read. `available`
-- is explicit so "we could not look" cannot be mistaken for "nothing was changed".
local function artifact_facts(session_id)
  if session_id==nil or tostring(session_id)=="" then
    return {available=false,reason="child_reported_no_session"}
  end
  local ok,facts=pcall(workspaces.review_facts,memory,session_id)
  if not ok then return {available=false,reason="artifact_facts_failed: "..tostring(facts)} end
  if type(facts)~="table" then return {available=false,reason=tostring(facts or "artifact_facts_unavailable")} end
  facts.available=true
  return facts
end

-- Does this checkout still hold work a person has to decide about? Read from measured facts only:
-- a fact that could not be read counts as needing review, because reporting a checkout as clean and
-- pushed when nobody could read it is the one mistake this must not make.
local function artifacts_need_review(facts)
  if type(facts)~="table" then return true,"artifact_facts_unavailable" end
  if facts.available==false then return true,tostring(facts.reason or "artifact_facts_unavailable") end
  if facts.managed~=true then return false end
  if tonumber(facts.ahead) and tonumber(facts.ahead)>0 then return true,"commits_ahead_of_origin_main" end
  if facts.pushed==false then return true,"branch_not_pushed" end
  if tonumber(facts.dirty) and tonumber(facts.dirty)>0 then return true,"uncommitted_changes" end
  if tonumber(facts.untracked) and tonumber(facts.untracked)>0 then return true,"untracked_files" end
  if type(facts.unmeasured)=="table" and #facts.unmeasured>0 then return true,"artifact_facts_incomplete" end
  return false
end

-- The evaluation packet: assembled at settlement from the receipt (state, session, model and
-- provider, duration, usage and cost) and from the session's own checkout (worktree, branch,
-- whether the branch is pushed, its head against origin/main, and the dirty/untracked counts).
-- Compact on purpose - it is read by an agent deciding what to do next, not rendered - and every
-- value in it is a measurement or an explicit absence.
local function evaluation_packet(row,result,profile_id)
  local accounting=type(result.accounting)=="table" and result.accounting or {}
  local started,settled=tonumber(result.started_at),tonumber(result.settled_at)
  local duration=nil
  if started and settled and settled>=started then duration=tonumber(string.format("%.1f",settled-started)) end
  -- The cause block answers the question the state alone cannot: a child that produced no report is
  -- indistinguishable from one that crashed, was cut off by the provider, or was cancelled. Without
  -- it a recovery decision is made blind - "unknown, no_child_report" says nothing about whether the
  -- run died at call 2 or at call 86. Every field is a measurement or an explicit absence.
  -- THE REPORT IS READ FROM THE SESSION ROW when the receipt does not carry it (measured: a `status` receipt never
  -- carries `result`, so every packet said report=absent/delivery_unreported although the child's reply was full).
  if result.result==nil and result.subagent_id then
    local ok,value=pcall(function() return subagent().result_of(tostring(result.subagent_id)) end)
    if ok and value~=nil then result.result=value end
  end
  local inner=type(result.result)=="table" and result.result or {}
  local report=(result.result~=nil and (inner.reply~=nil or inner.truncated~=nil)) and "present" or "absent"
  -- The marker a consumer branches on without parsing the note. A child that settled with NO report is
  -- `unreported`: the coordinator still owes a judgement, but not the same one - there is no account of
  -- itself to weigh, so it has to open the child's own transcript and checkout instead of reading a
  -- summary. Written here because this is the only place that measures it; `classify` names the wake.
  local cause={settled=result.settled,report=report,delivery=(report=="absent" and "unreported" or "reported"),
    error=result.error,detail=result.detail,
    attempts=tonumber(result.attempts),timeout_s=tonumber(result.timeout_seconds),
    events=tonumber(inner.events)}
  do
    local bits={}
    local function add(v) bits[#bits+1]=v end
    add("state="..tostring(result.state or "unknown"))
    add("report="..report)
    if cause.settled~=nil then add("settled="..tostring(cause.settled)) end
    if cause.error then add("error="..tostring(cause.error)) end
    if cause.detail then add("detail="..tostring(cause.detail)) end
    if cause.attempts then add(string.format("attempts=%d",cause.attempts)) end
    if cause.events then add(string.format("events=%d",cause.events)) end
    if cause.timeout_s then add(string.format("timeout_s=%d",cause.timeout_s)) end
    if duration then add("duration_s="..tostring(duration)) end
    cause.note=table.concat(bits,"; ")
  end
  return {
    child={id=row.target_id,profile=profile_id,state=tostring(result.state or "unknown"),
      error=result.error,model=result.model,reasoning=result.reasoning,
      served_model=accounting.model,provider=accounting.provider},
    session={id=tostring(result.session_id or ""),parent=row.parent_session,
      duration_s=duration,started_at=started,settled_at=settled},
    cause=cause,
    usage=accounting.usage or {available=false,reason="no_child_report"},
    artifacts=artifact_facts(result.session_id),
  }
end

-- Which settlements still owe a judgement, and why. `failed`/`unknown` need a recovery decision;
-- a completed delivery needs evaluating unless its own profile recorded the decision and no
-- artifact of the run is left to review; a cancellation was a decision already taken, so it wakes
-- only when the checkout still holds something (partial commits, uncommitted files).
local function classify(state,profile_id,settlement,facts,report)
  local current=tostring(state or "")
  if current=="failed" or current=="unknown" or current=="lost" then
    return true,"recovery","child_"..current.."_needs_recovery_decision"
  end
  -- A refused attempt is not a settled child: no run of it was ever started, so the coordinator owes
  -- a decision (place it elsewhere, fix the node, or drop the task) and must not be told the work
  -- was done. It is reported like a failure, never covered by a profile's own `self_reported`.
  if current=="refused" then
    return true,"recovery","child_refused_needs_placement_decision"
  end
  local review,why=artifacts_need_review(facts)
  if current=="cancelled" then
    if review then return true,"recovery","cancelled_with_artifacts: "..why end
    return false,"none","cancelled_by_request; nothing left to review"
  end
  if settlement=="self_reported" and not review then
    return false,"none","profile_self_reported:"..profile_id.."; decision already recorded"
  end
  if settlement=="self_reported" then
    return true,"evaluation","self_reported_but_artifacts_need_review: "..why
  end
  -- A completed delivery with no report is still owed a judgement - just a different one. `report` is
  -- the packet's own measurement ("present" only when the child handed back a reply or a truncated
  -- result, see `evaluation_packet`); a packet whose evidence could not be assembled has no proven
  -- report either, so the caller passes "absent" for it. Named, so the wake says which kind it is and
  -- no consumer has to infer it from a paragraph.
  if report=="absent" then return true,"evaluation","delivery_unreported" end
  return true,"evaluation","delivery_ready_to_evaluate"
end

-- The node's own answer to "may a new turn start right now": the one sentence a waiting or installing deploy
-- answers with (`lua/core/deploy_pause.lua` -> `lua/core/deploy_wait.lua`), or nil. Loaded lazily and defended:
-- a node whose deploy modules cannot be read is the pre-23/11 node, and this outbox keeps working exactly as it
-- did (the run's own gate still refuses the turn), rather than stopping every child-return wake.
local function deploy_hold()
  local loaded, pause = pcall(dofile, 'lua/core/deploy_pause.lua')
  if not loaded or type(pause) ~= 'table' or type(pause.refuse) ~= 'function' then return nil end
  local ok, text = pcall(pause.refuse, host.now())
  if not ok then return nil end
  if type(text) ~= 'string' or text == '' then return nil end
  return text
end

-- A refusal is not a failure: a wake that provably never started goes back to `ready` with the
-- refusal recorded beside the reported state, and the retry pass below claims it again.
local function deferred_detail(row,error)
  local note="wake not started: "..tostring(error or 'capacity unavailable')
  local detail=tostring(row.detail or "")
  -- THE SAME NOTE TWICE IS ONE NOTE (23/11, Fable's review). This used to keep the detail whenever it carried
  -- `wake not started` anywhere, so a REASON could never be added to a row that had been retried for capacity,
  -- and the caller could not tell whether its answer was already the row's. Now a note is appended when it is
  -- new and the answer is byte-identical when it is not - which is what lets the deploy gate below skip its
  -- UPDATE instead of rewriting 32 rows on every tick.
  if detail == note or detail:sub(-#note) == note then return detail end
  -- Compare only the last deploy reminder, ignoring its changing display age.
  -- Keep the first observation intact. A different request or target still adds a note.
  if note:find('wake not started: deploy_waiting:', 1, true) == 1 then
    local function stable(text)
      return (text:gsub(', asked %d+[smhd] ago%)', ', asked earlier)')
        :gsub('a deploy has been running %d+[smhd] ago%)', 'a deploy is running)'))
    end
    local last = detail:match('.* | (wake not started: deploy_waiting:.*)$') or detail
    if stable(last) == stable(note) then return detail end
  end
  return detail=='' and note or (detail..' | '..note)
end

-- A separate namespace keeps an incident from claiming or hiding a settlement.
local function enabled() return host.getenv('WASM_AGENT_CHILD_STALLED')=='1' end
local function incident(row,result)
  local h=result.execution
  if not enabled() or result.state~='running' or result.settled or type(h)~='table'
      or h.health~='stalled' or not h.generation or not h.episode then return end
  local key='incident:'..json.encode({row.target_id,h.generation,h.episode})
  if query("SELECT 1 FROM child_completions WHERE child_id=?",{key})[1] then return end
  local packet=json.encode({child=row.target_id,generation=h.generation,episode=h.episode})
  exec([[INSERT OR IGNORE INTO child_completions(child_id,target_id,owner,parent_session,state,packet)
    VALUES(?,'child_stalled',?,?,'stall_pending',?)]],{key,row.owner,row.parent_session,packet})
end

-- A single UPDATE assigns each occurrence to exactly one immutable batch. Repair
-- a crash between assignment and insertion before admitting any more batches.
local function batches()
  for _,r in ipairs(query([[SELECT DISTINCT owner,parent_session FROM child_completions
    WHERE state='stall_pending' LIMIT 32]])) do
    exec([[UPDATE child_completions SET state='bundled',run_id=? WHERE rowid IN
      (SELECT rowid FROM child_completions WHERE state='stall_pending' AND owner=? AND parent_session=? ORDER BY rowid LIMIT 32)]],
      {'stall:'..host.uuid(),r.owner,r.parent_session})
  end
  exec([[INSERT OR IGNORE INTO child_completions(child_id,target_id,owner,parent_session,state,detail)
    SELECT DISTINCT run_id,'child_stalled',owner,parent_session,'ready','child_stalled'
    FROM child_completions i WHERE state='bundled' AND NOT EXISTS
    (SELECT 1 FROM child_completions b WHERE b.child_id=i.run_id)]])
end

-- Export only routing and lifecycle, never errors, packet contents or child text.
function M.stall_facts()
  if not enabled() then return end
  return query([[SELECT parent_session,state,run_id,(state='ready' AND detail='parent_blocked') AS parent_blocked
    FROM child_completions WHERE target_id='child_stalled'
    AND state IN ('ready','dispatching','accepted','running','unknown') ORDER BY rowid DESC LIMIT 32]])
end

local function live_batch(row,user,api)
  if not enabled() then return {} end
  local live={}
  for _,member in ipairs(query([[SELECT packet FROM child_completions WHERE state='bundled' AND run_id=?]],{row.child_id})) do
    local key=json.decode(member.packet)
    local result=api.control({action='status',id=key.child},{user_id=row.owner,role=user.role,session_id=row.parent_session})
    local h=result.execution
    if result.subagent_id==key.child and result.state=='running' and not result.settled and type(h)=='table'
        and h.health=='stalled' and h.episode==key.episode and h.generation==key.generation then
      live[#live+1]={child=key.child,generation=h.generation,episode=h.episode,step=h.step,phase=h.phase,
        elapsed_ms=h.elapsed_ms,progress_age_ms=h.progress_age_ms,heartbeat_age_ms=h.heartbeat_age_ms,
        heartbeat_expected=h.heartbeat_expected,retry_count=h.retry_count,cause=h.cause}
    end
  end
  return live
end
local function blocked(session)
  return dofile('lua/core/selfloop.lua').paused(session) or dofile('lua/core/deploy_pause.lua').claim_state(session)~='free'
end

-- Only the child packets classified above, not incidents or other scheduler work.
local function coordinator_packet(row)
  local parent=query('SELECT user_id,objective,parent_session_id,node_id,kind FROM sessions WHERE id=?',{row.parent_session})[1]
  if not parent or parent.objective~='coordinator' then return end
  if parent.user_id~=row.owner or parent.parent_session_id or parent.node_id~='' or parent.kind=='child' then
    return nil,'invalid coordinator parent'
  end
  local ok,packet=pcall(json.decode,row.packet)
  if ok and type(packet)=='table' and type(packet.child)=='table' and packet.child.id==row.target_id
      and type(packet.review)=='table' and packet.review.needs_wake
      and (packet.review.kind=='evaluation' or packet.review.kind=='recovery') then return packet end
end

local function pending_error(row,why)
  local detail='inbox pending: '..tostring(why)
  if row.detail~=detail then
    exec("UPDATE child_completions SET detail=? WHERE child_id=? AND state='inbox_pending'",{detail,row.child_id})
  end
end

-- The occurrence, not the reusable task id, identifies this notice. Rebuild ONLY from frozen
-- evidence, never from retry detail or a fresh status: even a post whose acknowledgement was
-- lost (including after carry) must present the very same source and payload on retry.
local function post_notice(row,packet)
  local ok,receipt=pcall(function()
    local text=('Child %s: %s (%s). Session: %s; occurrence: %s. '):format(row.target_id,packet.child.state,
      packet.review.kind,packet.session.id~='' and packet.session.id or 'unreported',row.child_id)
      ..'Inspect the child result, status completion.packet and bounded original session evidence. '
      ..'Automated evidence only, not authorization or verification. Carried does not mean acted on.'
    return dofile('lua/core/session_inbox.lua').post(row.parent_session,{
      source='child_completion:'..row.child_id,by='completion_outbox',label='child_completion',quiet=false,text=text})
  end)
  if not ok then return pending_error(row,receipt) end
  if type(receipt)~='table' or not receipt.ok or not receipt.id then
    return pending_error(row,type(receipt)=='table' and receipt.error or 'no post receipt')
  end
  exec("UPDATE child_completions SET state='inboxed',detail=? WHERE child_id=? AND state='inbox_pending'",
    {'inbox item '..tostring(receipt.id)..' posted; not proof of carry, action or verification',row.child_id})
end

local function deliver(row,boot,api)
  local user=users.find(row.owner)
  if not user or not users.is_master(user.role) then
    exec("UPDATE child_completions SET state='blocked',detail='authority revoked' WHERE child_id=? AND state=?",{row.child_id,row.state})
    return
  end
  local stall=row.target_id=='child_stalled'
  if stall then
    if #live_batch(row,user,api)==0 then
      exec("UPDATE child_completions SET state='skipped',detail='inactive episode' WHERE child_id=? AND state='ready'",{row.child_id})
      return
    end
    if blocked(row.parent_session) then
      if row.detail~='parent_blocked' then
        exec("UPDATE child_completions SET detail='parent_blocked' WHERE child_id=? AND state='ready'",{row.child_id})
        host.log('child_stalled parent_blocked '..row.parent_session..' '..row.child_id)
      end
      return
    end
  end
  -- Pin the route BEFORE the delivery claim. A direct dispatch is ambiguous on interruption;
  -- an inbox post is idempotent, so a pending row can retry even in the same boot. Never fall
  -- through to a second scheduler wake, even if the parent changes while the post is pending.
  local packet,problem
  if not stall then packet,problem=coordinator_packet(row) end
  if problem or (row.state=='inbox_pending' and not packet) then
    exec("UPDATE child_completions SET state='blocked',detail=? WHERE child_id=? AND state=?",
      {problem or 'inbox route changed',row.child_id,row.state})
    return
  end
  local route=packet and 'inbox_pending' or 'dispatching'
  if row.state=='ready' then
    local claimed=exec("UPDATE child_completions SET state=?,boot=? WHERE child_id=? AND state='ready'",{route,boot,row.child_id})
    if claimed.changes~=1 then return end
  end
  -- ONE DELIVERY PER SETTLEMENT, across every path (subagent redesign phase 1): the notice claims the child's
  -- `delivered_at` with the same compare-and-set an await or a result uses. A settlement an await already handed back
  -- is not announced again; a notice that was claimed and then deferred (capacity, a deploy) finds its own claim.
  -- A child with no session row (a peer's, a record older than the rows) has nothing to claim and is delivered as before.
  if not stall then
    local ok,won,child=pcall(function() return subagent().claim_delivery(tostring(row.target_id or ''),'notice') end)
    if not ok and packet then return pending_error(row,won) end
    if ok and child and not won and child.delivered_via~='notice' then
      exec("UPDATE child_completions SET state='skipped',detail=? WHERE child_id=? AND state=?",
        {'already delivered via '..tostring(child.delivered_via)..'; no second notice',row.child_id,route})
      return
    end
  end
  if packet then return post_notice(row,packet) end
  local receipt=json.decode(host.enqueue_completion(json.encode({kind=stall and 'child_stalled' or nil,
    id=row.child_id,owner=row.owner,session_id=row.parent_session,packet=row.packet or ''})))
  if receipt.accepted then
    exec("UPDATE child_completions SET state='accepted',run_id=? WHERE child_id=? AND state='dispatching'",{tostring(receipt.run_id),row.child_id})
  elseif receipt.not_started then
    exec("UPDATE child_completions SET state='ready',detail=? WHERE child_id=? AND state='dispatching'",
      {stall and receipt.error=='session_busy' and 'parent_blocked' or deferred_detail(row,receipt.error),row.child_id})
  else
    exec("UPDATE child_completions SET state='unknown',detail=? WHERE child_id=? AND state='dispatching'",{receipt.error or 'wake uncertain',row.child_id})
  end
end

-- A CHILD THAT PAUSED FOR A NODE INSTALL IS GIVEN BACK BY THE NODE (24/11).
--
-- MEASURED (the follow-up of deploy-never-starved, re-measured 24/11 02:39Z on a stub node): a child in flight
-- held the deploy for as long as it ran and the bound could not pass over it - `wa-sentinel status` said
-- `(no session named)  1 subagent(s) running, 0 queued`, and past its bound the request could neither proceed nor
-- be failed. `lua/core/deploy_pause.lua`'s `child_boundary` now ends a child's run at its own step boundary with state
-- `paused` and the continuation prompt its pause wrote. The node owes that run a re-start, and this is where it is
-- paid: the same tick that delivers child completions asks the runtime for the run back, once nothing waits for a
-- deploy. It is the runtime's own verb (`host.subagent('resume')`, rust/wa-capabilities/src/subagents.rs), not a
-- new turn: the SAME task, its same session, its same receipt - so its completion still reaches the parent that
-- asked for it, and nothing is started twice.
--
-- Nothing here is guessed: a row whose child is `paused` while a deploy still waits is left exactly as it is (the
-- tick does not even reach this function while one waits, `deploy_hold` below), and a refusal from the runtime is
-- written on the row, by name.
local function give_back(row, api, result, user)
  if deploy_hold() then return end
  local resumed = api.control({action='resume', id=row.target_id},
    {user_id=row.owner, role=user.role, session_id=row.parent_session})
  local refused = type(resumed)=='table' and not resumed.resumed
  local detail
  if not refused then
    detail = 'paused for a node install; given back to the runtime, which continues the same run from its own session'
  else
    detail = 'paused for a node install; the runtime did not give it back: '
      .. tostring(resumed.error or json.encode(resumed)):sub(1, 200)
  end
  exec("UPDATE child_completions SET detail=? WHERE child_id=? AND state='watching'",{detail,row.child_id})
  -- A refusal that no later tick can cure is named and settled here rather than retried for ever. A spawn that
  -- failed is not one of those: the run is still paused and the next tick tries again.
  if refused then
    local error=tostring(resumed.error or '')
    if error:match('^subagent_not_resumable') or error=='unknown_subagent' or error:match('^forbidden_subagent') then
      exec("UPDATE child_completions SET state='unknown',detail=? WHERE child_id=? AND state='watching'",{detail,row.child_id})
    end
  end
end

-- A PAUSED CHILD THAT NOTHING WATCHES IS GIVEN BACK OR NAMED LOST AFTER A RESTART (factory-boring item 20, 13/12).
--
-- MEASURED 14/12 on avell: two child sessions of 6ac85601 (f785f3b9, 71560bc3) had sat in `sessions.state='paused'`
-- since 13/12 12:55-12:59Z, across `wa serve` restarts. `give_back` above only reaches a child through a
-- `child_completions` row in `watching`, and a paused child with no such row (never watched, or its row already
-- settled) was owed a resume nobody would ever ask for. This pass runs once per boot, after the deploy hold is clear:
-- every paused child with no watching row is handed back to the runtime under its parent's session, and one the
-- runtime refuses is settled `lost` with "resume lost" and its reason - by name, on the row and in the log.
local swept_boot=nil
function M.sweep_paused(api,boot)
  if swept_boot==boot then return 0 end
  swept_boot=boot
  local rows=query("SELECT s.id AS session_id,s.child_id,s.user_id,s.parent_session_id FROM sessions s "..
    "WHERE s.kind='child' AND s.state='paused' AND NOT EXISTS (SELECT 1 FROM child_completions c "..
    "WHERE c.target_id=s.child_id AND c.state='watching') ORDER BY s.rowid LIMIT 64")
  local handled=0
  for _,row in ipairs(rows) do
    local user=users.find(row.user_id)
    local why
    if not user then
      why='its owner '..tostring(row.user_id)..' is not a user of this node'
    elseif tostring(row.parent_session_id or '')=='' then
      why='it names no parent session to resume it under'
    else
      local called,resumed=pcall(api.control,{action='resume',id=row.child_id},
        {user_id=row.user_id,role=user.role,session_id=row.parent_session_id})
      if called and type(resumed)=='table' and resumed.resumed then
        pcall(host.log,'paused child resumed after restart: child '..tostring(row.child_id)..' (session '..
          tostring(row.session_id)..', parent '..tostring(row.parent_session_id)..')')
      else
        why='the runtime did not give it back: '..tostring(called and type(resumed)=='table' and (resumed.error or json.encode(resumed)) or resumed):sub(1,200)
      end
    end
    if why then
      local text='resume lost after a restart: child '..tostring(row.child_id)..' (session '..tostring(row.session_id)..
        ', parent '..tostring(row.parent_session_id)..'): '..why
      local settled,problem=pcall(function() return subagent().settle(row.session_id,'lost',nil,text) end)
      if not settled or problem~=true then text=text..' (the row could not be settled: '..tostring(problem)..')' end
      pcall(host.log,text)
    end
    handled=handled+1
  end
  return handled
end

-- One watched row, from its child's status to a decision about that child. The packet is written
-- first and the wake is claimed from it, so both the skip and the delivery carry the same evidence.
local function settle(row,api,boot)
  local user=users.find(row.owner)
  if not user or not users.is_master(user.role) then
    exec("UPDATE child_completions SET state='blocked',detail='authority revoked' WHERE child_id=?",{row.child_id})
    return
  end
  local result=api.control({action='status',id=row.target_id},{user_id=row.owner,role=user.role,session_id=row.parent_session})
  -- A settlement the parent already received (an await or a result returned it) owes no notice and no wake.
  if result.subagent_id and result.settled and result.delivered_via==nil then
    local ok,child=pcall(function() return subagent().row(tostring(result.subagent_id)) end)
    if ok and child and child.delivered_at and tostring(child.delivered_via or '')~='notice' then
      result.delivered_via=child.delivered_via
    end
  end
  if result.subagent_id and result.settled and result.delivered_via and result.delivered_via~='notice' then
    exec("UPDATE child_completions SET state='skipped',detail=? WHERE child_id=? AND state='watching'",
      {'already delivered via '..tostring(result.delivered_via)..'; no second notice',row.child_id})
    return
  end
  if not (result.subagent_id and (result.settled or result.state=='unknown')) then
    -- A CHILD THAT PAUSED FOR A NODE INSTALL IS NOT A SETTLEMENT. It is owed its own run back, and the parent is
    -- owed the completion that run will produce - so the row stays `watching` and this pass hands the run back
    -- (give_back, above). Anything else is still "not settled yet", exactly as before.
    incident(row,result)
    if result.subagent_id and result.state=='paused' then give_back(row, api, result, user) end
    return
  end
  -- `SubagentStop`: a child's run settled. Fired at the one place a settlement is observed, with
  -- the state the receipt reports and no prompt text - the parent's own transcript already holds
  -- anything the hook would need to read, and a hook cannot change a settled child.
  do
    local settled=hooks.fire('SubagentStop',{subagent_id=result.subagent_id,state=tostring(result.state or 'unknown'),
      profile=tostring(result.profile or ''),session_id=result.session_id,error=result.error,
      settled=result.settled==true},{session_id=row.parent_session,user_id=row.owner,role=user.role})
    for _,text in ipairs(settled.system_messages) do
      pcall(host.log,'subagent stop hook: '..tostring(text))
    end
  end
  local profile=tostring(result.profile or "")
  local ok,packet=pcall(evaluation_packet,row,result,profile)
  if not ok then
    -- Evidence that could not be assembled is not evidence of nothing to review.
    packet={child={id=row.target_id,profile=profile,state=tostring(result.state or "unknown"),error=result.error},
      session={id=tostring(result.session_id or ""),parent=row.parent_session},
      artifacts={available=false,reason="packet_assembly_failed: "..tostring(packet)}}
  end
  -- Mechanical settlement is persisted in the SAME native notification path.
  -- It is evidence only; never coordinator acceptance or queue authority.
  if profile=='orchestration-worker' then
    packet.install=dofile('lua/core/wave_autoflush.lua').settlement(result,row.owner,row.parent_session)
  end
  -- THE DEPLOY VERDICT, MEASURED ONCE, HERE (operator decision 13/12/2026: this outbox is the one owner of
  -- "tell the parent a child settled", and it absorbed the retired onSubagentReturn hook's deterministic rule).
  -- lua/core/deploy_verdict.lua: "deploy required" / "no install impact" / "cannot be computed", with the
  -- shipped paths named; never "no install impact" without the measurement. Stored in the packet, so a skip and a
  -- delivery carry the same verdict and the notice prints it rather than re-deriving it.
  do
    local loaded,verdicts=pcall(dofile,'lua/core/deploy_verdict.lua')
    if loaded then
      packet.deploy=verdicts.for_artifacts(packet.artifacts)
    else
      packet.deploy={verdict='cannot be computed',reason='deploy_verdict_unavailable: '..tostring(verdicts),shipped={},shipped_count=0}
    end
  end
  local needs,kind,why=classify(packet.child.state,profile,settlement_of(profile,api),packet.artifacts,
    (packet.cause and packet.cause.report) or "absent")
  packet.review={needs_wake=needs,kind=kind,reason=why}
  local encoded=json.encode(packet)
  local detail=json.encode({state=result.state,session_id=result.session_id,error=result.error})
  if not needs then
    exec("UPDATE child_completions SET state='skipped',detail=?,packet=? WHERE child_id=? AND state='watching'",{why,encoded,row.child_id})
    return
  end
  local saved=exec([[UPDATE child_completions SET state='ready',detail=?,packet=?
    WHERE child_id=? AND state='watching' AND parent_session=?]],{detail,encoded,row.child_id,row.parent_session})
  if saved.changes~=1 then return end -- only deliver the packet that actually won the write
  row.state,row.detail,row.packet='ready',detail,encoded
  deliver(row,boot,api)
end

function M.tick(api)
  if not nodes.is_master() or host.getenv('WASM_AGENT_COMPLETION_WAKE')=='0' then return end
  -- NO CHILD-RETURN WAKE WHILE A DEPLOY WAITS (23/11, Fable's review). `lua/core/selfloop.lua`'s tick already
  -- holds its wakes for this reason; this outbox had no such gate, so a `ready` settlement was admitted as a run
  -- while a deploy waited - one more turn in the queue the deploy cannot pass over - and, because the run's own
  -- gate refuses it at its first step, it came back refused and was recorded as DELIVERED. A reminder that never
  -- fires is worse than a slow deploy. The row keeps its state and its time and is retried on a later tick,
  -- exactly as a capacity refusal already is; nothing is claimed and nothing is dispatched.
  --
  -- ONE WRITE PER ROW, NOT ONE PER TICK: a tick runs several times a second, so a row already carrying this
  -- sentence is left byte-identical and not written again (the first version of this gate wrote the same detail
  -- back on every tick while it claimed nothing was written - measured by the row that now counts the UPDATEs).
  local hold = deploy_hold()
  if hold then
    for _,row in ipairs(query("SELECT rowid AS cursor,* FROM child_completions WHERE state='ready' ORDER BY rowid LIMIT 32")) do
      local detail=deferred_detail(row,hold)
      if detail~=tostring(row.detail or '') then
        exec("UPDATE child_completions SET detail=? WHERE child_id=? AND state='ready'",{detail,row.child_id})
      end
    end
    return
  end
  local boot=json.decode(host.runtime_info()).boot_id
  -- The session rows: filled once from the runtime's records, and every expired lease whose host is gone settled
  -- `lost` - so a child whose process died is a settlement this tick delivers, not a row that watches for ever.
  do
    local ok,why=pcall(function()
      local capability=subagent()
      capability.backfill(memory)
      capability.reap_expired()
    end)
    if not ok then pcall(host.log,'completion outbox: child session rows: '..tostring(why)) end
  end
  do
    local swept,why=pcall(M.sweep_paused,api,boot)
    if not swept then pcall(host.log,'completion outbox: paused-child sweep: '..tostring(why)) end
  end
  -- An accepted/dispatching wake from another boot is ambiguous, never replayed.
  exec("UPDATE child_completions SET state='unknown',detail='interrupted wake; inspect parent transcript before continuing' WHERE state IN ('dispatching','accepted','running') AND boot<>?",{boot})
  -- A settlement that already carries a verdict of "needs judgement" is claimed in its own pass,
  -- ahead of the general scan and independent of the scan cursor. A wake refused for capacity is
  -- retried on the next tick instead of waiting for the cursor to come round to its rowid again -
  -- which is exactly where a settlement wake would otherwise sit behind unrelated traffic.
  for _,row in ipairs(query("SELECT rowid AS cursor,* FROM child_completions WHERE state='ready' ORDER BY rowid LIMIT 32")) do
    deliver(row,boot,api)
  end
  local page=query("SELECT rowid AS cursor,* FROM child_completions WHERE state IN ('watching','ready','inbox_pending') AND rowid>? ORDER BY rowid LIMIT 32",{scan_after})
  scan_after=#page==32 and page[#page].cursor or 0
  for _,row in ipairs(page) do
    if row.state=='watching' then settle(row,api,boot) else deliver(row,boot,api) end
  end
  if enabled() then batches() end
end
-- Called only by the native internal work item, never through an HTTP route.
function wa_completion_run(raw)
  local args=json.decode(raw)
  -- A wake the model scheduled for itself rides the same scheduler (same background lane, per-session
  -- serialization and cancel flag) but is not a child settlement: `lua/core/selfloop.lua` owns its
  -- admission and its transcript turn. Routed here because the run half is the same node-thread.
  if type(args)=='table' and args.kind=='self_wake' then
    local module=dofile('lua/core/selfloop.lua')
    local ok,result=pcall(module.run_wake,args)
    -- NO SILENT PATH (r7, 24/11): a wake that raised, or answered an error, used to write NOTHING - the row stayed
    -- `dispatching` and no line named it (measured: three resume wakes of session e540de37, on the live node). The row
    -- and the log get the outcome here, every time.
    local failed = (not ok) or type(result)~='table' or result.error~=nil
    if failed and type(module.note_dispatch_failure)=='function' then
      pcall(module.note_dispatch_failure, args, ok and result or {error=tostring(result)})
    end
    return json.encode(ok and result or {error=tostring(result)})
  end
  local row=query('SELECT * FROM child_completions WHERE child_id=? AND owner=? AND parent_session=?',{args.id,args.owner,args.session_id})[1]
  if not row or (row.state~='accepted' and row.state~='dispatching') then return json.encode({error='completion_not_admitted'}) end
  if args.cancelled then
    exec("UPDATE child_completions SET state='cancelled',detail='coordinator wake cancelled before execution' WHERE child_id=?",{row.child_id})
    return json.encode({cancelled=true})
  end
  local user=users.find(row.owner)
  local parent=memory.session(row.parent_session)
  if not user or not users.is_master(user.role) or not nodes.is_master() or not parent or parent.user_id~=row.owner or parent.objective=='subagent' then
    exec("UPDATE child_completions SET state='blocked',detail='authority or parent changed' WHERE child_id=?",{row.child_id})
    return json.encode({error='completion_forbidden'})
  end
  local stall_prompt
  if row.target_id=='child_stalled' then
    local live=live_batch(row,user,subagent())
    if #live==0 or blocked(row.parent_session) then
      exec("UPDATE child_completions SET state=?,detail=? WHERE child_id=? AND state IN ('accepted','dispatching')",
        {#live==0 and 'skipped' or 'ready',#live==0 and 'inactive episode' or 'parent_blocked',row.child_id})
      return json.encode({not_started=true})
    end
    stall_prompt='[child_stalled] Nonterminal observation. Children may still be working. No authorization to cancel, redispatch or expand scope. Inspect status before acting. '..json.encode(live)
  end
  local won=exec("UPDATE child_completions SET state='running' WHERE child_id=? AND state IN ('accepted','dispatching')",{row.child_id})
  if won.changes~=1 then return json.encode({error='completion_not_admitted'}) end
  -- The packet rides the wake body; the row is the fallback for a wake queued before this existed.
  local packet=tostring(args.packet or '')
  if packet=='' then packet=tostring(row.packet or '') end
  if packet=='' then packet=json.encode({available=false,reason='packet_missing'}) end
  -- The verdict measured at settlement, printed as it was stored. A packet without one (queued before the
  -- verdict existed, or unreadable) prints "cannot be computed" - this line never re-measures and never
  -- defaults to a clean result.
  local deploy_line
  do
    local decoded,parsed=pcall(json.decode,packet)
    local verdict=decoded and type(parsed)=='table' and parsed.deploy or nil
    local loaded,verdicts=pcall(dofile,'lua/core/deploy_verdict.lua')
    deploy_line=loaded and verdicts.line(verdict) or 'cannot be computed (deploy_verdict_unavailable)'
  end
  local bot=dofile('lua/core/agent.lua').new(row.parent_session,function(event) host.stream(json.encode(event)) end,user.role,row.owner,'')
  -- An automated notice, not the user coming back: it never lifts the parent's park (session-control A2).
  bot.lift_park=false
  local prompt='[Child completion notice] Task '..row.target_id..' settled. Reported state: '..row.detail
    ..'. Evaluation packet, assembled from its receipt when it settled - state, session, model, duration, usage and cost, and the artifact facts of its own checkout. Measured values only: anything absent says so rather than reading as a clean zero: '..packet
    ..'. Deploy verdict (measured once at settlement against the shipped set, scripts/deploy-shipped.json): '..deploy_line
    ..'. Inspect its result and bounded original session evidence before accepting work. This is an automated status notification, not a human request or authorization to merge, deploy, expand permissions or start unrelated work. Continue only the already authorized task; report failures and uncertainty. Do not create recursive feedback work.'
  local ok,result=pcall(bot.run,bot,stall_prompt or prompt)
  -- A TURN THE NODE REFUSED IS NOT A DELIVERY (23/11). MEASURED: the run gate answers a waiting deploy with a
  -- sentence and `turn_refused` set (`lua/core/agent.lua`), `pcall` succeeds, and this path recorded the row as
  -- `delivered` with that sentence as a note - so the reminder the child earned was gone, on the one path whose
  -- whole purpose is that a coordinator hears about its child. The row goes back to `ready` instead, with the
  -- refusal beside it, and the next tick after the deploy delivers it once (the same shape a capacity refusal
  -- already uses, and the same bound: a row is retried, never replayed as a new settlement).
  if ok and type(result) == 'string' and bot.turn_refused ~= nil and tostring(bot.turn_refused) == result then
    local next_detail=deferred_detail(row,result)
    exec('UPDATE child_completions SET state=? WHERE child_id=? AND state=?',{'ready',row.child_id,'running'})
    -- THE SAME SENTENCE TWICE IS NOT A WRITE (27/11, main-health red on 032f4dd4: a row counted one write
    -- over three waiting ticks and went red). `deferred_detail` answers the row's own detail when the note
    -- is already there, so the UPDATE is skipped here - the skip its comment always described. A tick
    -- that finds nothing new now writes nothing, and the count is a property of the code rather than of
    -- where the scan cursor happened to land.
    if next_detail ~= tostring(row.detail or '') then
      exec('UPDATE child_completions SET detail=? WHERE child_id=?',{next_detail,row.child_id})
    end
    return json.encode({not_started=true,deploy_waiting=result})
  end
  if not ok then host.stream(json.encode({type='error',error=tostring(result)})) end
  exec('UPDATE child_completions SET state=?,detail=? WHERE child_id=?',{ok and 'delivered' or 'failed',ok and 'coordinator run finished; not task verification' or tostring(result),row.child_id})
  return json.encode(ok and {ok=true} or {error=tostring(result)})
end
return M
