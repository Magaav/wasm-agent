-- fast-components: codemode
-- The seam's model-facing bytes: one fixed task set, one canonical line per script - the RESULT the model
-- receives from the run tool, in the loop's own encoding. It runs on the component path with the real guest
-- (scripts/test-codemode-component.sh) and compares against fixtures/codemode-seam-bytes.jsonl, which was
-- RECORDED ON main 522e12ae with the native host rendering the channel: CODEMODE_SEAM_BYTES_RECORD=1
-- rewrites it, and nothing else does. RE-RECORDED 29/11 on the component path: the only value that moved is the
-- full listing, which lost `codemode` when 19c773a03 (27/11) took the codemode tool out of the catalogue; the
-- retained capabilities/searchTools answers moved with the catalogue text. RE-RECORDED 30/11 for c1d81961f
-- (files-move-between-nodes): the only line that moved is `discovery`, whose searchTools answer carries the
-- `remote` description, which gained one sentence naming the fetch/put capabilities (3014 -> 3224 bytes).
-- RE-RECORDED 08/12 for change/subagent-in-script: `subagent` is callable in a top-level script now, so the
-- `fenced` case asks `node_update` (still direct-call-only); that case's line is the only one that moved.
-- RE-RECORDED 15/12 for factory-boring item 29: `node_update` in a script now files one operator request instead
-- of refusing (lua/core/approve.lua REQUESTABLE), so it is no longer a fenced tool; the `fenced` case asks
-- `session_worktree` (still DIRECT_ONLY in lua/core/codemode.lua), and that case's line is the one that moved.
-- RE-RECORDED 16/12 for peer-is-local P3 (one spelling: tools.at(node), remote retired; Victor 16/12): two lines
-- moved. `tool` (capabilities()): 8117 -> 8224 bytes - remote leaves the list and fetch/put arrive as tools of their
-- own. `listing` (searchTools("*")): 17942 -> 17896 bytes - the same change on the sorted 50-entry page. Recorded
-- through scripts/fast.sh on this tree's own binary.
-- RE-RECORDED 16/12 for peer-is-local P2 (the operation tool retired, Victor: "only bash, no zombies"): one line
-- moved. `listing` (searchTools("*")): 17970 -> 17942 bytes - operation leaves the 50-entry page and the next name
-- in sorted order takes the last slot. Recorded through scripts/fast.sh on this tree's own binary.
-- RE-RECORDED 16/12 for change/bash-description (bash contract step 6, Victor's ruling: the descriptions change
-- once): two lines moved. `discovery` (searchTools("capabilities")): 3224 -> 1612 bytes - remote's description no
-- longer carries the stale sentence "Inside codemode tools.remote runs the read-only capabilities ...", so remote
-- is no longer a keyword hit for "capabilities". `listing` (searchTools("*")): 17958 -> 17970 bytes - the first
-- lines of bash's and remote's new descriptions. Recorded through scripts/fast.sh on this tree's own binary.
-- RE-RECORDED 16/12 for change/one-command-tool (bash contract step 5): two lines moved, and only in the size and
-- hash of the retained original. `tool` (capabilities()): 8237 -> 8117 bytes, operation left the list capabilities
-- reports (it is out of the declared tools for code-mode sessions, lua/core/retired.lua WINDOW). `listing`
-- (searchTools("*")): 17959 -> 17958 bytes, the wait entry's 200-character clip of its reworded help (WAIT_HELP: "With
-- no wait_s it WAITS until the call settles") carries one escaped quote fewer. Recorded on the component path
-- with this branch's codemode build (ae01b409); every other line is byte-identical.
-- RE-RECORDED 10/12 for the select-schema-once change (bca8fa8f0): two lines moved, and only in the size and hash of
-- the retained original. `global` (describeTool("showCall")): 1484 -> 793 bytes, the entry no longer repeats its help
-- under `schema`. `listing` (searchTools("*")): 17961 -> 17959 bytes, the searchTools entry's clipped description is
-- the reworded help (no `schema` in the field list). Measured with main's codemode source (pin 35162b08) and with this
-- tree's (9c8f4a85): the same two lines both times, so the move is the Lua side's, and the component agrees.
--
-- Two things it is and is not. It IS the byte-for-byte answer to "did any byte a model reads move?" - the
-- value, the items, the attempts, the refusals, the unexecuted calls, the sandbox's own reason. It is NOT a
-- full test of the control channel: the probe observes just enough of host.codemode to prove the
-- route without adding those observations to the model-facing bytes. The seam tests in
-- rust/wa-capabilities/src/codemode_seam/tests.rs cover the fields of the control channel.
-- RE-RECORDED 16/12 for change/session-park-handover (session-control A2, Victor 16/12): two lines moved, recorded
-- through scripts/fast.sh on that tree's own binary. `capabilities` 8117 -> 8503 bytes: three new session tools
-- (session_park, session_release, session_handover). `listing` (searchTools("*")) 17970 -> 17670: the listing is capped
-- at 50 entries (lua/core/codemode.lua `limit`), so three entries later in the order leave it and the new tools' short
-- one-line descriptions take their place - fewer bytes although the catalogue grew.
-- RE-RECORDED 15/12 for factory-boring item 17 (worktree release reclaims ignored build scratch): one line moved,
-- `listing`, and only in the hash of the retained searchTools("*") original (17959 bytes both sides): lua/core/tools.lua
-- reworded one tool description at the same length.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua'); memory.setup()
-- NO LIVE PEERS (30/11, #183): with an empty catalogue in a fresh db, lua/core/federation.lua's catalog()
-- REFRESHES FROM THE MESH, so the capabilities/searchTools answers carried whatever peer was up that minute
-- (34 peer_work__mcp_* tools when the work node answered: 8127 -> 15471 bytes, green and red by turn on one
-- tree). A fresh, empty catalogue is seeded, so this row reads this tree and nothing on the network.
host.sql_exec('INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
  json.encode({'federation.catalog.v2', json.encode({at=host.now(), peers={}})}))
local tools=dofile('lua/core/tools.lua')
local policy=dofile('lua/core/codemode_policy.lua')
local seam=host.codemode
local sid=memory.start_session('','codemode seam bytes',{user_id='master'})
local ctx={session_id=sid,user_id='master',role='master',model_call=true}
policy.pin(memory,'master',ctx)
local function normalise(text)
  -- A retained original is named by its absolute path under this run's home; the home is the one thing
  -- that differs between the recording and this run, so it is the one thing folded away.
  text=text:gsub('([^"%s]*)/%.wasm%-agent/','/<home>/.wasm-agent/')
  text=text:gsub('/tmp/wa%-[%w%-]+','/<tmp>')
  -- elapsed_ms is the host's own measurement of the capability call, not the seam's answer.
  text=text:gsub('"elapsed_ms":%d+','"elapsed_ms":<n>')
  return text
end
local cases = {
  {'value',     'return 1'},
  {'console',   'console.log("hi"); text("there"); return 2'},
  {'tool',      'const r = await tools.capabilities({}); return {role:r.role, has_read:(r.capabilities || []).some(c => (c.name || c) === "read")}'},
  {'fenced',    'try { await tools.session_worktree({action:"status"}); return "NO"; } catch (e) { return String((e && e.message) || e) }'},
  {'discovery', 'const a = await searchTools("capabilities"); return a.map(t => ({name:t.name, callable:t.callable, route:t.route}))'},
  {'global',    'const p = await describeTool("showCall"); return {name:p.name, callable:p.callable}'},
  {'throw',     'throw new Error("golden boom")'},
  {'store',     'store("k1","v1"); vars.remembered = "yes"; return 3'},
  {'sleep',     'const s = await sleep(1); return s'},
  {'pending',   'const p = await pending(); return {kind:typeof p, n:(p.ops || []).length}'},
  {'listing',   'const all = await searchTools("*"); return all.map(t => t.name)'},
}
local function decode(raw)
  if type(raw)=='string' then
    local ok, value = pcall(json.decode, raw)
    if ok then return value end
  elseif type(raw)=='table' then return raw end
end

local function require_seam(ok, label)
  if ok then return end
  print('codemode seam bytes FAILED: '..label)
  os.exit(1)
end

local guard_ok, guard = pcall(seam, json.encode({op='open',session='bytes-guard',owner=string.rep('0',64),code='return 1'}))
local guard_answer = guard_ok and decode(guard)
require_seam(type(guard_answer)=='table' and guard_answer.ok==true and guard_answer.session=='bytes-guard'
  and not guard_answer.aborted and not guard_answer.sandbox_failure,
  'the seam capability did not answer ('..tostring(guard)..')')
local closed_ok, closed = pcall(seam, json.encode({op='finish',session='bytes-guard'}))
local guard_report = closed_ok and decode(closed)
require_seam(type(guard_report)=='table' and guard_report.ok==true and guard_report.op=='finish'
  and not guard_report.aborted and not guard_report.close_failure,
  'the seam capability did not finish ('..tostring(closed)..')')

-- A preflight only proves its own session. Observe the real capability on each production dispatch
-- (as in bench-codemode.lua), forwarding both directions unchanged. Check after dispatch so a failed
-- proof cannot be swallowed by the router's pcall or accidentally cause a native retry.
local harness = dofile('lua/core/codemode_harness.lua')
local function prove_case(case, calls, ok, result)
  local label = case[1]..': '
  require_seam(#calls>0, label..'no seam calls (native fallback or dispatch refusal)')
  local session, finished, report
  for i, call in ipairs(calls) do
    local request, answer = decode(call.request), decode(call.answer)
    local op = i==1 and 'open' or (finished and 'finish' or 'advance')
    require_seam(not report and type(request)=='table' and request.op==op, label..'expected '..op)
    require_seam(type(answer)=='table' and answer.op==op and answer.ok==true
      and not answer.aborted and not answer.sandbox_failure and not answer.close_failure,
      label..op..' did not succeed ('..tostring(call.answer)..')')
    if op=='open' then
      session=request.session
      -- run binds raw even with no raw blocks. Check the whole wrapped script.
      local source='\nconst raw = {}; {\n'..case[2]..'\n}'..harness.epilogue
      require_seam(type(session)=='string' and session~='' and answer.session==session
        and type(request.code)=='string' and request.code:sub(-#source)==source,
        label..'open did not match the measured script/session')
    else
      require_seam(request.session==session, label..op..' used a different seam session')
      if op=='advance' then
        local step=answer.step
        require_seam(type(step)=='table' and (step.kind=='call' or step.kind=='host_global'
          or (step.kind=='finished' and type(step.outcome)=='table')), label..'advance did not yield a live or finished step')
        finished=step.kind=='finished'
      else
        report=answer
      end
    end
  end
  -- outcome.ok can be false (the intentional JS throw); that is not a seam or close failure.
  require_seam(report and type(report.outcome)=='table' and type(report.sandbox_calls)=='number'
    and report.sandbox_calls>0, label..'missing completed seam report')
  require_seam(ok and type(result)=='table' and result.sandbox_calls==report.sandbox_calls,
    label..'dispatch did not return the measured seam result')
end

local produced={}
for _, case in ipairs(cases) do
  local calls={}
  host.codemode=function(request)
    local call={request=request}
    calls[#calls+1]=call
    call.answer=seam(request)
    return call.answer
  end
  local ok, result = pcall(function() return tools.dispatch(memory,'run',{code=case[2]},'master',ctx) end)
  host.codemode=seam
  prove_case(case,calls,ok,result)
  produced[#produced+1]='result '..case[1]..' '..normalise(ok and json.encode(result) or json.encode({threw=tostring(result)}))
end
local path='fixtures/codemode-seam-bytes.jsonl'
local recording=host.getenv and host.getenv('CODEMODE_SEAM_BYTES_RECORD') or nil
if recording=='1' then
  local out=assert(io.open(path,'w'))
  for _,line in ipairs(produced) do out:write(line.."\n") end
  out:close()
  print(('codemode seam bytes recorded (%d cases, %d lines)'):format(#cases,#produced))
  return
end
local expected={}
local file=assert(io.open(path,'r'),'missing fixture '..path)
for line in file:lines() do
  -- Mandatory run moved from after node_update to before tool_result in the
  -- 8827-byte capabilities list. Pin the new retained original in the old
  -- recording's paths and hashes only. Never rewrite the measured output.
  if line:match('^result tool ') then
    line=line:gsub('aaea0047249939da5e1b9045c3162319f4f47dde1d6367f33c2b897bbc28245e',
                   'f9eb440852b4a4f58a913a15239972ca4a78530957f0a5d5df569d2e78234a41')
  end
  if line~='' then expected[#expected+1]=line end
end
file:close()
if #expected~=#produced then
  print(('codemode seam bytes FAILED: %d lines recorded, %d produced'):format(#expected,#produced))
  os.exit(1)
end
local bad=0
for i,line in ipairs(produced) do
  if line~=expected[i] then
    bad=bad+1
    if bad<=3 then
      print(('codemode seam bytes FAILED on line %d:'):format(i))
      print('  recorded: '..expected[i]:sub(1,400))
      print('  produced: '..line:sub(1,400))
    end
  end
end
if bad>0 then print(('codemode seam bytes FAILED (%d of %d lines differ)'):format(bad,#expected)); os.exit(1) end
print(('codemode seam bytes ok (%d cases, %d lines byte-identical)'):format(#cases,#produced))
