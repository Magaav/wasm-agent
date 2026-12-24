-- The code-mode seam's parity suite (docs/CORE-SPLIT.md, docs/CODEMODE.md): the same scripts through
-- the native loop in `lua/core/codemode.lua` and through the `codemode` component, compared field for
-- field — the script's value, its output items, the calls and attempts the loop recorded, the fence's
-- discovery, a 200 KB answer, and the refusals a script can actually reach.
--
-- Self-contained: the runner's own `--db` and a scratch WASM_AGENT_HOME, no node, no network, no model.
-- The component half needs a built `codemode.wasm` reachable by this process
-- (`WA_CODEMODE_COMPONENT_WASM`, the development override) and the pinned code-mode assets, because
-- *both* paths run the real QuickJS guest: this suite compares the loops, not a stub.
-- `scripts/test-codemode-component.sh` builds the component and sets the variable. When either is
-- missing the comparisons are SKIPPED — printed as such and reported in REPORT.md — and a skip is
-- never counted as a pass.
local json = dofile('lua/vendor/json.lua')

local checks, comparisons, skipped = 0, 0, 0
local function check(value, label)
  checks = checks + 1
  if not value then error('CODEMODE SEAM CHECK FAILED: ' .. label) end
end
local function skip(what, why)
  skipped = skipped + 1
  print('SKIP codemode seam: ' .. what .. ' (' .. why .. ')')
end
local function decode(value)
  if type(value) ~= 'string' then return value end
  local ok, decoded = pcall(json.decode, value)
  return ok and decoded or value
end
local function text(value)
  if type(value) == 'string' then return value end
  local ok, encoded = pcall(json.encode, value)
  return ok and encoded or tostring(value)
end

-- The two interpreters. The switch is `docs/FEATURES.md`'s `codemode` feature, resolved through
-- `lua/core/features.lua` at every route; two instances of the module share one `host.features` table, so
-- the seam instance carries the module's own test seam (`M.seam_override`) rather than a host stub.
local memory = dofile('lua/core/memory.lua')
memory.setup()
local policy = dofile('lua/core/codemode_policy.lua')
local real_getenv, real_codemode, real_log = host.getenv, host.codemode, host.log
local logged = {}

