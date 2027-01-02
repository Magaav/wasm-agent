-- Read the local ledger, never the transcript or output artifacts. A result is
-- charged once, at tool/end. codemode_call is a second view, not another tool.
local M = {}

-- This is also on the telemetry writer's path. Recognize only a literal first
-- executable; no shell parsing, substitution, option/argument capture or fallback.
local programs = {}
for name in ([[awk bash cargo cat chmod cmp cp curl cut date df diff du echo env fd file find git gh go grep
  head jq ls make mkdir mv node npm perl pnpm printf ps pwd python python3 rg rm rustc sed sh sort sqlite3
  stat tail tar test touch tr tree uname uniq wa wc wget which xargs yarn zip]]):gmatch('%S+') do
  programs[name] = true
end

function M.program(command)
  if type(command) ~= 'string' then return nil end
  local word = command:match('^%s*(%S+)')
  if not word then return nil end
  local name = word:match('^/usr/bin/([^/]+)$') or word:match('^/bin/([^/]+)$')
    or word:match('^/usr/local/bin/([^/]+)$') or word
  return programs[name] and name or nil
end

-- A rejected tool's name can itself be private. Only emit names from the
-- built-in schemas, not arbitrary identifiers, peer or connector names. Don't
-- call catalog(): that would discover live tools instead of reading history.
local function public_names()
  local tools = dofile('lua/core/tools.lua')
  local names = {run=true, codemode=true, tool_result=true, route_task=true, operation=true, remote=true}
  for _, list in ipairs({tools.shared, tools.admin}) do
    for _, schema in ipairs(list) do names[schema['function'].name] = true end
  end
  return names
end

-- Session order makes exact distinct counts cost one cursor per bucket. Split
-- the seek in two: SQLite can otherwise rescan a long session's prefix for each
-- page of a (session_id,seq) > (?,?) scan. Pin seq once against concurrent appends.
-- An interrupted start has no verdict or cost; include it only if it has no end
-- in the *ledger*, not merely no end in the selected interval.
local PAGE = 256
local seek = [[
  SELECT e.session_id,e.seq,e.run_id,e.span_id,e.at,e.kind,e.phase,
    CASE WHEN length(CAST(e.payload AS BLOB)) <= 65536 AND json_valid(e.payload) THEN e.payload END AS doc
  FROM harness_events e INDEXED BY harness_events_session
  WHERE e.seq<=?3 AND e.at>=?4 AND e.at<?5 AND (
    (e.kind='codemode_repeat' AND e.phase='end') OR
    (e.kind='tool' AND (e.phase='end' OR (e.phase='start' AND NOT EXISTS (
      SELECT 1 FROM harness_events f INDEXED BY harness_events_span WHERE f.span_id=e.span_id AND f.phase='end'
        AND f.kind='tool' AND f.session_id=e.session_id AND f.seq>e.seq AND f.seq<=?3
    ))))) AND ]]
local query = [[WITH page AS MATERIALIZED (]] .. seek .. [[e.session_id=?1 AND e.seq>?2
  UNION ALL ]] .. seek .. [[e.session_id>?1 ORDER BY session_id,seq LIMIT ?6)
SELECT p.session_id,p.seq,p.run_id,p.at,p.kind,p.phase,json_type(doc) AS shape,
  json_extract(doc,'$.name') AS name,json_type(doc,'$.nested') AS nested,
  json_type(doc,'$.ok') AS ok,json_type(doc,'$.same') AS same,
  json_type(doc,'$.cancelled') AS cancelled,json_extract(doc,'$.outcome') AS outcome,
  json_extract(doc,'$.ms') AS ms,json_extract(doc,'$.result_bytes') AS result_bytes,
  json_extract(doc,'$.view_bytes') AS view_bytes,json_extract(doc,'$.full_bytes') AS full_bytes,
  json_extract(doc,'$.bash_program') AS program,substr(json_extract(doc,'$.code'),1,96) AS code,
  substr(json_extract(doc,'$.error'),1,256) AS problem,
  CASE WHEN json_valid(s.payload) THEN json_extract(s.payload,'$.arguments_hash') END AS digest,
  s.seq AS started,
  CASE WHEN json_extract(doc,'$.name') IN ('run','codemode') AND (s.at<?4 OR p.phase='start')
    THEN EXISTS (SELECT 1 FROM harness_events c INDEXED BY harness_events_session
      WHERE c.session_id=p.session_id AND c.seq>coalesce(s.seq,p.seq)
        AND c.seq<=CASE WHEN p.phase='start' THEN ?3 ELSE p.seq END
        AND c.run_id=p.run_id AND c.kind='tool' AND c.phase='end'
        AND CASE WHEN json_valid(c.payload) THEN json_type(c.payload,'$.nested')='true'
          AND json_extract(c.payload,'$.name') NOT IN ('run','codemode') END)
  END AS wrapped
FROM page p LEFT JOIN harness_events s ON s.seq=(
  SELECT max(b.seq) FROM harness_events b INDEXED BY harness_events_span
  WHERE p.kind='tool' AND p.phase='end' AND p.span_id<>''
    AND (json_type(doc,'$.ok')='false' OR json_extract(doc,'$.name') IN ('run','codemode'))
    AND b.span_id=p.span_id AND b.phase='start' AND b.kind='tool'
    AND b.session_id=p.session_id AND b.seq<p.seq)
ORDER BY p.session_id,p.seq]]

