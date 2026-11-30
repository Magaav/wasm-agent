-- The name half of "a test builds its store with the product's own setup": every `host.<name>`
-- in the shipped Lua tree is a capability the node REGISTERS, or the check says so by name.
--
-- WHY. deploy-hold-never-fails-our-load shipped r4b, whose sweep called `host.delete_file`. The host
-- exposes `remove_file` (rust/wa-capabilities/src/capabilities.rs), so the name was nil, `remover` was
-- nil on every live tick, and the sweep deleted nothing - with a green test, because the test INJECTED
-- the remover instead of calling the capability. A nil capability does not fail loudly: it skips work
-- and every caller around it looks fine. This scanner turns that class into a red row.
--
-- THE LIST IS DERIVED, NEVER TYPED. The names come from the one live registry,
-- `pub const REGISTRY` in rust/wa-capabilities/src/capabilities.rs (the list the interpreter boots from
-- and that `wa capabilities --json`, `/health` and docs/HOST.md are checked against), so a capability
-- added or renamed there moves this check with it and nothing here has to be kept in sync by hand.
--
-- UNKNOWN IS NOT YES. Where the check cannot tell, it refuses with a named reason and never passes:
--   * the registry cannot be read, parses to almost nothing, or has an entry whose name is not a
--     literal - `host_capability_registry_unreadable` / `_too_short` / `_entry_unparsed`;
--   * a name is reached through `host[expr]`, which no static check can resolve (r4b's mirror image:
--     the resolver gets the name from somewhere else) - `host_capability_dynamic_access`;
--   * the file rebinds `host`, so its `host.*` accesses are not the capability table -
--     `host_capability_host_shadowed`;
--   * a directory cannot be read, or holds no .lua file at all - `host_capability_list_failed` /
--     `host_capability_tree_empty`.
-- Each of those is satisfied by an entry in scripts/host-capability-names.allow that names the file,
-- the capability and WHY - and an entry without a reason, or one that names an access the file no
-- longer has, is itself a refusal, so the list cannot rot into a blanket exemption.
--
-- WHAT IT DOES NOT PROVE (stated, not implied): a capability name that never appears as `host.<name>`
-- - a name spelled as a string literal and handed to a resolver (`sql("sql_exec_typo", ...)`) - is out
-- of reach of a text scan. Those sites are the allow-listed `host[]` files, and their reason says so.
--
-- The scan reads TEXT, so it strips comments and string literals first (keeping their newlines, so
-- file:line is exact): a comment that names `host.delete_file` while explaining the bug is not a call.
local json = dofile('lua/vendor/json.lua')
local M = {}

M.SOURCE = 'rust/wa-capabilities/src/capabilities.rs'
M.TREE = 'lua'
M.ALLOW = 'scripts/host-capability-names.allow'
-- A registry that parses to fewer names than this is a broken derivation, not a small node.
M.MIN_REGISTRY = 20
-- Shorter than this is not a reason: it is a placeholder that would pass review unnoticed.
M.MIN_REASON = 12

local function trim(value) return (tostring(value or ''):gsub('^%s+', ''):gsub('%s+$', '')) end
local function blank(text) return (text:gsub('[^\n]', ' ')) end

-- ---------------------------------------------------------------- the registered capability list

-- The registry's rows: since the registry was split (capabilities.rs `mod capability_rows`, build.rs scanning
-- src/capability_rows/), each area file holds its own `pub const ROWS: &[Capability] = &[ ... ];`. The older single
-- `pub const REGISTRY` block is read the same way, so a fixture or an older tree still parses.
M.ROWS_DIR = 'rust/wa-capabilities/src/capability_rows'

