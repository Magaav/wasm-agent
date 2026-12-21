-- The turn note's own store (mission change/turn-signal, #33: the operator's "ensure models output
-- their friction so we can focus and nail it").
--
-- Feedback is optional. Keep the answer intact, but read notes from the journal,
-- not by re-parsing every transcript. The old and lean grammars share one parser.
local json = dofile("lua/vendor/json.lua")
local M = {}

M.SCHEMA_VERSION = 1
M.MAX_FIELD = 4000

-- The three fields, in the order the envelope asks for them. Kept here so the store, the reader and a
-- test name the same three things.
-- tool and cost join the three originals (27/11, turn-note-is-lean): the lean block asks the model for what it
-- touched and what it cost, and buys/focus stay optional. OLD notes carry no tool/cost and keep parsing: a missing
-- heading is simply an empty field, and the columns default to ''.
M.FIELDS = { "tool", "cost", "hurt", "buys", "focus" }

local deps = {}
local function dep(name)
  if not deps[name] then deps[name] = dofile("lua/core/" .. name .. ".lua") end
  return deps[name]
end

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Where the block starts, or nil. The tag has to OPEN A LINE: a message that mentions `<turn>` in a
-- sentence ("every session ends with a `<turn>` note") is talking about the section, not writing one.
-- (The same rule lua/core/turnfeed.lua measured on the real ledger; duplicated here rather than reached
-- for, because this module runs on every answer and must not load the grouping engine to do it.)
local function block_start(content)
  local from = 1
  while true do
    local at = content:find("<turn>", from, true)
    if not at then return nil end
    local line_start = (content:sub(1, at - 1):match(".*()\n") or 0) + 1
    if content:sub(line_start, at - 1):match("^%s*$") then return at end
    from = at + 1
  end
end

