-- Pi1.2-compatible guest protocol over Node-free host.quickjs. Agent/tool policy
-- stays here and in the native dispatcher; JS never receives host capabilities.
-- A tool called with no argument (`await tools.nodes()`) sends the text `undefined`, as a global does.
-- No arguments is {} - in BOTH dispatch loops (native and component). 13/11: only the native loop did
-- this, so the running component loop parsed "undefined" as JSON and died on json_number_invalid.
local function normalize_args(text)
 if text==nil or text=='' or text=='undefined' then return '{}' end
 return text
end
local json=dofile('lua/vendor/json.lua')
local contract=dofile('lua/core/json_contract.lua')
-- What a refusal says: the code, the real cause, the offending input, the fix - one helper, called at
-- the two places a call's value is settled (lua/core/refusal.lua). The two loops pass the SAME `site`
-- on purpose: `scripts/test-codemode-component.lua` compares their refusals field for field (the
-- argument and result hashes of every attempt), so a sentence that named the backend would make the
-- same refusal two different answers. The text says where it came from either way - the script loop,
-- not the parser that noticed.
local refusal=dofile('lua/core/refusal.lua')
-- Reflect in one line (operator 14/11, "combo -> combo -> output reflection -> loop"): every nested call
-- keeps its status and, when it failed, its code; the script result leads with
-- `summary: "read 200 · contacts 400 schema_extra:arguments.query · send 200"`, so the model reads what
-- happened to each call before it reads any payload. Both loops record it; finish() writes the line.
local status_lib=dofile('lua/core/status.lua')
-- The names a tool accepts without its schema declaring them: the runtime's own fields and the synonyms
-- its handlers map, in the ONE list that already exists (lua/core/tool_arguments.lua INTERNAL). The
-- contract layer refuses a name the schema never declares, so the caller that knows the tool passes this.
local accepted_extra
local function extra_names()
 if accepted_extra~=nil then return accepted_extra or nil end
 local ok,module=pcall(dofile,'lua/core/tool_arguments.lua')
 accepted_extra=(ok and type(module)=='table' and type(module.INTERNAL)=='table') and module.INTERNAL or false
 return accepted_extra or nil
end
local function call_status(value) return status_lib.of(value) end
local function call_why(value)
 if type(value)~='table' or (value.ok~=false and value.error==nil) then return nil end
 return tostring(value.code or value.error or ''):match('^[^\n(]*'):sub(1,60)
