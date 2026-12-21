-- Turn feed: the model's own `<turn>` notes, collected, grouped and ranked into a queue.
--
-- Both report paths read the journal; message rows only supply telemetry.
-- Missing evidence (e.g. compacted messages) does not erase the complaint.
--
-- The note fields are the model's OWN words about the harness (that is what the section asks for), so a
-- note is evidence about the tool surface, not about the operator's data. It can still quote user data -
-- a model writing "the WhatsApp message said ..." - which is why every record goes through `M.redact`
-- before it is stored, printed, digested or sent to a peer. Stripping happens at collection, not at
-- printing: a caller cannot forget it.
--
-- Grouping is deterministic and explainable, never a model call: a note joins the group it is most
-- similar to, where similarity is a weighted Dice coefficient over named signals (tool names, error
-- codes, file paths - weight 3) and ordinary words (weight 1). A signal that appears in more than half
-- the notes cannot name a group and is dropped from the comparison, which is what keeps a fleet where
-- every note mentions `bash` from collapsing into one group. Two notes belong together when they share
-- a named signal and at least a fifth of their weight, or when they agree on half of everything.
--
-- "Fixed" is a fact recorded, not a claim trusted: a marker names a cluster and the commit that claims
-- it, with the commit's own time, so the report can answer "are new notes about this still arriving
-- after that commit?" on any node, including one that cannot see the repository.
local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")

local M = {}

M.SCHEMA = 1
-- Bounded the way every other reader of the ledger is: a report is a page, not a dump. The cap is per
-- query and the query is ordered newest first when it truncates, because an old note is not the queue.
M.MAX_NOTES = 2000
-- A note is a paragraph. The cap is applied after redaction, so a field can never be carried past the
-- limit by the thing redaction inserted.
M.MAX_FIELD = 1200
-- What one line of a report quotes. Long enough to recognise the problem, short enough that forty
-- clusters stay readable on a terminal.
M.QUOTE = 220
-- A marker older than this is not proof of a fix any more - the note has had three weeks to come back.
M.QUIET_DAYS = 21

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- One line, no control bytes: a note's text reaches a report, a terminal and JSON, and a stray tab or
-- CR from a pasted block would break all three differently.
function M.one_line(text)
  return (tostring(text or ""):gsub("[%z\1-\31\127]", " "):gsub("%s+", " "))
end

local function cap(text, limit)
  local value = M.one_line(text)
  if #value > limit then value = value:sub(1, limit - 1) .. "…" end
  return value
end

-- --------------------------------------------------------------------------- privacy