local function instance(seam)
  host.log = function(line) logged[#logged + 1] = tostring(line) end
  local module = dofile('lua/core/codemode.lua')
  host.log = real_log
  -- BOTH sides are pinned (see `scripts/test-selfloop-component.lua`): an unpinned instance asks the
  -- resolver, which answers `active_component` whenever this tree's component is installed - so the
  -- `native` loop was the component loop on any machine that had one, and the field-for-field comparison
  -- below compared the component with itself.
  module.seam_override = seam and function() return true, 'active_component' end
    or function() return false, 'seam_disabled' end
  return module
end

local session = memory.start_session('local', 'chat', { id = 'codemode-seam', user_id = 'master', node_id = 'seam', title = 'code mode seam' })
local ctx = { session_id = session, user_id = 'master' }

-- The catalogue: two callable tools, one the fence refuses, one the node itself blocks. `execution` is
-- the node's pre-flight summary, so these records are the ones a real run would have.
-- `path` is here because the scripts below ask `read` for it: since 25/11 an argument a tool's schema does
-- not declare is refused by name, and a fixture whose schema is narrower than the calls it makes would
-- measure the fixture instead of the seam.
local function schema(name, description)
  return { type = 'function', ['function'] = { name = name, description = description,
    parameters = { type = 'object', properties = { text = { type = 'string' }, limit = { type = 'integer' },
      path = { type = 'string' } } } } }
end
local catalog = {
  schema('sessions', 'List sessions'),
  schema('read', 'Read a file'),
  schema('bash', 'Run a command'),
  schema('node_update', 'Update a node'),
  -- The fenced example (item 29, 15/12): `node_update` in a script now files an operator request, so the
  -- generic "a fenced tool refuses" case asks `session_worktree`, which is still direct-call only.
  schema('session_worktree', 'Point a session at its worktree'),
  schema('run', 'Code mode entry point'),
  schema('tool_call', 'Outer facade'),
  schema('operation', 'Operations'),
}
local function current_catalog() return catalog end
local dispatched = {}
-- Every tool call the guest asked for, across the whole run (see the probe after the comparison loop).
local suite_dispatched = 0
local function dispatch(name, params, fragment, node)
  dispatched[#dispatched + 1] = { name = name, args = fragment, node = node }
  if name == 'read' then return { ok = true, text = string.rep('x', 200 * 1024) } end
  return { ok = true, name = name, limit = (type(params) == 'table' and params.limit) or nil }
end
local function execution(name)
  if name == 'operation' then
    return { status = 'blocked', scope = 'workspace_policy_only', workspace_binding = 'supported',
      reason = 'session_workspace_unavailable', detail = 'no allocated binding' }
  end
  return { status = 'not_blocked', scope = 'workspace_policy_only', workspace_binding = 'not_applicable' }
end

-- Is the guest reachable at all? Both paths need the pinned assets; `ready` answers without starting a
-- script, and the native policy pin asks the same question.
local readiness = decode(host.quickjs('ready', json.encode({})))
if type(readiness) ~= 'table' or not readiness.ok then
  skip('parity', 'the pinned code-mode assets are not available to this binary: ' .. text(readiness))
  print(string.format('codemode seam: %d checks, %d parity comparisons, %d skipped', checks, comparisons, skipped))
  return
end

local native = instance(false)
local component = instance(true)

-- A component that cannot answer falls back to the native path (with a log line). A parity comparison
-- between the native path and a silent fallback would pass while proving nothing, so the component
-- instance is proved live before any comparison runs: one script whose answer only the seam can give.
policy.pin(memory, 'master', ctx)
check(policy.enforced(ctx), 'code mode is pinned for this run')
local probe = component.run(memory, { code = 'return 1' }, 'master', ctx, catalog, current_catalog, dispatch, execution)
policy.pin(memory, 'master', ctx)
-- IS A COMPONENT ANSWERING? A component that is not installed falls back to the native loop and logs it
-- (that is the line appended to `logged`), and the native answer carries no `sandbox_calls`: the field is
-- the component loop's own cost count (`lua/core/codemode.lua`'s component path). Testing `probe.ok` and
-- `probe.backend` alone accepted the fallback - both paths set `backend` - so the comparisons below ran
-- native against native, compared nothing, and failed on "the component reports the sandbox crossings it
-- cost" for a component that had never been loaded. The capability is declared, not assumed: absent, the
-- suite skips by name and says which command builds it; present, every comparison runs as before.
local answering = type(probe) == 'table' and probe.ok == true and type(probe.sandbox_calls) == 'number'
if not answering then
  skip('parity', 'the codemode component answered no script (' .. text(probe)
    .. (#logged > 0 and ('; the node logged: ' .. table.concat(logged, '; ')) or '')
    .. '). A component and the node that hosts it share `wit/codemode`, so a node built before this '
    .. 'tree\'s WIT refuses a component built from it: install the node from this tree, or run '
    .. 'scripts/test-codemode-component.sh with WA_BIN pointing at a build of it')
  print(string.format('codemode seam: %d checks, %d parity comparisons, %d skipped', checks, comparisons, skipped))
  return
end
check(probe.sandbox_calls and probe.sandbox_calls > 0, 'the component reports the sandbox crossings it cost')
check(#logged == 0, 'the component path did not fall back: ' .. table.concat(logged, '; '))

-- Does the component JOURNAL the globals it answers itself? It must: the native loop records every guest
-- call it answers - `searchTools`, `describeTool`, `capabilities` included - as an attempt with
-- `target: "global"`, `admitted: false` and the argument/result references. The component answers those
-- inside the guest, so it reports each one to the loop (`progress.answered`, journaled by
-- `lua/core/codemode.lua`); a seam that answered silently would leave the two journals disagreeing about
-- which calls happened. Asserted, not skipped: the comparison below is field for field, global rows
-- included.
local journals_globals = (function()
  policy.pin(memory, 'master', ctx)
  local answer = component.run(memory,
    { code = 'const found = await searchTools("*", {limit: 1}); return found.length;' },
    'master', ctx, catalog, current_catalog, dispatch, execution)
  dispatched = {}
  return type(answer) == 'table' and answer.ok == true and #((answer.attempts) or {}) >= 1
end)()
check(journals_globals, 'the component journals the global it answers in place, as the native loop does')

-- The comparison: everything the model and the journal can see, minus the one field each path owns
-- (`backend` is the same on both; `sandbox_calls` is the component's own cost number).
local function fields(result)
  local calls = {}
  for _, call in ipairs(result.calls or {}) do
    calls[#calls + 1] = { id = call.id, name = call.name, ok = call.ok, evidence = call.evidence and call.evidence.sha256 }
  end
  local attempts = {}
  for _, attempt in ipairs(result.attempts or {}) do
    attempts[#attempts + 1] = { id = attempt.id, name = attempt.name, target = attempt.target,
      admitted = attempt.admitted, ok = attempt.ok,
      arguments = attempt.arguments and attempt.arguments.sha256,
      result = attempt.result and attempt.result.sha256 }
  end
  local unexecuted = {}
  for _, call in ipairs(result.unexecuted or {}) do
    unexecuted[#unexecuted + 1] = { id = call.id, name = call.name, reason = call.reason }
  end
  return { ok = result.ok, error = result.error, value = result.value,
    items = result.items or {}, calls = calls, attempts = attempts, unexecuted = unexecuted }
end

local scripts = {
  -- A callable alias would start a second script before the outer loop can refuse it.
  { label = 'nested run is direct-only', code = 'await tools.run({});', forbidden = true },
  { label = 'trivial script', code = 'return 1' },
  { label = 'one tool call', code = 'const r = await tools.sessions({limit:2}); return r;' },
  { label = 'ten parallel calls', code = 'const rs = await Promise.all([1,2,3,4,5,6,7,8,9,10].map(i=>tools.sessions({limit:i}))); return rs.length;' },
  { label = 'the fence is not in the guest tool table', code = 'return JSON.stringify({node_update:typeof tools.node_update,session_worktree:typeof tools.session_worktree,codemode:typeof tools.codemode,tool_call:typeof tools.tool_call,sessions:typeof tools.sessions});' },
  { label = 'discovery lists what cannot be called', code = 'const all = await searchTools("*",{limit:200}); return JSON.stringify(all.filter(t=>t.callable===false).map(t=>t.name));' },
  { label = 'discovery gives an outside tool its route', code = 'const all = await searchTools("*",{limit:200}); const s=all.find(t=>t.name==="node_update"); return JSON.stringify({callable:s.callable,route:s.route,schema:typeof s.schema});' },
  { label = 'describeTool gives a schema', code = 'const d = await describeTool("operation"); return JSON.stringify({callable:d.callable,route:typeof d.route,parameters:typeof d.parameters});' },
  { label = 'local JS helpers and aliases', code = 'return await searchTools("select:program,tools.pipeline,tools.programResult");' },
  { label = 'script-only Bash controls', code = 'return (await searchTools("select:bash"))[0].parameters;' },
  { label = 'a keyword search', code = 'const one = await searchTools("sessions"); return one.length;' },
  { label = 'keyword name priority before truncation', code = 'return (await searchTools({query:"READ",limit:1})).map(t=>t.name);' },
  { label = 'multiword keyword ranking', code = 'return (await searchTools("read output")).map(t=>t.name);' },
  -- A keyword search that matches nothing is answered by the NODE on both paths (logic.rs hands it back
  -- through Guest::Host): its reason names the command-line program the word means, which is a PATH
  -- lookup no sandbox can make. Compared here so the two loops cannot drift about it (22/11).
  { label = 'a keyword miss says why, the same way on both paths', code = 'const a = await searchTools("zqxnotatool"); return JSON.stringify({n:a.length,found:a[0].found,reason:a[0].reason});' },
  { label = 'a batch with a miss', code = 'const b = await searchTools({names:["sessions","nope_tool"]}); return JSON.stringify({m:b.length,missing:b.filter(x=>x.missing).map(x=>x.name),found:b[1].found,reason:typeof b[1].reason});' },
  -- The guest's own names are discovery entries like any other (operator's decision, 11/11): one tool,
  -- one answer shape, and the help text is the entry. Compared field for field across the two loops.
  { label = 'the guest built-ins are selectable', code = 'const b = await searchTools("select:searchTools,results,showCall"); return JSON.stringify(b.map(t=>({n:t.name,c:t.callable,b:t.builtin,s:typeof t.schema,d:typeof t.description,v:t.version})));' },
  { label = 'a listing row and a keyword hit for a built-in', code = 'const all = await searchTools("*",{limit:200}); const row = all.find(t=>t.name==="searchTools"); const hit = (await searchTools("showCall"))[0]; return JSON.stringify({row:{c:row.callable,s:typeof row.schema},hit:hit&&hit.name});' },
  { label = 'the alias is the batch element', code = 'const a = await describeTool("read"); const b = (await searchTools("select:read"))[0]; const miss = await describeTool("nope_tool"); return JSON.stringify({same:JSON.stringify(a)===JSON.stringify(b),s:typeof a.schema,p:typeof a.parameters,f:miss.found,e:miss.error});' },
  { label = '.map on every form', code = 'const forms=[await searchTools("*"),await searchTools(""),await searchTools({query:"sessions",limit:2}),await searchTools({names:["sessions","read"]}),await searchTools("select:sessions,read")]; return JSON.stringify(forms.map(v=>[Array.isArray(v),v.map(t=>t.name).length]));' },
  { label = 'a 200 KB result', code = 'const big = await tools.read({path:"big"}); return big.text.length;' },
  { label = 'a script that throws', code = 'throw new Error("boom");' },
  { label = 'showCall help', code = 'const help = await describeTool("showCall"); return typeof help;' },
  { label = 'the node capability registry', code = 'const caps = await capabilities(); return typeof caps;' },
  { label = 'an unknown global is refused', code = 'const nope = await describeTool("no_such_tool"); return JSON.stringify({null:nope===null,found:nope.found,error:nope.error,reason:typeof nope.reason,suggest:nope.suggestions.length});' },
  { label = 'a fenced tool called from a script', code = 'return await tools.session_worktree({text:"x"});' },
  -- A tool called with no argument at all: the guest sends the literal text `undefined`, and the two loops
  -- must journal the SAME bytes for it. 13/11 fixed the parse (`normalize_args`); this case is the other
  -- half - the journal, the attempts reference and the telemetry hash must go through the same normaliser,
  -- or `prior`/`{reuse}`/`results.diff` answer differently depending on which loop drove the script.
  { label = 'a tool called with no argument', code = 'const now = await tools.time(); return now.time ~= nil;' },
  -- ONE SPELLING on both loops (mission peer-is-local, P3): tools.at(node) is the harness prologue BOTH
  -- loops run, and the node rides as one argument more that settle_call takes out. Compared field for field:
  -- a call on a node by name (this suite's own session node, 'seam'), the refusal of an empty node, the
  -- refusal of a member that is not a tool, and the retired name refused by name - byte-identical on both.
  { label = 'tools.at(node) is the local call plus a node', code = 'const r = await tools.at("seam").sessions({limit:1}); return JSON.stringify(r);' },
  { label = 'escaped selector stays addressed', code = [=[return await tools.at('peer"\\name').sessions({})]=],
    addressed = [=[peer"\name]=] },
  { label = 'control selector never runs locally', code = [=[return await tools.at('peer\nname').sessions({})]=],
    forbidden = true },
  { label = 'null selector never runs locally', code = [=[return await tools.sessions({$node:null})]=],
    forbidden = true },
  { label = 'tools.at with no node is refused the same way', code = 'try { tools.at(""); return "no refusal"; } catch (e) { return String(e.message); }' },
  { label = 'tools.at(node) on a name that is not a tool', code = 'try { await tools.at("ghost-node").nope_tool({}); return "no refusal"; } catch (e) { return String(e.message); }' },
  { label = 'tools.at(node).remote is refused by name', code = 'try { await tools.at("ghost-node").remote({}); return "no refusal"; } catch (e) { return String(e.message); }' },
}

-- Can THIS binary carry a failed script's reason across the component boundary? The node maps the guest's
-- `done` event - `value` when the script finished, `error` when it failed - onto the seam's record
-- (`rust/wa-capabilities/src/codemode_seam.rs`, `done-event.error`). A host built before that record had
-- the field answers a failed script with `{ok: false}` and no reason at all, so there is nothing to
-- compare the native message WITH.
--
-- That is a missing capability, not a reason to compare less: the suite names it and returns, and the
-- field-for-field comparison below runs in full the moment the installed node is built from a tree that
-- carries the field. Nothing else is skipped.
local carries = (function()
  policy.pin(memory, 'master', ctx)
  local probe = component.run(memory, { code = 'throw new Error("seam probe");' }, 'master', ctx, catalog,
    current_catalog, dispatch, execution)
  dispatched = {}
  return type(probe) == 'table' and probe.ok == false and probe.error ~= nil and tostring(probe.error) ~= ''
end)()
if not carries then
  skip('parity', 'this binary drops a failed script\'s reason at the seam (rust/wa-capabilities/src/codemode_seam.rs, '
    .. 'done-event.error); a node installed from this tree carries it, and then this suite compares every '
    .. 'field including that one. The native loop still names every failure, and that is asserted per script')
  print(string.format('codemode seam: %d checks, %d parity comparisons, %d skipped', checks, comparisons, skipped))
  return
end

-- Every tool call the guest asked for over the whole run, for the probe at the end: it asks whether the
-- guest can reach the real dispatcher AT ALL, and it used to read whatever the last iteration left (a
-- fenced call, which must dispatch nothing) - so it failed the moment this suite actually ran.
-- One session per run. `prior` (docs/CODEMODE.md, "Always fresh, explicit reuse") is session
-- history - a repeat of an identical read carries {call, age_s, same} - so if both halves shared one
-- session, the second half would be a repeat of the first and the comparison would measure history
-- instead of the loops. Both directions of `prior` are asserted by scripts/test-codemode-reuse.lua.
local function run_context(where)
  local id = memory.start_session('local', 'chat', { user_id = 'master', title = 'code mode seam: ' .. where })
  return { session_id = id, user_id = 'master' }
end
local pair = 0
for _, script in ipairs(scripts) do
  pair = pair + 1
  local left_ctx, right_ctx = run_context('native ' .. pair), run_context('component ' .. pair)
  dispatched = {}
  policy.pin(memory, 'master', left_ctx)
  local first = native.run(memory, { code = script.code }, 'master', left_ctx, catalog, current_catalog, dispatch, execution)
  if script.addressed then check(#dispatched == 1 and dispatched[1].node == script.addressed, script.label .. ": native target") end
  if script.forbidden then check(#dispatched == 0, script.label .. ": native dispatched nothing") end
  local native_calls = #dispatched
  suite_dispatched = suite_dispatched + native_calls
  dispatched = {}
  policy.pin(memory, 'master', right_ctx)
  local second = component.run(memory, { code = script.code }, 'master', right_ctx, catalog, current_catalog, dispatch, execution)
  if script.addressed then check(#dispatched == 1 and dispatched[1].node == script.addressed, script.label .. ": component target") end
  if script.forbidden then check(#dispatched == 0, script.label .. ": component dispatched nothing") end
  local component_calls = #dispatched
  comparisons = comparisons + 1
  local left, right = fields(first), fields(second)
  check(text(left) == text(right), script.label .. ': native ' .. text(left) .. ' vs component ' .. text(right))
  check(native_calls == component_calls, script.label .. ': the same number of tools was dispatched on both paths')
end

-- node_update in a script (item 29, operator 14/12): it runs NOTHING and files ONE operator request on BOTH
-- paths. Not in the field-for-field loop: the request id is minted per filing, so the value and the attempt's
-- result hash differ by exactly that id. Compared here with the id taken out; nothing is dispatched on either.
local requested = {}
for _, which in ipairs({ 'native', 'component' }) do
  local c = run_context('node_update request ' .. which)
  dispatched = {}
  policy.pin(memory, 'master', c)
  local loop = which == 'native' and native or component
  local result = loop.run(memory, { code = 'const r = await tools.node_update({task:"x"}); return JSON.stringify({state:r.state,effect:r.effect,tool:r.tool,id:/^req-/.test(String(r.request))});' },
    'master', c, catalog, current_catalog, dispatch, execution)
  check(result.ok == true, 'a script node_update files a request (' .. which .. '): ' .. text(result))
  check(#dispatched == 0, 'a script node_update dispatches nothing (' .. which .. '): ' .. #dispatched)
  requested[which] = text(decode(result.value))
end
check(requested.native == requested.component, 'node_update request: native ' .. requested.native .. ' vs component ' .. requested.component)
local filed = decode(requested.native)
check(type(filed) == 'table' and filed.state == 'waiting_operator' and filed.effect == 'none' and filed.tool == 'node_update' and filed.id == true,
  'a script node_update answers waiting_operator with a request id: ' .. requested.native)

-- Refusals unchanged, read the way the model reads them: the discovery view still marks the fenced
-- names `callable:false` with their route, and the guest's own tool table still does not contain them.
local listing = component.run(memory, { code = 'const all = await searchTools("select:node_update,session_worktree,tool_call,sessions,run"); return JSON.stringify(all.map(t=>({n:t.name,c:t.callable})));' },
  'master', ctx, catalog, current_catalog, dispatch, execution)
local rows = decode(decode(listing.value))
local seen = {}
for _, row in ipairs(type(rows) == 'table' and rows or {}) do seen[row.n] = row.c end
check(seen.run == false, 'run stays listed but direct-only: ' .. text(listing.value))
check(seen.session_worktree == false, 'a fenced tool stays refused inside code mode: ' .. text(listing.value))
-- node_update is still direct-call only (lua/core/codemode.lua DIRECT_ONLY): listed callable:false, and a
-- script's call files a request instead of running (asserted above).
check(seen.node_update == false, 'node_update stays listed callable:false inside code mode: ' .. text(listing.value))
check(seen.tool_call == false, 'the outer facade stays refused inside code mode: ' .. text(listing.value))
check(seen.sessions == true, 'a read tool stays callable inside code mode: ' .. text(listing.value))
check(suite_dispatched >= 1, 'the parity suite dispatched tools through the real dispatcher: ' .. suite_dispatched)

print(string.format('codemode seam: %d checks, %d parity comparisons, %d skipped', checks, comparisons, skipped))