-- The note's own parse, by heading. Deliberately simpler than turnfeed's grouping: this answers the
-- three fields of one note, never whether two notes are about the same thing.
local HEADINGS = {
  { key = "tool", label = "tool" },
  { key = "cost", label = "cost" },
  { key = "hurt", label = "what hurt" },
  { key = "hurt", label = "hurt" },
  { key = "buys", label = "what it buys" },
  { key = "buys", label = "what buys" },
  { key = "buys", label = "buys" },
  { key = "focus", label = "focus" },
}
local function heading(line)
  local bare = trim(line)
  for _ = 1, 3 do
    local stripped = bare:gsub("^[%-%*%+•–—]%s*", ""):gsub("^#+%s*", ""):gsub("^%d+[%.)]%s*", "")
    if stripped == bare then break end
    bare = stripped
  end
  local lower = bare:lower()
  for _, entry in ipairs(HEADINGS) do
    if lower:sub(1, #entry.label) == entry.label then
      local rest = bare:sub(#entry.label + 1)
      if rest == "" or rest:match("^[%*_%s]") or rest:match("^[—%-–:]") then
        local tail = rest
        for _ = 1, 4 do
          local stripped = tail:gsub("^[%*_%s]+", ""):gsub("^[—%-–:]+", "")
          if stripped == tail then break end
          tail = stripped
        end
        return entry.key, trim(tail)
      end
    end
  end
  return nil
end

-- Split one answer into the note it carried, LEAVING THE ANSWER INTACT.
--   { visible = <the answer, byte for byte, block included>, note = {hurt,buys,focus} | nil,
--     block = <the raw block> }
--
-- `visible` keeps its name because every caller asks for it by that name, but it is no longer "the
-- answer with the note removed": it is the text this function was handed, unchanged (Victor, 19/11
-- 09:15). The block stays where the model wrote it, so an answer that was only the block is that
-- block, and text before or after it is never cut, collapsed or re-spaced.
--
-- What this function still does is PARSE, and the parse has to be careful:
--   * a block only counts when its tag OPENS A LINE - a sentence that mentions `<turn>` is talking
--     about the section, not writing one;
--   * a block inside a fenced code region is CODE the answer is showing (an example, a quoted
--     format), never the answer's own note;
--   * an UNCLOSED `<turn>` carries no note, because guessing where that text ends is how an answer
--     gets truncated.
-- Several closed blocks contribute their fields in order.

-- Fenced code regions: a line opening a fence of three or more backticks or tildes closes at a line
-- with at least as many of the same character. A <turn> inside one is CODE the answer is showing - an
-- example, a quoted format - not the answer's own note, so it is never stripped (item 4).
local function fence_spans(text)
  local spans, open_at, open_char, open_len = {}, nil, nil, 0
  local pos = 1
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local start = pos
    pos = pos + #line + 1
    local ticks = line:match("^%s*([`~]+)")
    if ticks and #ticks >= 3 then
      local char = ticks:sub(1, 1)
      if not open_at then
        open_at, open_char, open_len = start, char, #ticks
      elseif char == open_char and #ticks >= open_len then
        spans[#spans + 1] = { from = open_at, to = start + #line }
        open_at = nil
      end
    end
  end
  if open_at then spans[#spans + 1] = { from = open_at, to = #text + 1 } end
  return spans
end

local function in_spans(spans, at)
  for _, span in ipairs(spans) do
    if at >= span.from and at < span.to then return true end
  end
  return false
end

function M.split(content)
  local text = type(content) == "string" and content or ""
  local blocks, fields = {}, { tool = {}, cost = {}, hurt = {}, buys = {}, focus = {} }
  local order = {}
  local spans = fence_spans(text)
  local search = 1
  while true do
    local found = block_start(text:sub(search))
    if not found then break end
    local start = search + found - 1
    if in_spans(spans, start) then
      -- Inside a fence: code the answer is showing, never a note. Step past the tag and keep looking.
      search = start + 6
    else
      local body_at = start + 6
      local stop = text:find("</turn>", body_at, true)
      if not stop or in_spans(spans, stop) then break end -- unclosed: the rest is answer text
      local inner = text:sub(body_at, stop - 1)
      blocks[#blocks + 1] = text:sub(start, stop + 6)
      local current = nil
      for line in (inner .. "\n"):gmatch("([^\n]*)\n") do
        local key, first = heading(line)
        if key then
          current = key
          if fields[key][1] == nil then order[#order + 1] = key end
          if first and first ~= "" then fields[key][#fields[key] + 1] = first end
        elseif current and trim(line) ~= "" then
          fields[current][#fields[current] + 1] = trim(line)
        end
      end
      search = stop + 7
    end
  end
  local block = #blocks > 0 and table.concat(blocks, "\n") or nil
  local note = nil
  if block then
    if #order == 0 then
      -- One line and no headings - the shape the section itself asks for when nothing hurt.
      local flat = trim(block:gsub("<[^>]->", " "))
      if flat ~= "" then fields.hurt[1] = flat end
    end
    note = {
      tool = trim(table.concat(fields.tool, " ")),
      cost = trim(table.concat(fields.cost, " ")),
      hurt = trim(table.concat(fields.hurt, " ")),
      buys = trim(table.concat(fields.buys, " ")),
      focus = trim(table.concat(fields.focus, " ")),
    }
    if note.tool == "" and note.cost == "" and note.hurt == "" and note.buys == "" and note.focus == "" then note = nil end
    for _, key in ipairs(M.FIELDS) do
      if note and #note[key] > M.MAX_FIELD then note[key] = note[key]:sub(1, M.MAX_FIELD) end
    end
  end
  -- The answer is the answer: visible is the text this function was handed, byte for byte.
  return { visible = text, note = note, block = block }
end

-- ---------------------------------------------------------------- the journal row

local ready = false
local SCHEMA = {
  [[CREATE TABLE IF NOT EXISTS turn_notes (
    id TEXT PRIMARY KEY,
    session_id TEXT NOT NULL,
    run_id TEXT NOT NULL DEFAULT '',
    message_id TEXT NOT NULL DEFAULT '',
    mission TEXT NOT NULL DEFAULT '',
    build TEXT NOT NULL DEFAULT '',
    mode TEXT NOT NULL DEFAULT '',
    model TEXT NOT NULL DEFAULT '',
    tool TEXT NOT NULL DEFAULT '',
    cost TEXT NOT NULL DEFAULT '',
    hurts TEXT NOT NULL DEFAULT '',
    buys TEXT NOT NULL DEFAULT '',
    focus TEXT NOT NULL DEFAULT '',
    block TEXT NOT NULL DEFAULT '',
    at REAL NOT NULL
  )]],
  [[CREATE INDEX IF NOT EXISTS turn_notes_page_idx ON turn_notes(at,id)]],
  [[CREATE INDEX IF NOT EXISTS turn_notes_session_idx ON turn_notes(session_id, at)]],
}

local function sql(method, statement, params)
  local raw = host[method](statement, json.encode(params or {}))
  local value = raw
  if type(raw) == "string" then
    local ok, decoded = pcall(json.decode, raw)
    if not ok then error("turn_journal_store: unreadable answer") end
    value = decoded
  end
  if type(value) ~= "table" then error("turn_journal_store: no answer from " .. method) end
  if value.error then error(tostring(value.error)) end
  return value
end

function M.setup()
  if ready then return true end
  for _, statement in ipairs(SCHEMA) do sql("sql_exec", statement, {}) end
  -- A JOURNAL THAT ALREADY EXISTS gains the two columns (27/11). Old rows are untouched: the defaults are '', so a
  -- note written before this change reads back exactly as it was written, and /turns keeps answering for both shapes.
  -- The ALTER is attempted and its failure ignored ON PURPOSE - a fresh table already has the columns, and a store
  -- that refuses DDL must not stop the journal from reading.
  for _, column in ipairs({ "tool", "cost" }) do
    pcall(sql, "sql_exec", [[ALTER TABLE turn_notes ADD COLUMN ]] .. column .. [[ TEXT NOT NULL DEFAULT '']], {})
  end
  ready = true
  return true
end

-- The build this run is a run OF: the SOURCE COMMIT the binary was built from, and never the crate
-- version. Item 2 (review 19/11): the first version read `version` too, and `version` is the same
-- "0.1.0" for every build of this repo - so every row claimed a known build that identified nothing,
-- which is worse than empty. The sources are an allow-list, in order:
--   1. `host.build_identity()`, when the host offers one: its own answer about the binary it is
--      running (a string, or a table naming `build_source_commit`);
--   2. `host.runtime_info().build_source_commit` - the commit the release build embedded
--      (rust/wa-capabilities/src/host.rs, `WA_BUILD_SOURCE_COMMIT`).
-- Only build_identity may name its source `commit`; runtime_info.build and version are not commits. A guess here
-- would be recorded as a fact. An empty answer means UNKNOWN and is stored empty (a reader prints
-- `(unknown build)`); it is never filled from HEAD, because this process cannot know which tree the
-- RUNNING binary came from. `h` is injectable so a test drives the rule without a node.
M.BUILD_KEYS = { "build_source_commit", "commit" }
M.MAX_BUILD = 200

local function identity_commit(value)
  if type(value) == "string" then
    local text = trim(value)
    if text:sub(1, 1) == "{" then
      local ok, obj = pcall(json.decode, text)
      if not ok or type(obj) ~= "table" then return nil end
      value = obj
    else
      return text ~= "" and text:sub(1, M.MAX_BUILD) or nil
    end
  end
  if type(value) == "table" then
    for _, key in ipairs(M.BUILD_KEYS) do
      local text = value[key]
      if type(text) == "string" and trim(text) ~= "" then return trim(text):sub(1, M.MAX_BUILD) end
    end
  end
  return nil
end

function M.build_of(h)
  h = h or rawget(_G, "host") or {}
  if type(h.build_identity) == "function" then
    local ok, value = pcall(h.build_identity)
    if ok then
      local commit = identity_commit(value)
      if commit then return commit end
    end
  end
  local ok, raw = pcall(function() return h.runtime_info and h.runtime_info() or nil end)
  if not ok then return "" end
  local info = raw
  if type(raw) == "string" then
    local decoded_ok, decoded = pcall(json.decode, raw)
    info = decoded_ok and decoded or nil
  end
  return identity_commit(type(info) == "table" and info.build_source_commit) or ""
end

-- The mode the run worked in: code mode's own spelling (`only`, `first`, `codemode`...) because that
-- is the switch every friction note about the harness is really about.
-- ONE PATH (Victor 21/11): a turn's note carries the transport this build has, and there is nothing
-- left to ask - the switch and its modes are gone (lua/core/raw_code.lua, M.switch_refusal).
function M.mode_of()
  return "native"
end

-- The two launchers share the first-line `mission NAME in WORKTREE` marker.
-- Never promote arbitrary chat titles/objectives or the path into report labels.
function M.mission_name(value)
  local name = tostring(value or ""):match("^mission ([%w][%w._%-]*) in %S")
  if name and #name <= 120 and not name:find("..", 1, true) then return name end
end

function M.mission_of(session_id)
  M.setup()
  -- Read only the launch marker and the first previously bound mission,
  -- never a session summary. A later rename must not reassign its evidence.
  local ok, rows = pcall(sql, "sql_query", [[SELECT title, objective,
      (SELECT mission FROM turn_notes WHERE session_id=s.id AND mission LIKE 'mission:%'
       ORDER BY at,id LIMIT 1) AS bound,
      (SELECT substr(content,1,160) FROM messages WHERE session_id=s.id AND role='user'
       ORDER BY seq LIMIT 1) AS launch
    FROM sessions s WHERE id=?]], { session_id })
  if not ok then return "" end
  local session = rows[1] or {}
  if tostring(session.bound):match("^mission:[%w][%w._%-]*$") then return session.bound end
  local name = M.mission_name(session.launch) or M.mission_name(session.title) or M.mission_name(session.objective)
  return name and ("mission:" .. name) or ""
end

function M.build_label(value)
  return identity_commit(value) or ""
end

-- Record one note. Answers the row id, or nil and a named reason: a journal write that failed is
-- reported, never silently dropped, and never fails the answer it is about.
function M.record(note, ctx)
  ctx = ctx or {}
  if type(note) ~= "table" then return nil, "turn_note_missing" end
  local ok, id = pcall(function()
    M.setup()
    -- Once per session and build: the same symptom on a new build is
    -- recurrence evidence, not a duplicate of the pre-fix observation.
    local tool = tostring(note.tool or "")
    local hurt = tostring(note.hurt or "")
    if hurt ~= "" then
      local seen = sql("sql_query", [[SELECT id FROM turn_notes WHERE session_id=? AND tool=? AND hurts=? AND build=? LIMIT 1]],
        { tostring(ctx.session_id or ""), tool, hurt, tostring(ctx.build or "") })
      local rows = seen.rows or seen
      if type(rows) == "table" and #rows > 0 then return nil, "turn_note_duplicate" end
    end
    local row_id = host.uuid()
    sql("sql_exec", [[INSERT INTO turn_notes(id,session_id,run_id,message_id,mission,build,mode,model,
        tool,cost,hurts,buys,focus,block,at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)]], {
      row_id, tostring(ctx.session_id or ""), tostring(ctx.run_id or ""), tostring(ctx.message_id or ""),
      tostring(ctx.mission or ""), tostring(ctx.build or ""), tostring(ctx.mode or ""),
      tostring(ctx.model or ""), tostring(note.tool or ""), tostring(note.cost or ""),
      tostring(note.hurt or ""), tostring(note.buys or ""),
      tostring(note.focus or ""), tostring(ctx.block or ""), host.now(),
    })
    return row_id
  end)
  if not ok then return nil, "turn_journal_store: " .. tostring(id) end
  -- The pcall carries the duplicate answer out as its VALUE, not as an error: it is a fact about the note, not a store
  -- failure.
  if id == nil then return nil, "turn_note_duplicate" end
  return id
end

-- Read-only on peers, including a brand new node where no note has been
-- written yet. Keyset pagination uses the exact stored timestamp (not a
-- rounded JSON float), with the unique journal id breaking equal-time ties.
-- Freeze a relative lower bound when the first page is read.
function M.page(opts)
  local limit = math.max(1, math.min(math.floor(tonumber(opts.limit) or 500), 2000))
  local since, before = opts.since or 0, nil
  local scope = opts.day and ("day-" .. opts.day) or opts.since_text or "all"
  if opts.cursor then
    local key, lower, id = tostring(opts.cursor):match("^v1:([^:]+):([%d%.]+):([%w_%-]+)$")
    if key ~= scope or not tonumber(lower) or #id > 128 then return nil, "invalid_turn_cursor" end
    since, before = tonumber(lower), id
  end
  local function rows(statement, params)
    local result = sql("sql_query", statement, params)
    return result.rows or result
  end
  local columns = rows("SELECT name FROM pragma_table_info('turn_notes')", {})
  if not columns[1] then
    if before then return nil, "expired_turn_cursor" end
    return {}
  end
  local where, params = "n.at>=?", { since }
  if opts.until_at then
    where = where .. " AND n.at<?"
    params[#params+1] = opts.until_at
  end
  if before then
    if not rows("SELECT 1 FROM turn_notes WHERE id=?", {before})[1] then return nil, "expired_turn_cursor" end
    where = where .. " AND (n.at,n.id)<(SELECT at,id FROM turn_notes WHERE id=?)"
    params[#params+1] = before
  end
  local statement = [[SELECT n.id,n.at,n.session_id,n.model,n.build,n.mode,n.focus,n.hurts,n.tool,n.buys
    FROM turn_notes n]]
  if opts.telemetry then
    statement = [[SELECT n.id,n.at,n.session_id,n.model,n.mission,n.message_id,n.focus,n.hurts,n.tool,n.cost,n.buys,
      m.seq,CASE WHEN n.model='' THEN m.trace END AS trace
      FROM turn_notes n LEFT JOIN messages m ON m.id=n.message_id AND m.session_id=n.session_id]]
  end
  -- Old read-only peers may predate the optional fields. Do not migrate
  -- their schema from the peer read capability.
  local known = {}
  for _, column in ipairs(columns) do known[column.name] = true end
  for _, column in ipairs({"tool", "cost"}) do
    if not known[column] then statement = statement:gsub("n%." .. column, "'' AS " .. column) end
  end
  local args = {table.unpack(params)}
  args[#args+1] = limit + 1
  local page = rows(statement .. " WHERE " .. where .. " ORDER BY n.at DESC,n.id DESC LIMIT ?", args)
  local capped
  if #page > limit then
    page[#page] = nil
    local total = rows("SELECT COUNT(*) AS n FROM turn_notes n WHERE " .. where, params)[1].n
    capped = { limit = limit, total = tonumber(total),
      next_cursor = string.format("v1:%s:%.9f:%s", scope, since, page[#page].id) }
  end
  local ordered = {}
  for i = #page, 1, -1 do ordered[#ordered+1] = page[i] end
  return ordered, capped
end

-- Recent notes, newest last. `day` is a `YYYY-MM-DD` in this node's own zone; without one, the last
-- `limit` notes.
function M.recent(opts)
  opts = opts or {}
  M.setup()
  local limit = math.max(1, math.min(tonumber(opts.limit) or 20, 500))
  local rows
  if opts.day and opts.day ~= "" then
    local from, to = M.day_bounds(opts.day)
    if not from then return {} end
    return M.page({day=opts.day, since=from, until_at=to, limit=limit, cursor=opts.cursor})
  elseif opts.session_id and opts.session_id ~= "" then
    rows = sql("sql_query", "SELECT * FROM turn_notes WHERE session_id=? ORDER BY at DESC LIMIT ?",
      { tostring(opts.session_id), limit })
    local reversed = {}
    for index = #rows, 1, -1 do reversed[#reversed + 1] = rows[index] end
    rows = reversed
  else
    rows = sql("sql_query", "SELECT * FROM turn_notes ORDER BY at DESC LIMIT ?", { limit })
    local reversed = {}
    for index = #rows, 1, -1 do reversed[#reversed + 1] = rows[index] end
    rows = reversed
  end
  for _, row in ipairs(rows) do row.at = tonumber(row.at) or 0 end
  return rows
end

-- The node's OWN local date, as YYYY-MM-DD, from the same clock day_bounds uses (item 4: the test
-- and the report must agree on which day "today" is; the guest's os.date is UTC, so a test that asked
-- it would disagree with the bounds for part of every day).
function M.local_day(epoch)
  local stamp = tonumber(epoch) or host.now()
  local ok, clock = pcall(function() return dep("platform").local_clock(stamp) end)
  if ok and type(clock) == "table" and type(clock.local_iso) == "string" then
    local day = clock.local_iso:match("^(%d%d%d%d%-%d%d%-%d%d)")
    if day then return day end
  end
  return os.date("!%Y-%m-%d", math.floor(stamp))
end

-- How many notes a day holds, exactly. `recent` answers a bounded page, so a report that only counted
-- the page could not tell one day's 500 notes from its 5000 (item 4).
function M.count_day(day)
  local from, to = M.day_bounds(day)
  if not from then return nil end
  M.setup()
  local rows = sql("sql_query", "SELECT COUNT(*) AS n FROM turn_notes WHERE at>=? AND at<?", { from, to })
  local row = type(rows) == "table" and rows[1] or nil
  return tonumber(type(row) == "table" and row.n or nil) or 0
end

-- Days since 1970-01-01 for a civil date, by arithmetic (Howard Hinnant's civil_from_days inverse).
-- Used instead of os.time: os.time reads a table in the PROCESS's zone, so a native node on -03 and a
-- guest on UTC would put the same "day" at two different instants. A day boundary must not depend on
-- which interpreter is asking.
local function days_from_civil(y, m, d)
  y = m <= 2 and y - 1 or y
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local mp = (m + 9) % 12
  local doy = math.floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

-- The half-open bounds of one local day, as epoch seconds. Refuses a malformed day by name: a reader
-- who typed a date must not silently get "the last N notes" instead.
function M.day_bounds(day)
  local y, m, d = tostring(day or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  if not y then return nil, "turn_day_must_be_YYYY-MM-DD" end
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if m < 1 or m > 12 or d < 1 or d > 31 then return nil, "turn_day_must_be_YYYY-MM-DD" end
  local utc_midnight = days_from_civil(y, m, d) * 86400
  -- The node's own zone, asked the way every other clock in this harness asks it, for the middle of
  -- the day in question: the offset of that instant, so a DST change is a different answer.
  local offset_minutes = 0
  local ok, clock = pcall(function() return dep("platform").local_clock(utc_midnight + 43200) end)
  if ok and type(clock) == "table" and tonumber(clock.utc_offset_minutes) then
    offset_minutes = tonumber(clock.utc_offset_minutes)
  end
  -- Local midnight = UTC midnight minus the offset (the offset says local = UTC + offset).
  local from = utc_midnight - offset_minutes * 60
  return from, from + 86400
end

return M
