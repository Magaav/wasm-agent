-- tools.mcp's member verbs answer what their action forms answer (mission mcp-in-run, C3.2), in BOTH loops.
--
-- The verbs live in the harness (lua/core/codemode_harness.lua, mcpVerbs), which is prepended to the script text
-- the native loop and the codemode component both run, so one row runs the same script through each:
--   * add, list, list(id), describe, probe and remove each answer the same bytes as the action form. Set aside:
--     `prior`, the script journal's note on a repeated identical call (the second of two equal reads carries it,
--     whichever form it was); add's registry revision, which moves with every write; a probe's run evidence.
--   * probe and remove fill expected_revision themselves; remove turns an enabled connector off first when a model
--     created it, and leaves a person's connector untouched (remove refuses it, Fable D+);
--   * searchTools('select:mcp') shows the action add and add's inputs (name, url, command, token, tools), each with
--     its own one-line description (Fable's ruling 1: the select answer is the contract);
--   * a stale revision is refused with the code the verbs retry on (mcp_store_revision_changed in the message), and
--     with a REAL concurrent writer between a verb's read and its write (another session's put), probe and remove
--     are refused once and retried once, and answer.
-- The component half needs the codemode component (WA_CODEMODE_COMPONENT_WASM, installed by scripts/fast.sh);
-- a component that does not answer is a FAIL here, never a skip: one behaviour, two loops.
-- Run it with the tree's binary and a scratch home:
--   WASM_AGENT_HOME=<scratch> WASM_AGENT_LUA_ROOT=$PWD WA_SCRIPT=scripts/test-mcp-verbs.lua wa --db <scratch>/t.db
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason_refused = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason_refused then error('this test refuses to run (' .. reason_refused .. ')') end

local json = dofile('lua/vendor/json.lua')
assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok)
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local mcp = dofile('lua/core/mcp.lua')
local policy = dofile('lua/core/codemode_policy.lua')
local checks, failed = 0, 0
local function check(ok, label) checks = checks + 1; if not ok then failed = failed + 1; print('FAIL ' .. label) end end

local readiness = json.decode(host.quickjs('ready', '{}'))
assert(type(readiness) == 'table' and readiness.ok, 'this node has no embedded code-mode assets, so no script ran')

local home = host.paths().home
local stub = home .. '/row-verbs-stub.mjs'
assert(host.write_file(stub, table.concat({
  "import readline from 'node:readline';",
  "const rl=readline.createInterface({input:process.stdin});const send=o=>process.stdout.write(JSON.stringify(o)+'\\n');",
  "rl.on('line',l=>{let m;try{m=JSON.parse(l)}catch{return}if(m.id===undefined)return;",
  " if(m.method==='initialize')return send({jsonrpc:'2.0',id:m.id,result:{protocolVersion:m.params.protocolVersion,capabilities:{tools:{}},serverInfo:{name:'row',version:'1'}}});",
  " if(m.method==='tools/list')return send({jsonrpc:'2.0',id:m.id,result:{tools:[{name:'echo',description:'echo',inputSchema:{type:'object',properties:{text:{type:'string'}}}}]}});",
  " if(m.method==='tools/call')return send({jsonrpc:'2.0',id:m.id,result:{content:[{type:'text',text:'echo:'+m.params.arguments.text}]}});",
  " send({jsonrpc:'2.0',id:m.id,error:{code:-32601,message:'no'}});});",
}, '\n')))
local node = mcp.node_program()

