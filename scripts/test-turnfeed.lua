-- Turn feed: the model's own `<turn>` notes, collected, grouped, ranked, and kept private.
--
-- Why this test exists. `wa turns` turns transcripts into a queue, which means every one of its steps
-- can be wrong in a way that looks right: a note read out of a sentence that merely mentions the tag, a
-- group that merged two different problems, a rank that ignores cost or recency, a "fixed" that never
-- asks whether the problem came back, and - the one that matters most - a digest that quotes somebody
-- else's WhatsApp message. Each of those is a check below, on fixtures written here, with no node, no
-- provider and no network: the peer half is exercised by replacing `dofile` for `nodes.lua` only, so the
-- capability is tested as the capability (a table of notes) rather than as an HTTP call.
--
-- The fixtures are rows in this row's own scratch ledger (`WASM_AGENT_HOME`), the same way
-- `scripts/test-harness-evaluator-privacy.lua` builds its own.
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()
local core = dofile("lua/core/turnfeed.lua")
local cli = dofile("lua/core/turnfeed_cli.lua")

local checks = 0
local function check(value, label)
  checks = checks + 1
  if not value then error("TURN FEED CHECK FAILED: " .. label) end
end
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then
    error(string.format("TURN FEED CHECK FAILED: %s\n  expected: %s\n  actual:   %s", label,
      tostring(expected), tostring(actual)))
  end
end
local function contains(haystack, needle, label)
  checks = checks + 1
  if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
    error("TURN FEED CHECK FAILED: " .. label .. " (looked for " .. tostring(needle) .. ")")
  end
end
local function absent(haystack, needle, label)
  checks = checks + 1
  if type(haystack) == "string" and haystack:find(needle, 1, true) then
    error("TURN FEED CHECK FAILED: " .. label .. " (found " .. tostring(needle) .. ")")
  end
end

local function exec(statement, params)
  local ok, raw = pcall(host.sql_exec, statement, json.encode(params or {}))
  if not ok then error("fixture insert failed: " .. tostring(raw) .. "\n" .. statement) end
  return raw
end

local HOME = host.getenv("WASM_AGENT_HOME") or ""
check(HOME ~= "", "the row runs with a scratch home")

-- --------------------------------------------------------------------------- fixtures
--
-- Four sessions on this node, one peer answered by a stub. The notes are shapes this fleet's models
-- actually wrote: `**what hurt** —`, `- **what hurt** -`, `**focus:**`, and one that says nothing hurt.
local MARK = "pf" .. tostring(math.floor(host.now()))
local session_ids = {}
local function session(id, title, at)
  session_ids[#session_ids + 1] = id
  exec([[INSERT INTO sessions(id,route_id,objective,started_at,user_id,node_id,mode,title)
    VALUES(?,?,?,?,?,?,?,?)]], { id, "", "fixture", at, "master", "fixture-node", "default", title })
end

local seq_of = {}
local function message(sid, role, content, at, extra)
  extra = extra or {}
  seq_of[sid] = (seq_of[sid] or 0) + 1
  local seq = seq_of[sid]
  exec([[INSERT INTO messages(id,session_id,seq,role,content,tool_calls,tool_call_id,tool_name,tokens,ms,ok,trace,created_at)
    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)]],
    { sid .. "-" .. seq, sid, seq, role, content, "[]", "", extra.tool_name or "", extra.tokens or 0, 0,
      extra.ok == false and 0 or 1, extra.trace or "[]", at })
  return seq
end

local function user(sid, text, at) return message(sid, "user", text, at) end
local function tool(sid, name, at, ok)
  return message(sid, "tool", "{}", at, { tool_name = name, ok = ok ~= false })
end
local function assistant(sid, text, at, trace)
  local seq = message(sid, "assistant", text, at, { trace = trace or "[]" })
  -- Seed the actual journal as well as the measured message span. Simulate
  -- pre-model rows so the trace attribution fallback is exercised.
  local journal = dofile("lua/core/turn_journal.lua")
  local parsed = journal.split(text)
  if parsed.note then
    local id = assert(journal.record(parsed.note, {session_id=sid, message_id=sid .. "-" .. seq, block=parsed.block}))
    exec("UPDATE turn_notes SET at=? WHERE id=?", {at, id})
  end
  return seq
end

-- Two sessions that hit the SAME problem (an empty connector schema), one older, one newer.
local A = MARK .. "-a"
local B = MARK .. "-b"
-- One session that hit a different one (an edit near-miss).
local C = MARK .. "-c"
-- One session whose note is the "nothing hurt" one-liner.
local D = MARK .. "-d"
local DAY = 86400
local base = math.floor(host.now()) - 10 * DAY
session(A, "connector schemas", base)
session(B, "connector schemas again", base + 5 * DAY)
session(C, "edit near miss", base + 2 * DAY)
session(D, "quiet turn", base + 3 * DAY)

local MODEL = '{"model":"deepseek-v4.1-flash"}'

-- A: three tool calls, one failed - the connector problem cost a redo.
user(A, "why are the connector schemas empty", base + 10)
tool(A, "mcp_whatsapp_read", base + 20)
tool(A, "mcp_whatsapp_read", base + 21, false)
tool(A, "search_messages", base + 22)
assistant(A, table.concat({
  "The connector catalogue answered with empty schemas.",
  "",
  "<turn>",
  "**what hurt** — `mcp_whatsapp_read` came back with an empty schema, so the call was refused as",
  "`json_number_invalid` and I retried it with a guessed argument.",
  "**what it buys** — fewer steps: one call instead of three.",
  "**focus** — the connector catalogue should refuse an empty schema by name instead of serving it.",
  "</turn>",
}, "\n"), base + 30, MODEL)

-- B: the same problem, newer, more calls - this is what makes the group rank first.
user(B, "the whatsapp connector schema is empty again", base + 5 * DAY)
for _ = 1, 6 do tool(B, "mcp_whatsapp_read", base + 5 * DAY + 1, false) end
assistant(B, table.concat({
  "<turn>",
  "- **what hurt** - the `mcp_whatsapp_read` schema was empty again and every call failed.",
  "- **what it buys** - better context: the schema is one fact, not a guess.",
  "- **focus** - an empty connector schema must be refused by name (`empty_connector_schema`).",
  "</turn>",
}, "\n"), base + 5 * DAY + 20, json.encode({
  {kind='model_call', model='old-attempt', ok=false}, {kind='model_call', model='op-b'},
  {kind='tool', model='not-an-author'} }))

