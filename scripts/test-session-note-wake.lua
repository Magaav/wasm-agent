-- Explicit delivery via the lane/operator CLI. Scratch ledger, no running node.
local why = dofile('scripts/lib/scratch-home.lua').guard('test-session-note-wake.lua')
if why then print('REFUSED ' .. why); os.exit(2) end
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local loop = dofile('lua/core/selfloop.lua'); loop.setup()
local inbox = dofile('lua/core/session_inbox.lua'); inbox.setup()
local park = dofile('lua/core/session_park.lua')
local owner = memory.start_session('', 'coordinator', {user_id='master'})
local other = memory.start_session('', 'chat', {user_id='guest'})
local child = memory.start_session('', 'chat', {parent_session_id=owner})
local remote = memory.start_session('', 'chat', {node_id='remote-node'})
assert(loop.park(owner, 'master', 'hold').parked)

-- In isolation this worker has only the post contract. Exercise the real producer
-- when present, checking the exact arguments on either path.
local load, post, calls, stored = dofile, inbox.post, 0, {}
local function checked_post(id, opts)
  calls = calls + 1
  assert(id == owner and opts.by == 'wa-land-lane' and opts.label == 'Landing')
  assert(opts.source == 'cli-note:landing:1' and opts.quiet == false)
  if post then return post(id, opts) end
  if stored.text and stored.text ~= opts.text then return {error='idempotency_conflict'} end
  local duplicate = stored.text ~= nil
  stored.text = opts.text
  return {ok=true, id=42, deduplicated=duplicate}
end
dofile = function(file)
  if file ~= 'lua/core/session_inbox.lua' then return load(file) end
  return setmetatable({post=checked_post}, {__index=inbox})
end
local env, simulated = host.getenv, {WASM_AGENT_PROVENANCE='', WASM_AGENT_IN_TURN='', WA_OPERATION_SESSION='', WASM_AGENT_SESSION_ID='', WA_SESSION_ID=''}
host.getenv = function(name) return simulated[name] or env(name) end
local function note(args, user)
  local out, emit = nil, print
  print = function(line) out = json.decode(line) end
  local code = park.cli('note', args, {user_id=user or 'master'})
  print = emit
  assert(code == out.code)
  return out
end
local words = 'lane: #1 change/x landed --wake --key invented'
local quiet = note({owner, words, '--by', 'wa-land-lane', '--label', 'Landing', '--json'})
assert(quiet.ok and calls == 0 and #inbox.unread(owner, {loud=true}) == 0)
assert(inbox.unread(owner)[1].body == words)
local function deliver(id, text, user)
  return note({'--wake','--key','landing:1','--json','--by','wa-land-lane','--label','Landing',id,'--',text or words}, user)
end
for _, target in ipairs({other, child, remote, owner:sub(1,8)}) do assert(not deliver(target).ok) end
assert(not deliver(owner, nil, 'guest').ok)
assert(not note({other,words,'--json'}).ok)
assert(not note({owner,'x','--wake','--json'}).ok)
simulated.WASM_AGENT_PROVENANCE = 'child'
assert(not deliver(owner).ok and calls == 0)
simulated.WASM_AGENT_PROVENANCE = ''
local receipt = deliver(owner)
assert(receipt.ok and receipt.session_id == owner and receipt.source == 'cli-note:landing:1' and receipt.id)
assert(not receipt.quiet and not receipt.deduplicated and not receipt.turn_started)
local replay = deliver(owner)
assert(replay.ok and replay.deduplicated and replay.id == receipt.id)
assert(not deliver(owner, 'other result').ok and calls == 3)
if post then assert(#inbox.unread(owner, {loud=true}) == 1) else assert(stored.text == words) end
assert(loop.summary(owner).parked and loop.summary(owner).pending == 0 and memory.message_count(owner) == 0)
host.getenv, dofile = env, load
print('session-note-wake ok (' .. (post and 'real post' or 'contract stub') .. ')')
