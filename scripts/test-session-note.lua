-- A1 of session-control (Victor 16/12): a NOTE to any session, without starting a turn.
--
-- lua/core/session_inbox.lua owns the item (M.note); `wa session note` is lua/core/session_park.lua's verb. The rows:
--   A. a table made before notes existed gains the note columns once (the migration beside M.setup);
--   B. a note to an idle session schedules no turn: no transcript row, no wake row, the idle door schedules
--      nothing even after the gather window, and the item is unread and QUIET;
--   C. a reader sees it: the summary counts it as a note (not a result), and the footer says "1 note waiting";
--   D. the next turn's boundary carries it exactly once, in order with the other unread items, rendered
--      `[<label>] <text> (by <by>, <local time>)`; a second boundary carries nothing;
--   E. it does not touch the cached prompt prefix: before the carry every stored row is byte-identical, and the
--      carry adds exactly one row, after them;
--   F. its text is redacted and capped at NOTE_MAX_BYTES;
--   G. `wa session note` refuses an unknown session by name, stores a note for a PARKED session (a park must be
--      explainable by notes), defaults --by to the wa session it runs inside, else cli:<user>@<node>.
-- Hermetic: its own scratch home, no model, no peer, no command.
-- FAILS ON BASE: origin/main's session_inbox has no M.note and its table no body/author/label columns (row A).
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-session-note.lua')
if why_home then print('REFUSED ' .. why_home); os.exit(2) end
local json = dofile('lua/vendor/json.lua')
local checks = 0
local function enc(value) local ok, text = pcall(json.encode, value) return ok and text or tostring(value) end
local function check(value, label) checks = checks + 1; if not value then error(label, 2) end end
local function rows(sql, params)
  local raw = host.sql_query(sql, json.encode(params or {}))
  return type(raw) == 'string' and json.decode(raw) or raw
end
local env = host.getenv
local fake_env = {}
host.getenv = function(k) if fake_env[k] ~= nil then return fake_env[k] or nil end return env(k) end

-- A. THE MIGRATION: the table as origin/main made it, then setup.
host.sql_exec('DROP TABLE IF EXISTS session_inbox', '[]')
host.sql_exec([[CREATE TABLE session_inbox(id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL,
  kind TEXT NOT NULL, source TEXT NOT NULL, scope TEXT, quiet INTEGER NOT NULL DEFAULT 0, created_at REAL NOT NULL,
  read_at REAL, read_by TEXT, carried_run TEXT, UNIQUE(session_id, source))]], '[]')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local selfloop = dofile('lua/core/selfloop.lua'); selfloop.setup()
rawset(_G, '__wa_session_inbox_ready', nil)
local inbox = dofile('lua/core/session_inbox.lua'); inbox.setup()
local columns = {}
for _, column in ipairs(rows('PRAGMA table_info(session_inbox)')) do columns[column.name] = true end
check(columns.body and columns.author and columns.label, 'A: an old table gains body/author/label: ' .. enc(columns))
rawset(_G, '__wa_session_inbox_ready', nil)
check(pcall(inbox.setup), 'A: and a second setup leaves them alone')
check(type(inbox.note) == 'function', 'A: session_inbox.note exists')