-- C: a different problem, high cost but only one note.
user(C, "the range edit was wrong", base + 2 * DAY)
for _ = 1, 3 do tool(C, "edit", base + 2 * DAY + 1, false) end
tool(C, "read", base + 2 * DAY + 2)
assistant(C, table.concat({
  "<turn>",
  "- **what hurt:** an inaccurate `read` range made the `edit` replace the wrong block, and two of the",
  "three retries were my own repair.",
  "- **what it buys:** fewer steps (5 → 2).",
  "**focus:** a range edit should echo the bytes it replaced.",
  "</turn>",
}, "\n"), base + 2 * DAY + 30, MODEL)

-- D: nothing hurt, one line, still a note (the section asks for exactly this shape).
user(D, "thanks", base + 3 * DAY)
assistant(D, "<turn>\nNothing hurt this turn; no harness change is owed.\n</turn>", base + 3 * DAY + 5, "[]")

-- --------------------------------------------------------------------------- 1. the note itself
local parse = core.parse
-- The reader and journal have one grammar. A display example or an interrupted reply is not a note.
do
  local journal = dofile('lua/core/turn_journal.lua')
  local block = '<turn>\n**what hurt** — missing cursor\n**what buys** — one read\n**focus** — return it\n</turn>'
  eq(parse(block).buys, 'one read', 'alternate benefit label is not swallowed by hurt')
  eq(journal.split(block).note.buys, 'one read', 'the live journal agrees with the feed')
  eq(journal.split(block).visible, block, 'feedback never changes the reply')
  eq(parse('```text\n' .. block .. '\n```'), nil, 'a code sample stays out of the queue')
  eq(parse('<turn>\nwhat hurt: interrupted'), nil, 'an unclosed block stays out of the queue')
  for _, text in ipairs({ 'none', 'No harness friction this turn.', 'No harness increment warranted.',
    'No new harness friction to report.', 'No harness friction worth incrementing.',
    'No harness friction requiring a change.', 'No additional harness friction observed this turn.',
    'No additional harness friction to increment.', 'No harness friction identified; nothing to increment.',
    'Nothing in wa got in my way this turn; nothing to report.', 'Nothing in the wa harness hurt this turn.',
    'Nothing new hurt this turn.', 'No harness friction identified this turn.',
    'Nothing in wa hurt this turn: one call sufficed.' }) do
    check(core.is_quiet(parse('<turn>' .. text .. '</turn>')), 'quiet: ' .. text)
  end
  for _, text in ipairs({ 'No harness friction except for a missed wake.', 'No friction, but stderr disappeared.',
    'Nothing in wa hurt this turn, apart from an old wake.', 'Nothing told me how to poll.',
    'Nothing in wa hurt this turn: one call gave a false success.',
    'None of the tools returned the handle.', 'Nothing hurt this turn; the report still lost a cursor.',
    'No harness friction identified. The backup wake repeated.' }) do
    check(not core.is_quiet({hurt=text}), 'retain qualified evidence: ' .. text)
  end
  check(not core.is_quiet({hurt='Nothing.', focus='Nothing blocks a second dispatch; deduplicate it.'}),
    'a specific proposal starting with nothing is still evidence')
end

local spellings = {
  ["**what hurt** — a\n**what it buys** — b\n**focus** — c"] = { "a", "b", "c" },
  ["- **what hurt** - a\n- **what it buys** - b\n- **focus** - c"] = { "a", "b", "c" },
  ["**what hurt:** a\n**what it buys:** b\n**focus:** c"] = { "a", "b", "c" },
  ["• what hurt — a\n• what it buys — b\n• focus — c"] = { "a", "b", "c" },
  ["1. **what hurt** — a\n2. **what it buys** — b\n3. **focus** — c"] = { "a", "b", "c" },
}
for body, expected in pairs(spellings) do
  local parsed = parse("<turn>\n" .. body .. "\n</turn>")
  check(parsed ~= nil, "a note is parsed: " .. body)
  if parsed then
    eq(parsed.hurt, expected[1], "what hurt is read out of " .. body)
    eq(parsed.buys, expected[2], "what it buys is read out of " .. body)
    eq(parsed.focus, expected[3], "focus is read out of " .. body)
  end
end
-- A sentence that MENTIONS the tag is not a note: no block, no note.
eq(parse("Every answer ends with a `<turn>` note, which is the point."), nil,
  "a message mentioning the tag in a sentence is not a note")
eq(parse("no tag at all"), nil, "a message without the tag is not a note")
eq(parse(nil), nil, "a missing content is not a note")
local one_liner = parse("<turn>\nNothing hurt this turn.\n</turn>")
check(one_liner ~= nil and one_liner.hurt == "Nothing hurt this turn.",
  "a closed one-line note is a note, with the sentence as what hurt")

