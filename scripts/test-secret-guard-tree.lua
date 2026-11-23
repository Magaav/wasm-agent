-- The checkout's own scripts directory is where the agent WORKS (23/11). Before this row's change every
-- file under it was refused whenever WASM_AGENT_LUA_ROOT named a checkout: scripts/main-health.sh,
-- scripts/lib/speed-stats.lua and scripts/speed/probe_common.py all answered secret_path_denied, so an
-- agent could not read the repo's own tests, benches or probes through a tool, while lua/core/memory.lua
-- was readable.
--
-- Both directions, and no widening: the code an approval covers inside the checkout (the connector runtime,
-- lua/core/mcp.lua M.RUNTIME) is still refused BY NAME, the product script directories are still refused
-- whole, and the credentials/store/request/interpreter roots are untouched.
--
-- Runs as a real script run: WA_SCRIPT=<this file> wa --db <scratch>, with WASM_AGENT_HOME a scratch
-- directory. Section A uses the env the row runs in (the gate exports WASM_AGENT_LUA_ROOT); section B asks
-- lua/core/secret_guard.lua resolved() about a tree of its own, so the answer does not depend on where the
-- gate ran.
local json=dofile('lua/vendor/json.lua')

-- The scratch-home guard: this test names paths under paths.data(), and a data directory that already holds
-- a node's keys or secrets is a REAL node - never this test's to describe.
local function refuse_real_home()
  local scratch = tostring(host.getenv('WASM_AGENT_HOME') or '')
  local data = dofile('lua/core/paths.lua').data()
  local live = host.path_kind(data .. '/keys') == 'dir' or host.path_kind(data .. '/secrets') == 'dir'
  if scratch == '' or data:find(scratch, 1, true) ~= 1 or live then
    print('SKIP refusing to run against ' .. data .. ' (set WASM_AGENT_HOME to a scratch directory)')
    os.exit(77)
  end
end
refuse_real_home()
local data = dofile('lua/core/paths.lua').data()

local checks = 0
local function check(v, label) assert(v, label); checks = checks + 1 end
local function allowed(sg, name, args, label)
  local r = sg.check(name, args)
  check(r == nil, 'a tool must be allowed it: ' .. label .. ' -> ' .. json.encode(r or {}))
end
local function denied(sg, name, args, label)
  local r = sg.check(name, args)
  check(r ~= nil and r.error == 'secret_path_denied' and r.effect == 'none' and r.status == 403,
    'must be refused: ' .. label .. ' -> ' .. json.encode(r or {}))
  return r
end

-- ---- A. the shape this row runs in: WASM_AGENT_LUA_ROOT names the checkout ----------------------
local root = tostring(host.getenv('WASM_AGENT_LUA_ROOT') or '')
check(root ~= '', 'this row needs WASM_AGENT_LUA_ROOT naming a checkout (the gate exports it)')
local sg = dofile('lua/core/secret_guard.lua')
for _, rel in ipairs({ 'scripts/test.sh', 'scripts/test-secret-guard.lua', 'scripts/lib/speed-stats.lua',
    'scripts/speed/probe_common.py' }) do
  check(host.path_kind(root .. '/' .. rel) == 'file', 'the probe file is there: ' .. rel)
  allowed(sg, 'read', { path = root .. '/' .. rel }, root .. '/' .. rel)
end
allowed(sg, 'bash', { command = 'bash test.sh', cwd = root .. '/scripts' },
  'a shell whose cwd is the checkout scripts directory')
allowed(sg, 'bash', { command = 'bash ' .. root .. '/scripts/test.sh' }, 'a shell command naming a tree script')
denied(sg, 'bash', { command = 'mv x.mjs mcp-client.mjs', cwd = root .. '/scripts' },
  'a shell running in the checkout scripts directory that names the runtime file')
-- and the code an approval covers there is still refused, by name
for _, name in ipairs(sg.RUNTIME) do
  check(host.path_kind(root .. '/scripts/' .. name) == 'file', 'the runtime file is there: ' .. name)
  local r = denied(sg, 'write', { path = root .. '/scripts/' .. name, content = 'x' }, name)
  check(r.root:lower() == (root .. '/scripts/' .. name):lower(),
    'the refusal names the file, not the tree: ' .. tostring(r.root))
  check(r.note == sg.NOTES.code, 'with the connector-code reason: ' .. tostring(r.note))