-- Third-party payload stripping, as named rules, so a leak names the rule that missed.
--
-- The order matters and is not arbitrary: dates and clock times are protected first (a phone-shaped
-- match would otherwise eat `2026-11-13 20:22` out of the model's own sentence), then credentials, then
-- the two channels a person's data arrives through - an address, a number - and last the quoted bodies
-- themselves. A quoted run of 24 characters or more is treated as somebody else's words: the model's
-- own remark about the harness is prose, not a quotation, and the sentences around a quotation survive.
local DATE_LIKE = "\1%d%d%d%d%-%d%d%-%d%d\1"
local TIME_LIKE = "\1%d%d:%d%d\1"

local function protect(text)
  local kept = {}
  local function stash(match)
    kept[#kept + 1] = match
    return "\1" .. (#kept) .. "\2"
  end
  text = text:gsub("%d%d%d%d%-%d%d%-%d%d", stash)
  text = text:gsub("%d%d:%d%d", stash)
  return text, kept
end

local function restore(text, kept)
  return (text:gsub("\1(%d+)\2", function(index)
    return kept[tonumber(index)] or ""
  end))
end

-- The rules, in the order `M.redact` applies them. Exposed as data so a test asserts every rule ran.
M.PRIVACY_RULES = { "notice", "bearer", "key", "email", "phone", "payload", "quoted" }

function M.redact(text)
  local value = M.one_line(text)
  if value == "" then return value end
  -- An automated notice's body is the Sentinel's status text, never the model's own words.
  value = value:gsub("%[Sentinel notice%][^%[]*", "[Sentinel notice] ")
  value = value:gsub("[Bb]earer%s+[%w%-%._~%+/=]+", "Bearer <secret>")
  value = value:gsub("%f[%w]sk%-[%w%-_]+", "<secret>")
  value = value:gsub("%f[%w%-%.][%w._%%%+%-]+@[%w%-]+%.[%a][%a]+", "<email>")
  local body, kept = protect(value)
  -- A number is a phone number when it is long enough to be one: nine digits or more, which is every
  -- international subscriber number and no date, no port, no pid.
  body = body:gsub("%+?%d[%d%s%-%.%(%)]*%d", function(candidate)
    local digits = #(candidate:gsub("%D", ""))
    if digits < 9 then return candidate end
    return "<phone>"
  end)
  -- A field carrying a person's message: `From:`, `Subject:`, `jid:`, `body:`, `text:` and the JSON
  -- spelling of the same field, up to the end of the line or the closing quote.
  body = body:gsub("(%f[%a]%a+:%s*\")[^\"]-\"", "%1<payload>\"")
  -- The plain field spellings (`From:`, `Subject:`, `jid:` ...). One pattern per name: a Lua pattern
  -- has no alternation, and the single-pattern version of this line matched nothing at all.
  for _, field in ipairs({ "From", "from", "To", "to", "Subject", "subject", "Body", "body",
      "jid", "Jid", "chat", "Chat" }) do
    body = body:gsub("(%f[%a]" .. field .. "%s*:)([^;,%(%)%[%]]*)", "%1<payload>")
  end
  value = restore(body, kept)
  -- Somebody else's words: a long quotation is a message or a transcript, the model's own remark is not.
  value = value:gsub("\"[^\"\n]-\"", function(quoted)
    if #quoted - 2 >= 24 then return "\"<quoted>\"" end
    return quoted
  end)
  value = value:gsub("\226\128\156[^\226]*\226\128\157", function(quoted)
    if #quoted - 6 >= 24 then return "\226\128\156<quoted>\226\128\157" end
    return quoted
  end)
  return trim(value:gsub("%s+", " "))
end

-- --------------------------------------------------------------------------- the note itself

-- The journal owns tags, fenced examples, headings and completeness for both readers.
local journal = dofile("lua/core/turn_journal.lua")
function M.parse(content)
  return journal.split(content).note
end

-- --------------------------------------------------------------------------- signals

-- Connective tissue: nothing here names a subsystem, a tool or an error.
local STOP = {}
for word in ([[the a an and or but if then than that this these those it its is are was were be been being
of to in on at for with from by as not no nor so such only also just very more most less least
what which who whom whose when where why how there here their them they we our you your i me my
would could should can may might must will shall do does did done have has had into over under
same other another each every any all some one two three step steps call calls turn turns note notes
because before after again still even about while since within without against between through
first second third last next both either neither own same another thing things way ways time times
case cases part parts make makes made made get gets got give gives given take takes taken
row rows line lines code lines file files says said say see seen look looks looked
work works worked run runs ran try tries tried need needs needed want wants use uses used
true false nil error errors right wrong good better best bad worse worst]]):gmatch("%S+") do
  STOP[word] = true
end

-- The tools and capabilities a note can name as a single word. Most of the surface is snake-cased
-- (`read_many`, `spell_run`) and is caught generically; these are the ones the catalogue spells without
-- an underscore, and without them a note about `edit` and a note about `bash` had no named signal at
-- all - only their prose, which is exactly the comparison the grouping is supposed to avoid.
local TOOL_WORDS = {}
for word in ([[bash codemode read write edit grep ls glob session sessions search recall remember
memories skill skills spell spells subagent operation remote nodes health status time wake notes
memory tools tool dispatch prompt model provider vault whatsapp mail component sandbox]]):gmatch("%S+") do
  TOOL_WORDS[word] = true
end

local KNOWN_EXT = { lua = true, rs = true, mjs = true, cjs = true, js = true, sh = true, ps1 = true,
  md = true, json = true, sql = true, toml = true, yml = true, yaml = true, wit = true, wasm = true,
  txt = true, csv = true }

-- A snake identifier: starts with a letter, letters/digits/underscores only, at least one underscore,
-- no doubled or trailing one. Lua patterns cannot repeat a group (`(_[a-z0-9]+)+` silently matches
-- nothing), so this is a small function rather than a pattern - the version written as a pattern made
-- every tool name and error code in a note invisible to the grouping.
local function snake(token)
  if not token:match("^[a-z]") then return false end
  if not token:match("^[a-z0-9_]+$") then return false end
  if not token:find("_", 1, true) then return false end
  if token:find("__", 1, true) or token:sub(-1) == "_" then return false end
  return true
end

-- The named things a note talks about, sorted so two runs of the same text agree byte for byte.
-- Named means: a tool/capability/error identifier (`read_many`, `json_number_invalid`, `stale_binary`)
-- or a path/file (`lua/core/init.lua`, `scripts/fast.sh`). Everything else is a word.
function M.signals(text)
  local lower = M.one_line(text):lower()
  local names, files, words = {}, {}, {}
  for token in lower:gmatch("[%w_][%w_%./%-]*") do
    local bare = token:gsub("[%.,;:%)]+$", "")
    local ext = bare:match("%.(%a+)$")
    if bare == "" then
      -- nothing to name
    elseif snake(bare) then
      -- A snake identifier: a tool, a capability or an error code (`read_many`, `stale_binary`).
      names[bare] = true
    elseif ext and KNOWN_EXT[ext] then
      -- A path or a file name with a known extension (`lua/core/init.lua`, `scripts/fast.sh`).
      files[bare] = true
    elseif TOOL_WORDS[bare] then
      names[bare] = true
    elseif #bare >= 3 and bare:match("^[a-z][a-z%-]*$") and not STOP[bare] then
      words[bare] = true
    end
  end
  local function sorted(set)
    local list = {}
    for key in pairs(set) do list[#list + 1] = key end
    table.sort(list)
    return list
  end
  return { named = sorted(names), files = sorted(files), words = sorted(words) }
end

-- --------------------------------------------------------------------------- collection

function M.state_dir()
  local override = host.getenv("WA_TURNS_STATE")
  if override and override ~= "" then return (override:gsub("\\", "/"):gsub("/+$", "")) end
  return paths.config() .. "/turns"
end

function M.reports_dir()
  local override = host.getenv("WA_TURNS_REPORTS")
  if override and override ~= "" then return (override:gsub("\\", "/"):gsub("/+$", "")) end
  return paths.config() .. "/reports"
end

function M.fixed_path() return M.state_dir() .. "/fixed.json" end

local function query(statement, params)
  local ok, raw = pcall(host.sql_query, statement, json.encode(params or {}))
  if not ok or type(raw) ~= "string" then return {} end
  local value = json.decode(raw)
  if type(value) ~= "table" then return {} end
  return value
end

local function exec(statement, params)
  local ok, raw = pcall(host.sql_exec, statement, json.encode(params or {}))
  if not ok then return false, tostring(raw) end
  return true, raw
end

-- Review r2, item 2 (change/done-gate-trial): `query` above answers {} for every failure, so a caller
-- cannot tell an EMPTY ledger from an UNREADABLE one - which is exactly the distinction the capture rate
-- turns on ("unknown is not yes"). This one answers nil and a named reason instead of an empty table, and
-- it reads a ledger error the way every other store in this repo does: a decoded table carrying error.
local function query_checked(statement, params)
  local ok, raw = pcall(host.sql_query, statement, json.encode(params or {}))
  if not ok then return nil, "ledger_unreadable: " .. tostring(raw) end
  if type(raw) ~= "string" then return nil, "ledger_unreadable: no answer from sql_query" end
  local decoded_ok, value = pcall(json.decode, raw)
  if not decoded_ok or type(value) ~= "table" then return nil, "ledger_unreadable: undecodable answer" end
  if value.error then return nil, "ledger_unreadable: " .. tostring(value.error) end
  return value
end

-- "24h", "7d", "90m", "2w", or an ISO date "2026-11-01". Seconds since the epoch, or nil for "all".
function M.parse_since(text, now)
  now = now or host.now()
  if text == nil or text == "" or text == "all" then return nil end
  local value = tostring(text)
  local count, unit = value:match("^(%d+)%s*([hdwm])$")
  if count then
    local seconds = { h = 3600, d = 86400, w = 604800, m = 60 }
    return now - tonumber(count) * seconds[unit]
  end
  local y, mo, d = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  if y then
    local epoch = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = 0 })
    return epoch
  end
  return nil, "invalid_since"
end

-- ---- change/done-gate-trial, item 3: the capture rate the decision rule is judged by ----------------
--
-- The operator's rule (19/11): after a day of missions on the release that carries this change, if fewer
-- than 30% of STATE-CHANGING turns called done_criteria the gate is deleted; at 30% or more, kept and
-- reduced to what is used. So the number has to be the real one:
--
--   * the denominator is every state-changing turn, not only the ones that skipped the capture. Counting
--     only the skips would report 0% by construction and answer the rule with a tautology;
--   * done_gate_turn (formerly done_gate_unchecked; both names are read) is written once per run by
--     lua/core/done_gate.lua (M.note_turn), so a run that
--     re-entered the gate ten times contributes ONE turn to each side;
--   * a turn is counted from its event, so it is counted once even if two rows carry its session;
--   * an UNREADABLE ledger is UNKNOWN, never 0% - a rule that deletes a gate on an unmeasured zero
--     deletes it on no evidence at all. The code agrees with this sentence (review r2, item 2): the read
--     goes through query_checked, and a failure answers available = nil, percent = nil and a named
--     reason, while an empty but readable ledger answers available = true, changed = 0. `wa turns --gate`
--     refuses the first and reports the second as "no state-changing turn yet";
--   * the events predate this change: a turn whose event has no changed_state field is not
--     state-changing, and is left out of both sides rather than guessed at.
--
-- since is the same window syntax as the rest of the reader (24h, 7d, or an ISO date), so the rule can
-- be read over exactly the day it names.
function M.gate_stats(opts)
  opts = opts or {}
  local since = opts.since
  local params = {}
  -- Review r1, fix 3: the event was renamed to done_gate_turn because it is written for every
  -- state-changing turn, not only the unchecked ones. Rows written before the rename still count: the
  -- reader asks for both names, so a window that straddles the rename is measured, not truncated.
  local where = "kind IN ('done_gate_turn','done_gate_unchecked')"
  if since then where = where .. " AND at>=?"; params[#params + 1] = since end
  local rows, read_reason = query_checked(
    "SELECT payload, session_id, at FROM harness_events WHERE " .. where .. " ORDER BY at", params)
  if not rows then
    -- Review r2, item 2: a ledger that cannot be read is UNKNOWN. It is not an empty ledger and it is
    -- not 0% - a rule that deletes a gate on an unmeasured zero would delete it on no evidence at all.
    return { available = nil, reason = read_reason, events = 0, changed = 0, called = 0,
      percent = nil, sessions = 0, since = since, build = opts.build }
  end
  local changed, called = 0, 0
  local sessions = {}
  -- Review r1, fix 5: the operator's window is "a day of missions on the RELEASE that carries this
  -- change", and a window that mixes builds answers a different question. build is the source commit
  -- the binary embedded (done_gate.note_turn); the filter is a PREFIX, because an operator has a
  -- 12-character sha in front of them and the payload holds the long one.
  --
  -- Unknown is not yes: a turn whose event carries no build (written before this stamp, or by a binary
  -- that could not name itself) is EXCLUDED when a build was asked for, never assumed to be it. And a
  -- filter that matches nothing says so by returning changed = 0, which the caller reports as
  -- unmeasured rather than as 0%.
  local want = opts.build and tostring(opts.build):lower():gsub('%s', '') or nil
  if want == '' then want = nil end
  local skipped_unknown_build = 0
  local mismatched = 0
  for _, row in ipairs(rows) do
    local ok, payload = pcall(json.decode, row.payload or '')
    payload = ok and type(payload) == 'table' and payload or {}
    if want then
      local build = type(payload.build) == 'string' and payload.build:lower() or ''
      if build == '' then
        skipped_unknown_build = skipped_unknown_build + 1
        payload = {}
      elseif build:sub(1, #want) ~= want then
        mismatched = mismatched + 1
        payload = {}
      end
    end
    -- unknown is not yes: a payload that does not say the turn changed state is not counted as one.
    if payload.changed_state == true then
      changed = changed + 1
      if payload.called_done_criteria == true then called = called + 1 end
      sessions[tostring(row.session_id or '')] = true
    end
  end
  local session_count = 0
  for _ in pairs(sessions) do session_count = session_count + 1 end
  local percent = changed > 0 and (called * 100 / changed) or nil
  return { available = true, events = #rows, changed = changed, called = called,
    percent = percent, sessions = session_count, since = since, build = want,
    skipped_unknown_build = skipped_unknown_build, mismatched_build = mismatched }
end

local function previous_user_seq(session_id, seq)
  local rows = query("SELECT MAX(seq) AS seq FROM messages WHERE session_id=? AND role='user' AND seq<?",
    { session_id, seq })
  return tonumber(rows[1] and rows[1].seq) or 0
end

-- What one turn cost, measured in the ledger rather than estimated from the note's prose: the span is
-- "after the user asked, up to and including the answering message", the way `runs` counts a turn.
-- `steps` counts assistant rows, `tool_calls` what it asked for, `tool_errors` the ones that
-- came back failed (a redo the model had to pay for) and `retries` the provider retries it ate.
local function turn_cost(session_id, seq)
  local from = previous_user_seq(session_id, seq)
  local rows = query([[
    SELECT SUM(CASE WHEN role='tool' THEN 1 ELSE 0 END) AS tool_calls,
           SUM(CASE WHEN role='tool' AND ok=0 THEN 1 ELSE 0 END) AS tool_errors,
           SUM(CASE WHEN role='retry' THEN 1 ELSE 0 END) AS retries,
           SUM(CASE WHEN role='assistant' THEN 1 ELSE 0 END) AS steps,
           SUM(tokens) AS tokens
    FROM messages WHERE session_id=? AND seq>? AND seq<=?]], { session_id, from, seq })
  local row = rows[1] or {}
  return { steps = tonumber(row.steps) or 0, tool_calls = tonumber(row.tool_calls) or 0,
    tool_errors = tonumber(row.tool_errors) or 0, retries = tonumber(row.retries) or 0,
    tokens = tonumber(row.tokens) or 0 }
end

-- The "5 → 2" a note sometimes states outright: the steps the model says the fix would save. The arrow
-- is matched as its UTF-8 bytes (a Lua character class is a byte class, so `[→-]` would match one byte of
-- the arrow and then fail on the digits), and `->` is accepted beside it.
local function stated_delta(text)
  local value = M.one_line(text)
  local from, to = value:match("(%d+)%s*\226\134\146%s*(%d+)")
  if not from then from, to = value:match("(%d+)%s*%-%->%s*(%d+)") end
  from, to = tonumber(from), tonumber(to)
  if from and to and from > to and from <= math.maxinteger then return from - to end
  return 0
end

-- A model's estimate is a separate observation, not a credit against measured work.
local function measured_cost(measured)
  return (measured.tool_errors or 0) + (measured.retries or 0) + math.floor((measured.steps or 0) / 10)
end

function M.cost(measured, parts)
  local delta = math.max(stated_delta(parts.hurt), stated_delta(parts.buys or ""), stated_delta(parts.focus))
  return measured_cost(measured), delta
end

-- A trace is either an ordered span list or a direct model/context record. Never
-- assign an untraced reply to a different turn just because it was in the same session.
local function model_of(content)
  local ok, trace = pcall(json.decode, content)
  if not ok or type(trace) ~= "table" then return nil end
  for i = #trace, 1, -1 do
    local span = trace[i]
    if type(span) == "table" and span.kind == "model_call" and span.ok ~= false then
      return span.model
    end
  end
  return trace.model or (type(trace.context) == "table" and trace.context.model or nil)
end

local function model_name(value)
  if type(value) ~= "string" or #value > 160 or not value:match("^[%w_./:+%-]+$") then return "unknown" end
  return M.redact(value) == value and value or "unknown"
end

local function node_name()
  local ok, nodes = pcall(dofile, "lua/core/nodes.lua")
  if ok and type(nodes) == "table" and type(nodes.node_name) == "function" then
    local ran, name = pcall(nodes.node_name)
    if ran and type(name) == "string" and name ~= "" then return name end
  end
  return "local"
end
M.node_name = node_name

-- Stable complaint ids are independent of other notes, the report window,
-- the model's cost estimate, and the grouping threshold. Similarity is only
-- for presentation. Never use a session title as a public mission label.
function M.issue_id(note)
  local symptom = trim(note.focus or "")
  if symptom == "" or symptom:lower():match("^none%.?$") then symptom = note.hurt or "" end
  local function key(s) return trim(s or ""):lower():gsub("`", ""):gsub("%s+", " "):gsub("%.$", "") end
  return "T-" .. host.sha256(key(note.tool) .. "\n" .. key(symptom)):sub(1, 16)
end

function M.notes(opts)
  opts = opts or {}
  local ok, rows, capped = pcall(journal.page, { since = opts.since, since_text = opts.since_text,
    limit = opts.limit or M.MAX_NOTES, cursor = opts.cursor, telemetry = true })
  if not ok then return nil, "turn_journal_unreadable" end
  if not rows then return nil, capped end
  local name, out = opts.node or node_name(), {}
  for _, row in ipairs(rows) do
    local function field(value) return cap(M.redact(value or ""), M.MAX_FIELD) end
    local hurt, buys, focus = field(row.hurts), field(row.buys), field(row.focus)
    local seq = tonumber(row.seq)
    local measured = seq and turn_cost(row.session_id, seq) or {}
    local cost, delta = M.cost(measured, { hurt = hurt, buys = buys, focus = focus })
    local mission = tostring(row.mission or ""):match("^mission:([%w][%w._%-]*)$") or journal.mission_name(row.mission)
    local note = {
      schema = M.SCHEMA, node = name, session = tostring(row.session_id or ""),
      message = tostring(row.message_id or ""), seq = seq or 0, at = tonumber(row.at) or 0,
      model = model_name(row.model ~= "" and row.model or model_of(row.trace or "")),
      mission = mission and field(mission), tool = field(row.tool), reported_cost = field(row.cost),
      hurt = hurt, buys = buys, focus = focus,
      quote = cap(focus ~= "" and focus or hurt, M.QUOTE), quote_field = focus ~= "" and "focus" or "hurt",
      cost = cost, delta = delta, measured = measured,
    }
    note.issue = M.issue_id(note)
    out[#out+1] = note
  end
  return out, capped
end

-- Abstention is a whole statement, not a prefix: "none of the tools worked"
-- and "no friction, but ..." are not silence. Unknown prose is kept for review.
local function words(value)
  return trim(tostring(value or ""):lower():gsub("[%s%p]+", " "))
end

local function no_point(value)
  value = value:gsub(" this turn$", ""):gsub(" on the harness side$", "")
  return value == "none" or value == "n a" or value == "no change" or value == "no point"
    or value == "no increment" or value == "nothing" or value == "nothing new"
    or value == "nothing to increment" or value == "nothing to improve" or value == "nothing to report"
    or value == "nothing to add" or value == "nada a incrementar neste turno"
end

local function abstains(value)
  value = value:gsub("^no new ", "no "):gsub("^no additional ", "no "):gsub("^nothing new ", "nothing ")
  value = value:gsub(" in the wa harness ", " "):gsub(" in wa ", " "):gsub(" from wa ", " ")
  value = value:gsub("^no harness ", "no "):gsub(" this turn$", "")
  if no_point(value) or value == "nada no harness neste turno" then return true end
  if value == "no friction or improvement identified"
    or value == "no improvement needed" or value == "nothing in the harness"
    or value == "no friction worth changing" or value == "no change needed" then return true end
  if value == "nothing hurt" or value == "nothing hurt my reasoning" or value == "nothing got in my way"
    or value == "no change warranted" or value == "no increment warranted" or value == "nothing in this turn" then return true end
  local tail = value:match("^no friction (.+)$")
  return value == "no friction" or tail == "identified" or tail == "to report" or tail == "to increment"
    or tail == "worth tracking" or tail == "worth incrementing" or tail == "requiring changes"
    or tail == "requiring a change" or tail == "observed" or tail == "affected this answer"
end

function M.is_quiet(note)
  if type(note) ~= "table" then return false end
  local focus = words(note.focus)
  if focus ~= "" and not no_point(focus) then return false end
  local text = tostring(note.hurt or ""):lower()
  local first, rest = text:match("^([^;:]+)[;:](.+)$")
  if not first then first, rest = text:match("^(.-) and (.+)$") end
  if not first then return abstains(words(text)) end
  if not abstains(words(first)) then return false end
  local tail = words(rest)
  return abstains(tail) or tail == "no harness change is owed" or tail == "no harness change needed"
    or tail == "there s nothing to improve" or tail == "a direct reply needed no tools"
    or tail == "one call sufficed" or tail == "no tools needed"
end

-- One aggregation for a whole window (including abstentions) and for a problem.
-- Use the same session identity as the ledger; a peer copy is not independent.
function M.models_of(notes)
  local by_name, list = {}, {}
  for _, note in ipairs(notes) do
    local name = model_name(note.model)
    local m = by_name[name]
    if not m then
      m = { model = name, notes = 0, quiet = 0, sessions = 0, seen = {} }
      by_name[name] = m
      list[#list + 1] = m
    end
    m.notes = m.notes + 1
    if M.is_quiet(note) then m.quiet = m.quiet + 1 end
    if not m.seen[note.session] then
      m.sessions = m.sessions + 1
      m.seen[note.session] = true
    end
  end
  for _, m in ipairs(list) do m.seen = nil end
  table.sort(list, function(a, b) return a.model < b.model end)
  return list
end

function M.split_quiet(notes)
  local loud, quiet = {}, 0
  for _, note in ipairs(notes) do
    if M.is_quiet(note) then quiet = quiet + 1 else loud[#loud + 1] = note end
  end
  return loud, quiet
end

-- --------------------------------------------------------------------------- grouping

local function weighted(signals, df, total)
  local map, named = {}, {}
  local function offer(token)
    local seen = df[token] or 0
    -- A signal in three quarters of the notes cannot name a group: it is the shape of the fleet's prose,
    -- not the shape of the problem (measured on this node's ledger: `scripts/fast.sh` and `bash` are in
    -- most notes, and a rule at half would also drop a tool named in three notes of five - which is a
    -- genuine cluster, not noise). The rule needs a corpus before it means anything, so a handful of
    -- notes is compared on everything it says.
    if total >= 5 and seen * 4 > total * 3 then return end
    map[token] = 3
    named[token] = true
  end
  for _, token in ipairs(signals.named) do offer(token) end
  for _, token in ipairs(signals.files) do offer(token) end
  for _, token in ipairs(signals.words) do
    if not map[token] then map[token] = 1 end
  end
  return map, named
end

local function dice(a, b)
  local shared, named_shared, sum_a, sum_b = 0, 0, 0, 0
  for token, weight in pairs(a) do
    sum_a = sum_a + weight
    local other = b[token]
    if other then
      shared = shared + math.min(weight, other)
      if weight > 1 and other > 1 then named_shared = named_shared + 1 end
    end
  end
  for _, weight in pairs(b) do sum_b = sum_b + weight end
  if sum_a + sum_b == 0 then return 0, 0 end
  return 2 * shared / (sum_a + sum_b), named_shared
end

-- The rule, because it is the whole of the answer to "why are these together?": a shared NAMED signal
-- plus a fifth of the weight, or half the weight agreeing on its own.
--
-- The fifth is measured, not chosen for taste. On this node's own ledger (50 notes) the same run answers
-- 27 clusters at 0.20, 46 at 0.30 and 50 at 0.40: a note is a paragraph, so its word set is large and the
-- Dice denominator grows with it, which makes three tenths unreachable except for near-identical text.
-- Raising the bar does not sharpen the grouping, it removes it. What keeps the 0.20 clusters honest is the
-- named-signal requirement beside it and the "three quarters of the notes" filter above.
local JOIN_NAMED_SIMILARITY = 0.20
local JOIN_PLAIN_SIMILARITY = 0.5

-- One spelling per file. Two notes about `scripts/fast.sh` do not belong apart because one of them
-- wrote `fast.sh`: a bare name that is the tail of exactly one full path in this run IS that path. A
-- bare name that matches several is left alone, because guessing would merge two different files.
local function normalize_paths(enriched)
  local tails = {}
  for _, item in ipairs(enriched) do
    for _, token in ipairs(item.signals.files) do
      if token:find("/", 1, true) then
        local tail = token:match("([^/]+)$")
        if tail then
          tails[tail] = tails[tail] or {}
          tails[tail][token] = true
        end
      end
    end
  end
  for _, item in ipairs(enriched) do
    local rewritten, touched = {}, false
    for _, token in ipairs(item.signals.files) do
      local candidates = (not token:find("/", 1, true)) and tails[token] or nil
      local count = 0
      local only = nil
      for path in pairs(candidates or {}) do count = count + 1; only = path end
      if count == 1 then
        rewritten[only] = true
        touched = true
      else
        rewritten[token] = true
      end
    end
    if touched then
      local list = {}
      for token in pairs(rewritten) do list[#list + 1] = token end
      table.sort(list)
      item.signals.files = list
    end
  end
end

-- The signals of a list of notes, with one spelling per file across the list. Exported because the
-- brief's anchor asks the same question the grouping asks, and two answers to "what does this note
-- name?" would drift - `fast.sh` in one and `scripts/fast.sh` in the other.
function M.note_signals(notes)
  local enriched = {}
  for index, note in ipairs(notes) do
    enriched[index] = { note = note,
      signals = M.signals(table.concat({ note.tool or "", note.hurt, note.buys, note.focus }, " ")) }
  end
  normalize_paths(enriched)
  local out = {}
  for index, item in ipairs(enriched) do out[index] = item.signals end
  return out
end

local function clusters_of(notes)
  local df = {}
  local enriched = {}
  local prepared = M.note_signals(notes)
  for index, note in ipairs(notes) do
    enriched[index] = { note = note, signals = prepared[index] }
  end
  for _, item in ipairs(enriched) do
    local signals = item.signals
    local seen = {}
    for _, token in ipairs(signals.named) do seen[token] = true end
    for _, token in ipairs(signals.files) do seen[token] = true end
    for token in pairs(seen) do df[token] = (df[token] or 0) + 1 end
  end
  local total = #enriched
  local clusters = {}
  for _, item in ipairs(enriched) do
    local map, named = weighted(item.signals, df, total)
    local best, best_similarity = nil, -1
    for _, cluster in ipairs(clusters) do
      local similarity, named_shared = dice(map, cluster.weights)
      local joins = (named_shared > 0 and similarity >= JOIN_NAMED_SIMILARITY)
        or similarity >= JOIN_PLAIN_SIMILARITY
      if joins and similarity > best_similarity then best, best_similarity = cluster, similarity end
    end
    if not best then
      best = { notes = {}, weights = {}, named = {}, files = {}, similarity = 0 }
      clusters[#clusters + 1] = best
    end
    best.notes[#best.notes + 1] = item.note
    best.similarity = math.max(best.similarity, best_similarity)
    for token, weight in pairs(map) do
      if not best.weights[token] or best.weights[token] < weight then best.weights[token] = weight end
    end
    for token in pairs(named) do best.named[token] = true end
    for _, token in ipairs(item.signals.files) do best.files[token] = true end
  end
  for _, cluster in ipairs(clusters) do
    local sorted = {}
    for token in pairs(cluster.weights) do sorted[#sorted + 1] = token end
    table.sort(sorted)
    local named, files = {}, {}
    for token in pairs(cluster.named) do named[#named + 1] = token end
    for token in pairs(cluster.files) do files[#files + 1] = token end
    table.sort(named)
    table.sort(files)
    cluster.signals = sorted
    cluster.named, cluster.files = named, files
    -- The identity of a cluster is what it NAMES and what it says about it, so the same problem on two
    -- nodes (or two months apart) answers with the same id - which is what makes a "fixed" marker
    -- addressable at all. The words have to be in the anchor: three clusters whose only named signal
    -- was `fast.sh` once shared one id, and a marker would have marked all three.
    local words = {}
    for _, token in ipairs(sorted) do
      if cluster.weights[token] == 1 then words[#words + 1] = token end
    end
    local anchor = table.concat(named, "|") .. "#" .. table.concat(words, "|")
    cluster.legacy_id = "T-" .. host.sha256(anchor):sub(1, 6)
    -- Surface a real issue, not a hash of the page's changing vocabulary.
    local issues, missions = {}, {}
    for _, note in ipairs(cluster.notes) do
      note.issue = M.issue_id(note)
      issues[note.issue] = true
      if note.mission then missions[note.mission] = true end
    end
    cluster.issues, cluster.missions = {}, {}
    for id in pairs(issues) do cluster.issues[#cluster.issues+1] = id end
    for name in pairs(missions) do cluster.missions[#cluster.missions+1] = name end
    table.sort(cluster.issues)
    table.sort(cluster.missions)
    cluster.id = cluster.notes[#cluster.notes].issue
  end
  return clusters
end
M.clusters_of = clusters_of

-- Each session contributes once, weighted by its highest observed cost here.
-- Raw counts and summed telemetry still describe the entire cluster.
function M.rank(clusters, opts)
  opts = opts or {}
  local now = opts.now or host.now()
  for _, cluster in ipairs(clusters) do
    local nodes, sessions, newest, cost, deltas = {}, {}, 0, 0, 0
    local measured = { tool_calls = 0, tool_errors = 0, retries = 0, steps = 0, tokens = 0 }
    for _, note in ipairs(cluster.notes) do
      nodes[note.node] = (nodes[note.node] or 0) + 1
      local facts = type(note.measured) == "table" and note.measured or {}
      for key in pairs(measured) do measured[key] = measured[key] + (facts[key] or 0) end
      -- Older peers included their claimed delta in cost. Use only the counters.
      local observed = measured_cost(facts)
      sessions[note.session] = math.max(sessions[note.session] or 0, observed)
      if note.at > newest then newest = note.at end
      cost = cost + observed
      deltas = deltas + (note.delta or 0)
    end
    local names, sessions_list = {}, {}
    for name in pairs(nodes) do names[#names + 1] = name end
    local rank_cost = 0
    for session, peak in pairs(sessions) do
      sessions_list[#sessions_list + 1] = session
      rank_cost = rank_cost + peak
    end
    table.sort(names)
    table.sort(sessions_list)
    local age_days = math.max(0, (now - newest) / 86400)
    local recency = 1 + 1 / (1 + age_days / 7)
    cluster.nodes = names
    cluster.sessions = sessions_list
    cluster.count = #cluster.notes
    cluster.cost = cost
    cluster.delta = deltas
    cluster.newest = newest
    cluster.age_days = age_days
    cluster.recency = recency
    cluster.rank_cost = rank_cost
    cluster.measured = measured
    cluster.models = M.models_of(cluster.notes)
    cluster.score = (#sessions_list + rank_cost) * recency
  end
  table.sort(clusters, function(a, b)
    if math.abs(a.score - b.score) > 1e-9 then return a.score > b.score end
    if a.newest ~= b.newest then return a.newest > b.newest end
    return a.id < b.id
  end)
  return clusters
end

-- --------------------------------------------------------------------------- fixed markers

local function read_json(path)
  local text = host.read_file(path)
  if not text or text == "" then return nil end
  local ok, value = pcall(json.decode, text)
  if not ok or type(value) ~= "table" then return nil, "unreadable" end
  return value
end

-- Every marker, keyed by cluster id. A corrupt store is named, never replaced by an empty one in
-- silence: "no cluster has been fixed" and "the file is broken" are different answers.
function M.fixed(opts)
  opts = opts or {}
  local store, problem = read_json(M.fixed_path())
  if store == nil then return {}, problem end
  if type(store.clusters) ~= "table" then return {}, "store_corrupt" end
  return store.clusters, store.error
end

local function write_fixed(store)
  host.write_file(M.state_dir() .. "/.keep", "")
  return host.write_file(M.fixed_path(), json.encode({ version = M.SCHEMA, clusters = store })) and true or false
end

-- The commit's own time, so a node that cannot see the repository still compares against the fix.
-- A sha that does not parse is refused before anything is run; a repository that cannot answer is
-- reported as `at_source = "marked_at"` rather than silently treated as "the fix time".
function M.commit_time(sha)
  if type(sha) ~= "string" or not sha:match("^%x%x%x%x%x%x%x%x+$") then return nil, "invalid_sha" end
  local root = host.getenv("WASM_AGENT_LUA_ROOT") or ""
  local ok, raw = pcall(host.exec, "git show -s --format=%ct " .. sha, root, 60)
  if not ok then return nil, "git_unavailable" end
  local value = type(raw) == "string" and json.decode(raw) or raw
  if type(value) ~= "table" or tonumber(value.code) ~= 0 then return nil, "commit_not_found" end
  local at = tonumber(trim(value.stdout or ""))
  if not at then return nil, "commit_time_unreadable" end
  return at
end

function M.mark_fixed(cluster, sha, opts)
  opts = opts or {}
  if type(cluster) ~= "string" or cluster == "" then return nil, "missing_cluster" end
  if type(sha) ~= "string" or sha == "" then return nil, "missing_sha" end
  if opts.mission and (not opts.mission:match("^[%w][%w._%-]*$") or #opts.mission > 120
    or M.redact(opts.mission) ~= opts.mission) then return nil, "invalid_mission" end
  local at, problem = M.commit_time(sha)
  local source = "commit"
  if not at then
    if problem ~= "invalid_sha" and problem ~= "commit_not_found" then
      -- No repository here to ask: the mark time is the honest bound, and the report says so.
      at, source = host.now(), "marked_at"
    else
      return nil, problem
    end
  end
  local clusters, problem = M.fixed()
  if problem then return nil, problem end
  local store = {clusters = clusters}
  store.clusters[cluster] = { cluster = cluster, sha = sha, at = at, at_source = source,
    marked_at = host.now(), node = opts.node or node_name(), note = cap(M.redact(opts.note or ""), 200),
    mission = opts.mission, exact = #cluster == 18 and cluster:match("^T%-%x+$") ~= nil }
  if not write_fixed(store.clusters) then return nil, "store_write_failed" end
  return store.clusters[cluster]
end

function M.unmark_fixed(cluster)
  local store = read_json(M.fixed_path()) or { clusters = {} }
  if type(store.clusters) ~= "table" or not store.clusters[cluster] then return nil, "not_marked" end
  store.clusters[cluster] = nil
  if not write_fixed(store.clusters) then return nil, "store_write_failed" end
  return true
end

-- Was this cluster's problem seen after its fix? The answer is the count of notes newer than the
-- commit, so "quiet" is a measurement, not an absence.
function M.status(cluster, markers, now, partial)
  markers = markers or {}
  local marker = markers[cluster.id] or markers[cluster.legacy_id]
  if not marker then return { state = "unfixed" } end
  local after, newest = 0, 0
  for _, note in ipairs(cluster.notes) do
    if (not marker.exact or note.issue == marker.cluster) and note.at > (marker.at or 0) then
      after = after + 1
      if note.at > newest then newest = note.at end
    end
  end
  local days = math.max(0, ((now or host.now()) - (marker.at or 0)) / 86400)
  if after > 0 then
    return { state = "still_hurting", after = after, sha = marker.sha, at = marker.at,
      at_source = marker.at_source, days = days, newest = newest }
  end
  return { state = partial and "partial" or (marker.exact and "not_seen_in_window" or "quiet"),
    after = 0, sha = marker.sha, at = marker.at,
    at_source = marker.at_source, days = days, newest = newest }
end

-- A fix may have no visible cluster at all. Report every registered issue
-- independently of --top, and never infer quiet from an incomplete page.
function M.recurrence(notes, markers, partial)
  local fixes = {}
  for id, marker in pairs(markers) do
    if marker.exact then
      fixes[id] = {sha = marker.sha, mission = marker.mission, after = 0, at = marker.at,
        at_source = marker.at_source, status = partial and "partial" or "not_seen_in_window"}
    end
  end
  for _, note in ipairs(notes) do
    local fix = fixes[note.issue]
    if fix and note.at > fix.at then
      fix.after, fix.status = fix.after + 1, "still_hurting"
    end
  end
  return fixes
end

local function fix_lines(fixes)
  local lines = {}
  for id, fix in pairs(fixes or {}) do
    lines[#lines+1] = string.format("%s %s%s: %s (%d after fix on this page)", id, fix.sha:sub(1,12),
      fix.mission and (" mission " .. fix.mission) or "", fix.status, fix.after)
  end
  table.sort(lines)
  return lines
end

-- --------------------------------------------------------------------------- peers

-- Peers answer their own notes. This is the read-only capability a master's `wa turns` calls on every
-- node it can see, so the queue is the fleet's and not the stopping-point's. Answering is the same
-- normalization the local run uses, redaction included: a peer never hands over a transcript, only the
-- notes it derived from one.
function M.serve(args)
  args = args or {}
  local since, problem = M.parse_since(args.since, host.now())
  if problem then return { error = problem, schema = M.SCHEMA } end
  local notes, capped = M.notes({ since = since, limit = args.limit, since_text = args.since, cursor = args.cursor })
  if not notes then return { error = capped, schema = M.SCHEMA } end
  return { schema = M.SCHEMA, node = node_name(), collected_at = host.now(), count = #notes, notes = notes, capped = capped }
end

local function node_list(opts)
  local ok, nodes = pcall(dofile, "lua/core/nodes.lua")
  if not ok or type(nodes) ~= "table" then return {}, "nodes_unavailable" end
  local ran, rows = pcall(nodes.list, { cached = true })
  if not ran or type(rows) ~= "table" then return {}, "nodes_unavailable" end
  local out = {}
  for _, node in ipairs(rows) do
    if not node.local_node and node.online ~= false then out[#out + 1] = node end
  end
  return out, nil
end

-- Every peer that answers, and every peer that does not - by name, because a fleet report that
-- silently covers one node is a report about that node only.
function M.peer_notes(opts)
  opts = opts or {}
  local nodes, problem = node_list(opts)
  if problem then return {}, { { node = "peers", error = problem } } end
  local wanted = opts.nodes
  local nodeslib = dofile("lua/core/nodes.lua")
  local notes, failures = {}, {}
  for _, node in ipairs(nodes) do
    local name = tostring(node.name or node.node_id or "")
    if not wanted or wanted[name] then
      local ok, answer = pcall(nodeslib.remote_call, node.node_id or name, "turns",
        { since = opts.since_text, limit = opts.limit, schema = M.SCHEMA })
      if ok and type(answer) == "table" and type(answer.notes) == "table" then
        if answer.capped then failures[#failures+1] = {node = name, error = "partial page; continue on peer",
          next_cursor = answer.capped.next_cursor} end
        for _, note in ipairs(answer.notes) do
          if type(note) == "table" then
            -- Older peers included raw titles. Only accept the observation
            -- fields we publish, never an arbitrary peer envelope.
            local observation = { node = name, model = model_name(note.model),
              session = tostring(note.session or ""), message = tostring(note.message or ""),
              seq = tonumber(note.seq) or 0, at = tonumber(note.at) or 0, delta = tonumber(note.delta) or 0,
              quote_field = note.quote_field == "hurt" and "hurt" or "focus", measured = {} }
            for _, k in ipairs({"steps", "tool_errors", "tool_calls", "retries", "tokens"}) do
              observation.measured[k] = tonumber(type(note.measured)=="table" and note.measured[k] or nil) or 0
            end
            for _, k in ipairs({"hurt", "buys", "focus", "tool", "reported_cost", "mission", "quote"}) do
              if note[k] then observation[k] = cap(M.redact(note[k]), M.MAX_FIELD) end
            end
            observation.cost = measured_cost(observation.measured)
            observation.issue = M.issue_id(observation)
            notes[#notes + 1] = observation
          end
        end
      else
        failures[#failures + 1] = { node = name,
          error = tostring(type(answer) == "table" and answer.error or answer) }
      end
    end
  end
  return notes, failures
end

-- --------------------------------------------------------------------------- report

local function plural(count, word) return tostring(count) .. " " .. word .. (count == 1 and "" or "s") end

local function when(at) return os.date("%Y-%m-%d %H:%M", math.floor(tonumber(at) or 0)) end
M.when = when

function M.model_lines(models)
  local lines = {}
  for _, m in ipairs(models or {}) do
    lines[#lines + 1] = string.format("  %s: %s, %d quiet, %s", m.model, plural(m.notes, "note"), m.quiet, plural(m.sessions, "session"))
  end
  return lines
end

local function brief(cluster, status)
  local listed, seen = {}, {}
  for _, token in ipairs(cluster.named or {}) do
    if not seen[token] then seen[token] = true; listed[#listed + 1] = token end
  end
  for _, token in ipairs(cluster.files or {}) do
    if not seen[token] then seen[token] = true; listed[#listed + 1] = token end
  end
  table.sort(listed)
  local named = #listed > 0 and table.concat(listed, ", ") or "(no tool, error or path named)"
  -- The anchor is the thing the acceptance line can address: the signal these notes name most often,
  -- and where two are named equally often, the more specific one - a path before a snake identifier
  -- before a bare tool word. Without the specificity tie-break a cluster about `scripts/fast.sh` was
  -- summed up as "no note naming `read`", which is true of every note in the fleet.
  local frequencies = {}
  for _, signals in ipairs(M.note_signals(cluster.notes)) do
    local seen = {}
    for _, token in ipairs(signals.named) do seen[token] = true end
    for _, token in ipairs(signals.files) do seen[token] = true end
    for token in pairs(seen) do frequencies[token] = (frequencies[token] or 0) + 1 end
  end
  local function specificity(token)
    if token:find("/", 1, true) or token:match("%.%a+$") then return 2 end
    if token:find("_", 1, true) then return 1 end
    return 0
  end
  local anchor = nil
  for token in pairs(frequencies) do
    if not anchor then
      anchor = token
    else
      local mine, theirs = frequencies[token], frequencies[anchor]
      if mine > theirs or (mine == theirs and specificity(token) > specificity(anchor))
        or (mine == theirs and specificity(token) == specificity(anchor) and token < anchor) then
        anchor = token
      end
    end
  end
  anchor = anchor or cluster.signals[1] or "the symptom"
  local evidence = {}
  for index = #cluster.notes, math.max(1, #cluster.notes - 2), -1 do
    local note = cluster.notes[index]
    evidence[#evidence + 1] = string.format("%s#%s %s %s: %s", note.node, note.session:sub(1, 8),
      when(note.at), model_name(note.model), note.quote)
  end
  local acceptance = string.format(
    "no note whose focus names `%s` after the fix commit for %d days, and the notes already in this cluster re-read as old",
    anchor, M.QUIET_DAYS)
  if status.state == "still_hurting" then
    acceptance = string.format("the %d note(s) after %s stop recurring: no note whose focus names `%s` in the next %d days",
      status.after, string.sub(status.sha or "?", 1, 8), anchor, M.QUIET_DAYS)
  end
  return {
    named = named,
    problem = string.format("%d note(s) from %d session(s) on %s (cost %d, ranked cost %d, claimed delta %d, newest %s)",
      cluster.count, #cluster.sessions, table.concat(cluster.nodes, ","), cluster.cost, cluster.rank_cost,
      cluster.delta, when(cluster.newest)),
    evidence = table.concat(evidence, " | "),
    acceptance = acceptance,
  }
end

local function status_line(status)
  if status.state == "unfixed" then return "unfixed" end
  if status.state == "partial" then return "partial page; no recurrence seen on this page" end
  if status.state == "not_seen_in_window" then return "not seen after fix in this window" end
  local sha = string.sub(tostring(status.sha or "?"), 1, 8)
  if status.state == "still_hurting" then
    return string.format("still hurting: %d note(s) after %s (%.1f days since the fix)", status.after, sha, status.days)
  end
  return string.format("quiet since %s (%.1f days)", sha, status.days)
end
M.status_line = status_line

-- The report, as lines. One block per cluster: what it is, who hit it, what it names, whether it is
-- fixed, and the brief a session can start from.
function M.report(opts)
  opts = opts or {}
  local markers = opts.markers or {}
  local now = opts.now or host.now()
  -- A report IS a ranking, so it ranks: a caller that hands over freshly grouped clusters (as the tests
  -- and any future reader do) gets the same numbers the command prints, instead of nils where the
  -- scores should be. `M.rank` is idempotent - it recomputes each cluster's count and cost from its own
  -- notes - so ranking an already-ranked set changes nothing.
  local clusters = M.rank(opts.clusters or {}, { now = now })
  local lines = {}
  local header = string.format("turn feed: %s from %s, %s%s", plural(opts.note_count or 0, "note"),
    plural(#(opts.nodes or {}), "node"), plural(#clusters, "cluster"),
    opts.since_text and (" (since " .. opts.since_text .. ")") or " (all time)")
  lines[#lines + 1] = header
  for _, line in ipairs(fix_lines(opts.fixes)) do lines[#lines+1] = "  " .. line end
  for _, failure in ipairs(opts.failures or {}) do
    if failure.next_cursor then
      lines[#lines+1] = string.format("  peer %s: partial page; continue there with --cursor %s", failure.node, failure.next_cursor)
    else
      lines[#lines+1] = string.format("  peer %s: not collected (%s)", failure.node, failure.error)
    end
  end
  -- What this report does NOT show is said under the header, in words: a count that silently covers part
  -- of the window reads as the whole window.
  if type(opts.capped) == "table" then
    lines[#lines + 1] = string.format("  capped: the newest %d of %d turn notes in this window are read;"
      .. " the older ones are left out",
      tonumber(opts.capped.limit) or 0, tonumber(opts.capped.total) or 0)
    if opts.capped.next_cursor then lines[#lines+1] = "  next local page: --no-peers --cursor " .. opts.capped.next_cursor end
  end
  local quiet_count = tonumber(opts.quiet_count) or 0
  if quiet_count > 0 then
    lines[#lines + 1] = string.format("  quiet: %s said nothing hurt and %s not ranked",
      plural(quiet_count, "note"), quiet_count == 1 and "is" or "are")
  end
  for _, line in ipairs(M.model_lines(opts.models)) do lines[#lines + 1] = line end
  if #clusters == 0 then
    lines[#lines + 1] = "  no <turn> note matches: nothing to rank"
    return lines
  end
  local shown = math.min(#clusters, tonumber(opts.top) or 10)
  for index = 1, shown do
    local cluster = clusters[index]
    local status = M.status(cluster, markers, now, opts.partial or opts.capped)
    local block = brief(cluster, status)
    lines[#lines + 1] = ""
    lines[#lines + 1] = string.format("%2d. %s  count %d  nodes %s  cost %d  score %.1f", index, cluster.id,
      cluster.count, table.concat(cluster.nodes, ","), cluster.cost, cluster.score)
    local latest = cluster.notes[#cluster.notes]
    -- Not wrapped in quotes: the model's own words often contain a quotation, and a line that ends in
    -- two sets of marks reads as a malformed quote rather than as one remark.
    lines[#lines + 1] = "    " .. (latest.quote_field or "focus") .. ": " .. latest.quote
    if #cluster.missions > 0 then lines[#lines+1] = "    missions: " .. table.concat(cluster.missions, ", ") end
    lines[#lines + 1] = "    named: " .. block.named
    lines[#lines + 1] = "    status: " .. status_line(status)
    lines[#lines + 1] = "    brief:"
    lines[#lines + 1] = "      problem: " .. block.problem
    lines[#lines + 1] = "      evidence: " .. block.evidence
    lines[#lines + 1] = "      acceptance: " .. block.acceptance
  end
  if #clusters > shown then
    lines[#lines + 1] = ""
    lines[#lines + 1] = string.format("  (%d more cluster(s); --top %d lists them)", #clusters - shown, #clusters)
  end
  return lines
end

-- The digest: the same ranking as markdown, for a reader who was not at the terminal. It is written to
-- the node's own reports directory, never into a repository (`wa clean` and `.gitignore` both know the
-- home), and it carries the same redacted text the terminal shows - the digest is not a second,
-- less careful surface.
function M.digest(opts)
  opts = opts or {}
  local markers = opts.markers or {}
  local now = opts.now or host.now()
  local clusters = M.rank(opts.clusters or {}, { now = now })
  local day = os.date("%Y-%m-%d", math.floor(now))
  local out = { "# Turn feed - " .. day, "" }
  out[#out + 1] = string.format("%s from %s, %s%s.", plural(opts.note_count or 0, "note"),
    plural(#(opts.nodes or {}), "node"), plural(#clusters, "cluster"),
    opts.since_text and (" since " .. opts.since_text) or " (all time)")
  out[#out + 1] = ""
  if opts.capped then
    out[#out+1] = string.format("Partial local page: %d of %d. Next: `--no-peers --cursor %s`.",
      opts.capped.limit, opts.capped.total, opts.capped.next_cursor or "")
  end
  out[#out + 1] = "Notes are the model's own `<turn>` retrospectives, redacted at collection: quoted third-party"
  out[#out + 1] = "text, addresses, numbers and connector payloads are stripped before they reach this file."
  out[#out + 1] = ""
  for _, line in ipairs(M.model_lines(opts.models)) do out[#out + 1] = "-" .. line end
  for _, line in ipairs(fix_lines(opts.fixes)) do out[#out+1] = "- " .. line end
  for _, failure in ipairs(opts.failures or {}) do
    out[#out+1] = "- Incomplete peer: " .. failure.node .. (failure.next_cursor and ("; cursor " .. failure.next_cursor) or "")
  end
  out[#out + 1] = ""
  if #clusters == 0 then
    out[#out + 1] = "No `<turn>` note matched, so there is nothing to rank."
  end
  for index, cluster in ipairs(clusters) do
    local status = M.status(cluster, markers, now, opts.partial or opts.capped)
    local block = brief(cluster, status)
    out[#out + 1] = string.format("## %d. %s - %s, cost %d, score %.1f", index, cluster.id,
      plural(cluster.count, "note"), cluster.cost, cluster.score)
    out[#out + 1] = ""
    out[#out + 1] = "- **nodes**: " .. table.concat(cluster.nodes, ", ")
    if #cluster.missions > 0 then out[#out+1] = "- **missions**: " .. table.concat(cluster.missions, ", ") end
    out[#out + 1] = "- **named**: " .. block.named
    out[#out + 1] = "- **status**: " .. status_line(status)
    local latest = cluster.notes[#cluster.notes]
    out[#out + 1] = "- **" .. (latest.quote_field or "focus") .. "**: " .. latest.quote
    out[#out + 1] = ""
    out[#out + 1] = "```"
    out[#out + 1] = "problem: " .. block.problem
    out[#out + 1] = "evidence: " .. block.evidence
    out[#out + 1] = "acceptance: " .. block.acceptance
    out[#out + 1] = "```"
    out[#out + 1] = ""
  end
  local path = M.reports_dir() .. "/turns-" .. day .. ".md"
  host.write_file(M.reports_dir() .. "/.keep", "")
  local written = host.write_file(path, table.concat(out, "\n") .. "\n")
  return path, written and true or false
end

return M