-- Use the harness's own refusal codes, never a user-supplied substring as
-- a category. A nonzero shell exit alone is not evidence of an agent mistake.
local reasons = {}
local function codes(group, words)
  for word in words:gmatch('%S+') do reasons[word] = group end
end
codes('invalid_arguments', [[unknown_argument invalid_tool_arguments_json invalid_arguments invalid_nothrow
  argument_alias_conflict json_contract_invalid schema_type schema_required schema_range schema_length
  schema_items schema_pattern schema_enum schema_anyof schema_const path_required command_required
  content_required old_text_required new_text_required notes_text_required unsupported_edit_option
  mixed_edit_forms invalid_read_range read_range_out_of_bounds column_out_of_bounds]])
codes('wrong_tool', 'unknown_tool codemode_target_not_available codemode_global_not_available codemode_only')
codes('edit_mismatch', [[old_text_not_found old_text_ambiguous overlapping_edits stale_selection
  selection_hash_mismatch selection_path_mismatch edit_anchor_outside_read_page write_of_partial_read_page]])
codes('script_error', 'syntaxerror referenceerror typeerror codemode_source_required')
codes('environment', [[database_busy resource_busy disk_cap permission_denied connection_refused timed_out
  timeout timeouterror rate_limit rate_limited network_error network_unreachable node_unreachable node_offline tool_definition_changed
  command_not_found eacces enospc etimedout econnrefused]])

-- Only known codes reach nested spans, never arbitrary errors returned by a tool.
function M.failure_code(value)
  if type(value)~='table' then return nil end
  local code=value.code
  if code==126 or code==127 then return code end
  local function known(v)
    local k=type(v)=='string' and v:match('^([%w_]+)')
    if k and (reasons[k:lower()] or k=='not_found') then return k:lower() end
  end
  return known(code) or known(value.error)
end

local function classify(event, name)
  local text = (event.problem or ''):lower()
  local code = (event.code or ''):lower()
  local reason = reasons[text:match('^([%w_]+)')] or reasons[code]
  if reason then return reason end
  if text:match('^permission denied') or text:match('^connection refused') or text:match('^no space left')
    or text:match('^[%w_]+_timeout') or text:match('^[%w_]+_unavailable')
    or (name == 'bash' and (event.code == '126' or event.code == '127')) then return 'environment' end
  if (name == 'read' or name == 'edit') and (text == 'not_found' or code == 'not_found') then return 'missing_path' end
  return 'unknown'
end

local NULL = setmetatable({}, {__json_empty='null'})
local function bucket(name)
  return {name=name, calls=0, sessions=0, attempts=0, failures=0, cancelled=0, unknown=0,
    ms_calls=0, token_calls=0, agent_failures=0, environmental_failures=0, unknown_failures=0,
    repeated_failures=0}
end

local function group(map, name)
  if not map[name] then map[name] = bucket(name) end
  return map[name]
end

local function add(row, event)
  row.calls = row.calls + 1
  if row.last ~= event.session_id then row.sessions, row.last = row.sessions + 1, event.session_id end
  if event.cancel then row.cancelled = row.cancelled + 1
  elseif event.ok == 'true' or event.ok == 'false' then
    row.attempts = row.attempts + 1
    if event.ok == 'false' then
      row.failures = row.failures + 1
      if event.reason == 'environment' then row.environmental_failures = row.environmental_failures + 1
      elseif event.reason == 'unknown' then row.unknown_failures = row.unknown_failures + 1
      else row.agent_failures = row.agent_failures + 1 end
      if event.repeated then row.repeated_failures = row.repeated_failures + 1 end
    end
  else row.unknown = row.unknown + 1 end
  if event.ms then
    row.ms, row.ms_calls = (row.ms or 0) + event.ms, row.ms_calls + 1
  end
  if event.tokens then
    row.estimated_tokens, row.token_calls = (row.estimated_tokens or 0) + event.tokens, row.token_calls + 1
  end
end

local function finish(row)
  row.last = nil
  row.failure_rate = row.attempts > 0 and row.failures / row.attempts or NULL
  row.ms, row.estimated_tokens = row.ms or NULL, row.estimated_tokens or NULL
end