local real_log = host.log
local logged = {}
local function instance(seam)
  host.log = function(line) logged[#logged + 1] = tostring(line) end
  local module = dofile('lua/core/codemode.lua')
  host.log = real_log
  module.seam_override = seam and function() return true, 'active_component' end
    or function() return false, 'seam_disabled' end
  return module
end

local SCRIPT = [==[
const NODE = __NODE__, STUB = __STUB__;
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const without = (value, keys) => { const copy = JSON.parse(JSON.stringify(value)); for (const key of keys) delete copy[key]; return copy; };
const out = { diffs: [] };
const pair = (label, a, b, keys) => { const x = without(a, ['prior'].concat(keys || [])), y = without(b, ['prior'].concat(keys || [])); out[label] = same(x, y); if (!out[label]) out.diffs.push({ label, verb: x, action: y }); };
const addVerb = await tools.mcp.add({ name: 'stubv', command: [NODE, STUB] });
out.addState = addVerb.state; out.addTools = addVerb.tools; out.addNote = addVerb.note;
pair('list', await tools.mcp.list(), await tools.mcp({ action: 'list' }));
pair('listId', await tools.mcp.list('stubv'), await tools.mcp({ action: 'list', id: 'stubv' }));
pair('describe', await tools.mcp.describe('stubv'), await tools.mcp({ action: 'describe', id: 'stubv' }));
const described = await tools.mcp.describe('stubv');
out.describedTools = described.tools.map(t => t.name + ':' + t.effect + ':' + (t.parameters && t.parameters.type));
const probeVerb = await tools.mcp.probe('stubv');
const probeAction = await tools.mcp({ action: 'probe', id: 'stubv', expected_revision: (await tools.mcp({ action: 'list' })).revision });
pair('probe', probeVerb, probeAction, ['operation_id', 'elapsed_ms', 'duration_ms', 'started_at', 'finished_at', 'request', 'evidence']);
const removeVerb = await tools.mcp.remove('stubv');
const addAction = await tools.mcp({ action: 'add', definition: { name: 'stubv', command: [NODE, STUB] } });
pair('add', addVerb, addAction, ['revision']);
await tools.mcp({ action: 'disable', id: 'stubv', expected_revision: (await tools.mcp({ action: 'list' })).revision });
const removeAction = await tools.mcp({ action: 'remove', id: 'stubv', expected_revision: (await tools.mcp({ action: 'list' })).revision });
pair('remove', removeVerb, removeAction);
await tools.mcp.add({ name: 'stubw', command: [NODE, STUB] });
const removedOn = await tools.mcp.remove('stubw');
out.removedOn = removedOn.removed === true;
const selected = (await searchTools('select:mcp'))[0] || {};
const props = (selected.parameters && selected.parameters.properties) || {};
out.selectAdd = ((props.action && props.action.enum) || []).includes('add');
out.selectInputs = ['name', 'url', 'command', 'token', 'tools'].filter(k => props[k] && typeof props[k].description === 'string' && props[k].description.indexOf('add: ') === 0);
try { await tools.mcp.remove('stubp'); out.personRemove = 'answered'; } catch (e) { out.personRemove = String(e && e.message || e); }
out.personAfter = (await tools.mcp.list('stubp')).server.enabled;
try { await tools.mcp({ action: 'probe', id: 'stubv', expected_revision: 987654 }); out.stale = 'answered'; }
catch (e) { out.stale = String(e && e.message || e); }
return out;
]==]
SCRIPT = SCRIPT:gsub('__NODE__', function() return json.encode(node) end):gsub('__STUB__', function() return json.encode(stub) end)

-- A CONCURRENT WRITER: when an action is armed here, the first call of it waits for another session's put to move the
-- registry between the verb's own read of the revision and its write - so the verb's CAS is refused and must retry.
local armed, seen = {}, {}
local writes = 0
local function concurrent(name, params)
  if name ~= 'mcp' or type(params) ~= 'table' then return end
  seen[params.action] = (seen[params.action] or 0) + 1
  if armed[params.action] then
    armed[params.action] = nil
    writes = writes + 1
    assert(mcp.control({ action = 'put', expected_revision = mcp.inventory().revision,
      definition = { id = 'writer' .. writes, transport = 'stdio', program = node, args = { stub }, tools = {} } },
      { role = 'master', person = true, session_id = 'other-session' }).ok, 'the concurrent writer wrote')
  end
end
local RETRY = [==[
const NODE = __NODE__, STUB = __STUB__;
await tools.mcp.add({ name: 'stubq', command: [NODE, STUB] });
const probed = await tools.mcp.probe('stubq');
const removed = await tools.mcp.remove('stubq');
return { probed: probed.ok === true, removed: removed.removed === true };
]==]
RETRY = RETRY:gsub('__NODE__', function() return json.encode(node) end):gsub('__STUB__', function() return json.encode(stub) end)

local function run_in(label, module, script, arm)
  local session = memory.start_session('local', 'chat', { id = 'mcp-verbs-' .. label, user_id = 'master', title = 'mcp verbs ' .. label })
  local ctx = { session_id = session, user_id = 'master' }
  policy.pin(memory, 'master', ctx)
  -- A person's connector, which the script's remove must leave exactly as it is (Fable D+).
  if not arm then assert(mcp.add({ name = 'stubp', command = { node, stub } }, { role = 'master', person = true, session_id = 'verbs-person' }).ok, 'the person adds stubp') end
  local catalog = tools.all('master', ctx, memory)
  local execution = tools.discovery_execution(memory, ctx)
  local function dispatch(name, params, raw)
    if arm then concurrent(name, params) end
    return tools.dispatch(memory, name, params, 'master', ctx, raw)
  end
  local result = module.run(memory, { code = script or SCRIPT, timeout_ms = 120000 }, 'master', ctx, catalog,
    function() return tools.all('master', ctx, memory) end, dispatch, execution)
  local value
  if type(result) == 'table' and type(result.value) == 'string' then
    local ok, decoded = pcall(json.decode, result.value); if ok then value = decoded end
  end
  return result, value
end

for _, loop in ipairs({ { 'native', false }, { 'component', true } }) do
  local label = loop[1]
  logged = {}
  local result, value = run_in(label, instance(loop[2]))
  if loop[2] then
    check(type(result) == 'table' and type(result.sandbox_calls) == 'number' and #logged == 0,
      'component: the codemode component answered (no fallback): ' .. table.concat(logged, '; '))
  end
  check(type(value) == 'table', label .. ': the script answered: ' .. json.encode(result):sub(1, 600))
  value = type(value) == 'table' and value or {}
  check(value.addState == 'on' and json.encode(value.addTools) == '["mcp_stubv_echo"]' and value.addNote == 'stubv: on, 1 tool (write-gated)',
    label .. ': tools.mcp.add turns it on in one call: ' .. json.encode({ value.addState, value.addTools, value.addNote }))
  for _, name in ipairs({ 'list', 'listId', 'describe', 'probe', 'add', 'remove' }) do
    check(value[name] == true, label .. ': ' .. name .. ' answers what its action form answers')
  end
  if value.diffs and #value.diffs > 0 then print(label .. ' diffs: ' .. json.encode(value.diffs):sub(-2500)) end
  check(json.encode(value.describedTools) == '["mcp_stubv_echo:write:object"]', label .. ': describe names the plain name, tier and schema: ' .. json.encode(value.describedTools))
  check(value.removedOn == true, label .. ': remove turns an enabled connector off first')
  check(value.selectAdd == true and json.encode(value.selectInputs) == '["name","url","command","token","tools"]',
    label .. ': select:mcp shows add and its inputs, each with its line: ' .. json.encode(value.selectInputs))
  check(tostring(value.personRemove):find('ask the user to remove it', 1, true) ~= nil and value.personAfter == true,
    label .. ': remove of a person\'s connector is refused and leaves it on (not disabled first): ' .. tostring(value.personRemove) .. ' / ' .. tostring(value.personAfter))
  check(tostring(value.stale):find('mcp_store_revision_changed', 1, true) ~= nil, label .. ': a stale revision is refused with the code the verbs retry on: ' .. tostring(value.stale))
  for _, server in ipairs(mcp.inventory().servers) do
    mcp.control({ action = 'disable', id = server.id, expected_revision = mcp.inventory().revision }, { role = 'master', operator = true })
    mcp.control({ action = 'remove', id = server.id, expected_revision = mcp.inventory().revision }, { role = 'master', operator = true })
  end
  -- The CAS retry: probe and remove each meet a writer between their read and their write, and still answer.
  armed, seen = { probe = true, remove = true }, {}
  local retried_result, retried = run_in(label .. '-retry', loop[2] and instance(true) or instance(false), RETRY, true)
  retried = type(retried) == 'table' and retried or {}
  check(retried.probed == true and retried.removed == true, label .. ': probe and remove answer despite a concurrent writer: ' .. json.encode(retried_result):sub(1, 400))
  check(seen.probe == 2 and seen.remove == 2, label .. ': each was refused once and retried once (probe ' .. tostring(seen.probe) .. ', remove ' .. tostring(seen.remove) .. ')')
  for _, server in ipairs(mcp.inventory().servers) do
    mcp.control({ action = 'disable', id = server.id, expected_revision = mcp.inventory().revision }, { role = 'master', operator = true })
    mcp.control({ action = 'remove', id = server.id, expected_revision = mcp.inventory().revision }, { role = 'master', operator = true })
  end
  check(#mcp.inventory().servers == 0, label .. ': the registry is empty for the next loop')
end

if failed > 0 then print(string.format('mcp-verbs FAILED %d of %d checks', failed, checks)); os.exit(1) end
print(string.format('mcp-verbs ok (%d checks)', checks))
