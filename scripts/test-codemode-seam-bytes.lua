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
-- look at the control channel's own shape: the loop reaches host.codemode through a reference this probe
-- cannot wrap, and a step's kind never reaches the model. That shape is held by the seam's own tests
-- (rust/wa-capabilities/src/codemode_seam/tests.rs), which assert every field of it.
-- RE-RECORDED 16/12 for change/session-park-handover (session-control A2, Victor 16/12): two lines moved, recorded
-- through scripts/fast.sh on that tree's own binary. `capabilities` 8117 -> 8503 bytes: three new session tools
-- (session_park, session_release, session_handover). `listing` (searchTools("*")) 17970 -> 17670: the listing is capped
-- at 50 entries (lua/core/codemode.lua `limit`), so three entries later in the order leave it and the new tools' short
-- one-line descriptions take their place - fewer bytes although the catalogue grew.
-- RE-RECORDED 15/12 for factory-boring item 17 (worktree release reclaims ignored build scratch): one line moved,
-- `listing`, and only in the hash of the retained searchTools("*") original (17959 bytes both sides): lua/core/tools.lua
-- reworded one tool description at the same length.
local json=dofile('lua/vendor/json.lua')
local env=host.getenv
host.getenv=function(k) if k=='WASM_AGENT_CODEMODE' then return nil end return env(k) end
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
local ctx={session_id=sid,user_id='master'}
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
-- Unknown is not yes: a node without the component answers the same scripts through the native loop, and
-- native bytes are not what this row measures. The capability itself is asked once, opened and finished, so
-- a fallback is a named failure here instead of a green comparison of the wrong path.
local guard_ok, guard = pcall(seam, json.encode({op='open',session='bytes-guard',owner=string.rep('0',64),code='return 1'}))
local guard_answer = guard_ok and (type(guard)=='string' and json.decode(guard) or guard) or nil
if type(guard_answer)~='table' or guard_answer.ok~=true or guard_answer.session~='bytes-guard' then
  print('codemode seam bytes FAILED: the seam capability did not answer ('..tostring(guard)..')')
  os.exit(1)
end
pcall(seam, json.encode({op='finish',session='bytes-guard'}))

local produced={}
for _, case in ipairs(cases) do
  local ok, result = pcall(function() return tools.dispatch(memory,'codemode',{code=case[2]},'master',ctx) end)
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
for line in file:lines() do if line~='' then expected[#expected+1]=line end end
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