end

-- The same answer through the tool path real use takes: lua/core/tools.lua dofiles its own copy of the
-- guard, so this is the module a `tools.read` actually asks. Reads only - a write here would land in the
-- checkout if the guard ever regressed, and the refusal itself is proven on the module above.
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local ctx = { user_id = 'master', role = 'master' }
local allowed_read = tools.dispatch(memory, 'read', { path = root .. '/scripts/test-secret-guard-tree.lua' },
  'master', ctx)
check(tostring(allowed_read.error or '') ~= 'secret_path_denied',
  'the read tool is not denied the checkout: ' .. json.encode(allowed_read):sub(1, 160))
local refused_read = tools.dispatch(memory, 'read', { path = root .. '/scripts/mcp-client.mjs' }, 'master', ctx)
check(refused_read.error == 'secret_path_denied' and refused_read.status == 403,
  'and the read tool refuses the runtime by name: ' .. json.encode(refused_read):sub(1, 200))

-- ---- B. a tree of this test's own, so the verdicts do not depend on where the gate ran ------------
local TREE = '/home/agent/wt'
local saved_conf, saved_trees = sg.CONFIGURED, sg.TREE_SCRIPTS
local function getter(for_root, mcp_dir, install)
  return function(name)
    if name == 'WASM_AGENT_LUA_ROOT' then return for_root or '' end
    if name == 'WA_MCP_SCRIPT_DIR' then return mcp_dir or '' end
    if name == 'WA_INSTALL_DIR' then return install or '' end
    return ''
  end
end
local function under(conf, trees, label, fn)
  sg.CONFIGURED, sg.TREE_SCRIPTS = conf, trees
  local ok, err = pcall(fn)
  sg.CONFIGURED, sg.TREE_SCRIPTS = saved_conf, saved_trees
  check(ok, label .. ': ' .. tostring(err))
end
local conf, trees = sg.resolved(getter(TREE, TREE .. '/scripts'))
check(#trees == 1 and trees[1] == TREE .. '/scripts',
  'the checkout is held as a named tree: ' .. json.encode(trees))
for _, entry in ipairs(conf) do
  check(entry:find(TREE, 1, true) == nil, 'the checkout is NOT a directory-wide root: ' .. entry)
