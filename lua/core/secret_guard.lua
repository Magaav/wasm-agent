-- The agent's own tools never reach credentials (15/11: with the mail connector refusing, a model listed
-- ~/.wasm-agent/secrets and logged into Gmail over IMAP with the password from that folder). The agent and
-- the connectors run as the same OS user, so file modes cannot separate them; this is the tool-level wall:
-- read/write/edit/ls/grep refuse a path under a secret root, and bash/shell refuse a command naming one.
-- It does not stop deliberate obfuscation inside a shell (the vault-delivered secrets plan closes that);
-- it stops the plain routes. Internal harness code (the mail wrapper, deploys) does not pass through here.
local M = {}

-- The paths the agent's own tools never touch. Two more kinds were added on 18/11, because each was a
-- write that decided what a connector IS rather than what it does:
--
--   * `memory.db` (and its `-wal`/`-shm`) is the node's own store, and the MCP registry lives in it: a
--     `sqlite3 ~/.wasm-agent/memory.db "update meta set value=..."` set a connector's approval by hand,
--     which nothing else could see. Refusing the file is the tool-level half of that hole; the digest a
--     launch is checked against (docs/VAULT.md) is the other.
--   * the connector SCRIPT directories (`<data>/scripts`, `~/.local/bin/scripts`, and whatever
--     `WA_MCP_SCRIPT_DIR`/`WA_INSTALL_DIR` name) hold the code an approved connector runs: overwriting
--     one script replaced the program behind an approval.
--   * the CHECKOUT's own scripts directory is the one script directory that is NOT on this list, and
--     23/11 is why: it is the tree the agent works in (1097 files under scripts/ on that tree - test.sh,
--     lib/, speed/, benches, probes), and refusing it whole refused the repo's own tests and probes to
--     every agent tool on a node whose WASM_AGENT_LUA_ROOT names the checkout. What an approval covers
--     there is the runtime, so the runtime is refused BY NAME (M.RUNTIME) and nothing else is.
--   * `<data>/mcp/requests` (19/11) holds the request and seed files a launch is spawned from: the child
--     reads `server.program`/`args`/`cwd` out of them, so a background loop rewriting one between the
--     console's write and the child's read chose the program that got the vault value. The kernel now
--     hashes the file it approved and the child verifies those bytes before it spawns, and the directory
--     is refused here as well - belt and braces, because the kernel/child check is the one that matters.
--
-- These are refused for READS as well as writes, like every other root here: one list, one rule, and a
-- refusal that is the same whichever tool asked.
M.ROOTS = { '.wasm-agent/secrets', '.wasm-agent/keys', '.wasm-agent/node.key', '.config/wa-vault',
  '.config/wasm-agent-sandbox', 'wasm-agent-sandbox/vault',
  '.wasm-agent/memory.db', '.wasm-agent/scripts', '.local/bin/scripts', 'wasm-agent-sandbox/scripts',
  '.wasm-agent/mcp/'..'requests',
  -- 20/11 (round 6): the interpreter the installer provisions (<data>/node/bin/node). It is the process a
  -- vault connector's values are put in, so a file the agent can rewrite is a file that can read them; the
  -- approval hashes it (docs/VAULT.md), and this is the tool-level half - a binary the agent cannot reach
  -- is also a binary it cannot replace with something it wrote.
  '.wasm-agent/node' }

-- The code an approved connector runs, BY NAME (23/11). `lua/core/mcp.lua` M.RUNTIME is the set a launch's
-- approval is hashed over (mcp.lua hashes `directory..'/'..name` for each of these, and the child verifies
-- those bytes before it spawns), and the set is closed: measured 23/11, the eight files import only each
-- other, so writing one of them writes the program behind an approval and writing anything else under the
-- checkout's scripts directory writes no approved code. `scripts/test-secret-guard-tree.lua` fails when
-- this list and mcp.lua's disagree.
M.RUNTIME = { 'mcp-client.mjs', 'mcp-client-core.mjs', 'mcp-server-core.mjs', 'mcp-session.mjs',
  'mcp-web.mjs', 'mcp-mail.mjs', 'web-core.mjs', 'web-http-outcomes.mjs' }