-- --------------------------------------------------------------------------- 2. collection
local notes = core.notes({ node = "here" })
eq(#notes, 4, "every fixture note is collected, and only the notes")
local by_session = {}
for _, note in ipairs(notes) do by_session[note.session] = note end
check(by_session[A] ~= nil, "the first session's note is collected")
eq(by_session[A].node, "here", "a record carries the node it came from")
eq(by_session[A].model, "deepseek-v4.1-flash", "the model is read from the turn's trace")
eq(by_session[A].measured.tool_calls, 3, "the turn's tool calls are measured from the ledger")
eq(by_session[A].measured.tool_errors, 1, "the turn's failed tool calls are measured, not guessed")
eq(by_session[A].measured.steps, 1, "the turn's model calls are measured")
eq(by_session[B].model, 'op-b', 'the last answering model, not the first attempt or a tool')
eq(by_session[C].cost, 3, 'a hypothetical step saving is not measured cost')
eq(by_session[A].cost, 1, "one failed call is one unit of cost")
eq(by_session[B].cost, 6, "six failed calls are six, and the note states no delta")
eq(by_session[C].delta, 3, "a note's own `5 → 2` is read as 3 steps saved")

-- `--since` is a bound on the notes, and it is applied in SQL, not by trimming afterwards.
local since = core.parse_since("24h", host.now())
check(tonumber(since) ~= nil, "24h parses to an epoch")
eq(core.parse_since("all"), nil, "all time is no bound")
eq(select(2, core.parse_since("yesterday")), "invalid_since", "an unparseable window is refused by name")
local recent = core.notes({ since = math.floor(host.now()) - DAY, node = "here" })
eq(#recent, 0, "no fixture note is within the last day")
local older = core.notes({ since = base - DAY, node = "here" })
eq(#older, 4, "every fixture note is inside a window that starts before them")

-- --------------------------------------------------------------------------- 3. grouping
local clusters = core.clusters_of(notes)
eq(#clusters, 3, "four notes that describe three problems make three clusters")
local function cluster_with(token)
  for _, cluster in ipairs(clusters) do
    for _, name in ipairs(cluster.named) do
      if name == token then return cluster end
    end
  end
  return nil
end
local connector = cluster_with("mcp_whatsapp_read")
check(connector ~= nil, "the connector cluster names the tool its notes name")
eq(connector and #connector.notes, 2, "both connector notes are in it - the same problem, two sessions")
local editor = cluster_with("edit")
check(editor ~= nil, "the edit cluster names the tool its note names")
eq(editor and #editor.notes, 1, "the edit note is not merged into the connector cluster")
local quiet = nil
for _, cluster in ipairs(clusters) do
  for _, note in ipairs(cluster.notes) do if note.session == D then quiet = cluster end end
end
check(quiet ~= nil and quiet ~= connector and quiet ~= editor, "the one-line note is its own cluster")

-- The similarity rule, as the rule: a shared named signal plus a fifth of the weight joins; sole
-- agreement on half the words joins; a shared word alone does not.
local function pair(left, right)
  local built = core.clusters_of({
    { node = "n", session = "1", seq = 1, at = 1, hurt = left, buys = "", focus = "", cost = 0, measured = {}, quote = left },
    { node = "n", session = "2", seq = 1, at = 2, hurt = right, buys = "", focus = "", cost = 0, measured = {}, quote = right },
  })
  return #built
end
eq(pair("`mcp_whatsapp_read` answered an empty schema", "`mcp_whatsapp_read` served an empty schema again"),
  1, "two notes naming the same tool are one cluster")
eq(pair("the gate printed a skip with no reason", "an edit replaced the wrong block silently"),
  2, "two notes about different subsystems stay apart")
-- A bare file name that is the tail of exactly one path in the run IS that path: one problem, one
-- spelling of it.
local normalized = core.clusters_of({
  { node = "n", session = "1", seq = 1, at = 1, hurt = "`scripts/fast.sh` reported nothing useful",
    buys = "", focus = "", cost = 0, measured = {}, quote = "" },
  { node = "n", session = "2", seq = 1, at = 2, hurt = "`fast.sh` reported nothing useful again",
    buys = "", focus = "", cost = 0, measured = {}, quote = "" },
})
check(#normalized == 1, "a bare file name and its full path are one signal")
check(normalized[1] and normalized[1].files[1] == "scripts/fast.sh",
  "and the cluster is named by the full path")

-- --------------------------------------------------------------------------- 4. ranking
local ranked = core.rank(clusters, { now = base + 6 * DAY })
eq(ranked[1], connector, "the problem two sessions hit ranks above the one-observation ones")
local order = {}
for _, cluster in ipairs(ranked) do order[#order + 1] = cluster.id end
eq(#order, 3, "every cluster is ranked")
-- Replaying one session is not independent evidence. Even old peers with estimated
-- cost already included must not buy rank by writing down a larger estimate.
do
  local function note(s)
    return {node='here',session=s,at=100,cost=1000,delta=999,measured={tool_errors=1, retries=0, steps=1}}
  end
  local many = {id='repeats', notes={}}
  for _=1,40 do table.insert(many.notes,note('repeat')) end
  local pair = {id='two', notes={note('other'), note('another')}}
  local ranked_pair = core.rank({many,pair},{now=100})
  eq(ranked_pair[1], pair, 'two sessions beat forty copies in one')
  eq(many.count,40,'repetitions stay visible')
  eq(many.cost,40,'all measured costs stay visible')
  eq(many.score,4,'one session with one observed error, today')
  eq(pair.score,8,'linear in independent sessions')
  eq(many.models[1].model,'unknown','missing attribution stays unknown')
  eq(many.models[1].sessions,1,'per-model counts deduplicate sessions')
  local private = core.models_of({{session='s', model='private@example.com', hurt='none'}})
  eq(private[1].model,'unknown','model summaries never display a payload as an identity')
  eq(many.measured.tool_errors,40,'underlying telemetry remains auditable')
  eq(many.delta,39960,'claimed savings stay separate')
  many.notes[1].measured.tool_errors=3
  eq(core.rank({many},{now=100})[1].score,8,'peak within session, not first or last')
end
-- These fixture clusters have one observation per session.
for _, cluster in ipairs(ranked) do
  local age = (base + 6 * DAY - cluster.newest) / DAY
  local recency = 1 + 1 / (1 + age / 7)
  local expected = (#cluster.sessions + cluster.cost) * recency
  checks = checks + 1
  if math.abs(cluster.score - expected) > 1e-6 then
    error(string.format("TURN FEED CHECK FAILED: score is session evidence x recency (%s: %.6f vs %.6f)",
      cluster.id, cluster.score, expected))
  end
  eq(cluster.count, #cluster.notes, "count is the cluster's notes")
  eq(cluster.cost, (function() local total = 0; for _, n in ipairs(cluster.notes) do total = total + n.cost end; return total end)(),
    "cost is the sum of its notes' measured cost")
end
check(ranked[1].newest >= ranked[#ranked].newest, "a tie in score breaks towards the newer cluster")
-- Recency alone: the same one-note cluster scores higher when its note is newer.
local function score_at(age_days)
  local built = core.clusters_of({ { node = "n", session = "1", seq = 1, at = 1,
    hurt = "the gate skip had no reason", buys = "", focus = "", cost = 0, measured = {}, quote = "" } })
  local now = base + 6 * DAY
  built[1].notes[1].at = now - age_days * DAY
  return core.rank(built, { now = now })[1].score
end
check(score_at(0) > score_at(60), "recency is a factor: a note from today outranks the same note two months old")
check(score_at(0) > 1.9 and score_at(60) < 1.2, "and the weight is bounded (2.0 today, approaching 1.0 with age)")

-- --------------------------------------------------------------------------- 5. fixed / still hurting
--
-- The marker is two facts: which cluster, and the time of the commit that claims it. The comparison is
-- "are there notes newer than that time?", so a marker is written here with a chosen time instead of a
-- real commit era - the git half is checked separately, further down.
local function write_markers(entries)
  host.write_file(core.state_dir() .. "/.keep", "")
  check(host.write_file(core.fixed_path(), json.encode({ version = 1, clusters = entries })) ~= nil,
    "the marker store is written")
end

local connector_id = connector.id
local SHA = "0123456789abcdef0123456789abcdef01234567"
write_markers({})
eq(next(core.fixed()), nil, "an empty store names no cluster")

-- A marker OLDER than both connector notes: the problem came back.
write_markers({ [connector_id] = { cluster = connector_id, sha = SHA, at = base, at_source = "commit" } })
local markers = core.fixed()
check(markers[connector_id] ~= nil, "the marker is read back by id")
local ranked_again = core.rank(core.clusters_of(core.notes({ node = "here" })), { now = base + 6 * DAY })
local marked = nil
for _, cluster in ipairs(ranked_again) do if cluster.id == connector_id then marked = cluster end end
check(marked ~= nil, "the marked cluster is found again in a fresh run (its id is content-derived)")
local still = core.status(marked, markers, base + 6 * DAY)
eq(still.state, "still_hurting", "notes newer than the fix commit mean the problem is still hurting")
eq(still.after, 2, "and the count of notes after the fix is reported")
contains(core.status_line(still), "still hurting", "the report says so in words")
contains(core.status_line(still), string.sub(SHA, 1, 8), "the report names the commit")

-- A marker NEWER than every note: quiet since the fix.
write_markers({ [connector_id] = { cluster = connector_id, sha = SHA, at = base + 6 * DAY, at_source = "commit" } })
local quiet_status = core.status(marked, core.fixed(), base + 8 * DAY)
eq(quiet_status.state, "quiet", "a commit newer than every note means the cluster is quiet")
eq(quiet_status.after, 0, "with no note after it")
contains(core.status_line(quiet_status), "quiet since", "and the report says so in words")
contains(core.status_line(quiet_status), string.sub(SHA, 1, 8), "naming the commit")

-- An unmarked cluster is not "quiet": it is unmarked.
write_markers({})
eq(core.status(marked, core.fixed(), base).state, "unfixed", "a cluster nobody fixed is not reported as quiet")

-- The git half: a real commit in this checkout answers with ITS time, not the mark time.
local tree = host.getenv("WASM_AGENT_LUA_ROOT") or ""
local head = nil
if tree ~= "" then
  local ok, raw = pcall(host.exec, "git rev-parse HEAD", tree, 60)
  local answer = type(raw) == "string" and json.decode(raw) or raw
  if ok and type(answer) == "table" and tonumber(answer.code) == 0 then
    head = (answer.stdout or ""):gsub("%s+$", "")
  end
end
check(head ~= nil, "the row can read this checkout's HEAD (a runner without git skips only this part)")
if head then
  local at = core.commit_time(head)
  check(at ~= nil, "HEAD has a committer time")
  local marker = core.mark_fixed(connector_id, head, { note = "connector schema fixed", mission = "feedback" })
  check(marker ~= nil, "a cluster can be marked fixed with a real commit")
  eq(marker and marker.at_source, "commit", "and the time recorded is the commit's, not the mark time")
  eq(marker and marker.at, at, "the exact committer time")
  eq(marker and marker.sha, head, "the marker carries the commit")
  check(core.fixed()[connector_id] ~= nil, "the marker persists to the store")
  eq(core.fixed()[connector_id].mission, "feedback", "the mission persists with the fix commit")
  eq(core.unmark_fixed(connector_id), true, "a marker can be taken back")
  eq(core.fixed()[connector_id], nil, "and is gone from the store")
end
eq(select(2, core.commit_time("not-a-sha")), "invalid_sha", "a sha that does not parse is refused by name")

-- --------------------------------------------------------------------------- 6. privacy
--
-- The rule the digest cannot break: a note that quotes a person's message must reach the report with the
-- message gone and the model's own remark kept. The fixture is a WhatsApp-shaped quotation with a phone
-- number, an address and a long body - the three things that arrive through a connector.
local P = MARK .. "-p"
session(P, "whatsapp quote", base + DAY)
local SECRET_BODY = "Oi Victor, o boleto vence amanha, segue o comprovante anexo"
user(P, "read the last message", base + DAY + 5)
tool(P, "mcp_whatsapp_read", base + DAY + 6)
assistant(P, table.concat({
  "<turn>",
  "**what hurt** — `mcp_whatsapp_read` answered the chat as +55 11 98765-4321 with \"" .. SECRET_BODY .. "\"",
  "and the schema for `mcp_whatsapp_send` was empty, so the reply path needed two probes.",
  "**what it buys** — one call instead of two.",
  "**focus** — the connector schema should be served before a chat is read (contact victor@example.com).",
  "</turn>",
}, "\n"), base + DAY + 20, MODEL)

local private_notes = core.notes({ node = "here" })
local privacy_note = nil
for _, note in ipairs(private_notes) do if note.session == P then privacy_note = note end end
check(privacy_note ~= nil, "the note that quotes a chat is collected")
local as_json = json.encode(privacy_note)
absent(as_json, "boleto", "a quoted chat body never survives collection")
absent(as_json, "98765", "a phone number never survives collection")
absent(as_json, "victor@example.com", "an address never survives collection")
contains(privacy_note.focus, "<email>", "the address is replaced, not dropped silently")
contains(privacy_note.hurt, "mcp_whatsapp_read", "the model's own words about the tool are kept")
contains(privacy_note.hurt, "schema", "and its description of the harness cost")
contains(privacy_note.hurt, "<phone>", "the number is replaced, not left in place")

-- The same text through every surface this feature has: the report, the digest file, and a peer answer.
local report_text = table.concat(core.report({ clusters = core.clusters_of(private_notes),
  note_count = #private_notes, nodes = { "here" }, top = 99 }), "\n")
absent(report_text, "boleto", "the terminal report does not print a quoted chat body")
absent(report_text, "98765", "the terminal report does not print a phone number")
local digest_path, digest_written = core.digest({ clusters = core.clusters_of(private_notes),
  note_count = #private_notes, nodes = { "here" } })
check(digest_written, "the digest is written")
check(digest_path:sub(1, #HOME) == HOME, "the digest lands inside this node's home, never a repository")
local digest_text = host.read_file(digest_path) or ""
contains(digest_text, "Turn feed", "the digest is the turn feed's")
absent(digest_text, "boleto", "the digest does not print a quoted chat body")
absent(digest_text, "98765", "the digest does not print a phone number")
absent(digest_text, "victor@example.com", "the digest does not print an address")
local peer_answer = json.encode(core.serve({ since = "30d" }))
absent(peer_answer, "boleto", "the peer answer carries no quoted chat body either")
absent(peer_answer, "98765", "the peer answer carries no phone number")
contains(peer_answer, "mcp_whatsapp_read", "but it does carry the model's words about the tool")

-- A date and a clock time in the model's own sentence are not phone numbers.
local kept = core.redact("at 2026-11-13 20:22 the timer fired")
contains(kept, "2026-11-13 20:22", "a date and a time are not mistaken for a number")

-- Each rule, on its own shape: the list of rules is documentation, so it is checked against the code.
eq(#core.PRIVACY_RULES, 7, "seven privacy rules, each named")
local jid = core.redact("jid: 5511987654321@s.whatsapp.net asked twice")
absent(jid, "5511987654321", "a chat id in a payload field is stripped")
local field = core.redact("Subject: the invoice for the house")
absent(field, "the invoice for the house", "a mail subject field is stripped")
local json_body = core.redact('{"chat":"x","text":"a message body that is quite long indeed"}')
absent(json_body, "a message body", "a message body in a JSON field is stripped")
local secret = core.redact("the key was sk-live-abcdef0123456789 and the Bearer abcdefgh12345 was sent")
absent(secret, "sk-live-abcdef0123456789", "an api key is stripped")
absent(secret, "abcdefgh12345", "a bearer token is stripped")
local notice = core.redact("[Sentinel notice] deploy finished at 20:22 on wa-desktop")
absent(notice, "deploy finished", "a sentinel notice body is stripped")

-- --------------------------------------------------------------------------- 7. the peer half
--
-- `nodes.lua` is replaced for this section only, so the collection is tested as the capability it is:
-- a table of notes from another node, and a peer that does not answer named rather than skipped.
local real_dofile = dofile
local peer_notes = {
  { schema = 1, node = "peer-one", session = "peer-session-1", title = "private title", message = "m", seq = 1, at = base + 4 * DAY,
    hurt = "`mcp_whatsapp_read` served an empty schema and the call was refused",
    buys = "", focus = "refuse an empty connector schema by name", quote = "refuse an empty connector schema by name",
    quote_field = "focus", cost = 2, delta = 0, measured = {} },
}
local asked = {}
local stub = {
  node_name = function() return "here" end,
  list = function() return {
    { id = "local", node_id = "local", name = "here", local_node = true, online = true },
    { id = "peer-1", node_id = "peer-1", name = "peer-one", online = true },
    { id = "peer-2", node_id = "peer-2", name = "peer-two", online = true },
    { id = "peer-3", node_id = "peer-3", name = "peer-three", online = false },
  } end,
  remote_call = function(node_id, capability, args)
    asked[#asked + 1] = { node = node_id, capability = capability, args = args }
    if node_id == "peer-1" then return { schema = 1, node = "peer-one", notes = peer_notes } end
    return { error = "peer_unreachable" }
  end,
}
dofile = function(path, ...)
  if type(path) == "string" and path:find("nodes.lua", 1, true) then return stub end
  return real_dofile(path, ...)
end
local collected, failures = core.peer_notes({ since_text = "30d" })
absent(json.encode(collected), "private title", "an older peer cannot export a raw session title")
dofile = real_dofile
eq(#asked, 2, "every ONLINE peer is asked, and the offline one is not")
eq(asked[1].capability, "turns", "the capability asked for is `turns`")
eq(#collected, 1, "the peer's notes are collected")
eq(collected[1].node, "peer-one", "a peer note keeps the node that answered it")
eq(#failures, 1, "a peer that does not answer is reported")
eq(failures[1].node, "peer-two", "by name")
eq(failures[1].error, "peer_unreachable", "with its own reason")

-- The fleet's queue is one queue: a peer note about the same problem joins this node's cluster.
local fleet = core.notes({ node = "here" })
for _, note in ipairs(collected) do fleet[#fleet + 1] = note end
local fleet_clusters = core.rank(core.clusters_of(fleet), {})
local fleet_connector = nil
for _, cluster in ipairs(fleet_clusters) do
  for _, note in ipairs(cluster.notes) do
    if note.node == "peer-one" then fleet_connector = cluster end
  end
end
check(fleet_connector ~= nil, "the peer's note is in a cluster")
eq(fleet_connector and #fleet_connector.nodes, 2, "and that cluster spans both nodes")

-- --------------------------------------------------------------------------- 8. the command
local real_print = print
local printed = {}
print = function(line) printed[#printed + 1] = tostring(line) end
local code = cli.run({ "turns", "--no-peers", "--top", "3" })
print = real_print
eq(code, 0, "`wa turns` answers with 0")
local text = table.concat(printed, "\n")
contains(text, "turn feed:", "it prints one header line")
contains(text, "brief:", "a cluster prints a brief")
contains(text, "acceptance:", "the brief has an acceptance line")
contains(text, "problem:", "the brief has a problem line")
contains(text, "evidence:", "the brief has an evidence line")
contains(text, "op-b: 1 note, 0 quiet, 1 session", "text reports per-model coverage")
contains(text, "digest:", "and names the digest it wrote")
absent(text, "boleto", "the command's own output is redacted too")

printed = {}
print = function(line) printed[#printed + 1] = tostring(line) end
code = cli.run({ "turns", "--no-peers", "--json", "--no-digest" })
print = real_print
local machine = json.decode(table.concat(printed, "\n"))
check(machine ~= nil, "`wa turns --json` prints one JSON document")
eq(machine.schema, 1, "with its schema")
check(machine.notes >= 4, "and how many notes it read")
do
  local total, quiet, models = 0,0,{}
  for _, m in ipairs(machine.models) do
    total,quiet=total+m.notes,quiet+m.quiet
    models[m.model]=m
  end
  eq(total,machine.notes,'model summary accounts for every note even with top filtering')
  eq(quiet,machine.quiet,'model summary includes quiet notes')
  eq(models.unknown.quiet,1,'unknown authors are not borrowed from a previous turn')
  eq(models['op-b'].sessions,1,'model-specific session reach')
end
local where = nil
for _, record in ipairs(machine.clusters) do
  if record.count > 1 then where = record end
end
check(where ~= nil and where.count >= 2, "a cluster of more than one note is in the machine form")
do
  local lines = {}
  print = function(line) lines[#lines+1] = line end
  local rc = cli.run({"turns", "--no-peers", "--json", "--top", "1"})
  print = real_print
  eq(rc, 0, "JSON with default digest succeeds")
  local result = json.decode(table.concat(lines, "\n"))
  check(result and result.digest, "digest receipt inside one JSON document")
  eq(#result.clusters, 1, "--top limits clusters")
  eq(json.encode(result.models), json.encode(machine.models), "--top never truncates model evidence")
end
check(where.measured.tool_errors>=7,'JSON exposes observed errors')
check(#where.models>=2,'JSON ties independent model observations to the cluster')
check(where.rank_cost<=where.cost,'JSON exposes cost actually used in the score')
check(where and where.status == "unfixed", "an unmarked cluster says unfixed in the machine form")

eq(cli.run({ "turns", "fixed", connector_id }), 2, "marking fixed without a commit is refused")
eq(cli.run({ "turns", "nonsense" }), 2, "an unknown verb is refused by name")
eq(cli.run({ "turns", "--top", "1", "--no-peers", "--no-digest" }), 0, "a one-cluster report is still a report")
eq(cli.run({ "turns", "--since", "last tuesday", "--no-peers", "--no-digest" }), 2,
  "an unparseable window is refused by name")

-- ---- change/done-gate-trial, item 3: wa turns --gate measures the capture rate --------------------
-- Review r1, fix 2: this block used to RECOUNT the rows itself - a second implementation of the rule,
-- which can agree with a bug in the first. It now asserts what gate_stats ANSWERS, on a ledger this
-- row owns. The two facts the operator rule depends on, each pinned: the denominator is every
-- state-changing turn, and a turn that re-entered the gate is still ONE turn.
local gate_session = "gate-" .. MARK
exec("INSERT INTO sessions(id,user_id,node_id,title,created_at,updated_at) VALUES(?,?,?,?,?,?)",
  { gate_session, "master", "", "gate rate", host.now(), host.now() })
local function gate_event(payload)
  exec("INSERT INTO harness_events(id,session_id,run_id,span_id,kind,phase,at,payload) VALUES(?,?,?,?,?,?,?,?)",
    { host.uuid(), gate_session, "r1", "", "done_gate_unchecked", "end", host.now(), json.encode(payload) })
end
-- Two state-changing turns (one captured), one turn that did not change state, and one payload with
-- no changed_state field at all (unknown is not yes: it is in neither side).
gate_event({ changed_state = true, called_done_criteria = true })
gate_event({ changed_state = true, called_done_criteria = false })
gate_event({ changed_state = false, called_done_criteria = false })
gate_event({ called_done_criteria = false })
-- Review r1, fix 3: the event was renamed done_gate_unchecked -> done_gate_turn because it is written
-- for EVERY state-changing turn. A row written under the old name still counts: the fixture above uses
-- the OLD name on purpose, so this assertion fails the moment the reader stops accepting it.
local legacy_stats = core.gate_stats({})
check(legacy_stats.changed >= 2, "rows written under the old event name are still counted")

-- Review r2, item 2 nit: the old helper took a session id and ignored it - a scoped-looking call that
-- was a node-wide read. gate_stats IS node-wide by design (the rate is the node release's rate), so the
-- helper is gone and the two facts it was pretending to scope are asserted separately: the module's own
-- availability, and the fixture's contribution to the counts (2 changed, 1 captured, 50% when this
-- fixture is the only stamped build in the window).
local stats = core.gate_stats({})
check(stats.available == true, "gate_stats reports its own availability")
check(stats.changed == 2, "gate_stats counts the two state-changing turns: " .. tostring(stats.changed))
check(stats.called == 1, "and the one that called done_criteria: " .. tostring(stats.called))
eq(stats.percent, 50, "so the rate is exactly 50%, answered by the module, not recounted here")

-- The re-entered run: a run that re-entered the gate ten times wrote its one event ten times ONLY if
-- the latch is broken. note_turn latches on the state, so a second call answers false and writes
-- nothing - pinned here against the module itself.
local latch = { session_id = gate_session, effected = true, done_criteria_called = true }
check(dofile("lua/core/done_gate.lua").note_turn(latch, { run_id = "r1" }) == true, "the first note_turn writes")
check(dofile("lua/core/done_gate.lua").note_turn(latch, { run_id = "r1" }) == false, "and the second is latched away")
local after = core.gate_stats({})
check(after.changed == 3 and after.called == 2, "so one more turn is counted, not two: "
  .. tostring(after.changed) .. "/" .. tostring(after.called))

-- Review r1, fix 5: the window is "this RELEASE", so the event carries the build and the reader takes
-- a 12-character prefix of it. Three shapes, each one a way a build filter can lie:
--   * a stamped turn matches on its prefix (and the payload holds the long sha);
--   * a turn with NO build stamp is unknown, and is EXCLUDED - never assumed to be this build;
--   * a turn from ANOTHER build is excluded too, and the answer says how many it left out.
local function build_event(build, changed, called)
  exec("INSERT INTO harness_events(id,session_id,run_id,span_id,kind,phase,at,payload) VALUES(?,?,?,?,?,?,?,?)",
    { host.uuid(), gate_session, "r1", "", "done_gate_turn", "end", host.now(),
      json.encode({ changed_state = changed, called_done_criteria = called, build = build }) })
end
local MINE = "0123456789abcdef0123456789abcdef01234567"
build_event(MINE, true, true)
build_event(MINE, true, false)
build_event("fedcba9876543210fedcba9876543210fedcba98", true, true)
build_event(nil, true, true)
local built = core.gate_stats({ build = "0123456789ab" })
eq(built.changed, 2, "the 12-character prefix selects exactly this build's two turns")
eq(built.called, 1, "and one of them called done_criteria")
eq(built.percent, 50, "so the rate over that release alone is 50%")
-- The exact totals are not fixed here on purpose: this ledger also holds the event note_turn itself
-- wrote, stamped with whatever build this binary really is. What must hold is that both kinds of
-- exclusion are REPORTED, and that neither leaks into the two turns the filter selected.
check(built.mismatched_build >= 1, "the other build's turn is excluded and counted as excluded")
check(built.skipped_unknown_build >= 1, "a turn with no build stamp is excluded, not assumed")
eq(built.changed, 2, "and neither exclusion changes the selected build's own count")
local unstamped = core.gate_stats({ build = "ffffffffffff" })
eq(unstamped.changed, 0, "a build with no turn answers zero, not another build's turns")

-- Review r2, item 2: an UNREADABLE ledger is unknown, not empty and not 0%. The comment said so and the
-- code did not (gate_stats always answered available = true), which is the one shape of this metric that
-- could delete a gate on no evidence. Both halves are pinned here, with the failure injected: a raise,
-- and the decoded error table the store answers with when SQLite refuses.
local real_query = host.sql_query
host.sql_query = function() error("fixture: database is locked") end
local broken = core.gate_stats({})
eq(broken.available, nil, "an unreadable ledger answers available = nil, not true")
eq(broken.percent, nil, "and no percentage")
check(type(broken.reason) == "string" and broken.reason:find("ledger_unreadable", 1, true) ~= nil,
  "with a named reason: " .. tostring(broken.reason))
eq(cli.run({ "turns", "--gate" }), 2, "and wa turns --gate refuses instead of printing a count")
host.sql_query = function() return json.encode({ error = "database is locked" }) end
local refused = core.gate_stats({})
eq(refused.available, nil, "a decoded ledger error is unknown too")
check(tostring(refused.reason):find("database is locked", 1, true) ~= nil, "and the reason carries the store's words")
host.sql_query = real_query
local healed = core.gate_stats({})
eq(healed.available, true, "and a readable ledger is available again")

-- The verb over it: text, machine, and the refusal of an unreadable window.
eq(cli.run({ "turns", "--gate" }), 0, "wa turns --gate reports the rate and exits 0")
printed = {}
print = function(line) printed[#printed + 1] = tostring(line) end
eq(cli.run({ "turns", "gate", "--json" }), 0, "the gate verb also answers in machine form")
print = real_print
local machine_gate = json.decode(table.concat(printed, "\n"))
eq(machine_gate.threshold, 30, "the machine form states the rule's threshold")
-- Compared against the module re-read AT THIS POINT, not a snapshot taken before the build fixtures
-- were inserted: the verb must print what gate_stats answers now, which is the whole claim.
local now_stats = core.gate_stats({})
eq(machine_gate.percent, math.floor(now_stats.percent * 10 + 0.5) / 10,
  "and the machine form prints the module's own rounded rate, not a second count")
eq(machine_gate.changed, now_stats.changed, "over the same state-changing turns the module counted")
eq(cli.run({ "turns", "--gate", "--since", "last tuesday" }), 2, "and refuses an unreadable window by name")
exec("DELETE FROM harness_events WHERE session_id=?", { gate_session })
exec("DELETE FROM sessions WHERE id=?", { gate_session })

-- --------------------------------------------------------------------------- what the report leaves out
-- (08/12) Three ways the command answered less than it was asked and did not say so, each measured on
-- avell: a cap that cut the NEWEST notes, `--json` ignored when it was the last word, and "nothing
-- hurt" notes ranked as problems.
local every = core.notes({ node = "here" })
check(#every >= 3, "the fixtures still hold enough notes to cap")
local _, no_cap = core.notes({ node = "here" })
eq(no_cap, nil, "a read under the cap says nothing about a cap")
local newest, cap_info = core.notes({ node = "here", limit = 2 })
check(#newest >= 1 and #newest <= 2, "a capped read returns no more than the cap")
check(type(cap_info) == "table" and cap_info.limit == 2, "and says it was capped, with the cap")
check(type(cap_info) == "table" and cap_info.total >= #every, "and how many turn notes the window holds")
for back = 0, #newest - 1 do
  eq(newest[#newest - back].message, every[#every - back].message,
    "a capped read keeps the NEWEST notes, oldest first (position " .. back .. " from the end)")
end

check(core.is_quiet({ hurt = 'No harness friction worth tracking.' }), 'do not rank the standard no-friction reply')
check(core.is_quiet({ hurt = 'No harness friction identified.', focus = 'None.' }), 'no friction identified is quiet')
check(not core.is_quiet({ hurt = 'No harness friction except for a missed wake.' }), 'retain qualified complaints')
check(not core.is_quiet({ hurt = 'No harness friction identified.', focus = 'Show the missing id.' }), 'retain a specific focus')
local loud, quiet_count = core.split_quiet(every)
check(quiet_count >= 1, "the one-line 'nothing hurt' note is counted as quiet")
eq(#loud + quiet_count, #every, "and every note is either ranked or counted, never dropped")
for _, note in ipairs(loud) do check(note.session ~= D, "the quiet session's note is not among the ranked") end
check(core.is_quiet({ hurt = "nothing; a direct reply needed no tools.", focus = "none." }),
  "a labelled 'nothing / none' note is quiet")
check(core.is_quiet({ hurt = "Nothing hurt this turn and nothing to increment.", focus = "" }),
  "the one line the section asks for is quiet")
check(not core.is_quiet({ hurt = "nothing told me the grant semantics before I built on them", focus = "" }),
  "a complaint that merely begins with 'nothing' stays ranked")
check(not core.is_quiet({ hurt = "nothing this turn", focus = "let edit accept an anchor from a bash result" }),
  "a note that names a point is never quiet")

local left_out = table.concat(core.report({ clusters = core.clusters_of(loud), markers = core.fixed(),
  note_count = #every, nodes = { "here" }, quiet_count = 3, capped = { limit = 2, total = 9 } }), "\n")
contains(left_out, "the newest 2 of 9 turn notes", "a capped report says what it read and out of how many")
contains(left_out, "quiet: 3 notes said nothing hurt", "and how many notes it did not rank")
local whole = table.concat(core.report({ clusters = core.clusters_of(loud), markers = core.fixed(),
  note_count = #every, nodes = { "here" } }), "\n")
absent(whole, "capped:", "an uncapped report does not mention a cap")
absent(whole, "quiet:", "and a report with no quiet note does not mention one")

printed = {}
print = function(line) printed[#printed + 1] = tostring(line) end
local last_code = cli.run({ "turns", "--no-peers", "--no-digest", "--json" })
print = real_print
eq(last_code, 0, "`--json` as the last word still answers 0")
local decoded, last_json = pcall(json.decode, table.concat(printed, "\n"))
check(decoded and type(last_json) == "table" and last_json.schema == 1,
  "and answers in machine form - the option is read wherever it stands")
check(decoded and type(last_json) == "table" and type(last_json.quiet) == "number" and last_json.quiet >= 1,
  "the machine form counts the quiet notes too")
-- Journal-only records survive compaction. The three tied times also prove
-- that pagination needs both the timestamp and the id, even on the last page.
do
  local journal = dofile("lua/core/turn_journal.lua")
  local stamp = math.floor(host.now()) + 60
  local sid = MARK .. "-mission"
  session(sid, "mission morning in /private/worktree", stamp)
  local name = journal.mission_of(sid)
  eq(name, "mission:morning", "keep the launcher id, not the worktree")
  eq(journal.mission_of(A), "", "a plain chat title is not a mission")
  eq(journal.build_label('{"commit":"abcd","label":"a different tree"}'), "abcd", "normalize old identity JSON")
  for i=1,3 do
    local id = assert(journal.record({tool="wake",cost="3 rounds",hurt="Missing receipt " .. i .. " private@example.com"},
      {session_id=sid, message_id="compacted-"..i, mission=name, model="journal-model"}))
    exec("UPDATE turn_notes SET at=? WHERE id=?", {stamp,id})
  end
  exec("UPDATE sessions SET title='unrelated new title' WHERE id=?",{sid})
  eq(journal.mission_of(sid),name,"session rename does not change mission")
  message(sid, "assistant", "<turn>must not reparse the transcript</turn>", stamp+1)
  local first, page = core.notes({since=stamp, limit=2})
  eq(#first, 2, "journal page limit")
  eq(page.total, 3, "do not mix journal records with transcript candidates")
  eq(first[1].mission, "morning", "safe mission label travels with evidence")
  eq(first[1].reported_cost, "3 rounds", "lean cost visible separately")
  eq(first[1].cost, 0, "no invented measurements after compaction")
  eq(first[1].model, "journal-model", "journal model survives compaction")
  absent(json.encode(first), "private", "no title, worktree or email in observations")
  local rest, last = core.notes({cursor=page.next_cursor,limit=2})
  eq(#rest, 1, "cursor retains lower bound")
  eq(last, nil, "cursor chain ends")
  check(first[1].message~=rest[1].message and first[2].message~=rest[1].message, "no overlapping rows at tied timestamps")
  local bad, why = core.notes({cursor="not-a-token"})
  check(not bad and why=="invalid_turn_cursor", "invalid cursor is not page one")
  local mixed = core.notes({cursor=page.next_cursor,since_text="7d"})
  check(not mixed, "reject another window's cursor")
  local function json_page(cursor)
    local cmd = {"turns", "--no-peers", "--json", "--observations", "--no-digest", "--limit", "2", "--top", "1"}
    if cursor then cmd[#cmd+1]="--cursor";cmd[#cmd+1]=cursor end
    local result
    print = function(line) result=line end
    local rc = cli.run(cmd)
    print = real_print
    eq(rc,0,"report page readable")
    return json.decode(result)
  end
  local out=json_page()
  eq(#out.observations,2,"--top limits clusters, not redacted observations")
  check(out.next_cursor and #out.clusters==1, "ranked page exposes a continuation")
  local second=json_page(out.next_cursor)
  eq(second.observations[2].message,rest[1].message,"CLI resumes on exactly the next record")
  local issue=first[1].issue
  local again={session="other", tool="wake", hurt=first[1].hurt, at=stamp+1, focus="", buys="", cost=100}
  eq(core.issue_id(again),issue,"same complaint across sessions and costs")
  eq(core.clusters_of({again})[1].id,issue,"id does not need the original cluster vocabulary")
  local marked={[issue]={cluster=issue, exact=true, sha=SHA, mission="morning", at=first[1].at}}
  local partial=core.recurrence(first,marked,true)[issue]
  eq(partial.status,"partial","incomplete evidence is never quiet")
  eq(partial.after,0,"a note at the cutoff is not a recurrence")
  local fixes=core.recurrence({again},marked,false)
  eq(fixes[issue].after,1,"a new exact observation counts after fix")
  eq(fixes[issue].mission,"morning","fix links to mission")
  check(core.is_quiet({hurt="Nothing hurt; no harness improvement needed."}),"observed quiet wording")
  check(core.is_quiet({hurt="No additional harness friction or improvement identified."}),"observed quiet variant")
end
-- --------------------------------------------------------------------------- cleanup
for _, id in ipairs(session_ids) do
  exec("DELETE FROM turn_notes WHERE session_id=?", {id})
  exec("DELETE FROM messages WHERE session_id=?", { id })
  exec("DELETE FROM sessions WHERE id=?", { id })
end
exec("DELETE FROM messages WHERE session_id=?", { P })
exec("DELETE FROM sessions WHERE id=?", { P })

print(string.format("turn feed ok (%d checks)", checks))