-- One `ROWS`/`REGISTRY` block of `text` into `names`/`list`, or nil, refusal-token, detail. Every line that invokes
-- the registry macros must yield a literal name: a line that does not is refused by number, so a registry that
-- grows a shape this parser cannot read fails loudly instead of silently shrinking the list.
local function parse_block(text, where, names, list)
  local start = text:find('pub const ROWS', 1, true) or text:find('pub const REGISTRY', 1, true)
  if not start then
    return nil, 'host_capability_registry_unreadable',
      where .. ': no `pub const ROWS` or `pub const REGISTRY` in it, so the registered names cannot be derived'
  end
  local close = text:find('\n];', start, true)
  if not close then
    return nil, 'host_capability_registry_unreadable', where .. ': the rows block has no closing `];`'
  end
  local body = text:sub(start, close)
  local line_no = select(2, text:sub(1, start):gsub('\n', ''))
  for line in body:gmatch('([^\n]*)\n?') do
    line_no = line_no + 1
    local code = trim(line)
    if code ~= '' and code:sub(1, 2) ~= '//' then
      local macro, rest = code:match('^([%a_]+)!%((.*)$')
      if macro then
        if macro ~= 'plain' and macro ~= 'upvalue' then
          return nil, 'host_capability_registry_entry_unparsed',
            where .. ':' .. line_no .. ': unknown registry macro `' .. macro .. '!`'
        end
        local name = rest:match('^%s*"([%a_][%w_]*)"')
        if not name then
          return nil, 'host_capability_registry_entry_unparsed',
            where .. ':' .. line_no .. ': no literal capability name in `' .. code:sub(1, 80) .. '`'
        end
        if names[name] then
          return nil, 'host_capability_registry_duplicate',
            name .. ' is registered twice (' .. where .. ':' .. line_no .. ')'
        end
        names[name] = true
        list[#list + 1] = name
      end
    end
  end
  return true
end

local function enough(list, where)
  if #list < M.MIN_REGISTRY then
    return nil, 'host_capability_registry_too_short',
      where .. ': ' .. #list .. ' capabilities, fewer than ' .. M.MIN_REGISTRY
        .. '; a derivation that broke would otherwise pass every call'
  end
  return true
end

function M.registry_from_text(text, origin)
  local where = tostring(origin or M.SOURCE)
  if type(text) ~= 'string' or text == '' then
    return nil, 'host_capability_registry_unreadable', where .. ': the file is empty or was not read'
  end
  local names, list = {}, {}
  local ok, reason, detail = parse_block(text, where, names, list)
  if not ok then return nil, reason, detail end
  ok, reason, detail = enough(list, where)
  if not ok then return nil, reason, detail end
  return {names = names, list = list, count = #list}
end

-- `read` is (path) -> text, e.g. the host's own read_file. The rows directory when this tree has one (every area
-- file, each one's block parsed, a name registered in two files refused), else the single-file registry.
function M.registry(read)
  local listed_ok, raw = pcall(host.list_dir, M.ROWS_DIR)
  local decoded_ok, doc = false, nil
  if listed_ok and type(raw) == 'string' then decoded_ok, doc = pcall(json.decode, raw) end
  if decoded_ok and type(doc) == 'table' and type(doc.entries) == 'table' and #doc.entries > 0 then
    local files = {}
    for _, entry in ipairs(doc.entries) do
      if entry.kind ~= 'dir' and tostring(entry.name):match('%.rs$') then files[#files + 1] = M.ROWS_DIR .. '/' .. entry.name end
    end
    table.sort(files)
    local names, list = {}, {}
    for _, path in ipairs(files) do
      local ok, text = pcall(read, path)
      if not ok or type(text) ~= 'string' or text == '' then
        return nil, 'host_capability_registry_unreadable', path .. ': a rows file could not be read'
      end
      local parsed, reason, detail = parse_block(text, path, names, list)
      if not parsed then return nil, reason, detail end
    end
    local ok, reason, detail = enough(list, M.ROWS_DIR)
    if not ok then return nil, reason, detail end
    return {names = names, list = list, count = #list}
  end
  local ok, text = pcall(read, M.SOURCE)
  if not ok or type(text) ~= 'string' or text == '' then
    return nil, 'host_capability_registry_unreadable', M.SOURCE .. ': the registry source could not be read'
  end
  return M.registry_from_text(text, M.SOURCE)
end

-- ---------------------------------------------------------------- the lexer (comments and strings)

-- The same bytes with every comment and every string literal replaced by spaces, plus the literals
-- found (with their byte offsets, so `host["name"]` can still be read). Newlines are kept, so an
-- offset in the masked text lands on the same line as in the file.
function M.mask(text)
  local out, literals, n = {}, {}, #text
  local i, plain = 1, 1
  local function flush(upto)
    if upto >= plain then out[#out + 1] = text:sub(plain, upto) end
  end
  while i <= n do
    local c = text:sub(i, i)
    if c == '-' and text:sub(i + 1, i + 1) == '-' then
      flush(i - 1)
      local opener = text:match('^%[(=*)%[', i + 2)
      local last
      if opener then
        local closer = ']' .. opener .. ']'
        local stop = text:find(closer, i + 2 + #opener + 2, true)
        last = stop and (stop + #closer - 1) or n
      else
        local nl = text:find('\n', i + 2, true)
        last = nl and (nl - 1) or n
      end
      out[#out + 1] = blank(text:sub(i, last))
      i, plain = last + 1, last + 1
    elseif c == '[' and text:match('^%[(=*)%[', i) then
      local opener = text:match('^%[(=*)%[', i)
      local body_start = i + #opener + 2
      local closer = ']' .. opener .. ']'
      local stop = text:find(closer, body_start, true)
      local last = stop and (stop + #closer - 1) or n
      flush(i - 1)
      literals[#literals + 1] = {start = i, stop = last,
        text = text:sub(body_start, (stop or (n + 1)) - 1)}
      out[#out + 1] = blank(text:sub(i, last))
      i, plain = last + 1, last + 1
    elseif c == '"' or c == "'" then
      local j, last = i + 1, nil
      while j <= n do
        local d = text:sub(j, j)
        if d == '\\' then j = j + 2
        elseif d == c then last = j; break
        elseif d == '\n' then break
        else j = j + 1 end
      end
      local stop = last or math.min(j, n)
      flush(i - 1)
      literals[#literals + 1] = {start = i, stop = stop, text = text:sub(i + 1, stop - 1)}
      out[#out + 1] = blank(text:sub(i, stop))
      i, plain = stop + 1, stop + 1
    else
      i = i + 1
    end
  end
  flush(n)
  return table.concat(out), literals
end

-- ---------------------------------------------------------------- one file's `host.*` accesses

local function newline_index(code)
  local index, pos = {}, 1
  while true do
    local nl = code:find('\n', pos, true)
    if not nl then break end
    index[#index + 1] = nl
    pos = nl + 1
  end
  return index
end

local function line_at(index, offset)
  local line = 1
  for _, nl in ipairs(index) do
    if nl < offset then line = line + 1 else break end
  end
  return line
end

-- Every `host.<name>`, `host["<name>"]`, `host[<expr>]` and every rebinding of `host` in one file.
-- A finding is {file, line, name, kind = 'literal'|'dynamic'|'shadow'[, subscript]}. `registered` is
-- not consulted here: this is the measure, the judge decides.
function M.scan_text(rel, text, registered)
  local code, literals = M.mask(text)
  local index = newline_index(code)
  local by_start = {}
  for _, literal in ipairs(literals) do by_start[literal.start] = literal end
  local findings, n, pos = {}, #code, 1
  while true do
    local s, e = code:find('host', pos, true)
    if not s then break end
    pos = e + 1
    local before = s > 1 and code:sub(s - 1, s - 1) or ''
    if not before:match('[%w_%.:]') then
      local j = e + 1
      while j <= n and code:sub(j, j):match('%s') do j = j + 1 end
      local c = code:sub(j, j)
      if c == '.' then
        local name = code:match('^%.%s*([%a_][%w_]*)', j)
        if name then
          findings[#findings + 1] = {file = rel, line = line_at(index, s), name = name, kind = 'literal'}
        end
      elseif c == '[' then
        local k = j + 1
        -- Skip the spaces BETWEEN the bracket and the subscript, but never a masked string literal:
        -- its bytes are spaces in the masked text, so a plain whitespace skip would step over the very
        -- name this branch is here to read.
        while k <= n and by_start[k] == nil and code:sub(k, k):match('%s') do k = k + 1 end
        local literal = by_start[k]
        if literal and literal.text:match('^[%a_][%w_]*$') then
          findings[#findings + 1] = {file = rel, line = line_at(index, s), name = literal.text,
            kind = 'literal', subscript = true}
        else
          findings[#findings + 1] = {file = rel, line = line_at(index, s), name = 'host[]', kind = 'dynamic'}
        end
      end
    end
  end
  -- `local host = host` is an alias of the capability table and stays checkable. Any OTHER rebinding
  -- of `host` makes the names in this file unknowable to a text scan (provider.lua keeps an upstream
  -- HOST NAME in a local called `host`), so it is refused rather than guessed at.
  local shadow_pos = 1
  while true do
    local s, e = code:find('%f[%w_]local%s+host%s*=', shadow_pos)
    if not s then break end
    shadow_pos = e + 1
    local nl = code:find('\n', e + 1, true) or (n + 1)
    if trim(code:sub(e + 1, nl - 1)) ~= 'host' then
      findings[#findings + 1] = {file = rel, line = line_at(index, s), name = 'host', kind = 'shadow'}
    end
  end
  return findings
end

-- ---------------------------------------------------------------- the tree

-- Every .lua file under `root`, sorted, or nil, refusal-token, detail. A directory that cannot be
-- read is a refusal: a scan that silently skipped it would call itself green over files it never saw.
function M.lua_files(root)
  local files = {}
  local function walk(path)
    local ok, raw_answer = pcall(host.list_dir, path)
    local decoded_ok, doc = false, nil
    if ok and type(raw_answer) == 'string' then decoded_ok, doc = pcall(json.decode, raw_answer) end
    if not decoded_ok or type(doc) ~= 'table' or type(doc.entries) ~= 'table' then
      return nil, 'host_capability_list_failed',
        path .. ': list_dir answered ' .. tostring(raw_answer):sub(1, 160)
    end
    for _, entry in ipairs(doc.entries) do
      local child = path .. '/' .. tostring(entry.name)
      if entry.kind == 'dir' then
        local ok_dir, reason, detail = walk(child)
        if not ok_dir then return nil, reason, detail end
      elseif tostring(entry.name):match('%.lua$') then
        files[#files + 1] = child
      end
    end
    return true
  end
  local ok, reason, detail = walk(root)
  if not ok then return nil, reason, detail end
  table.sort(files)
  return files
end

-- {files = {...}, findings = {...}} over `root`, or nil, refusal-token, detail.
function M.scan_tree(root, registered)
  local files, reason, detail = M.lua_files(root)
  if not files then return nil, reason, detail end
  if #files == 0 then
    return nil, 'host_capability_tree_empty', root .. ': no .lua file under it, so the scan checked nothing'
  end
  local findings = {}
  for _, file in ipairs(files) do
    local ok, text = pcall(host.read_file, file)
    if not ok or type(text) ~= 'string' then
      return nil, 'host_capability_read_failed',
        file .. ': read_file answered ' .. tostring(text) .. '; a file that cannot be read is not a file that passed'
    end
    for _, finding in ipairs(M.scan_text(file, text, registered)) do
      findings[#findings + 1] = finding
    end
  end
  return {files = files, findings = findings}
end

-- ---------------------------------------------------------------- the allow-list

-- `<path> <capability|host[]> <why>`, one per line, `#` comments. Every entry states a reason; an
-- entry that names no access the file still has is refused, so the list stays a record of real
-- exceptions instead of a place to silence a row.
-- `tree` is the directory the entries have to live under (default: the scanned tree). It is a
-- parameter so a fixture can test the path rule against its own scratch tree.
function M.allow_from_text(text, origin, tree)
  local where = tostring(origin or M.ALLOW)
  local root = tostring(tree or M.TREE)
  local entries, refusals, seen = {}, {}, {}
  local line_no = 0
  for line in (tostring(text or '') .. '\n'):gmatch('([^\n]*)\n') do
    line_no = line_no + 1
    local row = trim(line)
    if row ~= '' and row:sub(1, 1) ~= '#' then
      local path, name, reason = row:match('^(%S+)%s+(%S+)%s*(.-)%s*$')
      if not path or not name then
        refusals[#refusals + 1] = 'host_capability_allow_entry_unparsed: ' .. where .. ':' .. line_no
          .. ': `' .. row:sub(1, 80) .. '` is not `<path> <capability|host[]> <why>`'
      elseif name ~= 'host[]' and not name:match('^[%a_][%w_]*$') then
        refusals[#refusals + 1] = 'host_capability_allow_entry_unparsed: ' .. where .. ':' .. line_no
          .. ': `' .. name .. '` is neither a capability name nor host[]'
      elseif path:sub(1, #root + 1) ~= root .. '/' then
        refusals[#refusals + 1] = 'host_capability_allow_path_outside_tree: ' .. where .. ':' .. line_no
          .. ': ' .. path .. ': the check scans ' .. root .. '/, and an entry for another tree exempts nothing'
      elseif #(reason or '') < M.MIN_REASON then
        refusals[#refusals + 1] = 'host_capability_allow_reason_missing: ' .. path .. ' ' .. name
          .. ' (' .. where .. ':' .. line_no .. '): an entry says WHY, in at least ' .. M.MIN_REASON
          .. ' characters; without it the exception is a placeholder'
      else
        local key = path .. '\0' .. name
        if seen[key] then
          refusals[#refusals + 1] = 'host_capability_allow_duplicate: ' .. path .. ' ' .. name
            .. ' (' .. where .. ':' .. line_no .. '): already listed on line ' .. seen[key].line
        else
          local entry = {path = path, name = name, reason = reason, line = line_no}
          seen[key] = entry
          entries[#entries + 1] = entry
        end
      end
    end
  end
  return {entries = entries}, refusals
end

-- ---------------------------------------------------------------- the verdict

local function distance(a, b)
  local la, lb = #a, #b
  local prev, cur = {}, {}
  prev[0] = 0
  for j = 1, lb do prev[j] = j end
  for i = 1, la do
    cur[0] = i
    for j = 1, lb do
      local cost = (a:sub(i, i) == b:sub(j, j)) and 0 or 1
      local best = prev[j] + 1
      if cur[j - 1] + 1 < best then best = cur[j - 1] + 1 end
      if prev[j - 1] + cost < best then best = prev[j - 1] + cost end
      cur[j] = best
    end
    prev, cur = cur, {}
  end
  return prev[lb] or la
end

-- The registered name nearest to a misspelling, within two edits, or nil.
function M.suggest(name, registered)
  local best, best_distance = nil, 3
  for _, candidate in ipairs(registered.list or {}) do
    local d = distance(name, candidate)
    if d < best_distance or (d == best_distance and best and candidate < best) then
      best, best_distance = candidate, d
    end
  end
  return best, best_distance
end

function M.refusal_text(finding, registered)
  local at = tostring(finding.file) .. ':' .. tostring(finding.line)
  if finding.kind == 'dynamic' then
    return 'host_capability_dynamic_access: ' .. at
      .. ': host[...] cannot be checked against the registry; call the capability by its literal name, '
      .. 'or add this file to ' .. M.ALLOW .. ' with a reason'
  end
  if finding.kind == 'shadow' then
    return 'host_capability_host_shadowed: ' .. at
      .. ': this file rebinds `host`, so its host.* names cannot be checked against the registry; '
      .. 'add this file to ' .. M.ALLOW .. ' with a reason'
  end
  local hint = M.suggest(finding.name, registered)
  local called = finding.subscript and ('host["' .. finding.name .. '"]') or ('host.' .. finding.name)
  return 'host_capability_name_unknown: ' .. at .. ': ' .. called .. ' is not a registered capability'
    .. (hint and (' (did you mean ' .. hint .. '?)') or '')
    .. '; an unknown name is nil at runtime, so the call silently skips its work'
end

-- The refusals a scan produces against an allow-list: every access the registry does not explain and
-- the list does not name, plus every entry that no longer names anything. Sorted, so two runs print
-- the same lines.
function M.judge(scan, allow, registered, allow_origin)
  local refusals, used, by_key = {}, {}, {}
  for _, entry in ipairs((allow and allow.entries) or {}) do
    by_key[entry.path .. '\0' .. entry.name] = entry
  end
  for _, finding in ipairs((scan and scan.findings) or {}) do
    local key = tostring(finding.file) .. '\0' .. tostring(finding.name)
    local unresolved = finding.kind == 'dynamic' or finding.kind == 'shadow'
      or not ((registered and registered.names or {})[finding.name])
    if unresolved then
      if by_key[key] then
        used[key] = true
      else
        refusals[#refusals + 1] = M.refusal_text(finding, registered)
      end
    end
  end
  local origin = tostring(allow_origin or M.ALLOW)
  for _, entry in ipairs((allow and allow.entries) or {}) do
    local key = entry.path .. '\0' .. entry.name
    if not used[key] then
      refusals[#refusals + 1] = 'host_capability_allow_stale: ' .. entry.path .. ' ' .. entry.name
        .. ' (' .. origin .. ':' .. entry.line .. '): this file has no such access any more; delete the entry'
    end
  end
  table.sort(refusals)
  return refusals
end

return M