-- The fixture: an idle session whose transcript ends with the assistant's answer.
local sid = memory.start_session('', 'session note', { user_id = 'master' })
memory.append_turn(sid, { role = 'user', content = 'first question' })
memory.append_turn(sid, { role = 'assistant', content = 'first answer' })
local function transcript()
  local out = {}
  for _, row in ipairs(memory.session_messages(sid, { all = true })) do
    out[#out + 1] = tostring(row.seq) .. '\0' .. tostring(row.role) .. '\0' .. tostring(row.content or '')
  end
  return out
end
local function wakes() return rows('SELECT id, status FROM self_wakes WHERE session_id=?', { sid }) end
local before_rows = transcript()
local before_bytes = table.concat(before_rows, '\1')
local before_newest = rows('SELECT MAX(created_at) AS at FROM messages WHERE session_id=?', { sid })[1].at

-- B. A NOTE TO AN IDLE SESSION STARTS NOTHING.
local first = inbox.note(sid, 'parked for the night: the lane is red', { by = 'cli:tester@avell', label = 'Parked', now = 1797400000 })
check(first.ok == true and tonumber(first.id) and first.turn_started == false, 'B: the note is stored: ' .. enc(first))
local item = rows('SELECT * FROM session_inbox WHERE id=?', { first.id })[1]
check(item and item.kind == 'note' and tonumber(item.quiet) == 1 and item.read_at == nil, 'B: one QUIET unread note item: ' .. enc(item or {}))
check(item.body == 'parked for the night: the lane is red' and item.author == 'cli:tester@avell' and item.label == 'Parked',
  'B: with its words, its author and its label')
check(memory.message_count(sid) == #before_rows, 'B: no transcript row (no turn, no model call)')
check(#wakes() == 0, 'B: no wake row: ' .. enc(wakes()))
host.sql_exec('UPDATE session_inbox SET created_at=created_at-3600', '[]')
local idle = inbox.idle()
check(idle.scheduled == 0 and #wakes() == 0, 'B: the idle door schedules no turn for it: ' .. enc(idle))
check(inbox.wake_is_spent({ id = inbox.WAKE_PREFIX .. sid .. ':1', session_id = sid }) == true,
  'B: a note is not loud: an inbox wake finds nothing loud to deliver')
check(rows('SELECT MAX(created_at) AS at FROM messages WHERE session_id=?', { sid })[1].at == before_newest,
  'B: the newest message did not move, so the re-arm keeper reads the session as it was')
check(table.concat(transcript(), '\1') == before_bytes, 'E: before the carry, every stored row is byte-identical')

-- C. A READER SEES IT.
local total, notes = inbox.waiting(sid)
check(total == 1 and notes == 1 and #inbox.unread(sid) == 1 and #inbox.unread(sid, { loud = true }) == 0,
  'C: unread lists it, waiting counts it as a note: ' .. tostring(total) .. '/' .. tostring(notes))
local summary = selfloop.summary(sid)
check(tonumber(summary.notes) == 1 and tonumber(summary.inbox) == 0, 'C: the summary says note, not result: ' .. enc(summary))
local footer = selfloop.footer_text(sid)
check(footer:find('1 note waiting', 1, true) and not footer:find('result', 1, true), 'C: the footer says 1 note waiting: ' .. footer)

-- D. THE NEXT TURN CARRIES IT, ONCE, IN ORDER.
check(inbox.add(sid, inbox.KIND_RESULT, 'op-gone-for-note-row', { quiet = true, scope = 'session-note-no-scope' }).created, 'D: a result item after the note')
local second = inbox.note(sid, 'adopted child c-1', { by = 'factory', label = 'Adopted' })
check(second.ok and tonumber(second.id) > tonumber(first.id), 'D: and a second note after it')
local carried = inbox.carry(sid, 'run-note-1')
check(carried.carried == 3, 'D: the boundary carries all three: ' .. enc(carried):sub(1, 300))
local text = tostring(carried.text)
local one = text:find('[Parked] parked for the night: the lane is red (by cli:tester@avell, '
  .. os.date('%Y-%m-%d %H:%M', 1797400000 - 3600) .. ')', 1, true)
local head = text:find('[inbox] A call finished while no script was waiting for it:', 1, true)
local gone = text:find('op-gone-for-note-row: its record is gone', 1, true)
local two = text:find('[Adopted] adopted child c-1 (by factory, ', 1, true)
check(one == 1 and head and gone and two and one < head and head < gone and gone < two,
  'D: in order, each note as [label] text (by, local time), the header before the first result: ' .. text)
check(inbox.carry(sid, 'run-note-2').carried == 0, 'D: a second boundary carries nothing')
check(rows('SELECT read_by, carried_run FROM session_inbox WHERE id=?', { first.id })[1].carried_run == 'run-note-1', 'D: marked carried by that run')
local total_after = inbox.waiting(sid)
check(total_after == 0 and selfloop.footer_text(sid) == '', 'C: and nothing is waiting once carried')

-- E. THE PREFIX IS UNTOUCHED: the carry adds one row, after every row that was there.
local after_rows = transcript()
check(#after_rows == #before_rows + 1, 'E: exactly one row is added: ' .. #after_rows)
for index, row in ipairs(before_rows) do check(after_rows[index] == row, 'E: row ' .. index .. ' keeps its bytes') end
local last = memory.session_messages(sid, { limit = 1 })[1]
check(last.role == 'user' and last.phase == 'inbox' and last.content == text, 'E: the new row is the inbox user row')

-- F. REDACTED AND CAPPED.
local secret = 'sk-' .. string.rep('Q', 40)
local masked = inbox.note(sid, 'token ' .. secret .. ' leaked', { by = 'node:n1' })
check(masked.ok and not rows('SELECT body FROM session_inbox WHERE id=?', { masked.id })[1].body:find(secret, 1, true),
  'F: a secret is redacted before it is stored')
local long = inbox.note(sid, string.rep('\195\169', 3000), { by = 'node:n1' })
local body = rows('SELECT body FROM session_inbox WHERE id=?', { long.id })[1].body
check(long.cut == true and #body <= inbox.NOTE_MAX_BYTES + 40 and body:find('[note cut at ' .. inbox.NOTE_MAX_BYTES .. ' bytes]', 1, true),
  'F: the text is capped at NOTE_MAX_BYTES: ' .. #body)
check(body:sub(1, inbox.NOTE_MAX_BYTES):match('^[\195][\169]') and select(2, body:gsub('\195\169', '')) == inbox.NOTE_MAX_BYTES / 2,
  'F: and never cut inside a character')
for _, refused in ipairs({ { 'no-such-session-xyz', 'x', { by = 'factory' }, 'no_such_session' },
  { sid, '   ', { by = 'factory' }, 'note_text_required' }, { sid, 'x', {}, 'note_author_required' },
  { sid, 'x', { by = 'factory', label = 'two words' }, 'note_label_not_one_word' } }) do
  local answer = inbox.note(refused[1], refused[2], refused[3])
  check(answer.ok == false and answer.reason == refused[4], 'F: refused by name: ' .. refused[4] .. ' ' .. enc(answer))
end
inbox.carry(sid, 'run-note-3')

-- G. THE VERB.
local park = dofile('lua/core/session_park.lua')
-- A park asks the node to stop the run (session-control A2): never a live node's port from a row.
park.stop_run = function() return { ok = false, error = 'cancel_unreachable' } end
local unknown = park.note({ wanted = 'no-such-session-xyz', text = 'hello', by = 'factory' })
check(unknown.ok == false and unknown.error == 'no_such_session' and unknown.lines[1] == 'no such session: no-such-session-xyz',
  'G: an unknown session is refused by name: ' .. enc(unknown))
local printed = {}
local real_print = print
print = function(line) printed[#printed + 1] = tostring(line) end
local code = park.cli('note', { 'no-such-session-xyz', 'hello' }, { user_id = 'master' })
print = real_print
check(code == 2 and printed[1] == 'no such session: no-such-session-xyz', 'G: and the CLI exits 2 saying so: ' .. enc(printed))
local parked_sid = memory.start_session('', 'parked one', { user_id = 'master' })
check(park.park({ session_id = parked_sid, reason = 'lane red' }).parked == true, 'G: a parked session')
fake_env.WASM_AGENT_SESSION_ID = sid
printed = {}
print = function(line) printed[#printed + 1] = tostring(line) end
code = park.cli('note', { parked_sid, 'parked', 'because', 'the', 'lane', 'is', 'red', '--label', 'Parked' }, { user_id = 'master' })
print = real_print
check(code == 0 and printed[1]:match('^note #%d+ for ' .. parked_sid:gsub('%-', '%%-') .. ' %(by ' .. sid:gsub('%-', '%%-') .. '%)$')
  and printed[2] == '  carried at its next turn; no turn started', 'G: the verb prints the item, the session, and no turn: ' .. enc(printed))
-- The park leaves its own [Parked] note first (session-control A2: the reason, by the parking entity), so the
-- note this verb posted is the second item.
local stored = rows('SELECT * FROM session_inbox WHERE session_id=? AND kind=? AND body<>?', { parked_sid, 'note', 'lane red' })
check(#stored == 1 and stored[1].body == 'parked because the lane is red' and stored[1].author == sid and stored[1].label == 'Parked'
  and stored[1].read_at == nil, 'G: a parked session still stores it, by the session the shell runs inside: ' .. enc(stored))
check(memory.message_count(parked_sid) == 0 and #rows('SELECT id FROM self_wakes WHERE session_id=?', { parked_sid }) == 0,
  'G: and nothing ran for it')
local status = park.status({ wanted = parked_sid })
-- Two: the park's own [Parked] note and this one (session-control A2).
check(status.lines[1]:find('parked since', 1, true) and status.lines[1]:find('2 notes waiting', 1, true),
  'G: status explains the park with its note: ' .. tostring(status.lines[1]))
fake_env.WASM_AGENT_SESSION_ID, fake_env.WA_SESSION_ID = false, false
local outside = park.note({ session_id = parked_sid, text = 'from a shell' })
check(outside.ok and tostring(outside.by):match('^cli:[^@]+@.+$'), 'G: outside a session the author is cli:<user>@<node>: ' .. tostring(outside.by))

print(json.encode({ ok = true, checks = checks }))