end
under(conf, trees, 'the tree of its own', function()
  for _, rel in ipairs({ 'scripts/main-health.sh', 'scripts/lib/speed-stats.lua',
      'scripts/speed/probe_common.py', 'scripts/test.sh', 'scripts/deploy.sh' }) do
    allowed(sg, 'read', { path = TREE .. '/' .. rel }, TREE .. '/' .. rel)
  end
  allowed(sg, 'write', { path = TREE .. '/scripts/test-my-own-row.lua', content = 'x' },
    'a new script in the checkout')
  allowed(sg, 'bash', { command = 'rg speed ' .. TREE .. '/scripts/lib', cwd = TREE },
    'a search over the checkout')
  allowed(sg, 'bash', { command = 'bash test.sh', cwd = TREE .. '/scripts' },
    'a shell whose cwd is the checkout scripts directory')
  local hit = denied(sg, 'write', { path = TREE .. '/scripts/mcp-client.mjs', content = 'x' },
    'the runtime inside the checkout')
  check(hit.root == TREE .. '/scripts/mcp-client.mjs',
    'the refusal names the runtime file: ' .. tostring(hit.root))
  check(hit.note == sg.NOTES.code, 'and gives the connector-code reason: ' .. tostring(hit.note))
  denied(sg, 'read', { path = TREE .. '/scripts/web-core.mjs' }, 'reading the runtime')
  denied(sg, 'bash', { command = 'cp /tmp/x ' .. TREE .. '/scripts/mcp-web.mjs' },
    'a shell command rewriting the runtime')
  denied(sg, 'bash', { command = 'mv x.mjs mcp-client.mjs', cwd = TREE .. '/scripts' },
    'a shell running in the checkout scripts directory that names the runtime file')
  denied(sg, 'bash', { command = 'cd ' .. TREE .. '/scripts && mv x.mjs web-core.mjs' },
    'a shell that enters the directory and names the runtime file')
end)
-- WA_MCP_SCRIPT_DIR naming the checkout must not turn it back into a secret root; naming a product
-- directory must still refuse that directory whole.
local pconf, ptrees = sg.resolved(getter(TREE, '/opt/agent/product/scripts'))
check(#ptrees == 1, 'only the checkout is a named tree: ' .. json.encode(ptrees))
under(pconf, ptrees, 'the tree beside a product script directory', function()
  allowed(sg, 'read', { path = TREE .. '/scripts/main-health.sh' },
    'the checkout, while WA_MCP_SCRIPT_DIR names a product directory')
  denied(sg, 'read', { path = '/opt/agent/product/scripts/mcp-client.mjs' },
    'the runtime in the product script directory')
  denied(sg, 'read', { path = '/opt/agent/product/scripts/wave-audit.mjs' },
    'an ordinary file in the product script directory (that directory is a root)')
end)
-- A lua root that IS the install directory names a product directory, and that directory stays a root
-- whole: it is what the sentinel runs its `run` actions from, and the agent never works in it.
local iconf, itrees = sg.resolved(getter('/opt/agent/product', '', '/opt/agent/product'))
check(#itrees == 0, 'an install directory is not a tree: ' .. json.encode(itrees))
under(iconf, itrees, 'a lua root that is the install', function()
  denied(sg, 'read', { path = '/opt/agent/product/scripts/main-health.sh' },
    'any file in the install scripts directory')
  denied(sg, 'read', { path = '/opt/agent/product/scripts/mcp-client.mjs' },
    'the runtime in the install scripts directory')
end)
local bconf, btrees = sg.resolved(getter('', ''))
check(#btrees == 0, 'no WASM_AGENT_LUA_ROOT, no named tree: ' .. json.encode(btrees))
under(bconf, btrees, 'no tree at all', function()
  allowed(sg, 'read', { path = TREE .. '/scripts/main-health.sh' }, 'without a tree root, nothing is a tree')

  -- ---- C. the roots this narrowing did not touch --------------------------------------------------
  for _, c in ipairs({
    { 'read', { path = '~/.wasm-agent/secrets/mail.env' } },
    { 'write', { path = '~/.wasm-agent/keys/node', content = 'x' } },
    { 'read', { path = data .. '/memory.db' } },
    { 'read', { path = data .. '/scripts/mcp-client.mjs' } },
    { 'read', { path = data .. '/scripts/anything.mjs' } },
    { 'read', { path = '~/.local/bin/scripts/anything.mjs' } },
    { 'read', { path = data .. '/mcp/' .. 'requests/r1.json' } },
    { 'read', { path = data .. '/node/bin/node' } },
    { 'bash', { command = 'cat ' .. data .. '/secrets/x' } },
  }) do
    denied(sg, c[1], c[2], c[1] .. ' ' .. json.encode(c[2]))
  end
end)

-- ---- D. the two runtime lists cannot drift -------------------------------------------------------
local ok, mcp = pcall(dofile, 'lua/core/mcp.lua')
check(ok and type(mcp) == 'table' and type(mcp.RUNTIME) == 'table',
  'lua/core/mcp.lua names the runtime it hashes: ' .. tostring(mcp))
local want, have, count = {}, {}, 0
for _, name in ipairs(mcp.RUNTIME) do want[name] = true end
for _, name in ipairs(sg.RUNTIME) do
  have[name] = true
  check(want[name] == true, 'mcp.lua names this runtime file too: ' .. name)
end
for name in pairs(want) do
  count = count + 1
  check(have[name] == true, 'secret_guard refuses this runtime file too: ' .. name)
end
check(count == #sg.RUNTIME, 'the two lists hold the same files: ' .. count .. ' vs ' .. #sg.RUNTIME)

print(string.format('secret guard tree ok (%d checks)', checks))