local function rank(map, metric, top)
  local rows = {}
  for _, row in pairs(map) do
    if row[metric] ~= NULL and (metric ~= 'failure_rate' or row.failures > 0) then rows[#rows+1] = row end
  end
  table.sort(rows, function(a,b)
    if a[metric] ~= b[metric] then return a[metric] > b[metric] end
    if metric == 'failure_rate' and a.failures ~= b.failures then return a.failures > b.failures end
    if a.calls ~= b.calls then return a.calls > b.calls end
    return a.name < b.name
  end)
  for i=#rows,top+1,-1 do rows[i] = nil end
  return rows
end

local function measured(n)
  if type(n) == 'number' and n >= 0 and n < math.huge then return n end
end

function M.snapshot(opts)
  local sql = dofile('lua/core/sql_answer.lua')
  local reader = host.sql_rows and 'sql_rows' or 'sql_query'
  local head = sql.run(reader, 'SELECT coalesce(max(seq),0) AS high FROM harness_events')
  if not head or not head[1] then return nil, 'tool_history_unavailable' end
  local names, tools, mistakes, bash = public_names(), {}, {}, {}
  local total, daily = bucket(), setmetatable({}, {__json_empty='object'})
  total.repeats, total.unchanged_repeats = 0, 0
  local session, seq, nested, previous = '', 0, nil, {}
  local errors, bad = {}, 0

  local function consume(e)
    if e.shape ~= 'object' then bad = bad + 1; return end
    -- The journal explicitly observed a fresh identical read. A changed
    -- answer is not a probable mistake; neither signal is another tool call.
    if e.kind == 'codemode_repeat' then
      total.repeats = total.repeats + 1
      if e.same == 'true' then
        total.unchanged_repeats = total.unchanged_repeats + 1
        e.ms = nil -- the marker's clock, not the tool's
        add(group(mistakes, 'unchanged_read'), e)
      end
      return
    end
    local name = names[e.name] and e.name or 'other'
    if name == 'run' or name == 'codemode' then
      -- A standalone script (including a compile failure) is real work.
      -- A script enclosing nested calls is their transport, not extra work.
      if e.nested == 'true' then return end
      -- For a span crossing the window boundary or missing its end we
      -- also check for children outside the streamed page range in SQL.
      local wrapped = e.wrapped == 1 or (nested and nested.run_id == e.run_id and nested.seq > (e.started or 0))
      nested = nil
      if wrapped then return end
    elseif e.nested == 'true' then nested = {run_id=e.run_id, seq=e.seq} end

    e.cancel = e.cancelled == 'true' or e.outcome == 'cancelled_before_execution' or e.outcome == 'cancelled'
    if e.phase == 'start' then e.ok, e.ms = nil, nil
    else
      e.ms = measured(e.ms)
      -- One estimate per measured answer, not a sum of its different views.
      local bytes = measured(e.result_bytes) or measured(e.view_bytes) or measured(e.full_bytes)
      if bytes then e.tokens = math.ceil(bytes / 4) end
    end
    if e.ok == 'false' and not e.cancel then
      e.reason = classify(e, name)
      -- Consecutive failed attempts of this tool with the same measured
      -- arguments in this session. Never infer equality from absent hashes.
      e.repeated = name ~= 'other' and type(e.digest) == 'string' and e.digest ~= '' and previous[name] == e.digest
      if e.reason ~= 'environment' and e.reason ~= 'unknown' then add(group(mistakes, e.reason), e) end
    end
    previous[name] = e.reason and e.digest or nil
    add(total, e)
    local day = os.date('!%Y-%m-%d', math.floor(e.at))
    if not daily[day] then daily[day] = bucket() end
    add(daily[day], e)
    add(group(tools, name), e)
    if name == 'bash' and programs[e.program] then add(group(bash, e.program), e) end
  end

  while true do
    local page = sql.run(reader, query, {session,seq,head[1].high,opts.since,opts.until_at,PAGE})
    if not page then
      if seq == 0 then return nil, 'tool_history_unreadable' end
      errors[#errors+1] = 'tool_history_read_interrupted'
      break
    end
    for _, e in ipairs(page) do
      if session ~= e.session_id then previous, nested = {}, nil end
      session, seq = e.session_id, e.seq
      consume(e)
    end
    if #page < PAGE then break end
  end
  if bad > 0 then errors[#errors+1] = 'invalid_tool_payloads:' .. bad end
  finish(total)
  for _, map in ipairs({daily,tools,mistakes,bash}) do for _, row in pairs(map) do finish(row) end end
  local top = opts.top
  return {complete=#errors==0, errors=errors, totals=total, daily=daily,
    used=rank(tools,'calls',top), failures=rank(tools,'failure_rate',top), time=rank(tools,'ms',top),
    tokens=rank(tools,'estimated_tokens',top), mistakes=rank(mistakes,'calls',top), bash=rank(bash,'calls',top)}
end

return M