-- The same rule for the directories this node RESOLVES rather than assumes: the data directory the host
-- reports and the script directory the MCP runtime is actually launched from. A fixed list cannot know
-- them - `WA_MCP_SCRIPT_DIR`, a custom `WA_DATA`, a per-install layout - and a root that is not in the
-- list is the one an agent would use.
--
-- It takes its environment as a getter so that it can be asked about a directory without running in a
-- process that names it: `scripts/test-secret-guard-tree.lua` hands it a tree of its own and swaps
-- M.CONFIGURED/M.TREE_SCRIPTS while it asks, which is the only way to prove the tree rule on a machine
-- whose own checkout is not the one under test.
function M.resolved(getenv)
  local list, trees = {}, {}
  local function norm(path)
    return (tostring(path):gsub('\\', '/'):lower():gsub('/+', '/'):gsub('/$', ''))
  end
  local function add(path, into)
    if type(path) ~= 'string' or path == '' then return end
    local target = into or list
    target[#target + 1] = norm(path)
  end
  local ok, paths = pcall(dofile, 'lua/core/paths.lua')
  if ok and type(paths) == 'table' then
    local okdata, data = pcall(paths.data)
    if okdata and type(data) == 'string' then
      add(data .. '/memory.db')
      add(data .. '/scripts')
      add(data .. '/mcp/'..'requests')
    end
  end
  local install = getenv('WA_INSTALL_DIR')
  if install ~= '' then add(install .. '/scripts') end
  -- The CHECKOUT is the one script directory this list does not hold (23/11). It is the tree the agent
  -- works in, so `trees` holds it and `hit` refuses the runtime files inside it rather than the directory.
  -- A `WA_MCP_SCRIPT_DIR` that names the same directory is held the same way: an operator pointing the
  -- runtime at the checkout must not turn the checkout back into a secret root.
  local root = getenv('WASM_AGENT_LUA_ROOT')
  if root ~= '' then
    -- A lua root that IS the install directory names the PRODUCT's scripts directory, not a checkout: the
    -- install's scripts are the code an approval covers AND what the sentinel runs `run` actions from
    -- (scripts/deploy.sh), so that directory stays a root whole. Only a root that is not the install's is a
    -- tree the agent works in.
    local candidate = norm(root) .. '/scripts'
    if install ~= '' and candidate == norm(install) .. '/scripts' then add(candidate)
    else add(candidate, trees) end
  end
  local mcp_dir = getenv('WA_MCP_SCRIPT_DIR')
  if mcp_dir ~= '' then
    local named, in_tree, listed = norm(mcp_dir), false, false
    for _, dir in ipairs(trees) do
      if named == dir then in_tree, listed = true, true
      elseif named:sub(1, #dir + 1) == dir .. '/' then in_tree = true end
    end
    if not in_tree then add(mcp_dir) elseif not listed then trees[#trees + 1] = named end
  end
  return list, trees
end

-- The real environment, with a host that has no getenv answering nothing rather than failing the load.
local function environment(name)
  local ok, value = pcall(host.getenv, name)
  return ok and type(value) == 'string' and value or ''
end
local CONFIGURED, TREE_SCRIPTS = M.resolved(environment)
M.CONFIGURED = CONFIGURED
M.TREE_SCRIPTS = TREE_SCRIPTS

local FILE_TOOLS = { read = true, write = true, edit = true, ls = true, grep = true }
local SHELL_TOOLS = { bash = true, shell = true }

local function home()
  local ok, value = pcall(host.getenv, 'HOME')
  if ok and type(value) == 'string' and value ~= '' then return value end
  local ok2, profile = pcall(host.getenv, 'USERPROFILE')
  return ok2 and profile or ''
end

local function normal(text)
  text = tostring(text or ''):gsub('\\', '/')
  if text:sub(1, 1) == '~' then text = home() .. text:sub(2) end
  text = text:gsub('%$HOME', home()):gsub('%${HOME}', home())
  text = text:gsub('/%./', '/'):gsub('/+', '/')
  return text:lower()
end

-- Inside the checkout's scripts directory, these names - and nothing else - are refused. The hit is the
-- file, so the refusal names the file an approval covers instead of the tree the agent is working in.
local function tree_hit(value)
  for _, dir in ipairs(M.TREE_SCRIPTS) do
    for _, name in ipairs(M.RUNTIME) do
      local file = dir .. '/' .. name
      if value:find(file, 1, true) then return file end
    end
  end
  return nil
end

-- The NAME is the rule, not the spelling of the path (23/11, review). Once the checkout's scripts
-- directory itself is open, a relative path or a sibling name is the way in: `scripts/mcp-client.mjs`
-- from a cwd in the checkout, `mv x scripts/web-core.mjs`, `cd scripts; cp x mcp-client.mjs`, and a bare
-- `mcp-client.mjs` in any file tool all name the bytes an approval hashes. Refusing the eight names
-- wherever they are named is stricter than the base was for them, and it is the trade for opening the rest
-- of the directory.
local hit -- declared below; file_hit and shell_hit answer through it

local function named_runtime(value)
  local base = tostring(value or ''):match('([^/]+)$')
  if not base then return nil end
  for _, name in ipairs(M.RUNTIME) do
    if base == name then return name end
  end
  return nil
end

-- A relative path is resolved against the call's own cwd when the tool names one, so `../scripts/x` cannot
-- be read as something else; with no cwd it stays relative and named_runtime decides on the name alone.
local function resolve(path, cwd)
  local value = normal(path)
  if value:sub(1, 1) == '/' or value:match('^%a:/') then return value end
  if type(cwd) ~= 'string' or cwd == '' then return value end
  local parts = {}
  for part in (normal(cwd) .. '/' .. value):gmatch('[^/]+') do
    if part == '..' then table.remove(parts) elseif part ~= '.' then parts[#parts + 1] = part end
  end
  return '/' .. table.concat(parts, '/')
end

-- The refusal a runtime name carries: the file an approval covers, named by the first tree this node has,
-- or the bare name when this node has no checkout at all.
local function runtime_root(name)
  local dir = M.TREE_SCRIPTS[1]
  if type(dir) == 'string' and dir ~= '' then return dir .. '/' .. name end
  return name
end

local function file_hit(path, cwd)
  local value = resolve(path, cwd)
  local root = hit(value)
  if root then return root end
  local name = named_runtime(value)
  if name then return runtime_root(name) end
  return nil
end

local function shell_hit(command, cwd)
  local root = hit(command) or hit(cwd)
  if root then return root end
  local text = normal(command)
  for _, name in ipairs(M.RUNTIME) do
    if text:find(name, 1, true) ~= nil then return runtime_root(name) end
  end
  return nil
end

hit = function(text)
  local value = normal(text)
  for _, root in ipairs(M.ROOTS) do
    if value:find(root, 1, true) then return root end
  end
  for _, root in ipairs(M.CONFIGURED) do
    if root ~= '' and value:find(root, 1, true) then return root end
  end
  return tree_hit(value)
end

M.NOTE = 'credentials are reachable only through their connectors (mcp_google_*, mcp_whatsapp_*, email tools); an agent tool never reads them'

-- The same refusal, for the reason that root is a root. "Credentials are reachable only through their
-- connectors" is the truth about a key file and the wrong fact about memory.db or a script directory: a
-- model told that after asking to read a script learns nothing about why the call was refused, and the
-- next session asks again. One note per KIND of root, chosen by the root that matched.
M.NOTES = {
  store = "this is the node's own store: it holds the MCP registry, every connector's approval and the "
    .. 'session ledger, so an agent tool neither reads nor writes it (wa show / wa vault are the surfaces; '
    .. 'the ledger itself is read with wa events)',
  code = 'this directory holds the code an approved connector runs: an agent tool neither reads nor '
    .. 'writes it, so the bytes that were approved are the bytes that run',
  request = "these are the kernel's own per-launch request and seed files: a launch is spawned from the "
    .. 'bytes the kernel read and approved, so an agent tool neither reads nor writes them',
  runtime = 'this is the interpreter the node runs its connectors on: the process a vault value is put in, '
    .. 'so an agent tool neither reads nor writes it',
}
local function note_for(root)
  local value = tostring(root or ''):lower()
  if value:find('memory%.db') then return M.NOTES.store end
  if value:find('mcp/'..'requests', 1, true) then return M.NOTES.request end
  if value:find('scripts', 1, true) then return M.NOTES.code end
  if named_runtime(value) then return M.NOTES.code end
  if value:find('.wasm-agent/node', 1, true) then return M.NOTES.runtime end
  return M.NOTE
end

-- TEXT THE MODEL AUTHORS IS NOT AN OPEN. A commit message that NAMES a guarded path - "the registry is
-- no longer editable in memory.db" - matched the plain substring rule, so the whole command was refused
-- and the round went on rewriting a sentence (worker notes 145 and 251: a document or a commit message
-- that merely CONTAINS a guarded path). The value of a message option cannot reach the path: `git commit
-- -m "..."` hands it to git as data. So the words of a message are matched away before the check - and
-- ONLY when the message is a plain literal: a message carrying `$(...)` or a backtick is refused in
-- full, because `git commit -m "$(cat ~/.wasm-agent/memory.db)"` is a real read wearing a message.
local MESSAGE_OPTIONS = { '--message', '-m', '--body', '--comment', '--note', '--description' }
local function option_at(text, option, at)
  local found = nil
  local search = at
  while true do
    local start = text:find(option, search, true)
    if not start then break end
    -- A word, not a fragment: `-m` must not match inside `--mlock`, `--body` not inside `--bodyfile`.
    local before = start == 1 and '' or text:sub(start - 1, start - 1)
    local after = text:sub(start + #option, start + #option)
    if (before == '' or before:match('%s')) and (after == '' or after:match('[%s="\']')) then
      found = start
      break
    end
    search = start + 1
  end
  return found
end
local function without_message_text(command)
  local text = tostring(command or '')
  local parts, at = {}, 1
  while at <= #text do
    local best, name
    for _, option in ipairs(MESSAGE_OPTIONS) do
      local start = option_at(text, option, at)
      if start and (not best or start < best) then best, name = start, option end
    end
    if not best then parts[#parts + 1] = text:sub(at) break end
    parts[#parts + 1] = text:sub(at, best - 1)
    -- ONLY A MESSAGE TO git OR gh IS DATA (orchestrator's read, 30/11). Other programs give the same option
    -- letters other meanings - `sort -m '<file>'` MERGES the quoted files, so stripping it would let a secret
    -- path through unread. The option is treated as a message only inside a git/gh command of the same shell
    -- segment (after the last ; & or |).
    local segment = text:sub(1, best - 1):match('[^;&|]*$') or ''
    if not (segment:find('%f[%w]git%f[%W]') or segment:find('%f[%w]gh%f[%W]')) then
      parts[#parts + 1] = text:sub(best, best)
      at = best + 1
      goto continue
    end
    local cursor = best + #name
    if text:sub(cursor, cursor) == '=' then cursor = cursor + 1 end
    while text:sub(cursor, cursor) == ' ' do cursor = cursor + 1 end
    local quote = text:sub(cursor, cursor)
    if quote == '"' or quote == "'" then
      local close = text:find(quote, cursor + 1, true)
      local body = close and text:sub(cursor + 1, close - 1) or ''
      if close and not body:find('$', 1, true) and not body:find('`', 1, true) then
        parts[#parts + 1] = ' '
        at = close + 1
      else
        parts[#parts + 1] = text:sub(best, best)
        at = best + 1
      end
    else
      parts[#parts + 1] = text:sub(best, best)
      at = best + 1
    end
    ::continue::
  end
  return table.concat(parts)
end
M.without_message_text = without_message_text
M.option_at = option_at
M.MESSAGE_OPTIONS = MESSAGE_OPTIONS

-- nil when allowed; the refusal when a call reaches a secret root.
function M.check(name, args)
  args = type(args) == 'table' and args or {}
  local root
  if FILE_TOOLS[name] then
    root = file_hit(args.path, args.cwd)
    if not root and type(args.paths) == 'table' then
      for _, p in ipairs(args.paths) do root = root or file_hit(p, args.cwd) end
    end
  elseif SHELL_TOOLS[name] then
    root = shell_hit(without_message_text(args.command), args.cwd)
  end
  if not root then return nil end
  return { ok = false, error = 'secret_path_denied', status = 403, effect = 'none', root = root, tool = name, note = note_for(root) }
end

return M
