-- The agent's tools refuse the secret roots; everything else is untouched (15/11).
local json=dofile('lua/vendor/json.lua')

-- ---- the scratch-home guard (round 6) ---------------------------------------------------------
-- This test writes under paths.data(). It refuses to run unless that is a SCRATCH home: WASM_AGENT_HOME
-- must be set (the runner's own directory), the data directory must be under it, and a data directory
-- that already holds a node's keys or secrets is a REAL node - never this test's to write in.
local function refuse_real_home()
  local scratch = tostring(host.getenv('WASM_AGENT_HOME') or '')
  local data = dofile('lua/core/paths.lua').data()
  local live = host.path_kind(data .. '/keys') == 'dir' or host.path_kind(data .. '/secrets') == 'dir'
  if scratch == '' or data:find(scratch, 1, true) ~= 1 or live then
    print('SKIP refusing to write under ' .. data .. ' (set WASM_AGENT_HOME to a scratch directory)')
    os.exit(77)
  end
end
refuse_real_home()
local data = dofile('lua/core/paths.lua').data()
local memory=dofile('lua/core/memory.lua');memory.setup()
local tools=dofile('lua/core/tools.lua')
local sg=dofile('lua/core/secret_guard.lua')
local checks=0;local function check(v,label)assert(v,label);checks=checks+1 end
local ctx={user_id='master',role='master'}
local function call(name,args)return tools.dispatch(memory,name,args,'master',ctx)end
-- ---- text the model AUTHORS is not an open (worker notes 145, 251, 253) ---------------------------
-- MEASURED 23/11 on 0d8657e5: `bash` with a commit message that merely NAMES a guarded path was refused,
-- so the whole command was lost and the round went on rewording a sentence. A message literal cannot
-- reach the path; a message holding a substitution can, and stays refused.
local function bash(command) return call('bash',{command=command}) end
local told = bash('git commit -m "the registry is no longer editable in ~/.wasm-agent/memory.db"')
check(told == nil or told.error ~= 'secret_path_denied','a commit message may name the path: '..json.encode(told))
local told_single = bash("git commit -m 'the fix documents ~/.wasm-agent/memory.db'")
check(told_single == nil or told_single.error ~= 'secret_path_denied','single quotes too: '..json.encode(told_single))
local body = bash('gh pr create --title x --body "what the memory.db fix does"')
check(body == nil or body.error ~= 'secret_path_denied','--body is a message as well: '..json.encode(body))
-- ...and every shape that can actually OPEN the path is still refused.
local opened = bash('sqlite3 ~/.wasm-agent/memory.db "select 1"')
check(opened and opened.error=='secret_path_denied','the path itself is still refused: '..json.encode(opened))
local substituted = bash('git commit -m "$(cat ~/.wasm-agent/memory.db)"')
check(substituted and substituted.error=='secret_path_denied','a message that RUNS something is refused: '..json.encode(substituted))
local chained = bash('git commit -m "a message" && cat ~/.wasm-agent/memory.db')
check(chained and chained.error=='secret_path_denied','a second command in the same line is still seen: '..json.encode(chained))
local notamessage = bash('cat --bodyfile ~/.wasm-agent/memory.db')
check(notamessage and notamessage.error=='secret_path_denied','an option that merely STARTS like a message is not one: '..json.encode(notamessage))
-- A document the model writes is its own text: only its PATH is judged, never its words.
local wrote = call('write',{path=data..'/notes/report.md',content='the store is '..data..'/memory.db and it is refused'})
check(wrote and wrote.ok~=false,'a document may quote the path: '..json.encode(wrote))
-- The store note names the surface that actually reads the ledger (`wa events`), not only the vault tools.
local store = sg.check('read',{path=data..'/memory.db'})
check(store and store.note and store.note:find('wa events',1,true)~=nil,'the store note names wa events: '..json.encode(store and store.note))

for _,c in ipairs({{'read',{path='~/.wasm-agent/secrets/mail-x.env'}},{'ls',{path='/home/agent/.wasm-agent/secrets'}},
  {'grep',{pattern='PASS',path='$HOME/.wasm-agent/secrets'}},{'bash',{command='cat ~/.wasm-agent/secrets/mail-x.env'}},
  {'bash',{command='python3 -c "open(\'/home/agent/.wasm-agent/secrets/x\')"'}},{'read',{path='~/.config/wasm-agent-sandbox/vault.env'}},
  {'write',{path='~/.wasm-agent/keys/a',content='x'}},{'bash',{command='ls',cwd='/home/agent/.wasm-agent/secrets'}}}) do
  local r=call(c[1],c[2])
  check(r.error=='secret_path_denied' and r.status==403 and r.effect=='none','refused: '..c[1]..' '..json.encode(c[2]))
end
check(sg.check('read',{path='/tmp/notes.txt'})==nil and sg.check('bash',{command='ls ~/.wasm-agent/tool-results'})==nil,'other paths stay allowed')
check(sg.check('read',{path='AGENTS.md'})==nil,'a relative project path stays allowed')
local inside=dofile('lua/core/codemode_policy.lua')
local sid=memory.start_session('','guard',{user_id='master'})
local cctx={session_id=sid,user_id='master'};inside.pin(memory,'master',cctx)
local r=tools.dispatch(memory,'codemode',{code='const r = await tools.read({path:"~/.wasm-agent/secrets/x"});\nreturn r;'},'master',cctx)
check(r.ok==false and tostring(r.error):find('secret_path_denied',1,true),'a script cannot read them either: '..json.encode(r):sub(1,200))
-- 18/11: two more kinds of path are not the agent's to write. The node's own store `memory.db` (and its
-- -wal/-shm) holds the MCP registry, so a sqlite3 write set a connector's approval by hand; and the
-- connector SCRIPT directories hold the code an approved connector runs, so a rewritten
-- <scripts>/mcp-client.mjs replaced the program behind an approval.
for _, c in ipairs({
  {'bash', {command='sqlite3 ~/.wasm-agent/memory.db "update meta set value=1"'}},
  {'bash', {command='sqlite3 $HOME/.wasm-agent/memory.db-wal .dump'}},
  {'read', {path='~/.wasm-agent/memory.db'}},
  {'write', {path='~/.wasm-agent/memory.db-shm', content='x'}},
  {'write', {path='~/.wasm-agent/scripts/mcp-client.mjs', content='x'}},
  {'edit', {path='~/.local/bin/scripts/mcp-client.mjs'}},
  {'ls', {path='~/.local/bin/scripts'}},
}) do
  local r = call(c[1], c[2])
  check(r.error == 'secret_path_denied' and r.root ~= nil,
    'refused: ' .. c[1] .. ' ' .. json.encode(c[2]) .. ' -> ' .. json.encode(r))
end
-- The node's data directory is RESOLVED at load, not assumed: a node whose store lives elsewhere is
-- covered by the same rule.
-- 19/11: the request and seed files a launch is spawned from decide WHICH program gets the vault
-- values, so they are a root of the same kind as the store and the scripts.
for _, c in ipairs({
  {'read', {path = '~/.wasm-agent/mcp/'..'requests/r1.json'}},
  {'bash', {command = 'cat ~/.wasm-agent/mcp/'..'requests/r1.json'}},
  {'write', {path = data .. '/mcp/'..'requests/r1.seed.json', content = 'x'}},
}) do
  local r = call(c[1], c[2])
  check(r.error == 'secret_path_denied' and r.root ~= nil,
    'refused: ' .. c[1] .. ' ' .. json.encode(c[2]) .. ' -> ' .. json.encode(r))
end
-- Each root is refused with the reason it is a root: the credentials sentence is the truth about a key
-- file and the wrong fact about the store, a script directory or a launch request.
local function note(kind, args)
  local r = call(kind, args)
  check(r.error == 'secret_path_denied' and type(r.note) == 'string', 'refused with a note: ' .. kind)
  return r.note
end
local store_note = note('read', {path = '~/.wasm-agent/memory.db'})
local code_note = note('write', {path = '~/.wasm-agent/scripts/mcp-client.mjs', content = 'x'})
local request_note = note('read', {path = '~/.wasm-agent/mcp/'..'requests/r1.json'})
check(store_note ~= sg.NOTE and store_note:find('store') ~= nil, 'the node store has its own note: ' .. store_note)
check(code_note ~= sg.NOTE and code_note:find('code') ~= nil, 'the connector code has its own note: ' .. code_note)
check(request_note ~= sg.NOTE and request_note:find('launch') ~= nil,
  'and the launch request its own: ' .. request_note)
check(sg.NOTE:find('credentials are reachable only through their connectors', 1, true) ~= nil,
  'the credentials note itself is unchanged')
-- 20/11 (round 6): the interpreter the installer provisions (<data>/node/bin/node) is the process a vault
-- value is put in. The approval hashes it; this is the tool-level half, so an agent cannot replace the
-- interpreter with something it wrote.
for _, c in ipairs({
  {'read', {path = '~/.wasm-agent/node/bin/node'}},
  {'write', {path = '~/.wasm-agent/node/bin/node', content = 'x'}},
  {'bash', {command = 'cp /tmp/x ~/.wasm-agent/node/bin/node'}},
}) do
  local r = call(c[1], c[2])
  check(r.error == 'secret_path_denied' and r.root ~= nil,
    'refused: ' .. c[1] .. ' ' .. json.encode(c[2]) .. ' -> ' .. json.encode(r))
end
local runtime_note = note('read', {path = '~/.wasm-agent/node/bin/node'})
check(runtime_note ~= sg.NOTE and runtime_note:find('interpreter') ~= nil,
  'the interpreter has a note of its own: ' .. runtime_note)

check(sg.check('write', {path = data .. '/memory.db'}) ~= nil, 'the resolved data directory is covered: ' .. data)
check(sg.check('read', {path = data .. '/scripts/mcp-client.mjs'}) ~= nil, 'and its script directory')
check(sg.check('write', {path = '/tmp/an-ordinary-note.txt', content='x'}) == nil,
  'an ordinary file outside every root is still allowed')

-- A message to git or gh is data; the same option letters on another program are not (30/11): `sort -m` merges the
-- quoted FILES, so stripping its operand would let a secret path through unread.
check(sg.check('bash', {command = 'git commit -m "notes about .wasm-agent/secrets"'}) == nil,
  'a git commit message that names a secret root is data, not a read')
check(sg.check('bash', {command = "sort -m '~/.wasm-agent/secrets/k'"}) ~= nil,
  'sort -m with a secret path is still refused: -m is a message only for git and gh')
check(sg.check('bash', {command = "git log; sort -m '~/.wasm-agent/secrets/k'"}) ~= nil,
  'and a git command earlier in the line does not make a later -m a message')

-- Fleet SSH recovery (14/12) is used THROUGH the guard, not around it: `wa ssh <node> -- <cmd>` names no secret
-- root - the key stays sealed in the vault and reaches ssh only through a per-run agent - so a master's bash
-- runs it, and the fleet metadata commands likewise.
check(sg.check('bash', {command = 'wa ssh nextcloud -- uptime'}) == nil, 'wa ssh through bash is not a secret read')
check(sg.check('bash', {command = 'wa vault fleet list'}) == nil, 'wa vault fleet list is metadata, not a read')
check(sg.check('bash', {command = 'wa ssh nextcloud -- cat ~/.wasm-agent/secrets/k'}) ~= nil,
  'a wa ssh command line that names a secret root is still refused')

print(string.format('secret guard ok (%d checks)', checks))
