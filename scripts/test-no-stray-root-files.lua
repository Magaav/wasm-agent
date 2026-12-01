-- Nothing scratch lives at the top of the tree.
--
-- MEASURED: commit 7e5ff9b1 (deploy-hold follow-ups) landed two python edit helpers, `r2.py` and `u1.py`,
-- beside AGENTS.md and README.md. They are one-shot scripts that rewrote a file with a string replace, they
-- belong to no build, and they were found by a person reading the root, not by any check. A top-level file
-- is a promise about where the repository starts; scratch does not get to make one.
--
-- The rule is an allow-list: a `.py` that is meant to live at the root is named here WITH its reason, and
-- anything else fails. The row reads the tree it is run in (WASM_AGENT_LUA_ROOT), never a fixed path.
local root = host.getenv('WASM_AGENT_LUA_ROOT') or '.'

-- Deliberately empty: no python belongs at the root of this repository. A helper belongs in `scripts/`.
local ALLOWED = {}

local listing = {}
local handle = io.popen('ls -1 "' .. root:gsub('"', '') .. '" 2>/dev/null')
if not handle then error('this row needs a shell to list the tree root') end
for name in handle:lines() do listing[#listing + 1] = name end
handle:close()
assert(#listing > 0, 'the tree root could not be listed: ' .. root)

local stray = {}
for _, name in ipairs(listing) do
  if name:match('^[^/]+%.py$') and not ALLOWED[name] then stray[#stray + 1] = name end
end
if #stray > 0 then
  error('a scratch file is at the top of the tree: ' .. table.concat(stray, ', ')
    .. ' - move it under scripts/ or delete it; a top-level .py that really belongs here is added to '
    .. 'ALLOWED in scripts/test-no-stray-root-files.lua with its reason', 0)
end

-- The row is judged by a tree that HAS the file it judges missing: if the listing came back empty above it
-- would pass for the wrong reason, so the check asks for one file that must be there.
local found_docs = false
for _, name in ipairs(listing) do if name == 'AGENTS.md' then found_docs = true end end
assert(found_docs, 'the tree root is not this repository: AGENTS.md is missing from ' .. root)

print('no stray root files: ' .. #listing .. ' entries, no top-level .py')
return 1
