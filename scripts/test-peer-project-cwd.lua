-- A PEER RUNS THE PROJECT WHERE THE PROJECT LIVES ON THE PEER (mission remote-bash-runs-in-the-project, 30/11).
--
-- MEASURED on the base of this branch (4b1b3d31a) before anything here was written, one real
-- wa_peer_dispatch row at a time in a scratch home (see lua/core/project_map.lua's header for the full
-- record): a peer bash with no cwd ran in the PEER's own directory; a peer bash whose cwd came from
-- peer_args_with_cwd was REFUSED with peer_bash_field_not_adoptable (unknown field cwd_source), because the
-- adoption path forwards only operation start's declared fields; and a cwd that exists only on the caller
-- was used as given until the operation layer substituted another directory for it. So a project's tests
-- either refused or ran somewhere else, and the answer did not even say where (effective_cwd was dropped
-- from a command's result).
--
-- What this row pins, each of which fails on that base:
--   1. a MAPPED project: the command runs in the PEER's copy, and cwd_source says project_map;
--   2. no mapping but the same path exists there: it runs there, cwd_source says project_path;
--   3. no copy at all: the peer's own default, stated (effective_cwd, cwd_source = node), never the
--      caller's path, and QUIET - no cwd_note, no fix (Victor's ruling 15/12: the caller named no cwd);
--   4. a mapping that points at a directory that is gone is a substituted node-recorded directory, and
--      its note comes from the one writer, rust/wa-operation's substitution_note;
--   5. a read-only project command travels in a calls batch, in ONE signed round trip, and runs there;
--   6. a read-only command inside the project is classed as a read here exactly as there, and an effect is
--      not, whatever directory it means;
--   7. an explicit cwd still travels as given and wins over the project;
--   8. a LOCAL command's answer says where it ran too, and the two keys cost bytes worth measuring.
--
-- TWO SCRATCH NODES IN ONE PROCESS (the pattern scripts/test-remote-edit.lua uses): the PEER half is the
-- real wa_peer_dispatch, the CALLER half is the real tools.remote handler, and the only stand-in is the
-- transport - nodes.remote_call, the exact seam tools.remote uses - which carries what that function
-- carries (the caller's budget for a bash capability, so the ADOPTION path is the one exercised here).
-- What it does NOT prove, said plainly: the relay, the peer's signature check, and two real machines - both
-- halves share this filesystem, so 'the peer's copy' is a different DIRECTORY here, not a different disk.
local scratch = dofile('scripts/lib/scratch-home.lua')
local refused = scratch.guard('test-peer-project-cwd')
if refused then
  print('REFUSED ' .. tostring(refused))
  os.exit(2)
end

local json = dofile('lua/vendor/json.lua')
local original_dofile = dofile
local nodes = original_dofile('lua/core/nodes.lua')
local memory = original_dofile('lua/core/memory.lua')
memory.setup()
-- One instance of the two modules both halves rest on, so the stand-ins below are the ones they call.
dofile = function(path)
  if path == 'lua/core/nodes.lua' then return nodes end
  if path == 'lua/core/memory.lua' then return memory end
  return original_dofile(path)
end
local tools = original_dofile('lua/core/tools.lua')
local paths = original_dofile('lua/core/paths.lua')
local platform = original_dofile('lua/core/platform.lua')
local project_map = original_dofile('lua/core/project_map.lua')
original_dofile('lua/core/server.lua')
assert(type(wa_peer_dispatch) == 'function', 'server.lua must define wa_peer_dispatch')

local checks = 0
local function check(value, label)
  if not value then error('peer-project-cwd FAILED: ' .. label, 2) end
  checks = checks + 1
end
local function norm(path)
  return (tostring(path or ''):gsub('\\', '/'):gsub('%s+$', ''):gsub('/+$', ''))
end

local PEER, PEER_ID = 'fixture-peer', 'fixture-peer-id'
local peer_caller = { node_id = PEER_ID, role = 'master', name = PEER }
local node_table = { name = PEER, node_id = PEER_ID, online = true }
local sent = {}
nodes.find = function() return node_table end
nodes.operator_status = function() return nil end
nodes.mesh_enabled = function() return false end
nodes.remote_call = function(selector, capability, args, options)
  sent[#sent + 1] = { selector = selector, capability = capability, args = args, options = options }
  -- THE PEER'S BATCH BRANCH lives in server.lua's node_capability, which only a SIGNED wire call reaches (it
  -- is a local function, and scripts/test-node-dispatch-wiring.lua audits it as source for that reason). This
  -- stand-in does what that branch does and nothing more: the same per-entry read fence, then every entry
  -- through the real wa_peer_dispatch - the same fallthrough the branch itself ends in.
  if capability == 'batch' then
    local calls = type(args.calls) == 'table' and args.calls or {}
    local results = {}
    for index, entry in ipairs(calls) do
      local fenced = tools.remote_read_refusal(entry.capability, entry.args)
      if fenced then
        fenced.index = index
        return { batch = 1, results = {} , refused = fenced }
      end
      results[index] = wa_peer_dispatch(entry.capability, entry.args, peer_caller, 'master', nil)
    end
    return { batch = 1, results = results }
  end
  local body = {}
  for key, value in pairs(args or {}) do body[key] = value end
  -- THE REAL WIRE ADDS THIS TO EVERY BASH CAPABILITY (lua/core/nodes.lua M.remote_call): the peer adopts a
  -- command rather than killing it, and adoption is the path a real call takes. Carried here so this row
  -- measures that path instead of a simpler one the relay never uses.
  if capability == 'bash' then body.budget_ms = nodes.RELAY_PEER_BUDGET_MS end
  return wa_peer_dispatch(capability, body, peer_caller, 'master', { capability = capability, args = body })
end

local data = paths.data()
local function mkdir(path)
  local ran = os.execute('mkdir -p "' .. path .. '"')
  assert(ran ~= nil and ran ~= false, 'mkdir ' .. path)
end
-- THE CALLER'S PROJECT, and the peer's copy of it, are two directories: the caller's exists on no disk at
-- all (it is a path on another machine), the peer's is real. That is the whole point - a path this side
-- means is not a directory there just because it is one here.
local root = data .. '/peer-project-row'
local caller_only = root .. '/caller/colmeio'
local peer_copy = root .. '/peer/colmeio'
local both_have = root .. '/both/colmeio'
local only_here = root .. '/caller/only-here'
mkdir(peer_copy)
mkdir(both_have)
assert(host.write_file(peer_copy .. '/peer-note.txt', 'the peer copy\n'))
assert(host.write_file(both_have .. '/shared-note.txt', 'both copies\n'))

local sid = memory.start_session('', 'peer project', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master' }
local function remote(args) return tools.dispatch(memory, 'remote', args, 'master', ctx) end

-- 1. A MAPPED PROJECT: the peer's own mapping of the caller's directory, resolved on the peer's disk.
assert(host.write_file(project_map.file(), json.encode({ [caller_only] = peer_copy })))
memory.set_session_cwd(sid, caller_only)
check(project_map.mappings()[caller_only] == peer_copy, 'the mapping this row wrote is the one read back')
local mapped = remote({ node = PEER, capability = 'bash', command = 'pwd' })
check(type(mapped) == 'table' and mapped.error == nil, 'the mapped call ran: ' .. json.encode({ error = mapped and mapped.error }))
check(sent[#sent].args.cwd_project == caller_only, 'the caller sends the directory it MEANS: ' .. json.encode(sent[#sent].args))
check(sent[#sent].args.cwd == nil, 'and never its own path as a cwd another machine must simply accept')
check(sent[#sent].args.cwd_source == nil, 'and not the field the peer refused on the base (peer_bash_field_not_adoptable)')
check(norm(mapped.effective_cwd) == norm(peer_copy), 'the answer says where it ran, the peer copy: ' .. tostring(mapped.effective_cwd))
check(mapped.cwd_source == 'project_map', 'and which rule chose it: ' .. tostring(mapped.cwd_source))
check(norm(mapped.stdout) == norm(peer_copy), 'and the shell really ran there: ' .. tostring(mapped.stdout))
check(mapped.cwd_note == nil, 'a resolved project needs no note: ' .. tostring(mapped.cwd_note))

-- 2. NO MAPPING, BUT THE SAME PATH EXISTS ON THE PEER: evidence, and the answer says which it was.
memory.set_session_cwd(sid, both_have)
local same = remote({ node = PEER, capability = 'bash', command = 'pwd' })
check(type(same) == 'table' and same.error == nil, 'the same-path call ran: ' .. json.encode({ error = same and same.error }))
check(norm(same.effective_cwd) == norm(both_have), 'it ran in that directory: ' .. tostring(same.effective_cwd))
check(same.cwd_source == 'project_path', 'and says the same path existed here: ' .. tostring(same.cwd_source))

-- 3. NO COPY AT ALL: the peer's own default, stated, and the refusal a caller can act on.
memory.set_session_cwd(sid, only_here)
local elsewhere = remote({ node = PEER, capability = 'bash', command = 'pwd' })
check(type(elsewhere) == 'table' and elsewhere.error == nil, 'the unmapped call still runs: ' .. json.encode({ error = elsewhere and elsewhere.error }))
check(norm(elsewhere.effective_cwd) ~= norm(only_here), 'a path that exists only on the caller is never used there: ' .. tostring(elsewhere.effective_cwd))
check(norm(elsewhere.stdout) ~= norm(only_here), 'and the shell did not run in it: ' .. tostring(elsewhere.stdout))
check(elsewhere.cwd_source == 'node', 'the peer says its own default answered: ' .. tostring(elsewhere.cwd_source))
-- QUIET (Victor's ruling 15/12): the caller named no cwd, so nothing it asked for was substituted - the
-- session's directory was only a hint the peer could not use. Measured 15/12: every peer bash from
-- /home/victor answered a cwd_note sentence plus a fix, even for `cd <dir> && ...`. effective_cwd and
-- cwd_source say where it ran; no sentence, no fix.
check(type(elsewhere.effective_cwd) == 'string' and elsewhere.effective_cwd ~= '', 'and names where it ran: ' .. tostring(elsewhere.effective_cwd))
check(elsewhere.cwd_note == nil, 'an implicit project the peer lacks carries no cwd_note: ' .. tostring(elsewhere.cwd_note))
check(elsewhere.fix == nil, 'and no fix sentence: ' .. tostring(elsewhere.fix))
local hopped = remote({ node = PEER, capability = 'bash', command = 'cd ' .. both_have .. ' && pwd' })
check(type(hopped) == 'table' and hopped.error == nil and hopped.cwd_note == nil and hopped.fix == nil,
  'a command that cds itself is quiet too: ' .. json.encode({ error = hopped and hopped.error, note = hopped and hopped.cwd_note }))

-- 4. A MAPPING THAT POINTS NOWHERE says so, instead of running in a directory that is not there.
assert(host.write_file(project_map.file(), json.encode({ [only_here] = root .. '/peer/retired' })))
local retired = remote({ node = PEER, capability = 'bash', command = 'pwd' })
check(type(retired) == 'table' and retired.error == nil, 'a stale mapping does not refuse the call: ' .. json.encode({ error = retired and retired.error }))
-- A node-RECORDED directory was substituted, so the note stays - and it has one writer, the operation
-- layer's substitution_note (rust/wa-operation), which names the mapped directory and where it ran instead.
check(retired.cwd_source == 'project_map', 'the mapping chose the directory, stated: ' .. tostring(retired.cwd_source))
check(norm(retired.effective_cwd) ~= norm(root .. '/peer/retired'), 'it did not run in the missing directory: ' .. tostring(retired.effective_cwd))
check(tostring(retired.cwd_note or ''):find('cwd_substituted', 1, true) ~= nil
  and tostring(retired.cwd_note or ''):find(root .. '/peer/retired', 1, true) ~= nil,
  'and the operation layer\'s note names the stale mapped directory: ' .. tostring(retired.cwd_note))
assert(host.write_file(project_map.file(), json.encode({ [caller_only] = peer_copy })))

-- 5. A READ-ONLY PROJECT COMMAND TRAVELS IN A CALLS BATCH, one hop, and runs in the project.
memory.set_session_cwd(sid, both_have)
local batched = remote({ node = PEER, capability = 'batch', calls = {
  { capability = 'bash', command = 'pwd' },
  { capability = 'bash', command = 'ls' } } })
check(sent[#sent].capability == 'batch', 'the two reads were one signed round trip, got ' .. tostring(sent[#sent].capability))
check(sent[#sent].args.calls[1].args.cwd_project == both_have, 'the project travels with the entry: ' .. json.encode(sent[#sent].args.calls[1].args))
check(type(batched.results) == 'table' and batched.results[1] ~= nil, 'the peer answered per entry: ' .. json.encode({ error = batched and batched.error }))
check(norm(batched.results[1].effective_cwd) == norm(both_have), 'and the read ran in the project on the peer: ' .. json.encode(batched.results[1]))
check(tostring(batched.results[2].stdout or ''):find('shared-note.txt', 1, true) ~= nil,
  'the second read read that directory and nothing else: ' .. tostring(batched.results[2].stdout))

-- 6. THE SAME READ HERE AND THERE, AND AN EFFECT IS NOT A READ (point 3 of the brief).
check(tools.remote_read_refusal('bash', { command = 'git status --short', cwd_project = both_have }) == nil,
  'a read-only command inside the project is a read here, exactly as it is on the peer')
local effect = tools.remote_read_refusal('bash', { command = 'touch made-here', cwd_project = both_have })
check(type(effect) == 'table' and effect.error == 'remote_effect_outside_codemode',
  'an effect is not a read, whatever directory it means: ' .. json.encode({ error = effect and effect.error }))
local fenced = remote({ node = PEER, capability = 'batch', calls = { { capability = 'bash', command = 'touch made-here' } } })
check(type(fenced) == 'table' and fenced.error == 'remote_effect_outside_codemode',
  'and a batch refuses it here, before anything is sent: ' .. json.encode({ error = fenced and fenced.error }))

-- 7. AN EXPLICIT CWD STILL WINS, and travels as given.
memory.set_session_cwd(sid, caller_only)
local explicit = remote({ node = PEER, capability = 'bash', command = 'pwd', cwd = both_have })
check(sent[#sent].args.cwd == both_have, 'the explicit directory travels as given: ' .. json.encode(sent[#sent].args))
check(sent[#sent].args.cwd_project == nil, 'and no project is sent beside it')
check(norm(explicit.effective_cwd) == norm(both_have), 'it ran there: ' .. tostring(explicit.effective_cwd))
check(explicit.cwd_source == 'explicit', 'and the record says the caller chose it: ' .. tostring(explicit.cwd_source))

-- 8. A LOCAL COMMAND SAYS WHERE IT RAN TOO, and the two keys cost what they cost.
local plain = memory.start_session('', 'peer project local', { user_id = 'master' })
local local_answer = tools.dispatch(memory, 'bash', { command = 'pwd' }, 'master', { session_id = plain, user_id = 'master' })
check(type(local_answer) == 'table' and local_answer.code == 0, 'the local command ran: ' .. json.encode({ error = local_answer and local_answer.error }))
check(norm(local_answer.effective_cwd) == norm(platform.cwd()), 'the local answer names the directory it ran in: ' .. tostring(local_answer.effective_cwd))
check(type(local_answer.cwd_source) == 'string' and local_answer.cwd_source ~= '', 'and which rule chose it: ' .. tostring(local_answer.cwd_source))
print(json.encode({ checks = checks, ok = true,
  local_answer_bytes = #json.encode(local_answer),
  where_it_ran_bytes = #json.encode({ effective_cwd = local_answer.effective_cwd, cwd_source = local_answer.cwd_source }) }))