end
-- What a script receives from a call, the same in both loops (14/11, a real run's email scripts all
-- guessed `r.structuredContent || r.result.structuredContent ... .data`, and a `pgrep` that found nothing
-- killed its script): the evidence keeps the original; the script gets the answer.
--   * a connector read (MCP shape: result.content / result.structuredContent) is its data - the
--     structured `data` when the server gave one, else the structured content, else the text (parsed
--     when it is JSON);
--   * a command that RAN and exited non-zero is a result, not an exception: {ok:true, status:200, code,
--     stdout, stderr, ...}. A timeout, a cancel or a process that never started stays a failure.
--     (That is this function's view; for a command, lua/core/bash_fails.lua then decides whether the script
--     receives it or catches it - bash contract item D.)
local function script_value(value,success)
 if type(value)~='table' then return value,success end
 local result=value.result
 if success and type(result)=='table' and value.tool_call_issued~=nil and (result.structuredContent~=nil or type(result.content)=='table') then
  local sc=result.structuredContent
  if type(sc)=='table' then
   if sc.data~=nil then return sc.data,true end
   return sc,true
  end
  local texts={}
  for _,item in ipairs(result.content) do if type(item)=='table' and item.type=='text' then texts[#texts+1]=tostring(item.text or '') end end
  local text=table.concat(texts,'\n')
  local ok,decoded=pcall(json.decode,text)
  -- The same rule as structured content: a server that answers {data, meta, summary} as TEXT (the
  -- google imap search does) is its data too (14/11: recent.messages was undefined, the model then
  -- read the raw result files with jq and python for eight calls).
  if ok and type(decoded)=='table' then
   if decoded.data~=nil and decoded[1]==nil then return decoded.data,true end
   return decoded,true
  end
  return {text=text},true
 end
 -- The fields are the ones a command result still CARRIES (lua/core/bash_result.lua): code, ok and
 -- output_complete. `settled`/`process_exit_code` moved to the operation record, and a reader left on
 -- them would have made every non-zero exit a thrown error again - the one behaviour this branch exists
 -- to keep (a command that RAN and exited non-zero is a result, not an exception).
 if not success and type(value.code)=='number' and value.code~=0 and value.output_complete~=false
   and value.timed_out~=true and value.cancelled~=true and value.error==nil then
  local out={};for k,v in pairs(value) do out[k]=v end
  out.ok=true;out.status=200
  return out,true
 end
 return value,success
end
local function summary_of(calls)
 if type(calls)~='table' or #calls==0 then return nil end
 local parts={}
 for i,call in ipairs(calls) do
  if i>12 then parts[#parts+1]='+'..(#calls-12)..' more';break end
  local part=tostring(call.name)..' '..tostring(call.status or (call.ok and 200 or 500))..(call.why and call.why~='' and (' '..call.why) or '')
  -- A REMOTE CALL'S STATUS IS NOT ITS EXIT (refusals-that-help (j)). Measured: `tools.remote` bash on a peer
  -- answered status 200 WITH process_exit_code 1 and stderr 'no such column: bucket_id', and the run line said
  -- only 'remote 200' - so a failed command looked like success and its empty stdout read as 'no rows'.
  if call.exit and call.exit~=0 then part=part..' exit='..tostring(call.exit) end
  if call.program then part=part..' '..call.program end
  if call.stderr_bytes and call.stderr_bytes>0 then part=part..' stderr '..tostring(call.stderr_bytes)..' B' end
  parts[#parts+1]=part
 end
 return table.concat(parts,' · ')
end
local output=dofile('lua/core/pure.lua')('lua/core/tool_output.lua')
local telemetry=dofile('lua/core/telemetry.lua')
local presentation=dofile('lua/core/codemode_view.lua')
-- The ergonomics layer the model's script is wrapped in (natural promises, explicit reuse) and the
-- per-scope journal that `results`/`{reuse}`/`prior` read. Both are this node's own code, so both
-- are testable from this tree (`scripts/test-codemode-promises.lua`, `scripts/test-codemode-reuse.lua`).
local harness=dofile('lua/core/pure.lua')('lua/core/codemode_harness.lua')
local session_results=dofile('lua/core/codemode_results.lua')
-- One pending-call handle for every call (docs/CODEMODE.md, "Pending calls"): a call still running
-- after its wait answers {state:"pending", op}, and `wait(op)`/`cancel(op)` resume or stop it. Built
-- on the managed operations the node already supervises - this file only names which tool call an
-- operation is (`lua/core/codemode_pending.lua`).
local pending_calls=dofile('lua/core/codemode_pending.lua')
-- THE STOP NAMES WHAT IT STOPPED (week 1, "Esc stops what it started"). The pending layer answers a
-- stopped call with one sentence (`stop_note`: `stopped: sleep 30, after 0.7 s (nothing survived the
-- 250 ms grace)`), which settles into this run's ctx; the cancel error then carries it, so the reader's
-- own line can say what went with the run. It is display text and a ledger fact, never part of a
-- request the provider sees: the run is over by the time this string exists.
local function cancel_error(ctx)
  local note=type(ctx)=='table' and type(ctx.stop_notice)=='string' and ctx.stop_notice or nil
  if note==nil or note=='' then return 'run_cancelled' end
  return 'run_cancelled: '..note
end
-- What a command's answer keeps for the caller, in one allow-list (lua/core/bash_result.lua).
local bash_result=dofile('lua/core/bash_result.lua')
-- Which failed command throws in a script, and the script-only `nothrow` (lua/core/bash_fails.lua).
local bash_fails=dofile('lua/core/bash_fails.lua')
-- What a connector answers, learned from its settled answers for the connector index (keys only).
local return_shapes=dofile('lua/core/return_shapes.lua')
-- The one owner of what a run ANSWERS (mission run-never-answers-undefined): its `shape_of` is recorded
-- per settled call below, so an answer that came back empty can name the fields its results DID carry.
local run_answer=dofile('lua/core/run_answer.lua')
local connector_name=dofile('lua/core/codemode_policy.lua').connector
local tool_policy=dofile('lua/core/tool_policy.lua')
-- Discovery spellings are parsed in one place: searchTools({names={...}}) and searchTools("select:a,b") are
-- the same request as tool_search, so the guest cannot drift from the outer facade (07/11).
local envelope=dofile('lua/core/envelope.lua')
-- The node's own capability inventory: the same registry the CLI prints and `/health` digests.
local inventory=dofile('lua/core/capability_inventory.lua')
local M={}
-- Control plane stays ordinary where BEING A SINGLE REVIEWABLE ACTION, or owning the session, is the
-- safety argument: delegation/authority/recursion (subagent, integrate, session_worktree, resume_session),
-- session shaping (session_debug, session_fixture), the internal autoflush, and the outer facades
-- (codemode, tool_call, tool_search, capabilities) that have in-sandbox equivalents. Everything else is now
-- callable from a script - connectors (mcp), the user's own shell and client, spells, and every peer
-- capability - with exactly the per-call permission, effect, workspace and binding checks an ordinary call
-- gets (31/10: the operator asked code mode to do everything it can, after a peer effect was refused).
-- Direct-call-only (operator's decision, 11/11): the effect stays one reviewable call with a receipt
-- outside the script, and each entry carries the reason it is not a script step. Everything NOT in this
-- table is callable inside code mode with exactly the per-call permission, effect, workspace and
-- binding checks an ordinary call gets - the fence is this table, never a second policy. A tool that
-- outside would refuse (binding, role, managed capability, operator gate) refuses inside with the same
-- text, because it reaches the same dispatcher.
local DIRECT_ONLY={
 run='it IS the code-mode door: wrapping a run call in a script makes the script call tools.run, and the same script then runs a second time - measured 28/11 as two sessions and two component opens for one call',
 codemode='a script does not nest: a second sandbox inside the first would hide one effect stream behind another',
 tool_call='the outer facade pins definitions into this session\'s loadout; a script calls await tools.<name>(args) directly instead',
 tool_search='the outer facade pins definitions into this session\'s loadout; searchTools answers the same question inside without changing it',
 -- `subagent` is NOT here (phase 4, 08/12): its fact is in lua/core/tool_policy.lua - a top-level script may
 -- start a child (the session's slots, then the script's own effects end), a worker's script is refused by name.
 integrate='landing a worker tip is a single receipted integration action, never a script step',
 session_worktree='it allocates and owns this session\'s worktree; a bound root that re-points mid-script would change what every later call means',
 resume_session='it folds another session into the conversation the script is already running in',
 session_debug='it sets this session\'s recording mode: changing what is recorded mid-script makes the script its own unrecorded effect',
 session_fixture='it exports this session as a fixture while the script is still writing that session',
 wave_autoflush='it installs a durable wave-end obligation for the coordinator; installation is a direct receipted action',
 -- In a script it files ONE operator request instead of refusing (item 29: lua/core/approve.lua REQUESTABLE).
 node_update='it updates and restarts a node: a deployment, not a script step',
 -- `mcp_whatsapp_send` is NOT here (11/12): it is one callable tool with two shapes, and both belong
 -- inside a script - the send form is an effect the dispatcher runs one at a time (operator decision,
 -- 11/11: several sends stay serialized), and the resume form waits on a job and is classified a read
 -- (`lua/core/whatsapp.lua`, `M.effect`), so a script can queue three sends with wait_s:0 and collect
 -- them with ONE `{ids}` resume.
 email_send='an outbound message is one operator-gated effect with a durable message id and a documented status; it stays a direct call',
}
local forbidden={}
for name in pairs(DIRECT_ONLY)do forbidden[name]=true end
M.DIRECT_ONLY=DIRECT_ONLY
-- What a tool that is not callable here is for, so discovery never reads as "does not exist" (29/10).
-- A retired batch name (`read_many`, `edit_many`, ...) is answered with the same one sentence outside
-- and inside a script, so `describeTool('read_many')` teaches the form instead of leaving a script to
-- guess from the nearest-name suggestions. One table, in `lua/core/retired.lua`, shared with the
-- dispatcher and `tool_call`.
local retired_lib=dofile('lua/core/retired.lua')
local function retired_text(name) return retired_lib.text(name) end
local function route_of(name,status)
 if DIRECT_ONLY[name] then return 'Direct call only: '..DIRECT_ONLY[name]..'. End the script, then call '..name..' as an ordinary tool.' end
 if name=='tool_search' or name=='tool_call' then return 'Outer facade: inside a script use searchTools and call await tools.<name>(args) directly.' end
 if status and (status.status=='blocked' or status.status=='unknown') then return 'Not callable in this run: '..tostring(status.reason or status.status)..'. '..tostring(status.next or '') end
 return 'Control plane: call '..name..' as an ordinary tool, outside codemode (end the script, then call it directly). Inside a script it is refused.'
end
-- ---------------------------------------------------------------- the code-mode seam
---
--- The guest's *protocol* - the fence, the tool table, `searchTools`/`describeTool`, the admit/deliver
--- order, the named refusals and the script's report - can be served by the `codemode` component
--- (docs/CORE-SPLIT.md, docs/CODEMODE.md), which imports `wa:kernel/quickjs` for the sandbox the kernel
--- hosts. `WA_CODEMODE_COMPONENT=1` routes a script there; **without it every line below runs exactly
--- the code it always ran**.
---
--- What stays here on both paths, because it needs the living turn: `codemode_policy.admit`, the tool
--- dispatcher with the current profile/catalog/workspace/effect checks and the strict JSON contract
--- against the live schema, the definition recheck, the retained originals and their evidence
--- references, the telemetry spans, the presentation (`showCall`) and the session store in `meta`.
---
--- A component that is missing or refuses *before a step is handed out* falls back to the native path
--- with one log line per reason. Once a script is live, a broken component is **reported**, never
--- replayed: the calls already dispatched had effects, and docs/CODEMODE.md's rule is that a failed
--- effectful script is never run again.
--
-- The switch is `docs/FEATURES.md`'s `codemode` feature, asked through `lua/core/features.lua` at every
-- route (not read once at load): an operator turns it on in `policy.json` and the next script takes the
-- component path, without a restart. A feature that is on with no component installed answers
-- `component_missing` and the fallback line says so.
local features = dofile("lua/core/features.lua")
-- The test seam: two instances of this module in one process (native and seam) share one `host.features`
-- table, so the component test sets this on the instance it wants routed. A node never sets it.
M.seam_override = nil
local function seam_component()
  if M.seam_override ~= nil then return M.seam_override() end
  return features.seam("codemode")
end

local fallback_logged = {}

-- The view's row for one nested call (`lua/core/codemode_block.lua`): it appears as `⏳` when the call
-- starts and its own row is rewritten to `✓`/`✗` when it settles, inside the block the CLI opened
-- for this script. A caller with no view (a run, a peer, a subagent, a test) has no `emit`, so this is
-- one nil check - and nothing on the result path reads it, which is why the model-facing result is
-- the same bytes whether a reader is watching or not.
local function live(ctx, event)
  local emit = type(ctx) == 'table' and ctx.emit or nil
  if type(emit) ~= 'function' then return end
  pcall(emit, event)
end

-- What a settled nested call says: its state, how long it took, and the error code the row shows in
-- red (`web_http_429`, not "failed"). `{state:"pending", op}` is its own state - a call that
-- outlived its wait is not a failure and not a success.
local function live_settled(ctx, id, name, result, success, ms, reference)
  local r = type(result) == 'table' and result or nil
  local state = success and 'ok' or 'failed'
  if r and r.state == 'pending' then state = 'pending' end
  -- The call's own CONTENT, so the reader sees what the command said under its row (Victor 21/11).
  -- An allow-list of the two output strings and nothing else: the operation envelope around them
  -- (ids, paths, timing, owner, flags) is not content and never travels to the view. This is the
  -- VIEW's copy only - the value the script gets back, and the result the model receives, are the
  -- bytes they always were.
  local output = nil
  if r and (type(r.stdout) == 'string' or type(r.stderr) == 'string') then
    output = { stdout = type(r.stdout) == 'string' and r.stdout or '',
      stderr = type(r.stderr) == 'string' and r.stderr or '' }
  end
  live(ctx, { type = 'codemode_call', id = id, name = name, state = state,
    ms = ms,
    error = r and r.error or nil, code = r and (r.code or r.error) or nil, op = r and r.op or nil,
    -- Other tools have structured answers. A local transcript can open the same saved result
    -- as a replay, without putting its private contents on the event stream.
    output = output, result_sha256 = reference.sha256 })
end

local function note_fallback(op, reason)
  local key = tostring(op) .. "|" .. tostring(reason)
  if fallback_logged[key] then return end
  fallback_logged[key] = true
  pcall(host.log, "codemode: " .. tostring(op) .. " served natively: " .. tostring(reason))
end

-- One component call. The capability speaks JSON like every other `host.*`; the component boundary
-- itself is typed (`wit/codemode`).
local function seam(request)
  local active, reason = seam_component()
  if not active then return nil, reason end
  if type(host.codemode) ~= "function" then return nil, "component_capability_missing" end
  local ok, answer = pcall(host.codemode, json.encode(request))
  if not ok then return nil, "component_call_failed" end
  if type(answer) == "string" then
    local decoded_ok, decoded = pcall(json.decode, answer)
    answer = decoded_ok and decoded or nil
  end
  if type(answer) ~= "table" then return nil, "component_no_answer" end
  if not answer.ok then return nil, tostring(answer.error or "component_failed") end
  return answer
end

-- The fence's refusal, rendered the way the dispatcher already words a target that runs elsewhere.
local function refusal_value(refusal)
  if type(refusal) ~= "table" or refusal.kind ~= "target_not_available" then
    return { error = "codemode_target_not_available", effect = "none" }
  end
  if refusal.route then
    return { error = "codemode_target_not_available: " .. tostring(refusal.name) .. " runs outside code mode",
      route = refusal.route, effect = "none" }
  end
  return { error = "codemode_target_not_available" }
end

-- The guest's argument list for a global: no arguments is `[]`, and an argument list that is not JSON
-- is refused by the strict contract exactly as the native loop refuses it.
local function global_params(raw)
  local text = raw
  if text == nil or text == "" or text == "undefined" then text = "[]" end
  local ast, err = contract.parse(text)
  if not ast then error(err) end
  return json.decode(text)
end

-- How long a script may pause is ONE surface, and it is owned by lua/core/codemode_pending.lua: the
-- per-pause ceiling (PAUSE_MS_MAX) and the budget a script may pause in total (MAX_WAIT_S). sleep(ms),
-- every timer built on it, and wait(op) all read those two fields, so a change there reaches all three
-- and there is no second limit to drift out of step (Victor 27/11). A pause is not work: it is not
-- charged to the script's computing budget (the host sleeps, rust/wa-capabilities/src/host.rs).
local function pause_limits()
  return tonumber(pending_calls.PAUSE_MS_MAX) or 5000, (tonumber(pending_calls.MAX_WAIT_S) or 0) * 1000
end
-- The node's own globals, answered here because they read the living registry and the retained
-- evidence: `capabilities()`/`describe()` are the host capability inventory, `showCall` and
-- `describeTool("showCall")` are the presentation's.
local function host_global(name, params, calls, selected, lookup, ctx, journal, popts)
  -- These host helpers can read by id outside the script journal. Transport
  -- alone must not give a guest or a restricted child those reads.
  local child=ctx.subagent
  local held=ctx.coordinator_tools or child and (child.allowed or {})
  if name=='read' or name=='results' or name=='describe' then
    local master=ctx.role=='master' or ctx.role=='admin'
    if not master or (held and ((name=='read' and not held.bash and not held.operation)
      or (name=='results' and not held.tool_result) or (name=='describe' and not held.capabilities))) then
      return {error='codemode_global_not_available',effect='none'},false
    end
  end
  if name == 'showCall' then return presentation.select(calls, selected, params) end
  -- `wait(op|[ops], {wait_s, until})` and `cancel(op|[ops])`: the one resume and the one stop for a
  -- call that answered a handle. A READ and an effect-stopper, both over managed operations, both
  -- answered by the same module for this loop and the component's.
  if name == 'wait' or name == 'cancel' or name == 'pending' or name == 'read' then
    if not popts then return { error = 'codemode_global_not_available' }, false end
    local asked = type(params) == 'table' and params[1] or nil
    local value
    if name == 'read' then
      -- `read(op, {offset, limit, stream})`: one page of the handle's stream, routed by its record
      -- (a peer's handle is read on that peer). A refusal of the read itself carries `error` and throws.
      value = pending_calls.read(popts.dispatch, popts, asked, type(params) == 'table' and params[2] or nil)
      if type(value) ~= 'table' then return { error = 'codemode_global_not_available' }, false end
      return value, value.error == nil
    end
    if name == 'wait' then
      local wait_opts = type(params) == 'table' and params[2] or nil
      value = pending_calls.wait(popts.dispatch, popts, asked, wait_opts)
      -- A wait answers ENTRIES, and since the one-result-shape change (21/11) a settled entry IS the
      -- tool's own result - so a failed call's own 'error' field sits at the entry's top level, where
      -- the generic 'a global that answers an error failed' rule below would read it as this call's
      -- refusal and throw. What a script must be able to do is branch on a failed entry, so the only
      -- answer that throws is a real REFUSAL of the wait itself (a malformed request), and a refusal
      -- is the one answer with no 'state': an entry always carries one.
      local refusal = type(value) == 'table' and value.state == nil and value.error ~= nil
      if refusal then return value, false end
      -- ONE FAILURE RULE: a command handle that settled with a non-zero exit throws here exactly as the
      -- direct call throws in settle_call (lua/core/bash_fails.lua through pending_calls.thrown).
      local thrown = pending_calls.thrown(popts, value, type(wait_opts) == 'table' and wait_opts.nothrow == true)
      if thrown then return thrown, false end
      return value, true
    elseif name == 'pending' then
      -- The whole pool this scope holds: a read, so a later step or turn needs no memory of handles.
      value = pending_calls.list(popts.dispatch, popts)
    else
      value = pending_calls.cancel(popts.dispatch, popts, asked)
    end
    if type(value) ~= 'table' then return { error = 'codemode_global_not_available' }, false end
    return value, value.error == nil
  end
  -- `sleep(ms)`: the one pause a script can ask for (22/11 measured over the retained ledger:
  -- `ReferenceError: setTimeout is not defined` was the largest missing-global class - 40 recorded
  -- failures - and the guest has no timers). The pause happens in the HOST, where the sandbox's
  -- computing clock is stopped (rust/wa-capabilities/src/quickjs.rs pause/resume), so a pause is never
  -- charged to the script's budget; it is capped, and a longer wait is a call's own `wait_s`.
  if name == 'sleep' then
    local asked = type(params) == 'table' and tonumber(params[1]) or nil
    if not asked or asked ~= asked or asked < 0 then
      return { error = 'codemode_sleep_requires_milliseconds' }, false
    end
    local pause_max, budget_ms = pause_limits()
    if asked > pause_max then
      return { error = 'codemode_sleep_too_long' }, false
    end
    -- The pause of THIS SCRIPT, not of this call (MUST, 22/11 review): a cap per call says nothing
    -- about a loop of them. Past the total, the next sleep is refused by name; the fix says where the
    -- count stands and what to use instead - a pause spaces retries, it never waits for work.
    local spent = tonumber(popts and popts.slept_ms) or 0
    local slept = math.floor(asked)
    if spent + slept > budget_ms then
      return { error = 'codemode_sleep_total_too_long', paused_ms = spent, asked_ms = slept }, false
    end
    if type(host.sleep) == 'function' then pcall(host.sleep, slept) end
    if popts then popts.slept_ms = spent + slept end
    return { slept_ms = slept, paused_ms = spent + slept }, true
  end
  -- `describeTool(name)` is the hidden alias of `searchTools("select:"..name)[0]`, and `searchTools`
  -- itself is answered here as well when the component hands a call back: one implementation of every
  -- discovery form (`tool_lookup`) for both loops, so the two paths cannot answer differently.
  if name == 'describeTool' then
    local asked = type(params) == 'string' and params or (type(params) == 'table' and params[1]) or nil
    return lookup.describe(asked), true
  end
  if name == 'searchTools' then return lookup.discover(params) end
  -- `capabilities()` inside is the tool grant list: the same object the outer `capabilities` tool
  -- returns, and it is answered by dispatching that tool. It used to return the host inventory
  -- (`wa capabilities --json`: audio, disk, http), which is a different question under the same name
  -- (measured 11/11). `describe()` keeps the inventory.
  if name == 'capabilities' then return lookup.capabilities(params), true end
  if name == 'results' then return session_results.answer(type(params) == 'table' and params[1] or nil, ctx, journal) end
  local value, success = inventory.global(name, params)
  if value == nil then return { error = 'codemode_global_not_available' }, false end
  return value, success
end

-- The guest's own names - `searchTools`, `results`, `showCall` - are discovery entries like any other,
-- and their help is the entry's own fields (name, description, parameters, code). That keeps
-- `searchTools("select:showCall")[0]` and the compatibility alias `describeTool("showCall")` the same
-- object, and keeps the help text in one place. The help is NOT repeated under a `schema` key: an entry
-- says each thing once (measured 10/12: a `select:subagent` entry was 7868 B with the copy, 3961 B without).
local compose=dofile('lua/core/codemode_policy.lua').compose
local function builtin_entries(catalog,execution)
 local entries={}
 local function add(help)
  local entry={}
  for key,value in pairs(help)do entry[key]=value end
  entry.execution={status='available',scope='codemode',workspace_binding='none'}
  entry.callable=true
  entry.builtin=true
  entries[#entries+1]=entry
 end
 add(presentation.searchtools_help)
 add(session_results.HELP)
 add(pending_calls.WAIT_HELP)
 add(pending_calls.PENDING_HELP)
 add(pending_calls.CANCEL_HELP)
 add(pending_calls.READ_HELP)
 add(presentation.help)
 local bash,skill=compose(catalog,execution)
 if bash then
  local more=skill and ' See skill codemode-compose.' or ''
  local result=' One JSON value on final stdout (24 KiB default, maxBytes up to 256 KiB). Check ok before value; on limit, stdout preview ≤4 KiB + next_offset.'..more
  local contract=' One local Bash operation.'..result
  local stage=' Stage: [runtime,source,...stringArgs] (bash/python3/node), not argv. Pass data in input.'
  add{name='program',description='JS tools.program(stage, options?)'..contract..stage,
   code="return await tools.program(['bash','cat'],{input:{n:42}})"}
  add{name='pipeline',description='JS tools.pipeline(stages, options?) pipes 1–6 stages.'..contract..stage,
   code="return await tools.pipeline([['bash','echo 42'],['bash','cat']])"}
  add{name='programResult',description='Await tools.programResult(receipt) on the matching Bash receipt. Reads recorded pages if needed; never replays.'..result,
   code='return await tools.programResult(await wait(op,{nothrow:true}))'}
 end
 table.sort(entries,function(a,b)return a.name<b.name end)
 return entries
end

-- One lookup for both seams: the definition a name has - callable, or fenced with the route that says
-- where it runs - or a `found:false` entry that says the name is not here. `capabilities()` is the
-- outer `capabilities` tool dispatched, so the two views of the grant list cannot drift.
--
-- It is also the ONE implementation of discovery: a batch entry, a keyword match, a listing row and
-- `describeTool(name)` are all `entry(name)`, so the one tool cannot answer four shapes. The operator's
-- decision (11/11): `searchTools` always answers an ARRAY; `describeTool` stays only as a hidden
-- compatibility alias for element 0 of a one-name batch.
-- The sandbox's own globals, in ONE place: what a script calls without `tools.`, the exact form it is
-- called as, and one line of what it does. Two readers: the run's own spec (name/spread), and
-- `searchTools` when a query names one of these instead of a tool. MEASURED 23/11: `tools.wait("op-1")`
-- answered "tools.wait is not a tool here. searchTools("wait") finds tools by words" - the one hint the
-- model was given - and `searchTools("wait")` then answered nothing at all, so the hint led to a dead
-- end. The names here are pinned to the real sandbox by scripts/test-tool-search-globals.lua, which asks
-- `typeof` for each one through a run block instead of trusting this table.
local SANDBOX_GLOBALS={
 {name='searchTools',spread=true,form='searchTools("text" | "*" | "select:a,b")',
  what='finds tools by words, lists them, or adds the named schemas'},
 {name='results',spread=true,form='results(value)',
  what='stores a value under a handle so a later step can {reuse} it'},
 {name='wait',spread=true,form='wait(op | [ops], {wait_s, until})',
  what='resumes a call that answered {state:"pending", op} and returns its result'},
 {name='cancel',spread=true,form='cancel(op | [ops])',what='stops a call that is still running'},
 {name='pending',spread=true,form='pending()',what='lists the calls this session still holds'},
 -- `read` is also the FILE tool's name, so a query for it is the tool's (`discover=false`): the global is
 -- described under its alias `read_op` (pending_calls.READ_HELP), the spelling `tools.read_op(...)` answers.
 {name='read',spread=true,form='read(op, {offset, limit, stream})',discover=false,
  what='reads one page of a call\'s output from a byte cursor, while it runs or after'},
 {name='sleep',spread=true,form='await sleep(ms)',
  what='pauses the script: 5 s in one call, 30 s in one script'},
 {name='describeTool',spread=false,form='describeTool(name)',
  what='the same object searchTools("select:"..name)[0] answers'},
 {name='showCall',spread=false,form='showCall(calls, selected, params)',
  what='the presentation of the calls a script made'},
 {name='capabilities',spread=false,form='capabilities()',what='the host capability inventory'},
 {name='describe',spread=false,form='describe(name?)',
  what='what this node can do, from the same registry'},
}
-- The pair the run's spec takes. Kept as a function so the spec cannot grow a global this table does not
-- describe: a name a script can call and a name `searchTools` cannot explain is the failure being fixed.
local function sandbox_spec()
 local list={}
 for _,g in ipairs(SANDBOX_GLOBALS)do list[#list+1]={name=g.name,spread=g.spread} end
 return list
end
local function sandbox_global(name)
 local echo=tostring(name or ''):lower()
 for _,g in ipairs(SANDBOX_GLOBALS)do if g.name:lower()==echo then return g end end
 return nil
end
M.sandbox_global=sandbox_global
-- The answer for a query that names a global: a member of the same array, marking itself as not a tool,
-- with the form it is called in and the one sentence that says why `tools.` in front of it fails. It is
-- `found=false` on purpose - a caller that branches on `found` must not read the word "wait" as a tool -
-- and it carries `form` so a script can be written from the answer alone.
local function global_answer(name)
 local g=sandbox_global(name)
 if not g or g.discover==false then return nil end
 local echo=envelope.echo_name(name)
 return {name=echo,found=false,missing=true,query=echo,global=true,form=g.form,calling=g.form,
  reason="'"..echo.."' is not a tool: it is a global of this sandbox, called exactly as "..g.form
   ..', without `tools.` in front - it '..g.what..'.'}
end
local function copy(value) local out={} for key,item in pairs(value)do out[key]=item end return out end

-- Both the native lookup and the component catalogue describe what a script can pass.
-- Copy only the Bash schema path: dispatch and its pinned hash still use the original.
local function discovery_schema(schema)
 local f=schema['function']
 if f.name~='bash' then return schema end
 local shown=copy(schema)
 shown['function']=copy(f)
 local args=copy(f.parameters or {})
 shown['function'].parameters=args
 args.properties=copy(args.properties or {})
 args.properties.wait_s={type='number',minimum=0,maximum=pending_calls.MAX_WAIT_S,default=pending_calls.DEFAULT_WAIT_S,
  description='Script only: seconds to wait (clamped to range). 0 returns immediately; unfinished work returns {state:"pending", op}. Does not change timeout_seconds.'}
 args.properties.nothrow={type='boolean',default=false,
  description='Script only: true returns non-zero exits instead of throwing. Timeouts and refusals still fail.'}
 return shown
end

local function tool_lookup(catalog,execution,dispatch,on_miss)
 local builtins=builtin_entries(catalog,execution)
 local function names()
  local list={}
  for _,schema in ipairs(catalog)do list[#list+1]=schema['function'].name end
  for _,builtin in ipairs(builtins)do list[#list+1]=builtin.name end
  table.sort(list)
  return list
 end
 local function unknown(name,list)
  if on_miss then on_miss(name,'exact') end
  local echo=envelope.echo_name(tostring(name))
  local set={}for _,known in ipairs(list or names())do set[known]=true end
  return {name=echo,found=false,missing=true,error='unknown_tool',
   reason="no name like '"..echo.."' in this script's catalogue",
   suggestions=envelope.nearest(echo,set,3),retired=retired_text(echo)}
 end
 -- One name, one object: {name, description, parameters, execution, callable, route} - the
 -- shape `describeTool(name)` has always answered; the schema is said once, never copied under `schema`. A name the
 -- script cannot see is a MEMBER of the answer (found:false, the reason, the nearest permitted names),
 -- never a throw and never a second envelope, so `.map` works on every form.
 -- A connector name without its hash suffix names the one tool it stems (14/11: the model typed
 -- `..._828c338` for `..._828ac338`): `mcp_google_imap_list_accounts` is that tool when exactly one
 -- catalogue name is it plus `_<hex>`. Two such tools stay unresolved, and the lookup lists them.
 local function stem(wanted)
  local hit
  for _,schema in ipairs(catalog)do
   local n=schema['function'].name
   if n:sub(1,#wanted+1)==wanted..'_' and n:sub(#wanted+2):match('^%x+$') then
    if hit then return nil end
    hit=n
   end
  end
  return hit
 end
 local function entry(name,list)
  local wanted=tostring(name)
  local exact=false
  for _,schema in ipairs(catalog)do if schema['function'].name==wanted then exact=true break end end
  if not exact then
   wanted=stem(wanted) or wanted
  end
  for _,schema in ipairs(catalog)do
   if schema['function'].name==wanted then
    local f=discovery_schema(schema)['function']
    local status=execution(f.name)
    local fenced=forbidden[f.name] or status.status=='blocked' or status.status=='unknown'
    -- name/description/parameters ARE the schema: the whole `function` object is not sent a second time.
    local out={name=f.name,description=tostring(f.description or ''),parameters=f.parameters,
      execution=status,callable=not fenced}
    if fenced then out.route=route_of(f.name,status) end
    return out
   end
  end
  for _,builtin in ipairs(builtins)do if builtin.name==wanted then return copy(builtin) end end
  return unknown(wanted,list)
 end
 -- `searchTools(args)`: the batch (`{names}`/`"select:a,b"`), the listing (`"*"`, `""` or nothing) and
 -- the keyword form, in that order - the same branches as the outer `tool_search`, over the guest's own
 -- ceiling. Every branch answers a plain ARRAY.
 local function discover(params)
  params=type(params)=='table' and params or {}
  local query=params[1];local options=params[2]
  if type(query)=='table' then options=query;query=options.query end
  options=type(options)=='table' and options or {}
  local wanted,batch_error=envelope.requested_names({query=query,names=options.names})
  local list=names()
  local listing=not wanted and (query==nil or query=='*' or (type(query)=='string' and not query:find('%S')))
  local limit=options.limit or (listing and 50 or 8)
  local offset=options.offset or 0
  if batch_error then return {error=batch_error},false end
  if wanted then
   if options.limit~=nil and (type(options.limit)~='number' or options.limit%1~=0 or options.limit<1 or options.limit>8) then
    return {error='invalid_tool_search_limit'},false
   end
   local tools={}
   for _,name in ipairs(wanted)do tools[#tools+1]=entry(name,list) end
   return tools,true
  end
  if listing then
   if type(limit)~='number' or limit%1~=0 or limit<1 or limit>200 or type(offset)~='number' or offset%1~=0 or offset<0 then
    return {error='invalid_tool_search_limit'},false
   end
   local page={}
   for index=offset+1,math.min(#list,offset+limit)do
    local found=entry(list[index],list)
    page[#page+1]={name=found.name,description=tostring(found.description or ''):match('^[^\n]*'):sub(1,200),
      execution=found.execution,callable=found.callable}
    if found.route then page[#page].route=found.route end
   end
   return page,true
  end
  if type(query)~='string' or #query>256 then return {error='tool_search_query_required'},false end
  if type(limit)~='number' or limit%1~=0 or limit<1 or limit>8 then return {error='invalid_tool_search_limit'},false end
  -- Same rank as search_tools in codemode/src/logic.rs. A new mention in help
  -- text must never push the named tool off the first page.
  local lowered=query:lower():match('^%s*(.-)%s*$')
  local terms,matches={},{}
  for term in lowered:gmatch('[%w_]+')do terms[#terms+1]=term end
  for _,name in ipairs(list)do
   local found=entry(name,list)
   local key,description=found.name:lower(),tostring(found.description or ''):lower()
   local named,hits=0,0
   for _,term in ipairs(terms)do
    if key:find(term,1,true)then named=named+1;hits=hits+1
    elseif description:find(term,1,true)then hits=hits+1 end
   end
   if hits>0 then
    found.exact,found.named,found.hits=key==lowered,named,hits
    matches[#matches+1]=found
   end
  end
  table.sort(matches,function(a,b)
   if a.exact~=b.exact then return a.exact end
   if a.named~=b.named then return a.named>b.named end
   if a.hits~=b.hits then return a.hits>b.hits end
   return a.name<b.name
  end)
  -- A word search answers what to call, compactly (14/11: searchTools("whatsapp") returned ~17 KB of
  -- full schemas - each twice, as `parameters` and inside `schema` - when the model needed names).
  -- `parameters` keeps its JSON-schema shape (type, properties, required) without the per-property
  -- prose; `select:` gives the whole schema.
  local function compact(schema)
   -- Positional helpers like read_op have no named parameters. Encode {} rather than [].
   if schema==nil then return setmetatable({},{__json_empty='object'}) end
   if type(schema)~='table' or type(schema.properties)~='table' then return schema end
   local props={}
   for key,value in pairs(schema.properties)do
    props[key]=type(value)=='table' and {type=value.type,enum=value.enum} or value
   end
   return {type=schema.type,properties=props,required=schema.required}
  end
  local found={}
  for index=1,math.min(limit,#matches)do
   local m=matches[index]
   found[index]={name=m.name,description=tostring(m.description or ''):match('^[^\n]*'),
     parameters=compact(m.parameters),callable=m.callable,route=m.route}
  end
  -- A query that names a sandbox global is answered FIRST, even when the word search finds tools: the
  -- codemode tool's own description contains the words `wait(op | [ops])`, so `searchTools("wait")`
  -- answered one large schema and never said that `wait` is a global the script can call directly
  -- (measured 23/11). The global entry is a member of the same bounded array, so the page size and shape
  -- a caller already handles do not change.
  -- ...except the three names that are discovery entries in BOTH loops (searchTools, results, showCall: the
  -- codemode component's own guest entries, rust/components/codemode/src/logic.rs). The two loops answer those
  -- the same way, and a second, global-shaped entry would make them disagree (scripts/test-codemode-component.lua,
  -- 'a listing row and a keyword hit'). The component does not have the global-first answer yet; until it
  -- does, the native loop is ahead of it for wait/cancel/pending/sleep only.
  local global = global_answer(query)
  local shared_entry = ({searchtools = true, results = true, showcall = true})[tostring(query):lower()]
  if global and not shared_entry then
   table.insert(found, 1, global)
   while #found > limit do table.remove(found) end
  end
  if #found == 0 then
   -- A miss answers WHY, as a member of the same array (22/11: `searchTools("github")` answered `[]`
   -- while `gh` was installed, so the model spent two discovery calls looking for a GitHub tool). The
   -- entry says nothing matched, and names the program the query means when this machine has it
   -- (`lua/core/cli_hints.lua`: one PATH lookup, at miss time only, and no probe of anything else).
   local hints = dofile('lua/core/cli_hints.lua')
   local echo = envelope.echo_name(query)
   -- A query that names one of the SANDBOX's globals is not a miss: the caller typed `tools.wait(...)`,
   -- was told to search for it, and searching answered nothing (measured 23/11). The answer names the
   -- global, the form it is called in, and how to say it: no `tools.` in front.
   local global = global_answer(echo)
   if global then
    local nearby = envelope.nearest(echo, (function() local set = {} for _, n in ipairs(list) do set[n] = true end return set end)(), 3)
    if type(nearby) == 'table' and #nearby > 0 then global.suggestions = nearby end
    return {global}, true
   end
   if on_miss then on_miss(query,'keyword') end
   local installed = hints.hint(query)
   local miss = {name = echo, found = false, missing = true, query = echo,
     reason = hints.reason("no tool in this script's catalogue matches '" .. echo .. "'.", installed)}
   -- The same nearest-name list the unknown-name answer carries: a miss on a near-miss spelling costs
   -- one round less when the answer names the names it is near.
   do
     local set = {}
     for _, n in ipairs(list) do set[n] = true end
     local nearby = envelope.nearest(echo, set, 3)
     if type(nearby) == 'table' and #nearby > 0 then miss.suggestions = nearby end
   end
   if installed then miss.cli = {name = installed.name, path = installed.path} end
   return {miss}, true
  end
  return found, true
 end
 -- `describeTool(name)` - the hidden compatibility alias
 -- (`searchTools("select:"..name)[0]`, same object): a script written against the old one name keeps
 -- working, and no catalogue or guidance list offers it any more. No argument is the presentation help
 -- it has always answered.
 return {describe=function(name) return entry(name==nil and 'showCall' or name) end,discover=discover,
  codemode_only=function(name) return codemode_only(name,{}) end,
  capabilities=function(params)
   local ok,value=pcall(dispatch,'capabilities',type(params)=='table' and params or {})
   if ok and type(value)=='table' then return value end
   return {error='capabilities_unavailable',effect='none'}
  end}
end

-- ONE settlement of one guest call, for both loops (15/11): each loop used to carry its own copy of
-- the global answers, the schema recheck, the wait budget, validation, dispatch, the journal, the
-- script value, the refusal boundary, the telemetry and the `calls`/`attempts` records, so a fix landed
-- in one engine and not the other (13/11 `undefined`). A loop now owns only its transport and its own
-- fence decision; it decodes the guest's call into `call` and delivers what this returns.
--   s    = {ctx, role, dispatch, popts, current_catalog, journal, calls, attempts, selected, lookup}
--   call = {id, name (the guest's name), target (as recorded), global (a node global, `params` decoded),
--           args (the argument text as recorded), refused (the loop's fence answer, if any),
--           tool + hash (the dispatched name and the schema hash pinned at start), keep_input}
-- `keep_input` is the one difference the two loops always had, kept as is: the native loop puts the
-- rejected argument text in the validation refusal itself, the component only in its context, and
-- `refusal.build` reads those two differently (a long input, a code with a detail). Making them one is
-- a behaviour change for one engine, so it is a separate decision, not part of this merge.
-- A picture the built-in `read` brought back, riding out of the script on the run's own result
-- (mission run-block-images-reach-model).
--
-- WHY. The model is shown ONE tool, `run`; `await tools.read({path:"shot.png"})` inside a script is a
-- call named `run`, and agent.lua promotes `_images` only for a call named `read`. MEASURED on
-- 42f49385, a real run block and a real 800x600 PNG: the next provider request carried ZERO image
-- parts, and the tool text carried the reference table itself -
--   {"_images":[{"bytes":12226,"mime":"image/png","name":"shot.png","path":"/…/attachments/3c/3ca4….png",
--    "sha256":"3ca48…"}],...}
-- so the model was told where a picture it could not see happened to be stored. The references leave
-- the loop here, and agent.lua turns them into ONE provider image message after the complete
-- tool-result block - the same mechanism a direct read already uses, never a second one.
--
-- Only the BUILT-IN read may promote: `call.tool == 'read'` is this dispatcher's own name for it, and
-- the key is removed from the answer before anything else reads it, so a plugin's `_images` is ordinary
-- untrusted JSON that never reaches this list. The bounds are SPOKEN, never silent: a run that reads
-- more than M.MAX_IMAGES pictures, or more than M.MAX_IMAGE_BYTES of them, attaches the ones that fit
-- and names every dropped one - its file, its size and the bound it hit - on `images_dropped`.
M.MAX_IMAGES = 4
M.MAX_IMAGE_BYTES = 12 * 1000 * 1000

local function take_result_images(state,call,value,params)
 -- The built-in read, and a PEER's read: the picture of the latter was verified against the digest the
 -- peer named and stored in THIS node's store before it arrived here (lua/core/tools.lua,
 -- lua/core/remote_image.lua), so it is this node's own reference and not a remote claim. Every other
 -- name - a plugin's, a connector's - keeps its `_images` as ordinary JSON.
 if call.tool ~= 'read' or type(value) ~= 'table' then return end
 local references = value._images
 -- The node's private transport, never a script's data: it carries an absolute path in THIS node's
 -- attachment store. The read's own answer keeps path, type, mime, bytes, sha256 and version, which is
 -- what a script acts on.
 value._images = nil
 if type(references) ~= 'table' then return end
 for _, reference in ipairs(references) do
  if type(reference) == 'table' then state.images[#state.images + 1] = reference end
 end
end

-- The bound, and what the model is told when a picture does not fit. One sentence per dropped picture:
-- silence would read as "the script saw nothing", and a bare count would not say which file to read again.
local function attach_result_images(result,images)
 if type(images) ~= 'table' or #images == 0 then return result end
 local kept,total,dropped={},0,{}
 for _, reference in ipairs(images) do
  local bytes = tonumber(reference.bytes) or 0
  local reason
  if #kept >= M.MAX_IMAGES then
   reason = 'at most ' .. M.MAX_IMAGES .. ' pictures ride out of one run result'
  elseif total + bytes > M.MAX_IMAGE_BYTES then
   reason = 'their total is capped at ' .. M.MAX_IMAGE_BYTES .. ' bytes'
  end
  if reason then
   dropped[#dropped + 1] = { name = tostring(reference.name or reference.sha256 or 'image'),
     bytes = bytes, reason = reason }
  else
   kept[#kept + 1] = reference
   total = total + bytes
  end
 end
 if #kept > 0 then result._images = kept end
 if #dropped > 0 then
  local named = {}
  for _, item in ipairs(dropped) do
   named[#named + 1] = item.name .. ' (' .. item.bytes .. ' bytes: ' .. item.reason .. ')'
  end
  result.images_dropped = dropped
  result.images_note = 'A picture read in the script is attached to this result as an image. Read in '
   .. 'the script but NOT attached: ' .. table.concat(named, '; ')
   .. '. Read one again in a run of its own to see it.'
 end
 return result
end

-- After a call whose fact is `script='last'` (lua/core/tool_policy.lua) made its effect, the script's own
-- effects stop: reads still run (awaiting the child it just started is the point), and an effect is
-- refused by name with effect:none. What counts as an effect is the node's own classifiers: the
-- governed tool's own actions, the WhatsApp send/read split, and orchestration_mode.effectful; a
-- connector whose effect this layer cannot know is refused rather than guessed a read.
local orchestration_mode_lib
local function effect_after_last(name,params)
 local kind=tool_policy.kind(name,params)
 if kind then return kind=='effect' end
 local ok_wa,whatsapp=pcall(dofile,'lua/core/whatsapp.lua')
 if ok_wa and type(whatsapp.effect)=='function' then
  local effect=whatsapp.effect(name,params)
  if effect then return effect~='read' end
 end
 if connector_name(name) then return true end
 orchestration_mode_lib=orchestration_mode_lib or dofile('lua/core/orchestration_mode.lua')
 return orchestration_mode_lib.effectful(name,params)==true
end
local function call_params(call)
 local ok,params=pcall(json.decode,normalize_args(call.args) or '{}')
 return ok and type(params)=='table' and params or {}
end
local approve_module
local function approve_lib() approve_module=approve_module or dofile('lua/core/approve.lua'); return approve_module end
-- ONE SPELLING (mission peer-is-local, P3): `tools.at(node).<tool>(args)` is the tool's own call with one argument
-- more. The harness (lua/core/codemode_harness.lua, both loops) sends it as the tool's own call whose argument text
-- ends with `"$node":"<node>"`; it is taken out here, before anything reads the arguments, so the schema, the
-- validation, the wait and the answer are the local call's, and the node travels beside them to the dispatcher.
local function at_strip(text)
 if type(text)~='string' then return text,nil end
 local root,problem=contract.parse(text)
 if not root then return text,nil,{error=problem,effect='none'} end
 local selector=root.kind=='object' and root.children['$node']
 if not selector then return text,nil end
 local node=selector.value
 if selector.kind~='string' or node=='' or node:find('%c') then
  return text,nil,{error='at_node_required',effect='none'}
 end
 local fields={}
 for _,key in ipairs(root.keys) do
  if key~='$node' then fields[#fields+1]=json.encode(key)..':'..contract.raw(text,root.children[key]) end
 end
 return '{'..table.concat(fields,',')..'}',node
end
-- The catalogue name of a tool only `node` serves (federation's kept catalogue), by its guest (JS) name, or nil.
local function peer_tool(s,js,node)
 local ok,federation=pcall(dofile,'lua/core/federation.lua')
 if not ok or type(federation)~='table' then return nil end
 for _,schema in ipairs(s.current_catalog())do
  local name=schema['function'].name
  if (name==js or name:gsub('[^%w_]','_')==js) and federation.tool_on(node,name) then return name end
 end
 return nil
end
local search_stats=dofile('lua/core/analytics_search.lua')
local tool_stats=dofile('lua/core/analytics_tools.lua')
-- Observe the returned page, never the candidate set or the guest's output. The
-- component resolves pure hits itself and hands mixed batches back to Lua.
local function observe_search(s,name,params,value)
 if (name~='searchTools' and name~='describeTool') or (s.role~='master' and s.role~='admin') then return end
 local exact=name=='describeTool'
 if exact then value={value}
 else
  if type(params)=='string' then
   local ok,args=pcall(json.decode,params)
   if not ok then return end
   params=args
  end
  if type(params)~='table' then return end
  local query,opts=params[1],params[2]
  if type(query)=='table' then opts=query;query=opts.query end
  exact=type(opts)=='table' and opts.names~=nil or type(query)=='string' and query:lower():match('^%s*select%s*:')~=nil
  if not exact and (not query or query=='*' or not tostring(query):find('%S')) then return end
 end
 -- A compact keyword row does not carry the builtin flag. Only count names
 -- from the actual tool catalogue, not helpers (wait, showCall, ...).
 if not s.tool_names then
  s.tool_names={}
  for _,schema in ipairs(s.popts.catalog)do s.tool_names[schema['function'].name]=true end
 end
 local names={}
 for _,row in ipairs(value)do
  if row.callable and s.tool_names[row.name] then names[#names+1]=row.name end
 end
 search_stats.hits(s.ctx,names,exact)
end

-- Start through the normal, live policy and dispatcher. Only a native read batch can defer
-- the operation poll. Finish even immediate refusals in issue order (attempts, spans, journal).
local function start_call(s,call)
 local value,success,admitted,pending_now,finish_tool
 local ctx=s.ctx
 local args_text,at_node,at_error=call.args,nil,nil
 if not call.global then args_text,at_node,at_error=at_strip(normalize_args(call.args)) end
 -- A tool only that node serves is listed here fenced, with its route (tools.at); called THERE it runs.
 if at_node and call.refused and not call.tool then
  local name=peer_tool(s,call.name,at_node)
  if name then call.refused=nil;call.tool=name;call.peer_only=true end
 end
 -- The tool that ended the effects keeps its own rules (a further `subagent` start is the session's slots'
 -- to answer, so a raised limit can fan out from one script); every OTHER effect of the parent stops.
 if s.last_effect and call.tool and call.tool~=s.last_effect.name and not call.global and not call.refused
   and effect_after_last(call.tool,call_params(call)) then
  call.refused={error='codemode_after_last: '..tostring(call.tool)..' was not run - '..s.last_effect.name
    ..' started a child earlier in this script ('..tostring(s.last_effect.why)..'). Reads still run in this script; make this effect in the next one, or put it before the start (docs/CODEMODE.md, "A child start is the script\'s last effect").',
    tool=call.tool,effect='none'}
 end
 if call.global then
  value,success=host_global(call.name,call.params,s.calls,s.selected,s.lookup,ctx,s.journal,s.popts)
  if success then observe_search(s,call.name,call.params,value) end
 elseif at_error then
  value,success=at_error,false
 elseif call.refused and approve_lib().REQUESTABLE[call.name] then
  -- Item 29 (operator 14/12): a requestable direct-call-only tool runs nothing here; the script's call files
  -- ONE operator request (lua/core/approve.lua owns the queue, the decision and the wake) and gets its id.
  local parsed_ok,params=pcall(json.decode,normalize_args(call.args) or '{}')
  value=approve_lib().file_request(ctx,s.role,call.name,parsed_ok and type(params)=='table' and params or {})
  success=value.error==nil
 elseif call.refused then
  value,success=call.refused,false
 else
  local current
  for _,schema in ipairs(s.current_catalog())do if schema['function'].name==call.tool then current=schema;break end end
  if not current or (not call.peer_only and host.sha256(json.encode(current))~=call.hash) then value,success={error='tool_definition_changed'},false
  else
   -- `wait_s` on any call: taken out of the arguments before the tool's own schema sees them,
   -- because it is a property of this call's *wait* and not an argument of the tool. A call that
   -- names none keeps its original text and its original answer.
   local stripped,wait_s,wait_error=pending_calls.strip(normalize_args(args_text))
   -- `nothrow` on a command: the script-only opt-out of the throw below (lua/core/bash_fails.lua).
   local nothrow
   if not wait_error then stripped,nothrow,wait_error=bash_fails.strip(call.tool,stripped) end
   if wait_error then value,success={error=wait_error,effect='none'},false
   else
    stripped=contract.normalize_names(current['function'].parameters,stripped)
    local _,err=contract.validate(current['function'].parameters,stripped or '{}',extra_names())
    -- The refusal carries the rejected argument text AND the tool's own schema, so the fix can name
    -- the arguments this tool takes instead of letting the model guess (13/11: `notes_write` answered
    -- `notes_text_required` three times before the model found `text`).
    if err then value,success=refusal.finalize({error=err,input=call.keep_input and stripped or nil},{tool=call.tool,
      parameters=current['function'].parameters,input=stripped,site='the code-mode script loop'}),false
    else
     local params=json.decode(stripped or '{}')
     -- ONE MODEL CALL IS ONE EVENT (27/11, run-is-the-only-declared-door item 3). MEASURED with
     -- scripts/test-run-logged-once.lua on 07d2b7c5: a model that calls `run` produced TWO kind='tool' phase='start'
     -- rows both named run and carrying the SAME arguments_hash - the model's own span (agent.lua:4069) and this
     -- nested one, because the door is re-entered through this loop to execute what it was given. The nested span is
     -- for a call made INSIDE a script; the door itself is not inside anything, so it gets no second span and no
     -- duplicate row for the stats to count.
     local span=nil
     if call.tool~='run' then
       span=telemetry.start(ctx,'tool',{name=call.tool,nested=true,codemode_call=call.id,arguments_hash=host.sha256(call.args or '{}')})
     end
     live(ctx,{type='codemode_call',id=call.id,name=call.tool,node=at_node,arguments=params,state='running'})
     local live_started=tonumber(host.now()) or 0
     local called,result,collect=pcall(pending_calls.invoke,s.dispatch,s.popts,call.tool,params,stripped,wait_s,nothrow,at_node);admitted=true
     local deferred=s.popts.read_batch and called and collect
     finish_tool=function()
      if deferred then called,result=pcall(deferred) end
      local live_ms=math.floor(((tonumber(host.now()) or live_started)-live_started)*1000)
      local execution_timing
      if called then pending_now=pending_calls.open_view(result) end
      -- The stop's sentence, kept on this run's ctx for the cancel error below (see cancel_error).
      if called and type(result)=='table' and type(result.stop_note)=='string' and type(ctx)=='table' then
        ctx.stop_notice=result.stop_note
      end
      if called then
       -- A command's answer keeps what a caller acts on (lua/core/bash_result.lua). The dispatcher already
       -- slimmed a DIRECT call; this one is the same shape built from the operation record by the pending
       -- layer (a script's bash IS a managed operation, lua/core/codemode_pending.lua), so it is slimmed
       -- here - one function, two producers, one shape for the script and for the evidence showCall reads.
       -- The outer run has no operation id. Keep phase evidence on this command's
       -- span, not the next call or the script result. A direct dispatch may have
       -- slimmed the result already; only accept the matching operation's timing.
       if call.tool=='bash' and type(result)=='table' then
         local saved=ctx.execution_timing
         execution_timing=type(result.timing)=='table' and result.timing or nil
         if not execution_timing and saved and result.operation_id and saved.operation_id==result.operation_id then
           execution_timing=saved.timing
         end
         ctx.execution_timing=nil
       end
       -- The patch audit belongs to the local turn, not to peers or pending handles.
       if call.tool=='read' and ctx.reviewed_paths and type(params.path)=='string'
           and not at_node and not params.node and not pending_now and type(result)=='table'
           and output.outcome('read',result) then
         ctx.reviewed_paths[params.path]=true
       end
       result=bash_result.slim_for(call.tool,params,result)
       value=result;success=type(value)~='table' or (not value.error and value.ok~=false)
       -- Journaled before it is encoded: a fresh read-only call that repeats an identical earlier one
       -- comes back with `prior:{call, age_s, same}`, and the repeat is counted in telemetry.
       value=session_results.record(ctx,s.journal,{id=call.id,tool=call.tool,args=host.sha256(call.args or '{}'),
        args_value=params,result=host.sha256(json.encode(value)),ok=success},value)
       success=type(value)~='table' or (not value.error and value.ok~=false)
       -- A picture this call brought back leaves the script's view here and rides out on the run's
       -- result (both loops settle through this one function, so both attach the same pictures).
       take_result_images(s,call,value,params)
      else value,success={error=tostring(result),effect='unknown',replay_allowed=false},false end
      -- WHAT THE CALL SAID ABOUT ITS OWN ENDING, read BEFORE the script's view is slimmed: a remote command
      -- that exits non-zero still answers HTTP 200, and `bash_result.slim_for` keeps only the tool's declared
      -- fields, so `process_exit_code` and `stderr` are gone by the time the call record is written.
      local exit_code, stderr_text = nil, nil
      if type(value)=='table' then
        exit_code=tonumber(value.process_exit_code or value.code)
        stderr_text=type(value.stderr)=='string' and value.stderr or nil
      end
      local encoded=json.encode(value);local reference=output.store(encoded)
      value,success=script_value(value,success)
      -- The shape the script RECEIVES is the allow-list, whatever a producer added to the answer (the
      -- non-zero-exit rewrite above marks it `ok:true, status:200`; a status is the same fact as ok, and the
      -- caller acts on the ok/code pair). The evidence stored above is the native answer, unchanged.
      value=bash_result.slim_for(call.tool,params,value)
      -- The one field a call on a peer adds to the local call's answer: the node it ran on.
      if at_node and type(value)=='table' and value.node==nil then value.node=at_node end
      -- A COMMAND THAT RAN AND FAILED THROWS (bash contract item D): the script catches it with code, stdout and
      -- stderr, or the run answers it. An expected "no" (grep, diff, test ... exiting 1) and nothrow return.
      local thrown_params=params
      if at_node and type(params)=='table' then thrown_params={};for key,item in pairs(params)do thrown_params[key]=item end;thrown_params.node=at_node end
      local thrown=bash_fails.thrown(call.tool,thrown_params,value,nothrow)
      if thrown then value,success=thrown,false end
      -- Keep the command's output and timing, but use the journal's verdict: an expected
      -- grep miss or a nothrow exit is an answer even when the process reported ok=false.
      live_settled(ctx,call.id,call.tool,result,success,live_ms,reference)
      -- The shape the SCRIPT saw, recorded once per change (lua/core/return_shapes.lua never raises).
      if success and connector_name(call.tool) then return_shapes.learn(call.tool,current['function'].parameters,value) end
      -- Retain the read-only marker on shell call records without exposing the command text.
      local read_only = nil
      if call.tool == "bash" or call.tool == "shell" then
        local command = type(params) == "table" and tostring(params.command or "") or ""
        read_only = command ~= "" and dofile("lua/core/orchestration_mode.lua").read_only_command(command) or nil
      end
      -- Only the generated wrapper owns the terminal status line. Keep raw
      -- evidence, stream pages and the receipt fed to programResult unchanged.
      local program
      if call.tool=='bash' and stderr_text and type(params.command)=='string'
          and params.command:find('wa_pipe=("$?" "${PIPESTATUS[@]}")',1,true) then
        local start,codes=stderr_text:match('()\nwa%-pipe:%d+:%d+:([0-9 ]+)\n$')
        if start then
          stderr_text=stderr_text:sub(1,start-1)
          if stderr_text~='' or exit_code~=0 then
            program=tostring(value.op or value.operation_id or '')..' stages ['..codes:gsub(' ', ',')..']'
          end
        end
      end
      local stderr_first=nil
      if stderr_text and stderr_text~='' then
        local line=stderr_text:match('([^\n]*)') or ''
        if #line>160 then line=line:sub(1,160)..'...' end
        stderr_first=line
      end
      local record={id=call.id,name=call.tool,node=at_node,ok=success,evidence=reference,status=call_status(value),why=call_why(value),read_only=read_only,
        program=program,
        -- A helper warning can be dropped even on a zero exit. The note needs
        -- that exit too, but quiet successes still carry no additional field.
        exit=(program or exit_code~=0) and exit_code or nil,
        stderr_bytes=(stderr_text and #stderr_text>0) and #stderr_text or nil,stderr_first=stderr_first,pending=pending_now}
      s.calls[#s.calls+1]=record
      -- AND THE SHAPE THIS RESULT HAD (keys only, never a value): a script that read a field the answer
      -- does not carry got nothing, silently, and the cost of that silence was the next round's guess. Held
      -- in the loop's state, never in the record (the records are model-read on every run); the result
      -- carries it only when its answer is empty (run_answer.attach_shapes, Fable 03/12).
      s.shapes=s.shapes or {}
      s.shapes[#s.calls]=run_answer.shape_of(value)
      if span then
        telemetry.finish(span,{ok=success,name=call.tool,nested=true,codemode_call=call.id,execution_timing=execution_timing,
          bash_program=call.tool=='bash' and type(params)=='table' and tool_stats.program(params.command) or nil,
          code=not success and tool_stats.failure_code(value) or nil,
          result_bytes=#encoded,result_hash=host.sha256(encoded)})
      end
     end
    end
   end
  end
 end
 return function()
  if finish_tool then finish_tool() end
  -- One boundary per settled call: a refusal from a global, the fence, the schema or a tool leaves
  -- the loop with its four fields (a value that has them already is returned untouched).
  -- Discovery answers are DATA, not a refusal of this call: `searchTools`/`describeTool` return
  -- catalogue entries, and an unknown name is one member of that array (`found=false`, `reason`,
  -- `suggestions`). They are left untouched here because the same member is produced by the component's
  -- own Rust (`unknown_tool`), and decorating one side only would make the two loops two different
  -- answers - scripts/test-codemode-component.lua compares them field for field, and
  -- scripts/test-tool-search-names-codemode.lua asserts the alias IS its batch element.
  if not (call.global and (call.name=='searchTools' or call.name=='describeTool')) then
   value=refusal.finalize(value,{tool=call.name,input=call.args,role=s.role,site='the code-mode script loop'})
  end
  -- A `script='last'` call that made its effect ends this script's own effects (see effect_after_last).
  if success and call.tool and not call.global and not call.refused and not s.last_effect
    and type(value)=='table' and value.error==nil and value.not_started==nil then
   local params=call_params(call)
   if tool_policy.ends_effects(call.tool,params,ctx) then
    s.last_effect={name=call.tool,why=tool_policy.why(call.tool,ctx)}
   end
  end
  local argument_reference=output.store(call.args or '{}');local result_reference=output.store(json.encode(value))
  local attempt={id=call.id,name=call.name,target=call.target,admitted=admitted or false,ok=success,arguments=argument_reference,result=result_reference}
  s.attempts[#s.attempts+1]=attempt
  return value,success,attempt
 end
end
local function settle_call(s,call)
 return start_call(s,call)()
end

-- Only a contiguous prefix of already-issued local reads may overlap. The ordinary read
-- classifier is necessary but not sufficient: e.g. git reads can run repository helpers.
-- Restrict further to literal argv, no shell syntax, hooks that can rewrite the command,
-- routes, stdin or explicit waits. Any uncertainty is a serial barrier.
local READ_WIDTH=4
local literal_reads={cat=true,head=true,wc=true,ls=true,pwd=true,grep=true,echo=true,stat=true,sha256sum=true}
local read_options={command='string',cwd='string',timeout_seconds='number',nothrow='boolean'}
local hooks
local function parallel_read(call)
 if not call or call.target~='tool' or call.name~='bash' then return false end
 if (host.getenv('BASH_ENV') or '')~='' then return false end
 local root=contract.parse(normalize_args(call.args))
 if not root or root.kind~='object' then return false end
 for key,node in pairs(root.children) do
  if read_options[key]~=node.kind then return false end
 end
 local field=root.children.command
 if not field or field.kind~='string' then return false end
 local command=field.value
 local verb=command:match('^ *([^ ]+)')
 -- Only simple line selection. Never admit arbitrary sed programs, tail -f, or
 -- config-dependent rg preprocessors just because the executable looks like a read.
 if verb=='sed' then
  local range=command:match("^ *sed +%-n +'([%d,]+p)' +[%w_./][%w_./-]* *$")
  if not range or not (range:match('^%d+p$') or range:match('^%d+,%d+p$')) then return false end
 elseif command:find('[^%w_./ -]') then return false
 elseif verb=='tail' then
  if not command:match('^ *tail +%-n +%d+ +[%w_./]+ *$') then return false end
 elseif verb=='rg' then
  if (host.getenv('RIPGREP_CONFIG_PATH') or '')~='' or not command:match('^ *rg +%-n +[%w_]+ +[%w_./]+ *$') then return false end
 elseif verb=='sleep' then
  local seconds=tonumber(command:match('^ *sleep +([%d.]+) *$'))
  if not seconds or seconds>=pending_calls.DEFAULT_WAIT_S then return false end
 elseif not literal_reads[verb] then return false end
 orchestration_mode_lib=orchestration_mode_lib or dofile('lua/core/orchestration_mode.lua')
 if not orchestration_mode_lib.read_only_command(command) then return false end
 hooks=hooks or dofile('lua/core/hooks.lua')
 return not hooks.configured() and not hooks.guard_refuses('bash',contract.materialize(root))
end

local function native_run(policy,memory,args,role,ctx,catalog,current_catalog,dispatch,execution,workspace,scope,popts)
 local descriptors,definitions,outside={},{},{}
 for _,schema in ipairs(catalog)do
  local f=schema['function'];local status=execution(f.name);local js=f.name:gsub('[^%w_]','_')
  local fenced=forbidden[f.name] or status.status=='blocked' or status.status=='unknown'
  if fenced then
   outside[f.name]={name=f.name,schema=schema,route=route_of(f.name,status)}
  else
   if definitions[js] and definitions[js].name~=f.name then return {error='codemode_identifier_collision'} end
   definitions[f.name]={name=f.name,schema=schema,hash=host.sha256(json.encode(schema))}
   definitions[js]=definitions[f.name]
  end
  -- Every name the model can see outside is a member inside, so *reading* one is never a TypeError
  -- that reads as "does not exist" (11/11: `typeof tools.capabilities` killed a startup script and
  -- sent it hunting for a capability it already had). A fenced member answers with its route - the
  -- same refusal a call to it already got. `searchTools` still marks it callable:false.
  descriptors[#descriptors+1]={name=f.name,jsName=js,description=tostring(f.description or ''),outside=fenced}
 end
 -- One lookup for both paths: the definition a name has, callable or fenced-with-route, or the
 -- nearest permitted names when there is none.
 local lookup=tool_lookup(catalog,execution,dispatch,popts.on_miss)
 -- Every global this script may call, from the one table that also explains them (SANDBOX_GLOBALS):
 -- `wait`/`cancel`/`pending` and `sleep` are registered with `spread` so `wait(op, {wait_s:120})`
 -- arrives with both arguments (`lua/core/codemode_pending.lua`), and `sleep` pauses in the host, so it
 -- spends none of the script's computing budget (see host_global). No authority moves for any of them.
 local globals=sandbox_spec()
 local selected={}
 -- One journal per script, loaded from the scope's own metadata and written back once the script is
 -- over - success or failure, because a call that *ran* is what `prior`/`{reuse}` ask about later.
 local journal=session_results.load(memory,scope)
 local store_key='codemode-store.v1:'..scope
 local raw=memory.meta_get(store_key);local store=raw and json.decode(raw) or {}
 -- No default budget: a script is bounded by each call's own wait (lua/core/codemode_pending.lua) and
 -- by the CPU guard, never by a wall clock this harness picked for it (18/11, the operator's rule).
 local spec={owner=scope,tools=descriptors,globals=globals,store=store,code=args.code,timeout_ms=args.timeout_ms}
 spec.wasm_path=policy.wasm_path;spec.prelude_path=policy.prelude_path
 local cached,cache=pcall(function()return dofile('lua/core/paths.lua').cache()end)
 if cached and type(cache)=='string' then spec.module_cache=cache..'/codemode' end
 local response=json.decode(host.quickjs('start',json.encode(spec)))
 if not response.ok then
  response.items={};response.unexecuted={}
  for _,event in ipairs(response.events or {})do
   if event.type=='output' then response.items[#response.items+1]=event.item
   elseif event.type=='call' then response.unexecuted[#response.unexecuted+1]={id=event.id,name=event.name,executed=false,effect='none',reason='sandbox_failed_before_admission'}end
  end
  return response
 end
 local sandbox=response.id;local pending,seen,items,calls,attempts={},{},{},{},{}
 local done
 -- What `settle_call` settles against: this script's records and this run's dispatch.
 local state={ctx=ctx,role=role,dispatch=dispatch,popts=popts,current_catalog=current_catalog,journal=journal,
  calls=calls,attempts=attempts,selected=selected,lookup=lookup,images={}}
 local function consume(events)
  for _,e in ipairs(events or {})do
   if e.type=='call' then pending[#pending+1]=e
   elseif e.type=='output' then items[#items+1]=e.item
   elseif e.type=='done' then done=e
   else error('codemode_protocol_unknown_event')end
  end
 end
 local function admit_next(position)
  if position>1 and not parallel_read(pending[1]) then return nil end
  local _,context_error=dofile('lua/core/codemode_policy.lua').admit(memory,role,ctx)
  if context_error then error(context_error) end
  if host.run_cancelled and json.decode(host.run_cancelled()).cancelled then error(cancel_error(ctx))end
  if popts.read_batch and ctx.steering_admit and not ctx.steering_admit() then error('superseded_by_steering') end
  local admitted_now=json.decode(host.quickjs('admit',json.encode({id=sandbox,owner=scope})))
  if not admitted_now.ok then error(admitted_now.error)end
  local call=table.remove(pending,1)
  if not call then error('codemode_stalled')end
  if seen[call.id] then error('codemode_duplicate_call')end;seen[call.id]=true
  local attempt_span=telemetry.start(ctx,'codemode_call',{name=call.name,target=call.target,nested=true,codemode_call=call.id,arguments_hash=host.sha256(call.args or '{}')})
  local settle={id=call.id,name=call.name,target=call.target,args=call.args}
  if call.target=='global' then
   -- A guest global called with no arguments sends the literal string `undefined`, not `[]`, and the
   -- strict JSON contract refuses it: `capabilities()` - the whole point of the inventory - died
   -- as `json_contract_invalid` before this line existed. No arguments is an empty argument list.
   local global_args=call.args
   if global_args==nil or global_args=='' or global_args=='undefined' then global_args='[]' end
   local ast,err=contract.parse(global_args);if not ast then error(err)end
   -- Every global this sandbox registers is answered by `host_global`, the component's answer too.
   settle.global=true;settle.params=json.decode(global_args)
  elseif call.target=='tool' then
   call.args=normalize_args(call.args) -- the same normalizer the component loop uses (see normalize_args)
   settle.args=call.args;settle.keep_input=true
   -- This loop's own fence: the definitions pinned at start, by guest (JS) name.
   local def=definitions[call.name]
   if not def or forbidden[call.name] then
    local out=outside[call.name]
    settle.refused=out and {error='codemode_target_not_available: '..call.name..' runs outside code mode',route=out.route,effect='none'} or {error='codemode_target_not_available'}
   else settle.tool=def.name;settle.hash=def.hash end
  else error('codemode_target_unknown')end
  local finish=start_call(state,settle)
  return function()
   local value,success,attempt=finish()
   telemetry.finish(attempt_span,{name=call.name,target=call.target,ok=success,admitted=attempt.admitted,nested=true,codemode_call=call.id,result_hash=attempt.result.sha256})
   return {owner=scope,id=sandbox,call_id=call.id,ok=success,payload=json.encode(value)}
  end
 end
 local ok,problem=pcall(function()
  consume(response.events)
  while not done do
   local width=1
   if definitions.bash and #pending>1 and parallel_read(pending[1]) and parallel_read(pending[2]) then
    local index=pending_calls.open(scope)
    width=math.min(READ_WIDTH,pending_calls.MAX_OPEN-index.count,#pending)
    if width>1 then popts.read_batch=index else width=1 end
   end
   -- Admit through the sandbox once per call, never pre-admit across an effect. Even if
   -- admission stops (including cancellation), drain and account for every started op.
   local wave,failure={}
   for i=1,width do
    local started,finish=pcall(admit_next,i)
    if not started then failure=finish;break end
    if not finish then break end
    wave[#wave+1]=finish
   end
   popts.read_batch=nil
   local replies={}
   for _,finish in ipairs(wave) do
    local settled,reply=pcall(finish)
    if settled then replies[#replies+1]=reply else failure=failure or reply end
   end
   if failure then error(failure,0) end
   for _,reply in ipairs(replies) do
    if done then break end
    local delivered=json.decode(host.quickjs('deliver',json.encode(reply)))
    consume(delivered.events)
    if not delivered.ok then error(delivered.error)end
   end
  end
  if done.ok and done.writes and done.writes~='undefined' then
   local writes=json.decode(done.writes)
   for _,entry in ipairs(writes)do
    if type(entry)=='table' and type(entry[1])=='string' and (entry[2]==nil or type(entry[2])=='string') then store[entry[1]]=entry[2]
    else error('codemode_store_protocol_invalid') end
   end
   memory.meta_set(store_key,json.encode(store))
  end
 end)
 session_results.save(memory,scope,journal)
 local closed=json.decode(host.quickjs('close',json.encode({id=sandbox,owner=scope})))
 if not closed.ok then return {ok=false,error='codemode_close_failed',detail=closed.error,items=items,calls=calls}end
 local skipped={};for _,call in ipairs(pending)do skipped[#skipped+1]={id=call.id,name=call.name,executed=false,effect='none',reason='script_finished_before_admission'}end
 local result={ok=ok and done and done.ok==true or false,error=not ok and tostring(problem) or done and not done.ok and done.error or nil,
  items=items,value=done and done.value,calls=calls,attempts=attempts,unexecuted=skipped,backend=response.backend or 'rust-wasmtime-quickjs-wasi',context_policy='only script output is model-facing; complete nested originals are retained by hash'}
 attach_result_images(result,state.images)
 -- THE EMPTY ANSWER'S FIELDS, STORED WITH IT (lua/core/run_answer.lua attach_shapes): only a script that printed
 -- and returned nothing gets `call_shapes`, so every other result's bytes are main's (scripts/test-codemode-seam-bytes.lua).
 run_answer.attach_shapes(result,state.shapes)
 local presented,view=pcall(presentation.finish,result,selected)
 if presented then return view end
 result.ok=false;result.presentation_partial=true;result.presentation_error=tostring(view)
 result.shown=nil
 return result
end
-- ---------------------------------------------------------------- the component path
--
-- One script, driven step by step. `open` starts the guest, each `advance` delivers the previous
-- answer and hands back one step, `finish` closes the guest and reports what the script did. The steps
-- are the component's decisions; the answers are this loop's, with the same checks the native path
-- makes. Nothing here changes what a script may do: the fence comes back as a `refusal` record, the
-- dispatch is `dispatch`, and the arguments are validated against the schema the node holds now.
local function component_run(policy,memory,args,role,ctx,catalog,current_catalog,dispatch,execution,workspace,scope,popts)
 local session=host.uuid()
 -- The lookup the globals this loop owns are answered through, exactly as the native loop builds it:
 -- `capabilities()`, a `searchTools` call the seam hands back, and `describeTool` all dispatch through
 -- here, so the two paths answer one implementation.
 local lookup=tool_lookup(catalog,execution,dispatch,popts.on_miss)
 -- The catalogue as typed records: the node's own pre-flight status per tool is pinned here (the
 -- component decides the fence from it), and the schema hash is kept for the per-call recheck.
 local entries,hashes,selected={},{},{}
 for _,schema in ipairs(catalog)do
  local f=schema['function']
  entries[#entries+1]={name=f.name,description=tostring(f.description or ''),
   schema_json=json.encode(discovery_schema(schema)),execution=execution(f.name)}
  hashes[f.name]=host.sha256(json.encode(schema))
 end
 local store_key='codemode-store.v1:'..scope
 local raw=memory.meta_get(store_key);local store=raw and json.decode(raw) or {}
 local cache
 do local ok,value=pcall(function()return dofile('lua/core/paths.lua').cache()end);if ok and type(value)=='string' then cache=value..'/codemode' end end
 -- The guest's own names travel as discovery entries, composed HERE and copied verbatim by the seam:
 -- the help text (`searchTools`, `results`, `showCall`) has one copy, and the component's batch,
 -- listing, keyword and alias answers are the node's bytes, not a second rendering of them.
 local builtins={}
 for _,entry in ipairs(builtin_entries(catalog,execution))do
  builtins[#builtins+1]={name=entry.name,description=tostring(entry.description or ''),
   execution=entry.execution,entry_json=json.encode(entry)}
 end
 local opened,open_reason=seam({op='open',session=session,owner=scope,code=args.code,
  timeout_ms=args.timeout_ms,catalogue=entries,builtins=builtins,store=store,
  wasm_path=policy.wasm_path,prelude_path=policy.prelude_path,module_cache=cache})
 -- Nothing has run yet: the native path is still a valid answer, and the router logs the reason.
 if not opened then return nil,open_reason end
 if opened.aborted then return {error=tostring(opened.aborted)} end
 if opened.sandbox_failure then
  -- The guest never started. This is the answer the native path gives too: the sandbox's own detail,
  -- the output it managed before it stopped, and the calls it never admitted.
  return {ok=false,error=tostring(opened.sandbox_failure),effect='none',
   items=opened.items or {},unexecuted=opened.unexecuted or {}}
 end
 -- Live from here on: a failure is reported, never replayed.
 local items,calls,attempts={},{},{}
 -- The same journal the native loop keeps, for the same scope: `prior`/`{reuse}`/`results` answer
 -- identically whichever loop drove the script (scripts/test-codemode-parity.lua compares the two).
 local journal=session_results.load(memory,scope)
 -- What `settle_call` settles against, the same shape the native loop hands it.
 local state={ctx=ctx,role=role,dispatch=dispatch,popts=popts,current_catalog=current_catalog,journal=journal,
  calls=calls,attempts=attempts,selected=selected,lookup=lookup,images={}}
 local function failed(message)
  -- A live script whose component stopped answering: the calls already dispatched may have had
  -- effects, so this is `unknown` and it is never replayed (docs/CODEMODE.md).
  return {ok=false,error=tostring(message),effect='unknown',replay_allowed=false,
   items=items,calls=calls,attempts=attempts,unexecuted={}}
 end
 for _,item in ipairs(opened.items or {})do items[#items+1]=item end
 local reply,loop_error,outcome
 local guard_policy=dofile('lua/core/codemode_policy.lua')
 while not loop_error do
  -- The same two checks the native loop makes before it admits the next call: the run's authority is
  -- rechecked, and a cancelled run stops before another effect.
  local _,context_error=guard_policy.admit(memory,role,ctx)
  if context_error then loop_error=context_error
  elseif host.run_cancelled and json.decode(host.run_cancelled()).cancelled then loop_error=cancel_error(ctx)
  else
   local progress,reason=seam({op='advance',session=session,reply=reply})
   reply=nil
   if not progress then loop_error=reason
   else
    for _,item in ipairs(progress.items or {})do items[#items+1]=item end
    -- The globals this seam answered inside the guest, journaled exactly as the native loop journals
    -- the same call: one attempt per guest call, `target: "global"`, `admitted: false`. The seam hands
    -- the answer as JSON text and it is re-encoded here through the same encoder the native path uses,
    -- so the argument and result references hold the same bytes on both paths (`output.store` hashes
    -- them, and the parity suite compares those hashes).
    for _,answer in ipairs(progress.answered or {})do
     -- Plain decoding turns the empty parameter schema of a positional helper into [].
     -- Preserve the shape when it occurs, or the journal hashes a different answer.
     local text=answer.result_json or '{}'
     local shaped=text:find('{}',1,true) and contract.parse(text)
     local value=shaped and contract.materialize(shaped) or json.decode(text)
     if answer.ok then observe_search(state,answer.name,answer.args_json,value) end
     attempts[#attempts+1]={id=answer.id,name=answer.name,target='global',admitted=false,ok=answer.ok==true,
      arguments=output.store(answer.args_json or '{}'),
      result=output.store(json.encode(value))}
    end
    local step=progress.step or {}
    if step.kind=='aborted' then loop_error=tostring(step.reason)
    elseif step.kind=='finished' then outcome=step.outcome;break
    elseif step.kind=='host_global' or step.kind=='call' then
     local global=step.kind=='host_global'
     local argument_text=step.args_json
     local settle={id=step.id,name=step.name,global=global,args=argument_text,
      target=(global and 'global') or step.target or 'tool'}
     if global then
      local called,params=pcall(global_params,argument_text)
      if not called then error(params) end
      settle.params=params
     elseif step.refusal then
      -- The component's own fence decision, handed back as a record; the node words the refusal.
      settle.refused=refusal_value(step.refusal)
     else settle.tool=step.name;settle.hash=hashes[step.name] end
     -- A raise from a settlement (the wait bound of one op that never settles, 18/11 round 2) ends the
     -- script by name AND releases the sandbox: it is caught here so the guest is still finished below.
     local settled,value,success=pcall(settle_call,state,settle)
     if not settled then loop_error=tostring(value) break end
     reply={call_id=step.id,ok=success and true or false,payload_json=json.encode(value)}
    else loop_error='codemode_protocol_unknown_step'
    end
   end
  end
 end
 local report,finish_reason=seam({op='finish',session=session})
 if not report then return failed(finish_reason or 'component_finish_failed') end
 if report.close_failure then
  return {ok=false,error='codemode_close_failed',detail=report.close_failure,items=items,calls=calls,attempts=attempts}
 end
 loop_error=loop_error or report.aborted
 for _,item in ipairs(report.items or {})do items[#items+1]=item end
 outcome=outcome or report.outcome
 -- The session store is the core's: the component hands over the entries, this writes the row.
 if not loop_error and outcome and outcome.ok==true then
  for _,entry in ipairs(outcome.writes or {})do
   if type(entry)=='table' and type(entry[1])=='string' then
    if entry[2]==nil then store[entry[1]]=nil else store[entry[1]]=tostring(entry[2]) end
   else loop_error='codemode_store_protocol_invalid' end
  end
  if not loop_error then memory.meta_set(store_key,json.encode(store)) end
 end
 local result={ok=(not loop_error) and outcome and outcome.ok==true or false,
  error=loop_error or (outcome and not outcome.ok and outcome.error) or nil,
  items=items,value=outcome and outcome.value,calls=calls,attempts=attempts,
  unexecuted=report.unexecuted or {},backend=opened.backend or 'rust-wasip2-wa:codemode',
  sandbox_calls=report.sandbox_calls,
  context_policy='only script output is model-facing; complete nested originals are retained by hash'}
 attach_result_images(result,state.images)
 -- THE EMPTY ANSWER'S FIELDS, STORED WITH IT (lua/core/run_answer.lua attach_shapes): only a script that printed
 -- and returned nothing gets `call_shapes`, so every other result's bytes are main's (scripts/test-codemode-seam-bytes.lua).
 run_answer.attach_shapes(result,state.shapes)
 session_results.save(memory,scope,journal)
 local presented,view=pcall(presentation.finish,result,selected)
 if presented then return view end
 result.ok=false;result.presentation_partial=true;result.presentation_error=tostring(view)
 result.shown=nil
 return result
end

-- One reading of a failed script, for both loops (14/11, operator: "the real JS error, line and cause").
-- The sandbox hands back {name,message,stack} - from the prelude for a runtime error, from the guest's
-- pending exception for a syntax error - sometimes inside a host sentence. The model gets ONE sentence:
-- the error, the line of ITS script (the harness prologue is compiled line 1, so script line N is
-- compiled line N+1), that line's text, and what already ran. A tool's refusal is unwrapped to the
-- tool's own message and fix instead of three levels of quoted JSON. `error` becomes the first line
-- of that sentence, and message/fix/input are all set, so the refusal layer keeps them as written.
local function first_object(text)
 local at=text:find('{',1,true); if not at then return nil end
 local ok,value=pcall(json.decode,text:sub(at)); if ok and type(value)=='table' then return value end
end
local function script_line(stack,source)
 if type(stack)~='string' then return nil end
 local mine=stack:match('^(.-)%sat enter ') or stack
 local count=select(2,source:gsub('\n',''))+1
 for line,col in mine:gmatch('codemode%.js:(%d+):(%d+)') do
  local n=tonumber(line)-1
  if n>=1 and n<=count then
   local text;local i=0
   for row in (source..'\n'):gmatch('([^\n]*)\n') do i=i+1;if i==n then text=row;break end end
   return n,tonumber(col),text
  end
 end
end
-- THREE LINES AROUND THE ERROR, IN THE MODEL'S OWN SCRIPT (23/11). One line was shown before, trimmed at
-- 160 characters: measured over the retained ledger (202 compile failures in the five days to 23/11
-- 13:00Z), 39 had their offending line cut at exactly that 160, so the backtick or quote the sentence asks
-- the model to remove could sit just past the cut and stay invisible. And the cause of "expecting ';'" or
-- "unexpected end of string" is often the line ABOVE, a literal left open - which was never shown. The
-- excerpt is the model's own text (origin), the '>' row is the line the sandbox stopped on, and a row too
-- long for the budget says how much it is not showing instead of ending silently.
local EXCERPT_LINE=200
local MESSAGE_MAX=900
local function excerpt(origin,line,radius)
 local rows={}
 for row in (origin..'\n'):gmatch('([^\n]*)\n') do rows[#rows+1]=row end
 local out={}
 for i=math.max(1,line-radius),math.min(#rows,line+radius) do
  local text=rows[i]:gsub('^%s+','')
  local dropped=#text-EXCERPT_LINE
  if dropped>0 then text=text:sub(1,EXCERPT_LINE)..' +'..dropped end
  out[#out+1]=(i==line and '>' or ' ')..i..': '..text
 end
 return table.concat(out,'\n')
end
-- A MISSING GLOBAL IS ONE CLASS, AND ITS FIX LINE SAYS WHY (22/11). Counted over the retained ledger
-- (~/.wasm-agent/tool-results, every `run` result whose fix line came from this file): setTimeout 40 (and 91
-- over the last 7 days on 27/11, which is why the timers are real globals now - codemode_harness.lua),
-- Buffer 17, HOME 16, location 12, require 6 - and btoa/atob 0: those two are already in the guest
-- (the pinned QuickJS), which is why they are not in this table; the harness only wraps their message. A name below is not a typo:
-- the script is running in the wrong runtime, so "Change line N" (which names where, not why) is
-- replaced by the way that exists here. The table is an ALLOW-LIST on purpose - a name it does not
-- hold (a script's own variable, `raw`, `wt`) keeps the plain sentence, because nothing here can say
-- what the script meant (AGENTS.md: an allow-list for anything a refusal depends on).
local NO_NODE = 'This is not Node: a script has no require, module, process or fs. Run a command with '
  ..'await tools.bash({command: "..."}), and read, write or search files with tools.read, tools.write, '
  ..'tools.ls and tools.grep.'
local NO_BROWSER = 'There is no browser in a script: no window, document, location or navigator. Read this '
  ..'node with tools.read, tools.ls and tools.bash, get its time with tools.time, and the user\'s own browser '
  ..'is the client tool.'
local NO_NET = 'A script has no network: fetch an address with await tools.bash({command: "curl -s <url>"}), '
  ..'and run a tool on another node with tools.at("<node>").<tool>(args) - tools.nodes() lists them.'
local GLOBAL_FIX = {
  Buffer = 'There is no Buffer in this sandbox: base64 is built in as btoa and atob, and a file body is a '
    ..'string - tools.write({path, content}) writes it here and tools.at("<node>").write({path, content}) '
    ..'puts it on a peer in one call. Bytes that must not pass through '
    ..'JavaScript go in the run call\'s raw argument (raw: {script: "..."}) and reach the script as raw.script.',
  HOME = 'There are no environment variables in a script: read one with '
    ..'await tools.bash({command: "printenv HOME"}) - a command runs with this node\'s environment.',

  require = NO_NODE, module = NO_NODE, exports = NO_NODE, process = NO_NODE, fs = NO_NODE, path = NO_NODE,
  __dirname = NO_NODE, __filename = NO_NODE,
  location = NO_BROWSER, window = NO_BROWSER, document = NO_BROWSER, navigator = NO_BROWSER,
  localStorage = NO_BROWSER, alert = NO_BROWSER,
  fetch = NO_NET, XMLHttpRequest = NO_NET, WebSocket = NO_NET,
}
-- The sentence a fix ends with is printed ONCE (22/11). A tool's own fix can already carry it, and a
-- nested refusal carries one out, so the model read "... run the script again. No call had succeeded
-- yet. No call had succeeded yet." - the last sentence twice, the second adding nothing.
local function fixed_tail(fix, tail)
 if type(fix)~='string' then return tail end
 if type(tail)~='string' or tail=='' then return fix end
 if fix:find(tail,1,true) then return fix end
 return fix..tail
end
-- ── THE FINISHED RESULTS OF A BLOCK THAT STOPPED (25/11, item 3) ────────────────────────────────────
-- Bounded twice so a failure never costs more context than a success: one answer up to DONE_EACH bytes
-- and the whole block up to DONE_TOTAL. An answer over that is a POINTER, never a silent cut: the entry
-- carries `unread` {sha256, offset, bytes} and tool_result reads it byte for byte. The entries are in the
-- order the calls settled, which is the order the script made them.
local DONE_EACH=1200
local DONE_TOTAL=4000
local function settled_answers(calls)
  local done,used={},0
  for _,call in ipairs(calls or {}) do
    if type(call)=='table' then
      local entry={n=#done+1,id=call.id,name=call.name,ok=call.ok==true}
      local evidence=type(call.evidence)=='table' and call.evidence or nil
      if evidence and type(evidence.path)=='string' then
        local raw=host.read_file(evidence.path)
        if type(raw)=='string' and raw~='' then
          -- AN ANSWER THAT CARRIED A CONFIGURED SECRET IS A POINTER, NEVER AN INLINE COPY. Redaction of a
          -- whole answer is the presentation's job (lua/core/redact.lua, lua/core/codemode_view.lua) and it
          -- is not something this block can prove for a bag it decodes here: measured on
          -- scripts/test-codemode-model-boundary.lua, an inline copy of a finished call put a configured
          -- value back into the model's text. So the answer travels by reference, and `redacted` says why.
          local clean,hits=dofile('lua/core/redact.lua').secrets(raw)
          local redacted=next(hits or {})~=nil
          local fits=not redacted and (#raw<=DONE_EACH and used+#raw<=DONE_TOTAL)
          if fits then
            local decoded_ok,decoded=pcall(json.decode,raw)
            entry.result=decoded_ok and decoded or raw
            used=used+#raw
          else
            entry.unread={sha256=evidence.sha256,offset=1,bytes=evidence.bytes or #raw}
            if redacted then
              local names={}
              for name in pairs(hits) do names[#names+1]=tostring(name) end
              table.sort(names)
              entry.redacted=names
            end
          end
        end
      end
      done[#done+1]=entry
    end
  end
  return done
end
local function explain(result,source,budget,origin,origin_line)
 if type(result)~='table' or result.ok~=false or type(result.error)~='string' or type(source)~='string' then return result end
 local raw=result.error
 -- A script that ran out of CPU says so, with the way on (14/11 replay: two email scripts died on
 -- 'codemode_sandbox: sandbox deadline or cancellation' and the model retried variants). Two shapes:
 -- the CPU guard (wasmtime's fuel - an endless loop, or too much work for one script) arrives as an
 -- execution error, and an explicit COMPUTING budget arrives as the deadline. Waiting on a tool is
 -- neither: since 18/11 the script's clock stops while a call is in the host
 -- (rust/wa-capabilities/src/quickjs.rs), so a script that waits is never stopped for waiting.
 local stopped=raw:find('codemode_sandbox: error while executing',1,true)
 -- One op that never settles is a bound of its own (18/11 round 2, finding 7), and it is neither a
 -- CPU stop nor a wall clock: the sentence says what it is, and the fix is the handle's next step.
 if raw:find(pending_calls.WAIT_BOUND_CODE,1,true) then
  local out={};for k,v in pairs(result) do out[k]=v end
  out.code=pending_calls.WAIT_BOUND_CODE
  out.error=raw:sub(1,300)
  out.message=raw:sub(1,900)
  local finished={}
  for _,call in ipairs(result.calls or {}) do if call.ok then finished[#finished+1]=tostring(call.name) end end
  out.fix=('The call is still running and its handle is not lost: pending() lists it and wait(op) resumes '
    ..'it in a new script, or cancel(op) stops it. Nothing was undone. ')
    ..(#finished>0 and ('Already done, not undone: '..table.concat(finished,', '):sub(1,200)..'.')
      or 'No call had succeeded yet.')
  out.input=out.input or 'codemode'
  return out
 end
 if raw:find('sandbox deadline or cancellation',1,true) or stopped then
  local ran={}
  for _,call in ipairs(result.calls or {}) do if call.ok==true then ran[#ran+1]=tostring(call.name) end end
  local out={};for k,v in pairs(result) do out[k]=v end
  local ms=tonumber(budget)
  out.error=stopped and ('TimeoutError: the script was stopped while computing - an endless loop, or too much work for one script'
      ..(ms and (' ('..ms..' ms of computing)') or ''))
   or ('TimeoutError: the script ran past the '..(ms and (ms..' ms of computing') or 'budget')
      ..' it was given (or the run was stopped)')
  out.code='TimeoutError'
  out.message=out.error
  out.fix=fixed_tail('Split the work across scripts: waiting on a tool is not charged to the script. ',(#ran>0 and ('Already done, not undone: '..table.concat(ran,', '):sub(1,200)..'.') or 'No call had succeeded yet.'))
  out.input=out.input or 'codemode'
  return out
 end
 local err=first_object(raw)
 if not (err and (err.message or err.name)) then return result end
 local name=type(err.name)=='string' and err.name or 'Error'
 local message=type(err.message)=='string' and err.message or ''
 local fix,code
 local inner=message:sub(1,1)=='{' and first_object(message) or nil
 if inner and (inner.message or inner.error) then
  local tool=inner.tool
  if not tool then for _,call in ipairs(result.calls or {}) do if call.ok==false then tool=call.name end end end
  tool=tool or (type(inner.message)=='string' and inner.message:match('refused ([%w_%.]+):')) or 'call'
  code=type(inner.error)=='string' and inner.error or nil
  local said=tostring(inner.message or inner.error)
  message='tools.'..tostring(tool)..' failed: '..said..((code and not said:find(code,1,true)) and (' ('..code..')') or '')
  fix=type(inner.fix)=='string' and inner.fix or nil
  name=nil
 end
 -- THE LINE THE MODEL WROTE, NOT THE LINE THE HARNESS COMPILED (23/11). `source` is not the model's
 -- script: the run tool wraps it before the sandbox sees it (lua/core/raw_code.lua: one line for the
 -- `raw = {}` binding, four when the call carries raw blocks) and the harness adds a prologue.
 -- script_line undoes the prologue only, so a call with one raw block answered "Change line 6" for a
 -- three-line script (reproduced on 23/11: reported 6, the line that broke was 2) - a line that does not
 -- exist, pointing at the end of the model's script. origin is the text as it was sent and origin_line is
 -- the source line it starts on, so the number below is the model's own line.
 local at,acol=script_line(err.stack,source)
 local line,col
 if at then
  local mapped=at-(tonumber(origin_line) or 1)+1
  local count=select(2,origin:gsub('\n',''))+1
  if mapped>=1 and mapped<=count then line,col=mapped,acol end
 end
 local where=''
 if line then
  -- The header keeps its recorded shape (`line N:C | the text`), because that is what a row and a reader
  -- already parse and this change is additive: the text is capped the same way the excerpt is, so it cannot
  -- end silently either.
  local rows={}
  for row in (origin..'\n'):gmatch('([^\n]*)\n') do rows[#rows+1]=row end
  local first=(rows[line] or ''):gsub('^%s+','')
  local trimmed=first:sub(1,EXCERPT_LINE)
  if #first>EXCERPT_LINE then trimmed=trimmed..' +'..(#first-EXCERPT_LINE) end
  where='\nline '..line..(col and (':'..col) or '')..' | '..trimmed..'\n'..excerpt(origin,line,1)
 end
 local ran={}
 for _,call in ipairs(result.calls or {}) do if call.ok==true then ran[#ran+1]=tostring(call.name) end end
 local before=#ran>0 and ('Already done, not undone: '..table.concat(ran,', '):sub(1,200)..'.') or 'No call had succeeded yet.'
 local compile_failure=raw:find('guest evaluation exception',1,true)~=nil
 if compile_failure then before='The script did not compile, so nothing ran.' end
 local out={};for k,v in pairs(result) do out[k]=v end
 out.message=((name and (name..': ') or '')..message..where):sub(1,MESSAGE_MAX)
 out.error=out.message:match('^[^\n]*'):sub(1,300)
 -- A SYNTAXERROR IS ONE CLASS, AND ITS LINE SAYS SO (22/11). Measured on the two days before: about 35
 -- compile failures - the largest single failure class - and the fix line then said only "Change line N",
 -- which names where and not why: 'expecting \';\'', "expected '}' after template expression" and
 -- 'unexpected end of string' are one cause, a shell command inside a JavaScript string (a backtick,
 -- ${...} or an unbalanced quote closes the literal early). The way out is the raw argument, where the
 -- bytes never pass through JavaScript at all - so the sentence names the cause, the way out, and the
 -- line. A tool's own fix, when there is one, still wins.
 local syntax_fix
 if name=='SyntaxError' and compile_failure then
  syntax_fix='The usual cause is shell text inside a JavaScript string - a backtick, ${...} or an '
   ..'unbalanced quote closes the literal early. Put the command in the run call\'s '
   ..'raw argument (raw: {script: "..."}) and pass raw.script to tools.bash, so the bytes never pass through '
   ..'JavaScript'
   ..(line and ('. Change line '..line..' and run the script again. ') or '. ')
 end
 -- A missing global: the sentence names the way that exists here, and the line, in place of the
 -- generic "Change line N" (GLOBAL_FIX above). A name the allow-list does not hold keeps the generic
 -- sentence - nothing here could say what a script's own typo meant.
 local global_fix
 if name=='ReferenceError' then
  local missing=message:match('^([%w_]+) is not defined')
  local said=missing and GLOBAL_FIX[missing]
  if said then global_fix=said..(line and (' Change line '..line..' and run the script again. ') or ' ') end
 end
 local base=fix and (fix..' ') or syntax_fix or global_fix
  or (line and ('Change line '..line..' and run the script again. ')) or 'Correct the script and run it again. '
 out.fix=fixed_tail(base,before):sub(1,600)
 out.input=out.input or 'codemode'
 out.code=code or name
 out.line=line
 return out
end
-- The router: the run's authority, its scope and its workspace are decided once, then one of the two
-- loops runs. A component that cannot answer *before the first step* falls back; after that it is a
-- failure with `effect: unknown`, because the calls it already handed out may have had effects.
-- The session's variables (`vars.<name>` in a script), read from the session store row both loops
-- commit: names and JSON sizes only, sorted by name. The guest receives it at start (the total cap and
-- `Object.keys(vars)`), and the observation lists it after the script (lua/core/tool_output.lua).
-- A deleted variable was committed as JSON `null` (the component seam refuses the prelude's bare
-- `[key]` delete, so the guest never sends one) and is dropped from the row here, on either loop.
local VARS_PREFIX='vars.'
local function session_vars(memory,scope)
 local key_of='codemode-store.v1:'..scope
 local raw=memory.meta_get(key_of)
 local list={}
 if not raw then return list end
 local ok,store=pcall(json.decode,raw)
 if not ok or type(store)~='table' then return list end
 local cleared=false
 for key,value in pairs(store)do
  local name=type(key)=='string' and key:sub(1,#VARS_PREFIX)==VARS_PREFIX and key:sub(#VARS_PREFIX+1) or nil
  if name and value=='null' then store[key]=nil;cleared=true
  elseif name and name:match('^[%a_$][%w_$]*$') and type(value)=='string' then list[#list+1]={name=name,bytes=#value} end
 end
 if cleared then memory.meta_set(key_of,json.encode(store)) end
 table.sort(list,function(a,b)return a.name<b.name end)
 return list
end
local function run_script(memory,args,role,ctx,catalog,current_catalog,dispatch,execution,on_miss)
 local policy,refusal=dofile('lua/core/codemode_policy.lua').admit(memory,role,ctx)
 if not policy then return {ok=false,error=refusal,calls={},attempts={}} end
 if type(args.code)~='string' or args.code=='' then return {error='codemode_source_required'} end
 -- The model's source is wrapped in this node's ergonomics layer before either loop sees it: the
 -- harness is prepended and appended as TEXT, so it reaches the native guest and the component's guest
 -- alike, and the script's own line 1 is line 2 of what the interpreter compiles
 -- (lua/core/codemode_harness.lua). A copy, so the decorated source never becomes the tool's args.
 local source=args.code
 -- What the model sent, and where its first line sits in `source` (raw_code.native_run says; a direct
 -- codemode call is its own origin from line 1). Used only by the line a compile error names.
 local origin=type(args.origin)=='string' and args.origin or source
 local origin_line=math.max(1,math.floor(tonumber(args.origin_line) or 1))
 local workspace=memory.session_workspace and memory.session_workspace(ctx.session_id) or nil
 -- The scope key this script's variables and pending handles live under. It carried the session
 -- straight from ctx.session_id, and a nil session simply vanished from the encoded table - so EVERY
 -- sessionless call shared one store and one pending index, and one caller's vars and handles were
 -- another's (session isolation, finding 10). A call with no session now gets its own key: it can neither
 -- read nor collide with anybody else's, and its own state does not survive the call, which is the honest
 -- answer for a caller that cannot be named.
 local session_key=type(ctx.session_id)=='string' and ctx.session_id~='' and ctx.session_id
   or ('no-session:'..tostring(host.uuid and host.uuid() or '')..':'..tostring(host.now and host.now() or 0))
 local scope=host.sha256(json.encode({session=session_key,user=ctx.user_id,role=role,workspace=workspace,profile=ctx.subagent and ctx.subagent.allowed or nil}))
 args={code=harness.decorate(args.code,session_vars(memory,scope),select(1,pause_limits()),select(2,pause_limits()),compose(catalog,execution)),timeout_ms=args.timeout_ms}
 -- One handle table for this script, on either loop: a call that outlives its wait answers
 -- {state:"pending", op} and wait(op)/cancel(op) answer it. A wait is bounded by its own wait_s and by
 -- the sandbox's CPU guard, never by a wall clock (18/11: a script is not killed for waiting).
 local popts={ctx=ctx,scope=scope,session=ctx.session_id,dispatch=dispatch,on_miss=on_miss,catalog=catalog}
 -- THE SCRIPT'S OWN SCOPE ON THE CONTEXT (28/11): a stop that tears this script down never reaches the pending
 -- layer's own stop_work, and the records it left are in THIS scope's index (a hash), not the native one - so the
 -- one place that can still answer for them is the stop closer, and it has to be told where to look.
 if type(ctx) == 'table' then ctx.pending_scope = scope end
 -- AND ON THE HOST, because the stop that ends the RUN is handled by lua/core/agent.lua's run_body, which has no
 -- ctx: the host table is the one object every module instance shares (each dofile is its own instance).
 if host then host.pending_scope = scope end
 -- A budget exists only when the caller asked for one, and it bounds COMPUTING: the sandbox pauses it
 -- while a call is in the host (rust/wa-capabilities/src/quickjs.rs). It is deliberately NOT used to
 -- bound a wait any more (18/11): a wall clock cannot say how much of a script's budget a wait spent,
 -- because a wait spends none of it, so clamping wait_s by what is "left" of the budget turned a
 -- legitimate wait into an immediate {state:"pending"} - the same bug as killing the script, one layer
 -- down. A call's wait is its own: wait_s, default 60, up to 300 (lua/core/codemode_pending.lua).
 local budget=tonumber(args.timeout_ms)
 -- Handles outlive the script, so an operation that finished while nobody waited is settled here
 -- (a status read each, never a wait) and reported once, on the next script of this scope.
 pending_calls.begin(dispatch,popts)
 local function finish(result)
  if type(result)~='table' then return result end
  result=explain(result,source,budget,origin,origin_line)
  -- A BLOCK THAT STOPPED HANDS BACK WHAT IT FINISHED (25/11, item 3). Measured: a script that ran a
  -- command and then hit a failing call answered only the error and a sentence naming the command
  -- ("Already done, not undone: bash"). The command's output was in this node's evidence store and
  -- nowhere the model could see it without already knowing its hash, so the model re-ran work that had
  -- already finished - and a bash call is not always repeatable. A failed block now carries `done`.
  -- A healthy block never does: its own items and value are the answer, and its bytes must not move.
  if result.ok==false and result.done==nil then
    local done=settled_answers(result.calls)
    -- ONE FAILED CALL IS ITS OWN ERROR, and repeating it costs bytes for nothing: measured on the scripted
    -- task set, a single refused call answered `error` AND `done[1].result.error` with the same sentence
    -- (+799 bytes a turn). The block hands back finished work when there IS some - another call settled
    -- beside the failure, or the block stopped for a reason that is not a call at all (a timeout, a
    -- stall, a syntax error), where a lone finished answer is exactly what was lost.
    local failed_call=false
    for _,call in ipairs(result.calls or {}) do
      if type(call)=='table' and call.ok==false then failed_call=true end
    end
    if #done>0 and (#done>1 or not failed_call) then
      result.done=done
      result.done_note='done: the calls that finished before this error, in order, with the answer each one '
        ..'produced. Read them instead of running the work again. An entry that carries `unread` instead of '
        ..'`result` is an answer too large for this block, and tool_result(sha256,offset,limit) reads it byte for byte.'
    end
  end
  -- A FAILED CALL WHOSE STDERR THE SCRIPT'S OWN RETURN DROPPED IS NAMED ONCE (refusals-that-help (j)). The
  -- measured script returned only `.stdout`, so the peer's "no such column: bucket_id" never reached the model
  -- and the empty stdout read as "no rows". `stderr_first` does not travel: it is consumed here.
  if type(result)=='table' then
    local returned=result.returned~=nil and result.returned or result.value
    local text
    if type(returned)=='string' then text=returned
    elseif returned~=nil then local ok,encoded=pcall(json.encode,returned); text=ok and encoded or nil end
    for _,call in ipairs(type(result.calls)=='table' and result.calls or {}) do
      local first=call.stderr_first
      if type(first)=='string' and first~='' and (call.program or (call.exit and call.exit~=0) or call.ok==false) then
        if not (type(text)=='string' and text:find(first,1,true)) then call.stderr_dropped=first end
      end
      call.stderr_first=nil
    end
  end
  if type(result)=='table' and result.summary==nil then result.summary=summary_of(result.calls) end
  local settled=pending_calls.announce(scope)
  if settled then result.pending_settled=settled end
  -- A handle this script returned and did not show (its console and value never name the op) is answered by name here, so
  -- a "remote 202" beside an empty console never stands alone (mission remote-waiting-costs-no-turns, item 2).
  local open_now=pending_calls.open_unseen(result.calls,result,scope)
  if open_now then result.pending_open=open_now end
  -- Every handle this script stops waiting for is work nobody is waiting for any more: its CPU
  -- priority is lowered HERE, once, at the boundary where the harness stops waiting (18/11 round 3,
  -- item 5). Never at the spawn (the wait_s a caller named is a guess about the future) and never on
  -- the way to pending (a wait_s:0 call the script resumes at once is foreground work throughout).
  local lowered=pending_calls.background(scope,dispatch,popts)
  if lowered then result.pending_backgrounded=lowered end
  -- The counters the next mission is planned from (docs/CODEMODE.md, "The three counters"). One
  -- increment per SCRIPT, never per call: "this script was told not yet" is the unit both of them
  -- count, and a script that polled a handle once is not a script that mishandled it.
  pcall(function()
    local counters=dofile('lua/core/counters.lua')
    if popts.cut_at_cap then counters.bump('script_cut_at_cap') end
    local problem=tostring(result.error or '')
    if problem:find('has not resolved yet',1,true)~=nil
      or problem:find(pending_calls.WAIT_BOUND_CODE,1,true)~=nil then
      counters.bump('handle_mishandled')
    end
  end)
  -- What the session holds after this script (its writes committed, or none if it failed).
  local vars=session_vars(memory,scope)
  if #vars>0 then result.vars=vars end
  return result
 end
 if seam_component() then
  local called,result,reason=pcall(component_run,policy,memory,args,role,ctx,catalog,current_catalog,dispatch,execution,workspace,scope,popts)
  -- A table is the component's answer (including its refusals and its sandbox failures). `nil, reason`
  -- means it could not answer *before a step was handed out*: only then is the native path run.
  if called and type(result)=='table' then return finish(result) end
  if not called then note_fallback('run',tostring(result))
  else note_fallback('run',tostring(reason or 'component_no_answer')) end
 end
 return finish(native_run(policy,memory,args,role,ctx,catalog,current_catalog,dispatch,execution,workspace,scope,popts))
end
-- The script's own clock, stamped where the sandbox's own `timeout_ms` is decided, so both ends of a
-- script agree on when it ends. One nested effect reads it today: a WhatsApp send waits for the answer
-- only until this deadline minus a margin (`lua/core/whatsapp.lua`, `M.wait_budget`), because the
-- sandbox refuses an admission after the same instant - a wait that spent it would turn a queued message
-- into a dead script, the one outcome worse than `pending`. Restored afterwards, so a ctx shared by
-- later calls carries no stale deadline.
-- THE FENCE READS THE POLICY FACT (lua/core/tool_policy.lua) for every tool that fact governs, not a
-- name list. A tool this caller's role may not run in a script is handed to BOTH loops as a blocked
-- entry carrying the fact's own sentence - the status the native fence and the component's fence
-- already honour - so the refusal, `searchTools` and `describeTool` name it and say why. A governed tool
-- the caller's catalogue does not carry at all (a worker's profile never lists `subagent`) is added as
-- that blocked entry, so a worker's `tools.subagent(...)` is refused by name, not as an unknown member.
-- A top-level session's catalogue passes through untouched: nothing it may call is fenced here.
local function policy_fence(catalog,execution,ctx)
 local fenced,any={},false
 for name in pairs(tool_policy.FACTS)do
  local route=tool_policy.fence(name,ctx)
  if route then fenced[name]=route;any=true end
 end
 if not any then return catalog,execution end
 local present,out={},{}
 for _,schema in ipairs(catalog or {})do out[#out+1]=schema;present[schema['function'].name]=true end
 local names={};for name in pairs(fenced)do if not present[name] then names[#names+1]=name end end
 table.sort(names)
 for _,name in ipairs(names)do
  out[#out+1]={type='function',['function']={name=name,description=fenced[name],parameters={type='object',properties={}}}}
 end
 local function fenced_execution(name)
  local route=fenced[name]
  if not route then return execution(name) end
  local ok,base=pcall(execution,name)
  local status={}
  if ok and type(base)=='table' then for key,value in pairs(base)do status[key]=value end end
  status.status='blocked';status.reason=route;status.next='Nothing ran.'
  return status
 end
 return out,fenced_execution
end
function M.run(memory,args,role,ctx,catalog,current_catalog,dispatch,execution,on_miss)
  local budget_ms=tonumber(args and args.timeout_ms)
  if budget_ms then budget_ms=math.max(1,math.min(300000,budget_ms)) end
  local previous=type(ctx)=='table' and ctx.codemode_deadline or nil
  if type(ctx)=='table' then
    -- No budget, no deadline: a nested effect that waited only until this instant would turn a queued
    -- message into a dead script for a clock nobody set.
    ctx.codemode_deadline=budget_ms and ((tonumber(host.now()) or 0)+budget_ms/1000) or nil
  end
  catalog,execution=policy_fence(catalog,execution,ctx)
  local ok,answer=pcall(run_script,memory,args,role,ctx,catalog,current_catalog,dispatch,execution,on_miss)
  if type(ctx)=='table' then ctx.codemode_deadline=previous end
  search_stats.flush(ctx)
  if not ok then error(answer,0) end
  return answer
end

-- The one lookup both loops build (`tool_lookup`), exported so a test can ask the SAME entry,
-- `searchTools("select:...")` and `describeTool` path the model does without a sandbox: a test that
-- rebuilt the lookup itself would be asserting against a copy. `scripts/test-tool-schema-fidelity.lua`
-- is the one caller, and what it holds is that every connector tool's declared `properties` reach
-- `searchTools`/`describeTool` instead of arriving empty (13/11, when the model had to guess argument
-- names three times before finding `q`).
M.lookup = tool_lookup
-- What a script receives from one settled call (both loops); exported for its test.
M.script_value = script_value

return M
