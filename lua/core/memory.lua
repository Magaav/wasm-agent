-- Memory: explicit memories + append-only ledger, all in Lua over host.sqlite.
-- The ledger is source of truth; *_fts is an index; the model never rewrites it.
local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")
local evidence = dofile("lua/core/evidence_view.lua")
local redact = dofile("lua/core/redact.lua")
-- The one place a lock is waited for and the one name it fails under (`database_busy`).
local sqlite_busy = dofile("lua/core/sqlite_busy.lua")
local M = {}
local in_transaction

local function decode(raw)
  if type(raw) == "string" then
    local ok, value = pcall(json.decode, raw)
    if ok then raw = value end
  end
  return raw
end

local function check(result)
  if type(result) == "table" and result.error then
    error(result.error, 2)
  end
  return result
end

-- The typed answer when this host has it: the same rows from the same reader, without the JSON text
-- the caller then decodes. Measured on avell: 47 KB of rows cost 2.6 ms of pure-Lua decoding per
-- read, 80% of the whole call (docs/missions/reports/seam-audit.md, row 9). A host without the
-- capability (an older binary) keeps the JSON path unchanged, and both answer the same rows -
-- scripts/test-sql-rows.lua proves it on a seeded ledger before the switch is taken.
local function query(sql, params)
  if type(host.sql_rows) == 'function' then
    local rows, failure = host.sql_rows(sql, json.encode(params or {}))
    -- A `nil, error` answer is raised here with the same level the JSON path used, so a caller's
    -- message still names its own line.
    if rows == nil then error(failure or 'sql_rows_unavailable', 2) end
    return rows
  end
  return check(decode(host.sql_query(sql, json.encode(params or {}))))
end

local function exec(sql, params)
  return check(decode(host.sql_exec(sql, json.encode(params or {}))))
end

-- The same statement with the reason RETURNED instead of raised. A retry has to look at *why* a
-- statement failed before it can decide, and a raised error cannot be inspected without wrapping
-- every call site in its own pcall.
local function try_exec(sql, params)
  local called, raw = pcall(host.sql_exec, sql, json.encode(params or {}))
  if not called then return nil, tostring(raw) end
  local result = decode(raw)
  if type(result) == "table" and result.error then return nil, tostring(result.error) end
  return result
end

-- ---------------------------------------------------------------- the memory seam
--
-- The store's *logic* - recall ranking, the search passes, scope rules, the retention decision - can be
-- served by the `memory` component (docs/KERNEL.md, "Memory as a component"; docs/MEMORY.md), with
-- `memory.db` staying in the kernel behind a scoped `wa:kernel/sql` grant. `WA_MEMORY_COMPONENT=1`
-- routes this file's six operations there; **without it every function below runs exactly the code it
-- always ran** and this block does nothing but read one environment value.
--
-- A component that is missing, wedged or refused falls back to the native path *with a reason in the
-- log*: a silent fallback would make a broken component look like a working store. The reason never
-- carries text from the database - the capability answers with its own error names.
-- The switch is the `memory` feature (docs/FEATURES.md), asked at every call through the one resolver
-- (`lua/core/features.lua`): a `policy.json` edit reaches a running node without a restart, and a
-- feature that is on with no component installed answers `component_missing` (reported below) instead
-- of the node looking native.
local features = dofile("lua/core/features.lua")
-- `M.seam_override` is the test seam: the component tests hold two instances of THIS module side by
-- side (native and seam) in one process, and `host.features` is one host table, so it cannot answer
-- differently for the two. A node never sets it (`scripts/test-memory-component.lua` does), and when it
-- is set it is the whole answer - it is not merged with the resolver's.
M.seam_override = nil
local function seam_component()
  if M.seam_override ~= nil then return M.seam_override() end
  return features.seam("memory")
end

local fallback_logged = {}

local function note_fallback(op, reason)
  -- One line per (operation, reason): a wedged component must be visible, and a log flooded with the
  -- same line on every recall is not visible.
  local key = tostring(op) .. "|" .. tostring(reason)
  if fallback_logged[key] then return end
  fallback_logged[key] = true
  pcall(host.log, "memory: " .. tostring(op) .. " served natively: " .. tostring(reason))
end

-- One component call. Returns the answer's `result`, or nil and the reason it is not there.
local function seam(op, args)
  local active, reason = seam_component()
  if not active then return nil, reason end
  if type(host.memory) ~= "function" then return nil, "component_capability_missing" end
  args.op = op
  local ok, answer = pcall(host.memory, json.encode(args))
  if not ok then return nil, "component_call_failed" end
  -- The capability answers with JSON text (`host.component_mcp` and `host.components` do the same);
  -- a table is accepted too, so a caller in this tree can stub it.
  answer = decode(answer)
  if type(answer) ~= "table" then return nil, "component_no_answer" end
  if not answer.ok then return nil, tostring(answer.error or "component_failed") end
  local result = answer.result
  if result == nil then return nil, "component_empty_answer" end
  return result
end

-- The id of this node, for the journal row the kernel writes after a mutation. Resolved once, and
-- empty when the node has no identity: the kernel then reports `journalled: false` instead of
-- inventing an origin.
local seam_origin_cached
local function seam_origin()
  if seam_origin_cached == nil then
    local ok, raw = pcall(host.node_identity)
    local identity = ok and decode(raw) or nil
    seam_origin_cached = (type(identity) == "table" and identity.node_id) or ""
  end
  return seam_origin_cached
end

-- Route one operation, or answer nil + the reason the native path has to run.
local function seam_or_native(op, args)
  local result, reason = seam(op, args)
  if result ~= nil then return result end
  if reason ~= "seam_disabled" then note_fallback(op, reason) end
  return nil, reason
end

-- Turn free text into a safe FTS5 AND-of-quoted-terms query.
-- Terms for an FTS5 MATCH expression, each quoted so that arbitrary user text
-- cannot be read as FTS syntax, and deduplicated so a repeated word does not
-- skew the ranking.
--
-- A word is a run of anything that is not ASCII space or punctuation, so UTF-8 letters stay inside it:
-- `[%w_]+` is ASCII-only and cut "configuração" into "configura" and "o", which then matched every row
-- containing an "o". The FTS tokenizer folds case and diacritics on both sides, so the query word
-- matches the indexed one. Quotes are punctuation, so a term can never close its own quoting.
local function fts_terms(text)
  local terms, seen = {}, {}
  for term in tostring(text or ""):gmatch("[^%s%p]+") do
    local key = term:lower()
    if not seen[key] then
      seen[key] = true
      terms[#terms + 1] = '"' .. term .. '"'
    end
  end
  return terms
end

function M.fts_query(text)
  return table.concat(fts_terms(text), " AND ")
end

local function has_column(table, column)
  for _, row in ipairs(query("PRAGMA table_info(" .. table .. ")")) do
    if row.name == column then return true end
  end
  return false
end

local function add_column(table, column, declaration)
  if not has_column(table, column) then
    exec("ALTER TABLE " .. table .. " ADD COLUMN " .. column .. " " .. declaration)
  end
end

-- Interruption classification. Declared here because `list_sessions` reports a
-- session's state and is defined earlier in the file than the section those
-- helpers belong to; an earlier function body cannot see a `local` declared
-- below it, it would resolve to a global and be nil at call time.
local decode_calls, classify, ago, detail_of

-- ---------------------------------------------------------------- the naming migration
--
-- ARCHITECTURE.md section 6 settles what these words mean, and three different things used to share
-- two of them: `session_messages()` returned *messages*, and one id name meant a *run* in one place and a
-- *message* in another, and the UI said "this turn" meaning the run. The names move once, here.
--
-- Two properties this has to have, both of them paid for elsewhere in this project:
--
--   * **It runs before the schema, not after.** `schema.sql` creates `messages`, so a rename that
--     arrived afterwards would find the name taken, skip, and strand every old row in a table nothing
--     reads any more - silent data loss, on the one database that matters. Renaming first means the
--     rows move, and the schema then fills in whatever a fresh database is missing.
--   * **It is identified by shape, not by the presence of another table.** The ledger is recognised
--     by its own `conversation_id` column, so a database that has the ledger but never had a
--     transcript still frees the name instead of colliding with it.
--
-- Every step is guarded by the old name *and* the absence of the new one, so a database already
-- migrated is left exactly as it is and a fresh one is not touched at all. Re-running changes
-- nothing, which is asserted by tests/naming-migration.lua against a database built the old way.
local function table_exists(name)
  return #query("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", {name}) > 0
end

local function index_exists(name)
  return #query("SELECT 1 FROM sqlite_master WHERE type='index' AND name=?", {name}) > 0
end

-- `meta` is a key/value table for facts about the database itself. The one it holds today is the
-- journal's vocabulary boundary: which word an entry was written with, and since when. It is written
-- once, by the migration, and read by anyone who has to interpret a durable log.
local function meta_get(key)
  local rows = query("SELECT value FROM meta WHERE key=?", {key})
  return rows[1] and rows[1].value or nil
end

local function meta_set(key, value)
  exec("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", {key, tostring(value)})
end

-- SQLite has no `ALTER INDEX ... RENAME`: an index follows its table's rename and keeps its own name,
-- so a moved table would leave behind an index called after the old one. Dropped and recreated, which
-- is what `schema.sql` does for a fresh database anyway.
local function rename_index(from, to, definition)
  if index_exists(from) and not index_exists(to) then
    exec("DROP INDEX " .. from)
    exec("CREATE INDEX " .. to .. " ON " .. definition)
  end
end

local function migrate_shape()
  -- 1. A database from before the transcript owned the name `messages` used it for another table;
  --    move that one aside. Recognised by its own column, so this cannot fire on a migrated database,
  --    where `messages` is the transcript and has no `conversation_id`.
  if table_exists("messages") and not table_exists("ledger_messages")
     and has_column("messages", "conversation_id") then
    exec("ALTER TABLE messages RENAME TO ledger_messages")
  end
  if table_exists("messages_fts") and not table_exists("ledger_messages_fts")
     and (has_column("messages_fts", "conversation_id") or table_exists("turns")) then
    exec("ALTER TABLE messages_fts RENAME TO ledger_messages_fts")
  end
  -- Only a database that still holds the old ledger: on a current one `messages_time_idx` is the
  -- transcript's own index, and moving it onto a ledger the schema no longer creates broke every
  -- second open of a fresh database (`no such table: main.ledger_messages`, 29/10).
  if table_exists("ledger_messages") then
    rename_index("messages_conversation_idx", "ledger_messages_conversation_idx",
                 "ledger_messages(conversation_id, observed_at)")
    rename_index("messages_time_idx", "ledger_messages_time_idx", "ledger_messages(observed_at)")
  end

  -- 2. The transcript is `messages`: one stored row per message (user turn, assistant turn, tool
  --    result, summary).
  if table_exists("turns") and not table_exists("messages") then
    exec("ALTER TABLE turns RENAME TO messages")
  end
  -- Its full-text index is rebuilt rather than renamed. SQLite renames an fts5 table happily, but refuses
  -- `ALTER TABLE ... RENAME COLUMN` on a virtual table ("cannot rename columns of virtual table") - and
  -- the column here is `turn_id`, where the row it points at is a message. Measured against this node's -- naming-check: allow (a migration, or a wire key for a peer that has not migrated)
  -- own SQLite, not assumed: the rebuild below is the path it accepted.
  if table_exists("turns_fts") and not table_exists("messages_fts") then
    exec([[CREATE VIRTUAL TABLE messages_fts USING fts5(
  content, session_id UNINDEXED, message_id UNINDEXED,
  tokenize = 'unicode61 remove_diacritics 2')]])
    exec("INSERT INTO messages_fts(content,session_id,message_id) SELECT content,session_id,turn_id FROM turns_fts") -- naming-check: allow (a migration, or a wire key for a peer that has not migrated)
    exec("DROP TABLE turns_fts")
  end
  rename_index("turns_session_idx", "messages_session_idx", "messages(session_id, seq)")
  rename_index("turns_time_idx", "messages_time_idx", "messages(created_at)")

  -- 3. The stored span kinds move with the readers: a `turn` span is the step (one model call and the
  --    tools it asked for), a `turn_span` is the run, and an `llm` span is a model call.
    --    Moved OUT of this transaction to rename_harness_kinds() below (a data migration is never one full-table
  --    statement under the write lock).

  -- 4. `turn_id` held a *run* in `runs` and `harness_events` (both are given the run's own id), and a -- naming-check: allow (a migration, or a wire key for a peer that has not migrated)
  --    *message* in the full-text index above - which is why this is three renames and not one.
  if table_exists("runs") and has_column("runs", "turn_id") and not has_column("runs", "run_id") then -- naming-check: allow (a migration, or a wire key for a peer that has not migrated)
    exec("ALTER TABLE runs RENAME COLUMN turn_id TO run_id") -- naming-check: allow (a migration, or a wire key for a peer that has not migrated)
  end
  if table_exists("harness_events") and has_column("harness_events", "turn_id") -- naming-check: allow (a migration, or a wire key for a peer that has not migrated)
     and not has_column("harness_events", "run_id") then
    exec("ALTER TABLE harness_events RENAME COLUMN turn_id TO run_id") -- naming-check: allow (a migration, or a wire key for a peer that has not migrated)
  end
end

-- Sessions become resumable threads: who, where, how verbose, and the
-- compaction watermark.
local function migrate()
  add_column("sessions", "user_id", "TEXT NOT NULL DEFAULT 'master'")
  add_column("sessions", "node_id", "TEXT NOT NULL DEFAULT ''")
  -- The checkout this session's tools work in, or '' for "the node's own working directory".
  -- The default is '' on purpose: a session that was never given a worktree keeps behaving
  -- exactly as it did before sessions could own one, so this column changes nothing until a
  -- session opts in. See docs/SESSION-FIRST.md.
  add_column("sessions", "worktree", "TEXT NOT NULL DEFAULT ''")
  -- THE DIRECTORY THE SESSION'S FIRST RUN WAS SERVED FROM (24/11). A session with no worktree still has
  -- a directory, and before this column the tool layer had none to name: `session_cwd` answered "" and the
  -- child inherited whatever process happened to serve the turn - the canonical checkout when the NODE
  -- served it (a resumed session after a deploy pause, a wake, a peer's call). Measured by
  -- change/worker-write-guard (docs/missions/reports/worker-write-guard.md, section 15). '' keeps the old
  -- behaviour for a session that never ran, because nothing has been recorded yet.
  add_column("sessions", "run_cwd", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "workspace_required", "INTEGER NOT NULL DEFAULT 0")
  add_column("sessions", "workspace_state", "TEXT NOT NULL DEFAULT 'unbound'")
  add_column("sessions", "workspace_branch", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "workspace_base_commit", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "workspace_source_path", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "workspace_start_state", "TEXT NOT NULL DEFAULT '{}'")
  add_column("sessions", "workspace_error", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "fork_parent_id", "TEXT")
  add_column("sessions", "fork_parent_seq", "INTEGER")
  add_column("sessions", "title", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "mode", "TEXT NOT NULL DEFAULT 'default'")
  add_column("sessions", "summary", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "summarized_until", "INTEGER NOT NULL DEFAULT 0")
  add_column("sessions", "updated_at", "REAL NOT NULL DEFAULT 0")
  exec("UPDATE sessions SET updated_at=started_at WHERE updated_at=0")
  -- Interruptions: a thread that was cut off mid-answer (see the section on
  -- derived state below). A hard kill cannot write these - that is the point of
  -- deriving the *current* state from the ledger - but the *history* has to be
  -- written down somewhere, or resuming the thread would erase the only trace
  -- that anything went wrong.
  add_column("sessions", "interrupted_at", "REAL")
  add_column("sessions", "interrupted_seq", "INTEGER NOT NULL DEFAULT 0")
  add_column("sessions", "interrupted_reason", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "interrupted_count", "INTEGER NOT NULL DEFAULT 0")
  -- When this row last changed in any way, for replication only. `updated_at` is deliberately not
  -- bumped by a worktree/workspace change (the session list is ordered by use), so last-writer-wins on
  -- `updated_at` let a stale peer row overwrite a newer local change. A trigger keeps it honest without
  -- every mutator having to remember; an applied replica that carries its own value is left alone.
  add_column("sessions", "changed_at", "REAL NOT NULL DEFAULT 0")
  -- ensure_session / latest_session / list_sessions filter on the owner and sort by last use; with one
  -- session per subagent this table grows fast, and every lookup was a scan and a sort.
  exec("CREATE INDEX IF NOT EXISTS sessions_owner_idx ON sessions(user_id, node_id, updated_at)")
  -- Status coverage must not visit transcript payload pages on every metadata refresh.
  exec("CREATE INDEX IF NOT EXISTS messages_status_coverage ON messages(session_id,seq) WHERE role<>'summary'")
  -- A SUBAGENT IS A SESSION (subagent redesign, phase 1). A child's lifecycle lives on its own session row, the one
  -- truth every process reads: `wa serve` sees a child the CLI started, and the completion outbox settles it
  -- without asking the in-memory table of a process that may be gone (lua/core/child_state.lua). The runtime writes
  -- every transition (rust/wa-capabilities/src/subagents/session_row.rs); `parent_session_id` above is the parent.
  -- `kind`: 'main' | 'child'. `child_id`: the newest subagent task of this session (a continuation re-arms it).
  -- `state`: queued|running|paused|completed|failed|cancelled|lost ('' for a main session). `result`: the settled
  -- result as JSON text. `lease_until`: renewed at the child's step boundaries; a lease that expired while its host
  -- process (`host_pid`/`host_boot`) is gone settles the row `lost`. `delivered_at`/`delivered_via`: the ONE
  -- compare-and-set that makes a settlement reach its parent once (await, result, or the completion notice).
  -- Defaults keep every existing row a 'main' session with no lifecycle; child rows are backfilled once from
  -- record.json (child_state.backfill). No old table is dropped.
  add_column("sessions", "kind", "TEXT NOT NULL DEFAULT 'main'")
  add_column("sessions", "child_id", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "profile", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "state", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "result", "TEXT")
  add_column("sessions", "error", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "run_started_at", "REAL")
  add_column("sessions", "settled_at", "REAL")
  add_column("sessions", "lease_until", "REAL")
  add_column("sessions", "last_progress_at", "REAL")
  add_column("sessions", "delivered_at", "REAL")
  add_column("sessions", "delivered_via", "TEXT NOT NULL DEFAULT ''")
  add_column("sessions", "timeout_s", "INTEGER NOT NULL DEFAULT 0")
  add_column("sessions", "host_pid", "INTEGER NOT NULL DEFAULT 0")
  add_column("sessions", "host_boot", "TEXT NOT NULL DEFAULT ''")
  -- THE CHILD'S TURN INPUT LIVES ON ITS ROW (subagent redesign step 5): the spec the spawner admitted the
  -- child with - prompt, context, profile, allowed_tools, instructions, limits, model, provider, role, depth
  -- and its locks (may_land/may_spawn/paths/nodes) - as JSON text, written by M.start before the runtime is
  -- asked to admit it. The turn that runs the child rebuilds itself from this column (wa_subagent_run in
  -- lua/core/subagents.lua), so what a child was asked to do, and what it may do, is readable by every
  -- process and outlives the runtime's own record.json. Empty for a session that is not a child.
  add_column("sessions", "child_spec", "TEXT NOT NULL DEFAULT ''")
  -- This is a reverse index over the existing local grants, not a second
  -- lifecycle or a new parent link. It covers pre-existing issuers on upgrade.
  exec([[CREATE INDEX IF NOT EXISTS coordinator_issuer_idx ON meta(
    json_extract(value,'$.issuer'),json_extract(value,'$.state')='completed',
    json_extract(value,'$.accepted_at') DESC,key)
    WHERE key GLOB 'coord:grant:*' AND json_valid(value)]])
  exec("CREATE INDEX IF NOT EXISTS sessions_child_idx ON sessions(child_id) WHERE kind='child'")
  exec("CREATE INDEX IF NOT EXISTS sessions_child_parent_idx ON sessions(parent_session_id, state) WHERE kind='child'")
  -- The completion tick asks every two seconds for live child rows whose lease expired; without this it scans
  -- every session (one per subagent ever started).
  exec("CREATE INDEX IF NOT EXISTS sessions_child_lease_idx ON sessions(state, lease_until) WHERE kind='child'")
  exec("CREATE TRIGGER IF NOT EXISTS sessions_changed AFTER UPDATE ON sessions " ..
       "WHEN NEW.changed_at = OLD.changed_at BEGIN " ..
       "UPDATE sessions SET changed_at = unixepoch('subsec') WHERE id = NEW.id; END")
  -- Images attached to a user turn. A JSON array of
  -- {mime, sha256, name, bytes}; the bytes live on disk as base64 under
  -- attachments/ (content-addressed by sha256), never in `content`. Content is
  -- FTS-indexed, so putting base64 there would poison every text search and
  -- bloat the index by three orders of magnitude.
  add_column("messages", "images", "TEXT NOT NULL DEFAULT '[]'")
  -- What the turn changed on disk: a JSON summary of {files:[{path,added,removed,...}],
  -- added, removed}, so the diff topic can be rebuilt from the ledger alone. The *bodies*
  -- (the previous text undo restores) are not here and must not be: this column is read
  -- into every transcript view, and a file's contents do not belong in a transcript any
  -- more than base64 images do. An older turn's `{}` means "nothing recorded", which
  -- reads as no topic rather than an empty one.
  add_column("messages", "changes", "TEXT NOT NULL DEFAULT '{}'")
  add_column("messages", "reasoning", "TEXT NOT NULL DEFAULT ''")
  -- The Responses route's encrypted reasoning items, `{model=..., items=[...]}` as JSON. Replayed to the
  -- same model so it keeps its chain of thought across tool rounds (store=false keeps nothing upstream).
  add_column("messages", "reasoning_items", "TEXT NOT NULL DEFAULT ''")
  -- Assistant message phases are part of the provider transcript contract. In
  -- particular, OpenAI Responses commentary must replay as commentary rather
  -- than being mistaken for a completed answer on the next request.
  add_column("messages", "phase", "TEXT NOT NULL DEFAULT ''")
  -- The settlement evaluation packet (lua/core/completions.lua) travels with the row that carries
  -- its wake. It is written once, when the child settles and before any model turn, and read back
  -- verbatim, so a wake delivered after a restart still starts from the evidence the child left.
  add_column("child_completions", "packet", "TEXT NOT NULL DEFAULT ''")
  -- A queued steering message can carry the same attached images a normal turn does. The bytes live
  -- in the same content-addressed attachments store; this column only holds the reference list, so
  -- the inbox stays a bounded queue rather than a second copy of the pictures.
  add_column("steering_inbox", "images", "TEXT NOT NULL DEFAULT '[]'")
  -- Rows written before the state was renamed kept the wording of the claim we used to
  -- make: "died after a tool result", "died right after a compaction". Nobody observed
  -- those deaths - a live run was reported as interrupted fourteen times in a row - so
  -- the stored detail is corrected rather than preserved. The facts (seq, time, count)
  -- are in their own columns and are untouched. Idempotent: a second run matches nothing.
  exec("UPDATE sessions SET interrupted_reason = replace(interrupted_reason, 'died after a tool result', 'stopped after a tool result') WHERE interrupted_reason LIKE '%died after a tool result%'")
  exec("UPDATE sessions SET interrupted_reason = replace(interrupted_reason, 'died right after a compaction', 'stopped right after a compaction') WHERE interrupted_reason LIKE '%died right after a compaction%'")
  exec("UPDATE sessions SET interrupted_reason = replace(interrupted_reason, 'died after a decision', 'stopped after a step') WHERE interrupted_reason LIKE '%died after a decision%'")
end

-- The schema this binary writes. Bump it with any migration a previous binary would misread.
local SCHEMA_VERSION = 1

-- WHAT THIS BINARY'S SETUP WOULD APPLY, as one number: the schema plus the code that migrates (this file and
-- telemetry's setup). FNV-1a 64 over their bytes - no host hash is needed and a collision costs one skipped
-- idempotent migration at worst... which is why the inputs are the whole files: any edit to them re-migrates once.
local function setup_fingerprint()
  -- Test seam (scripts/test-memory-setup-once.sh): two builds sharing one store, without building two binaries.
  local forced = os.getenv("WA_SETUP_FINGERPRINT")
  if forced and forced ~= "" then return forced end
  local parts = {}
  for _, name in ipairs({ "lua/core/schema.sql", "lua/core/memory.lua", "lua/core/telemetry.lua" }) do
    parts[#parts + 1] = (EMBEDDED and EMBEDDED[name]) or host.read_file(name) or ("missing:" .. name)
  end
  local text = table.concat(parts, "\0")
  local h = -3750763034362895579 -- 0xcbf29ce484222325
  for i = 1, #text do
    h = h ~ text:byte(i)
    h = h * 1099511628211
  end
  return string.format("%016x", h)
end
M._setup_fingerprint = setup_fingerprint

-- A DATA MIGRATION IS NEVER ONE FULL-TABLE STATEMENT UNDER THE WRITE LOCK (wa-always-opens item 2, 30/11).
-- The span-kind rename (`turn` -> step, `turn_span` -> run, `llm` -> model_call) ran as three UPDATEs inside setup's
-- one transaction on every start of every wa process, and `kind` has no index: measured on avell's 2.8 GB store
-- (774,105 rows), page cache cold, 52.4 s + 11.8 s holding the write lock - what kept Victor out of wa for ~70 s.
-- Now: done once (meta 'harness_kinds_renamed'); it first ASKS, as a read (a WAL read blocks no writer), whether any
-- row has an old kind; then writes in rowid chunks of RENAME_CHUNK rows, one short transaction each. Interrupted, it
-- records nothing, and the next start continues where the rows say (the WHERE skips rows already renamed).
local RENAME_CHUNK = 2000
M._rename_chunk = function(n) RENAME_CHUNK = n end
local function rename_harness_kinds()
  if not table_exists("harness_events") or meta_get("harness_kinds_renamed") then return end
  local old = "kind IN ('turn','turn_span','llm')"
  local first = query("SELECT MIN(rowid) AS lo, MAX(rowid) AS hi FROM harness_events WHERE " .. old)[1] or {}
  local lo, hi = tonumber(first.lo), tonumber(first.hi)
  if lo then
    while lo <= hi do
      in_transaction(function()
        exec("UPDATE harness_events SET kind = CASE kind WHEN 'turn' THEN 'step' WHEN 'turn_span' THEN 'run' ELSE 'model_call' END"
          .. " WHERE rowid >= ? AND rowid < ? AND " .. old, { lo, lo + RENAME_CHUNK })
      end)
      lo = lo + RENAME_CHUNK
    end
  end
  in_transaction(function() meta_set("harness_kinds_renamed", host.now()) end)
end

function M.setup()
  -- Migrations are idempotent but they WRITE. Every interpreter opens its own
  -- connection now, so a second interpreter booting while another holds a write
  -- transaction would block on the write lock (and fail with "database is
  -- locked") merely to re-run DDL that is already applied. The first interpreter
  -- in the process migrates; the rest trust the schema and use their connection.
  if host.db_ready and host.db_ready() then return end
  -- A database a newer binary has migrated is refused rather than written with an older idea of the
  -- schema (MEMORY.md used to rely on the operator remembering to roll the data back with the binary).
  local version = tonumber((query("PRAGMA user_version")[1] or {}).user_version) or 0
  if version > SCHEMA_VERSION then
    error(string.format("database_newer_than_binary: schema %d, this binary knows %d - upgrade wa or restore a backup",
      version, SCHEMA_VERSION))
  end
  -- ALREADY APPLIED: a READ, never the write lock (wa-always-opens item 2, 30/11). Every wa process - the CLI,
  -- serve, every idle-reads child the TUI starts per tick - ran the whole migration below in one write
  -- transaction on every start; on a 2.8 GB store with a cold page cache that held the write lock for over a
  -- minute. When this store already carries this binary's fingerprint, there is nothing to apply.
  -- One meta row PER fingerprint applied, never one value: two builds share a store (the installed wa and a
  -- build-tree wa, an old serve and a new CLI, a blue-green swap), and a single value would flip between them and
  -- re-migrate on every start - exactly while the factory runs.
  local fingerprint = setup_fingerprint()
  local applied_key = "setup_applied:" .. fingerprint
  local function applied() return version == SCHEMA_VERSION and table_exists("meta") and meta_get(applied_key) ~= nil end
  if applied() then
    if os.getenv("WA_SETUP_TRACE") == "1" then io.stderr:write("setup: already applied\n") end
    return
  end
  -- All of it is one transaction under the write lock: `wa serve` and a CLI `wa` booting together both
  -- ran "check, then ALTER" and one failed on "duplicate column"; a crash mid-way left a half-renamed
  -- database. SQLite DDL is transactional, so now it is all applied or none of it.
  in_transaction(function()
  -- RE-CHECKED UNDER THE LOCK: two processes starting on a new build both read "absent" above; the second one
  -- gets the lock after the first committed, sees its row, and applies nothing.
  if applied() then
    if os.getenv("WA_SETUP_TRACE") == "1" then io.stderr:write("setup: already applied (seen under the lock)\n") end
    return
  end
  if os.getenv("WA_SETUP_TRACE") == "1" then io.stderr:write("setup: applying " .. fingerprint .. "\n") end
  -- The shape migration runs *before* the schema. `schema.sql` creates `messages`, so a rename that
  -- arrived after it would find the name taken, skip, and strand the old rows in a table nothing reads
  -- any more. Renaming first moves the rows; the schema then fills in whatever a fresh database lacks.
  migrate_shape()
  local schema = (EMBEDDED and EMBEDDED["lua/core/schema.sql"]) or host.read_file("lua/core/schema.sql")
  if not schema then error("schema_missing") end
  exec(schema)
  if os.getenv("WA_SETUP_FAIL_AFTER_SCHEMA") == "1" then error("setup_test_failure: injected after the schema (WA_SETUP_FAIL_AFTER_SCHEMA)") end

  -- The journal's vocabulary changed with the rename, and the old log is kept exactly as it was.
  -- Rewriting it would erase which word each entry was written with, and the log is the record of what
  -- happened - so entries written before this moment say `turn`, entries after say `message`, and a
  -- reader accepts both. The boundary is *recorded* rather than inferred, so a later reader splits the
  -- log by era instead of guessing from the commit graph. Nothing is pruned: the journal is read only
  -- by the sync loop and never enters a prompt, so its old words cannot mislead an agent, while the
  -- entries themselves are the evidence this project exists to keep.
  --
  -- Recorded here rather than in `migrate_shape()`, which deliberately runs *before* the schema: `meta`
  -- does not exist yet at that point, and creating it in two places is how the two definitions drift.
  if not meta_get("journal_kind") then
    meta_set("journal_kind", "message")
    meta_set("journal_kind_legacy", "turn")
    meta_set("journal_kind_changed_at", host.now())
  end

  migrate()
  dofile("lua/core/telemetry.lua").setup()
  -- Threads that predate naming are all called "chat", which tells the reader nothing and makes a
  -- list of them unusable. Name them from their first user message, once: after this the name
  -- belongs to the thread, and only a thread without one gets named again.
  for _, row in ipairs(query("SELECT id FROM sessions WHERE title='' OR title='chat'")) do
    local first = query("SELECT content FROM messages WHERE session_id=? AND role='user' ORDER BY seq ASC LIMIT 1", {row.id})
    if first[1] then M.name_session(row.id, first[1].content or "") end
  end
  exec("PRAGMA user_version=" .. SCHEMA_VERSION)
  -- Recorded INSIDE the transaction: a migration that fails or is interrupted rolls this back with everything
  -- else, so the next start retries it.
  meta_set(applied_key, host.now())
  end)
  rename_harness_kinds()
  -- The schema is now present on this connection; later interpreters skip the DDL.
  if host.mark_db_ready then host.mark_db_ready() end
end

-- ---------------------------------------------------------------- memories

-- Store a fact, or correct one in place.
--
-- A wrong fact is the *same* fact with new text, so `id` replaces that entry: one row, one id, and the
-- search row rewritten in the same transaction. Correcting used to need `forget` + `remember`, which
-- left the store holding both versions between the two calls - and a reader in that window (or a crash
-- in it) kept the superseded text, which is exactly how a stale instruction misleads a later turn.
-- Without `id` this is unchanged: a content-identical fact in the same scope still dedupes to its
-- existing id.
function M.remember(content, scope, tags, id)
  if seam_component() then
    local stored, reason = seam_or_native("remember", {
      content = tostring(content or ""),
      scope = scope,
      tags = tags or {},
      id = id,
      origin = seam_origin(),
    })
    if stored ~= nil then return stored.id end
    -- The component's refusals are this function's refusals: an empty or oversized fact raises the
    -- same error the native path raises, and a replace of a row that is not there returns the same
    -- `nil, "memory_not_found"`.
    if reason ~= "seam_disabled" then
      local invalid = tostring(reason):match("^invalid_memory_request:(.+)$")
      if invalid then error(invalid) end
      if tostring(reason):match("^memory_not_found") then return nil, "memory_not_found" end
    end
  end
  content = tostring(content or "")
  if content == "" then error("memory_empty") end
  if #content > 8000 then error("memory_too_large") end
  scope = scope or "global"
  tags = tags or {}
  -- One unit: the row, its search entry and its journal entry. Before, a crash between them left a
  -- memory recall could never find, or one that never replicated; and two interpreters could both pass
  -- the duplicate check. BEGIN IMMEDIATE takes the write lock before the check.
  return in_transaction(function()
  local hash = host.sha256(content)
  if id ~= nil then
    id = tostring(id)
    if id == "" then error("memory_id_required") end
    local rows = query("SELECT scope,content,tags,created_at FROM memories WHERE id=? AND deleted_at IS NULL", {id})
    local row = rows[1]
    -- A guest's scope is a boundary, not a default: a replace may not name another guest's row.
    if not row or (scope:sub(1, 5) == "user:" and row.scope ~= scope) then return nil, "memory_not_found" end
    local stored_tags = json.decode(row.tags) or {}
    local same = row.content == content and #stored_tags == #tags
    if same then
      for i = 1, #tags do if stored_tags[i] ~= tags[i] then same = false; break end end
    end
    -- Re-storing the identical text is a no-op, not churn: no write, no new updated_at, no journal row.
    if same then return id end
    local now = host.now()
    exec("UPDATE memories SET content=?, tags=?, content_sha256=?, updated_at=? WHERE id=? AND deleted_at IS NULL",
         {content, json.encode(tags), hash, now, id})
    exec("DELETE FROM memories_fts WHERE memory_id=?", {id})
    exec("INSERT INTO memories_fts(content,tags,memory_id) VALUES(?,?,?)",
         {content, table.concat(tags, " "), id})
    -- The scope stays the entry's own: a caller's default scope (or a guest's bounded one) is not
    -- permission to move a fact out of the scope that owns it.
    M.journal("memory", id, {
      id = id, scope = row.scope, content = content, tags = tags, source = "user",
      created_at = row.created_at, updated_at = now, content_sha256 = hash,
    })
    return id
  end
  local existing = query(
    "SELECT id FROM memories WHERE scope=? AND content_sha256=? AND deleted_at IS NULL LIMIT 1",
    {scope, hash})
  if #existing > 0 then return existing[1].id end
  -- A guest's scope is bounded, so one caller cannot fill the shared database.
  if scope:sub(1, 5) == "user:" then
    local held = query("SELECT COUNT(*) AS n FROM memories WHERE scope=? AND deleted_at IS NULL", {scope})
    if (tonumber(held[1] and held[1].n) or 0) >= 500 then error("memory_scope_full") end
  end
  local new_id = host.uuid()
  local now = host.now()
  exec("INSERT INTO memories(id,scope,content,tags,source,session_id,created_at,updated_at,content_sha256) " ..
       "VALUES(?,?,?,?,?,?,?,?,?)",
       {new_id, scope, content, json.encode(tags), "user", "", now, now, hash})
  exec("INSERT INTO memories_fts(content,tags,memory_id) VALUES(?,?,?)",
       {content, table.concat(tags, " "), new_id})
  M.journal("memory", new_id, {
    id = new_id, scope = scope, content = content, tags = tags, source = "user",
    created_at = now, updated_at = now, content_sha256 = hash,
  })
  return new_id
  end)
end

local function query_memories(match, limit, scope, exclusive)
  local sql = "SELECT m.id,m.scope,m.content,m.tags,m.source,m.created_at,m.updated_at," ..
              "bm25(memories_fts) AS rank FROM memories_fts " ..
              "JOIN memories m ON m.id=memories_fts.memory_id " ..
              "WHERE memories_fts MATCH ? AND m.deleted_at IS NULL"
  local params = {match}
  if scope and exclusive then
    sql = sql .. " AND m.scope=?"
    params[#params + 1] = scope
  elseif scope then
    sql = sql .. " AND (m.scope=? OR m.scope='global')"
    params[#params + 1] = scope
  else
    -- An unscoped recall (a master's default) leaves out guests' own scopes: what a guest stored is
    -- that guest's text, and surfacing it in a master's context would let a guest plant instructions.
    sql = sql .. " AND m.scope NOT LIKE 'user:%'"
  end
  -- bm25 (lower is better) with a small bonus for recent memories, so of two equally relevant facts the
  -- newer one - usually the correction - comes first. The bonus is at most 1 and fades over months.
  sql = sql .. " ORDER BY rank - 1.0 / (1.0 + (? - m.updated_at) / 2592000.0) LIMIT ?"
  params[#params + 1] = host.now()
  params[#params + 1] = limit
  local rows = query(sql, params)
  for _, row in ipairs(rows) do row.tags = json.decode(row.tags) end
  return rows
end

-- Recall is searched twice on purpose. All terms present is the precise case
-- (a query naming a fact), so it is tried first. A conversational question -
-- "what did I ask you to remember?" - shares no complete term set with the note
-- it is about, so requiring every term returns nothing, and returning nothing
-- here is what made the agent tell the user the memory store was empty while the
-- fact was sitting in it. The second pass matches any term and lets bm25 rank.
-- `exclusive` searches `scope` alone, without the shared `global` scope: a guest's view.
function M.recall(text, limit, scope, exclusive)
  limit = limit or 10
  local rows = seam_or_native("recall", {
    text = tostring(text or ""), limit = limit, scope = scope, exclusive = exclusive and true or false,
  })
  if rows ~= nil then return rows end
  local terms = fts_terms(text)
  if #terms == 0 then return {} end
  local rows = query_memories(table.concat(terms, " AND "), limit, scope, exclusive)
  if #rows == 0 and #terms > 1 then
    -- Any-term matching, minus one-letter words ("a", "e", "o"): those match nearly every row.
    local wide = {}
    for _, term in ipairs(terms) do if #term > 3 then wide[#wide + 1] = term end end
    if #wide > 0 then rows = query_memories(table.concat(wide, " OR "), limit, scope, exclusive) end
  end
  return rows
end

function M.memories(scope, limit)
  limit = limit or 50
  local rows = seam_or_native("list", { scope = scope, limit = limit })
  if rows ~= nil then return rows end
  local sql = "SELECT id,scope,content,tags,source,created_at,updated_at FROM memories WHERE deleted_at IS NULL"
  local params = {}
  if scope then sql = sql .. " AND scope=?"; params[#params + 1] = scope end
  sql = sql .. " ORDER BY updated_at DESC LIMIT ?"
  params[#params + 1] = limit
  local rows = query(sql, params)
  for _, row in ipairs(rows) do row.tags = json.decode(row.tags) end
  return rows
end

-- The scope a stored memory lives in, or nil when there is no such live row.
--
-- A reader needs this to answer "may I delete this?" without loading the content: `forget` took an id and
-- deleted whatever it named, including a fact in a scope the caller could not read (session isolation,
-- finding 10). Ownership is the scope: a guest's memories are `user:<id>`, the shared ones are `global`
-- and the operator's.
function M.scope_of(memory_id)
  if type(memory_id) ~= "string" or memory_id == "" then return nil end
  local rows = query("SELECT scope FROM memories WHERE id=? AND deleted_at IS NULL", {memory_id})
  return rows[1] and rows[1].scope or nil
end

-- May this caller delete this fact? The SCOPE decides, exactly as it does for reading: a caller with a
-- scope deletes only from that scope, and a caller with none (the operator) may delete anything. An id that
-- names no live row is not deletable by a scoped caller either - an id is not an authorization (session
-- isolation, finding 10).
function M.may_delete(memory_id, caller_scope)
  local scope = M.scope_of(memory_id)
  if not scope then return false, "memory_not_found" end
  if caller_scope and scope ~= caller_scope then return false, "forget_forbidden_scope" end
  return true
end

function M.forget(memory_id)
  local forgotten = seam_or_native("forget", { id = tostring(memory_id or ""), origin = seam_origin() })
  if type(forgotten) == "table" then return forgotten.retired == true end
  return in_transaction(function()
    local now = host.now()
    local result = exec("UPDATE memories SET deleted_at=?, updated_at=? WHERE id=? AND deleted_at IS NULL",
                        {now, now, memory_id})
    if (result.changes or 0) > 0 then
      exec("DELETE FROM memories_fts WHERE memory_id=?", {memory_id})
      -- Journalled, so a forgotten memory is forgotten on every peer too (it used to stay there).
      M.journal("memory", memory_id, { id = memory_id, deleted_at = now, updated_at = now }, "delete")
    end
    return (result.changes or 0) > 0
  end)
end

-- `meta` is the node's key/value table.
function M.meta_get(key)
  return meta_get(key)
end

function M.meta_set(key, value)
  return meta_set(key, value)
end

local apply_entry

function M.stats()
  local function count(sql)
    local rows = query(sql)
    return rows[1] and rows[1]["COUNT(*)"] or 0
  end
  return {
    memories = count("SELECT COUNT(*) FROM memories WHERE deleted_at IS NULL"),
    sessions = count("SELECT COUNT(*) FROM sessions"),
    messages = count("SELECT COUNT(*) FROM messages"),
    runs = count("SELECT COUNT(*) FROM runs"),
  }
end

-- ---------------------------------------------------------------- sessions
-- A session is a resumable thread. `mode` is 'default' (compacted: user,
-- assistant and one-line tool traces, pruned after N days) or 'debug' (everything
-- verbatim, kept forever) so a failing task can be reproduced and turned into a
-- fixture.

-- `opts.id` starts the session under a name the caller already chose. A client that
-- wants a *new* thread says so by naming one it knows is unused; letting it pick the
-- name means the id it is holding and the id the node stored are the same thing, with
-- no round trip in which the node could answer "started" and hand back something else.
function M.start_session(route_id, objective, opts)
  opts = opts or {}
  local id = opts.id or host.uuid()
  local now = host.now()
  -- `parent_session_id` links a subagent's transcript to its parent without
  -- writing the parent's. A normal session stores NULL, which is what lets
  -- `ensure_session` reuse it; a subagent session always stores a value (possibly
  -- empty when it has no conversation), which keeps normal routing out of it.
  -- Written as two inserts rather than one with a nil parameter: a nil in the
  -- parameter array makes it sparse, the JSON encoder drops the tail, and the
  -- insert fails "got 9, needed 10" (the bug that cost an afternoon in apply_entry).
  local parent = opts.parent_session_id
  if parent == nil and route_id == "subagent" then parent = "" end
  local base = {id, route_id or "", objective or "", now, opts.user_id or "master",
                opts.node_id or "", opts.title or objective or "", opts.mode or "default", now}
  local required = opts.workspace_required == true
  if parent ~= nil then
    exec("INSERT INTO sessions(id,route_id,objective,started_at,user_id,node_id,title,mode,updated_at,parent_session_id,workspace_required,workspace_state) " ..
         "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
         {base[1], base[2], base[3], base[4], base[5], base[6], base[7], base[8], base[9], parent,
          required and 1 or 0, required and "pending" or "unbound"})
  else
    exec("INSERT INTO sessions(id,route_id,objective,started_at,user_id,node_id,title,mode,updated_at,workspace_required,workspace_state) " ..
         "VALUES(?,?,?,?,?,?,?,?,?,?,?)", {base[1],base[2],base[3],base[4],base[5],base[6],base[7],base[8],base[9],
           required and 1 or 0, required and "pending" or "unbound"})
  end
  M.journal("session", id, M.session(id))
  return id
end

-- Reuse the newest open session for this (user, node) pair, or start one.
-- Child (subagent) sessions are excluded: a normal turn must never land in a
-- child's transcript just because it is the newest open row for the pair.
-- A session another node started (`objective='remote'`, `lua/core/session_watch.lua`) is excluded for
-- the same reason, from the other side: it belongs to the master that asked for it, and a bare
-- `wa chat` on this node asking for "the newest open thread" must not silently adopt work it did not
-- request. It is still an ordinary session - `wa chat --session <id>` reaches it by name.
-- THE CLAIM IS MINTED WITH THE LEASE (session isolation, item 7 round 4).
--
-- `ensure_session` minted a lease per admission and then wrote NO presence row for the thread it chose,
-- so the next unnamed admission in the same process saw no claim at all, took the same "nobody is in it"
-- branch, and resumed the same conversation - two unnamed requests sharing one thread, which is exactly
-- what finding 6 measured. The wrapper takes the claim before answering, so the row exists from the moment
-- the lease does.
function M.ensure_session(user_id, node_id, title, opts)
  opts = opts or {}
  local chosen, note = M.ensure_session_choose(user_id, node_id, title, opts)
  if type(chosen) == 'string' and chosen ~= "" then
    local lease = tostring(opts.lease or "")
    -- Only a caller that HAS a lease claims one: an unnamed agent path keeps the pid+boot rule it had.
    if lease ~= "" then pcall(M.presence_begin, chosen, { lease = lease, role = tostring(opts.role or "run") }) end
  end
  return chosen, note
end

function M.ensure_session_choose(user_id, node_id, title, opts)
  opts = opts or {}
  user_id = user_id or "master"
  node_id = node_id or ""
  local rows = query(
    "SELECT id FROM sessions WHERE user_id=? AND node_id=? AND ended_at IS NULL " ..
    "AND parent_session_id IS NULL AND (objective IS NULL OR (objective<>'subagent' AND objective<>'remote' AND objective<>'coordinator')) " ..
    "ORDER BY started_at DESC LIMIT 1", {user_id, node_id})
  if #rows > 0 then
    local newest = rows[1].id
    -- NEVER attach a run to a thread a live process is serving (session isolation, finding 6).
    --
    -- The newest open row is not evidence that nobody is in it: `presence_begin` is the claim a live
    -- interpreter takes, and `presence_live` is what "this session is live" means on this node
    -- (`finish_session` already refuses to close a row under another live process for the same reason).
    -- A run with no thread id used to resume that row anyway, so two conversations wrote ONE transcript:
    -- their messages interleaved and each one's tool results landed under the other's turns.
    local live = M.presence_live(newest, 900)
    if not live then return newest end
    -- WHO holds it: the RUN, not the process. Inside one `wa serve` every run shares one pid, so the
    -- round-1 rule ("another pid is another writer") answered "mine" to every run of the server, and two
    -- unnamed runs wrote ONE transcript - the leak finding 6 exists to stop, still open under the only
    -- runtime this node actually serves conversations with (item 6 round 2).
    local mine = tostring(opts.lease or "")
    local held = tostring(live.lease or "")
    if held ~= "" or mine ~= "" then
      -- A lease is decisive when either side has one, and the sentence names the run. A row written
      -- before the column existed ('' on both sides) falls through to the old pid+boot rule.
      if held ~= "" and held == mine then return newest end
      if held == "" and mine ~= "" then
        local holder = M.process_identity()
        if holder.pid ~= 0 and tonumber(live.pid) == holder.pid
            and (live.boot == nil or live.boot == holder.boot) then
          -- A row with no lease held by THIS process is this process's own older claim.
          return newest
        end
      end
      local started = M.start_session(node_id, title or "chat", { user_id = user_id, node_id = node_id, title = title or "chat" })
      local held_by = held ~= "" and ("run " .. held) or ("pid " .. tostring(live.pid))
      return started, "thread_busy: the newest open conversation " .. tostring(newest) ..
        " is being served by " .. held_by .. ", so this run started " .. tostring(started)
    end
    local who = M.process_identity()
    -- The caller's own process may already hold it (a second turn in the same interpreter): that is not
    -- a second writer, so it keeps its thread.
    if who.pid ~= 0 and tonumber(live.pid) == who.pid and (live.boot == nil or live.boot == who.boot) then
      return newest
    end
    -- Busy: start a new thread, and SAY which one and why (the second return is the sentence).
    local started = M.start_session(node_id, title or "chat", { user_id = user_id, node_id = node_id, title = title or "chat" })
    return started, "thread_busy: the newest open conversation " .. tostring(newest) ..
      " is being served by pid " .. tostring(live.pid) .. ", so this run started " .. tostring(started)
  end
  return M.start_session(node_id, title or "chat", { user_id = user_id, node_id = node_id, title = title or "chat" })
end

function M.session(session_id)
  local rows = query("SELECT * FROM sessions WHERE id=?", {session_id})
  return rows[1]
end

-- Tool discovery and dispatch can run before setup on a standalone host. Only a
-- genuinely absent session ledger can skip this check; never swallow a read error.
-- Avoid loading ordinary sessions (including their summaries) on every nested call.
function M.coordinator_session(session_id)
  if not (host.db_ready and host.db_ready()) and not table_exists("sessions") then return end
  local rows = query("SELECT id,user_id,parent_session_id,ended_at,objective FROM sessions WHERE id=? AND objective='coordinator'", {session_id})
  return rows[1]
end

-- Ownership-only read: do not materialize a potentially large stored summary either.
function M.session_owner(session_id)
  local rows = query("SELECT id,user_id FROM sessions WHERE id=?", {session_id})
  return rows[1]
end

-- Fork an immutable transcript prefix into a new, independently writable conversation.
-- A boundary must be an existing non-summary message and may not leave a tool call
-- unresolved. Copied rows get new identities and local sequence numbers; the source
-- remains untouched and the new session starts without its parent's lossy summary or cwd.
function M.fork_session(source_id, boundary_seq, user_id)
  local source = M.session(source_id)
  if not source then return nil, "unknown_session" end
  if source.user_id ~= user_id then return nil, "forbidden" end
  boundary_seq = tonumber(boundary_seq)
  if not boundary_seq or boundary_seq < 1 or boundary_seq % 1 ~= 0 then return nil, "invalid_boundary" end
  local rows = query("SELECT * FROM messages WHERE session_id=? AND seq<=? ORDER BY seq", {source_id, boundary_seq})
  if #rows == 0 or rows[#rows].seq ~= boundary_seq or rows[#rows].role == "summary" then
    return nil, "invalid_boundary"
  end
  local pending, prefix = {}, {}
  for _, row in ipairs(rows) do
    if row.role ~= "summary" then
      local calls = decode(row.tool_calls or "[]") or {}
      for _, call in ipairs(calls) do
        local id = call.id or (call["function"] and call["function"].id)
        if not id or id == "" or pending[id] then return nil, "invalid_tool_history" end
        pending[id] = true
      end
      if row.role == "tool" then
        if not row.tool_call_id or not pending[row.tool_call_id] then return nil, "invalid_tool_history" end
        pending[row.tool_call_id] = nil
      end
      prefix[#prefix + 1] = row
    end
  end
  if next(pending) then return nil, "incomplete_tool_exchange" end

  local id = host.uuid()
  local now = host.now()
  local title = "Fork: " .. tostring(source.title or source_id)
  in_transaction(function()
    exec("INSERT INTO sessions(id,route_id,objective,parent_session_id,fork_parent_id,fork_parent_seq,started_at,ended_at,user_id,node_id,title,mode,summary,summarized_until,updated_at,worktree,workspace_required,workspace_state) VALUES(?,?,?,NULL,?,?,?,NULL,?,?,?,?,'',0,?,'',1,'pending')",
      {id, source.route_id or "", "fork", source_id, boundary_seq, now,
       source.user_id, source.node_id, title, source.mode or "default", now})
    for seq, row in ipairs(prefix) do
      local new_id = host.uuid()
      exec("INSERT INTO messages(id,session_id,seq,role,content,images,tool_calls,tool_call_id,tool_name,tokens,ms,ok,debug,trace,changes,created_at,reasoning,phase) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        {new_id,id,seq,row.role,row.content or "",row.images or "[]",row.tool_calls or "[]",row.tool_call_id or "",row.tool_name or "",row.tokens or 0,row.ms or 0,row.ok or 1,row.debug or 0,row.trace or "[]",row.changes or "{}",row.created_at or now,row.reasoning or "",row.phase or ""})
      exec("INSERT INTO messages_fts(content,session_id,message_id) VALUES(?,?,?)", {row.content or "",id,new_id})
      M.journal("message", new_id, {id=new_id,session_id=id,seq=seq,role=row.role,content=row.content or "",images=decode(row.images or "[]") or {},tool_calls=decode(row.tool_calls or "[]") or {},tool_call_id=row.tool_call_id or "",tool_name=row.tool_name or "",tokens=row.tokens or 0,ms=row.ms or 0,ok=row.ok or 1,debug=row.debug or 0,trace=decode(row.trace or "[]") or {},changes=decode(row.changes or "{}") or {},reasoning=row.reasoning or "",phase=row.phase or "",created_at=row.created_at or now})
    end
    M.journal("session", id, M.session(id))
  end)
  return id
end

-- The most recently used session for this (user, node) pair, open or finished.
-- `wa chat --continue` resumes the thread the user was last in: a session ends
-- when its process exits, so filtering to open ones would never find anything.
function M.latest_session(user_id, node_id)
  local rows = query(
    "SELECT * FROM sessions WHERE user_id=? AND node_id=? " ..
    "ORDER BY updated_at DESC, started_at DESC LIMIT 1",
    { user_id or "master", node_id or "" })
  return rows[1]
end

-- The newest chat thread that has a turn in it: what `wa --continue` goes back to. Every `wa`
-- opens a session before anything is typed, so the newest row is usually the empty one a
-- just-closed window left behind (`latest_session` returns it, and callers that just created a
-- session rely on that); continuing it would bring back nothing. Subagent threads are not the
-- conversation the reader was having.
function M.latest_thread(user_id, node_id)
  local rows = query(
    "SELECT * FROM sessions WHERE user_id=? AND node_id=? AND COALESCE(objective,'') NOT IN ('subagent','coordinator') " ..
    "AND EXISTS (SELECT 1 FROM messages m WHERE m.session_id=sessions.id) " ..
    "ORDER BY updated_at DESC, started_at DESC LIMIT 1",
    { user_id or "master", node_id or "" })
  return rows[1]
end

-- A SUBAGENT IS A SESSION (subagent redesign phase 1) put a child's lifecycle on its session row (see
-- `migrate` below): kind, child_id, profile, state, result, error and the lease/delivery columns. That is the
-- ledger `lua/core/child_state.lua` reads BY ID (`SELECT *`); it is not part of the thread list's row shape. The
-- list's `state` is the ENGINE view's derived value ('unfinished'/'answered', ...), and it is opt-in
-- (`opts.states`). Returning the lifecycle columns here silently changed every caller: a row listed without
-- the flag carried `state = ""` where it used to carry no key at all (scripts/test-recovery.lua), and the
-- native answer stopped matching the memory component's own projection of the same list
-- (scripts/test-memory-component.lua parity: the component selects an explicit column list, so only the native
-- query leaked). So the native list strips them and the lifecycle stays reachable where step 3 needs it: by
-- session id through child_state.
local LIFECYCLE_COLUMNS = { "kind", "child_id", "profile", "state", "result", "error", "run_started_at", "settled_at",
  "lease_until", "last_progress_at", "delivered_at", "delivered_via", "timeout_s", "host_pid", "host_boot",
  "child_spec" }
local function thread_row(row)
  for _, column in ipairs(LIFECYCLE_COLUMNS) do row[column] = nil end
  return row
end

-- Node-state notes stay in the ledger but are neither a question nor an answer.
-- Use the writer's phase, not text that a reader might also type.
local recovery_turn = "NOT (role='user' AND phase='session_update')"

-- Shared by session discovery, direct reads and FTS, before ranking or LIMIT.
-- Missing or malformed grant data never makes a top-level transcript a peer.
local layer_sql = [[s.kind='child' AND CASE WHEN json_valid(s.child_spec) THEN
  json_type(s.child_spec,'$.depth')='integer' AND json_extract(s.child_spec,'$.depth')>=?
  AND coalesce(json_extract(s.child_spec,'$.remote'),0)=0 END]]
function M.layer_filter() return layer_sql end
function M.layer_visible(id, user, depth)
  return query('SELECT 1 FROM sessions s WHERE s.id=? AND s.user_id=? AND '..layer_sql,{id,user,depth})[1]~=nil
end

-- `opts.states` adds each session's derived state (see "interruptions" below) to
-- the row: the engine view lists threads, and a thread that died mid-answer must
-- be distinguishable from a settled one without opening it.
function M.list_sessions(user_id, limit, opts)
  opts = opts or {}
  limit = limit or 30
  -- The seam carries the thread, its derived state and the last message the state came from; the
  -- readable sentence is built here, by the same `detail_of`, so both paths word it identically and
  -- redaction stays in one place. An `opts` this seam does not model (the `path` filter) keeps the
  -- native query rather than being silently ignored.
  if not opts.path and not opts.layer then
    local rows = seam_or_native("sessions", { user_id = user_id, limit = limit, states = opts.states and true or false })
    if rows and opts.states then
      -- Components that return the literal tail need the native batch query
      -- when a node update is last, not one lookup per affected thread.
      for _, row in ipairs(rows) do
        if row.last_role == "user" and row.last_phase == "session_update" then
          rows = nil
          break
        end
      end
    end
    if rows ~= nil then
      for _, row in ipairs(rows) do
        if opts.states then
          local last = row.last_role and {
            role = row.last_role, ok = row.last_ok, phase = row.last_phase,
            tool_calls = row.last_tool_calls, created_at = row.last_at, trace = row.last_trace,
          } or nil
          row.state_detail = detail_of(row.state, last, nil)
        else
          -- The native query does not derive a state unless it was asked for, and a row without the
          -- key is not the same answer as a row with `state = ""`.
          row.state = nil
        end
        row.last_role, row.last_ok, row.last_phase = nil, nil, nil
        row.last_tool_calls, row.last_at, row.last_trace = nil, nil, nil
      end
      return rows
    end
  end
  local sql = "SELECT s.*, (SELECT COUNT(*) FROM messages t WHERE t.session_id=s.id) AS message_count"
  if opts.states then
    -- The last turn per session, in the same query: one row per thread, no N+1.
    sql = sql .. ", l.role AS last_role, l.ok AS last_ok, l.phase AS last_phase, l.tool_calls AS last_tool_calls, " ..
                "l.created_at AS last_at, l.seq AS last_seq, " ..
                "CASE WHEN l.role='assistant' AND l.ok=0 THEN l.trace ELSE '[]' END AS last_trace"
  end
  sql = sql .. " FROM sessions s"
  if opts.states then
    sql = sql .. " LEFT JOIN messages l ON l.session_id=s.id " ..
                 "AND l.seq=(SELECT MAX(seq) FROM messages WHERE session_id=s.id AND " .. recovery_turn .. ")"
  end
  local params, where = {}, {}
  if user_id and user_id ~= "" then where[#where + 1] = "s.user_id=?"; params[#params + 1] = user_id end
  if opts.layer then where[#where + 1] = layer_sql; params[#params + 1] = opts.layer end
  -- "The last agent session on that repo" (29/10): a session bound to a worktree/source under the
  -- path, or one whose recorded file changes (`messages.changes`, written by every edit/write) name a
  -- file under it. The ledger is the artifact; nothing is written into the repository.
  if type(opts.path) == "string" and opts.path ~= "" then
    local path = opts.path:gsub("/+$", "")
    if path == "" then path = "/" end
    local under = path == "/" and "/" or path .. "/"
    local quoted = json.encode(path)
    where[#where + 1] = "(s.worktree=? OR instr(s.worktree,?)=1 OR s.workspace_source_path=? OR instr(s.workspace_source_path,?)=1 " ..
      "OR EXISTS (SELECT 1 FROM messages c WHERE c.session_id=s.id AND c.changes<>'{}' AND (instr(c.changes,?)>0 OR instr(c.changes,?)>0)))"
    for _, value in ipairs({ path, under, path, under, quoted, json.encode(under):sub(1, -2) }) do params[#params + 1] = value end
  end
  if #where > 0 then sql = sql .. " WHERE " .. table.concat(where, " AND ") end
  sql = sql .. " ORDER BY s.updated_at DESC LIMIT ?"
  params[#params + 1] = limit
  local rows = query(sql, params)
  for _, row in ipairs(rows) do thread_row(row) end
  if opts.states then
    for _, row in ipairs(rows) do
      local last = row.last_seq and { role = row.last_role, ok = row.last_ok, phase = row.last_phase,
        tool_calls = row.last_tool_calls, created_at = row.last_at, trace = row.last_trace } or nil
      row.state = classify(last)
      row.state_detail = detail_of(row.state, last, nil)
      row.last_trace = nil -- Keep the list bounded; original trace lives in the message.
    end
  end
  return rows
end

-- The directory this session's tools run in. '' means the node's own cwd.
function M.session_workspace(session_id)
  if type(session_id) ~= "string" or session_id == "" then return nil end
  local rows = query("SELECT worktree,workspace_required,workspace_state,workspace_branch,workspace_base_commit,workspace_source_path,workspace_start_state,workspace_error FROM sessions WHERE id=?", {session_id})
  local row = rows[1]
  if not row then return nil end
  row.required = row.workspace_required == 1
  row.state = row.workspace_state
  row.branch = row.workspace_branch
  row.base_commit = row.workspace_base_commit
  row.source_path = row.workspace_source_path
  row.error = row.workspace_error
  row.start_state = decode(row.workspace_start_state or "{}") or {}
  return row
end

function M.session_worktree(session_id)
  local workspace = M.session_workspace(session_id)
  return workspace and workspace.worktree or ""
end

-- Durable binding and allocation evidence are one session record. A required workspace that
-- is pending/failed is intentionally distinct from an old unbound session (which may use cwd).
function M.set_session_workspace(session_id, workspace)
  workspace = workspace or {}
  exec("UPDATE sessions SET worktree=?,workspace_required=?,workspace_state=?,workspace_branch=?,workspace_base_commit=?,workspace_source_path=?,workspace_start_state=?,workspace_error=? WHERE id=?",
    {workspace.worktree or "", workspace.required and 1 or 0, workspace.state or "unbound",
     workspace.branch or "", workspace.base_commit or "", workspace.source_path or "",
     json.encode(workspace.start_state or {}), workspace.error or "", session_id})
  M.journal("session", session_id, M.session(session_id))
  return M.session_workspace(session_id)
end

function M.require_session_workspace(session_id)
  local current = M.session_workspace(session_id)
  if not current then return nil, "unknown_session" end
  if current.required then return current end
  current.required, current.state = true, "pending"
  return M.set_session_workspace(session_id, current)
end

-- Point a session at a checkout. Not a usage event, so `updated_at` is left alone: the session
-- list is ordered by last use, and changing where the work happens is not using the thread.
function M.set_session_worktree(session_id, path)
  path = tostring(path or "")
  exec("UPDATE sessions SET worktree=? WHERE id=?", {path, session_id})
  M.journal("session", session_id, M.session(session_id))
  return path
end

-- The directory this session's runs start in, when it has no worktree. '' means "nothing recorded".
function M.session_cwd(session_id)
  local rows = query("SELECT run_cwd FROM sessions WHERE id=?", {session_id})
  local value = rows[1] and rows[1].run_cwd
  return type(value) == "string" and value or ""
end

-- Record it once, at the session's first run: the directory a session is served from is a fact about the
-- session, not about whichever process serves the next turn. A later call does not overwrite it (the first
-- answer is the one the user's shell was in); a worktree binding still wins over it in `session_cwd`
-- (lua/core/tools.lua), because a bound checkout is a stronger statement than a starting directory.
function M.set_session_cwd(session_id, path)
  path = tostring(path or "")
  exec("UPDATE sessions SET run_cwd=? WHERE id=?", {path, session_id})
  M.journal("session", session_id, M.session(session_id))
  return path
end

function M.set_session_mode(session_id, mode)
  mode = (mode == "debug") and "debug" or "default"
  exec("UPDATE sessions SET mode=?, updated_at=? WHERE id=?", {mode, host.now(), session_id})
  M.journal("session", session_id, M.session(session_id))
  return mode
end

function M.set_session_summary(session_id, until_seq, summary)
  exec("UPDATE sessions SET summarized_until=?, summary=?, updated_at=? WHERE id=?",
       {until_seq, summary or "", host.now(), session_id})
  M.journal("session", session_id, M.session(session_id))
end

-- ---------------------------------------------------------------- presence
--
-- Who is running a session *now*, as a process. A session row's `ended_at` says a conversation was
-- ended; it never said a process was gone, and readers treated it as if it did: the landing queue
-- refused a live session whose row a node restart had closed, and a piped `wa chat` closed its
-- caller's own row on the way out (`M:close`). This is the fact those readers actually need, kept
-- beside the transcript and owned by the process that serves the session:
--
--   begin  the process claims the session (one row; a second process replaces it, which is honest -
--          the last process to start serving the thread is the one a reader should find)
--   beat   refreshed while the process works, so a row is only live while its owner is
--   end    the process lets go: deleted, and only by the owner (same pid and boot)
--
-- A reader treats it as evidence, never as proof on its own: `scripts/lib/landing-queue.mjs` asks
-- the operating system whether the pid is alive before it believes the row.
local presence_identity = nil
-- Whether this ledger has the presence table. The table ships in lua/core/schema.sql, and a binary
-- built before it embeds an older schema, so the first read decides once for the process: a missing
-- table means "no presence signal here" (the callers fall back to the row's own evidence), never an
-- error on a path - a run ending, a beat - that has nothing to do with presence.
local presence_ready = nil
local function presence_table()
  if presence_ready ~= nil then return presence_ready end
  local found = false
  local ok, rows = pcall(query, "SELECT name FROM sqlite_master WHERE type='table' AND name='session_presence'", {})
  if ok and type(rows) == "table" then found = rows[1] ~= nil end
  presence_ready = found
  return found
end
M.presence_table = presence_table
local function process_identity()
  if presence_identity then return presence_identity end
  -- Published on the module (`M.process_identity`) so a reader ABOVE this line can ask who it is without
  -- a second implementation of the same question: `ensure_session` compares a presence row's pid with it.
  local identity = { pid = 0, boot = "" }
  -- THE CHEAP PAIR FIRST, and `runtime_info` only when the binary does not know it (an older one).
  -- `host.process_identity` answers the same two values and reads nothing; `host.runtime_info` answers
  -- them beside `binary_sha256`, which it can only fill by reading and hashing this whole binary - 66 ms
  -- of a release start, 730 ms of a debug one, measured 23/11 (a piped `wa chat` spent 28% and 52% of its
  -- time to first line there). A presence row needs the pid and the boot tag and never the digest, so
  -- the digest is not paid on the way to it. Neither half is trusted from a binary that cannot say one:
  -- pid 0 refuses the row by name in `presence_begin`, exactly as before.
  local source = type(host.process_identity) == "function" and host.process_identity or host.runtime_info
  local ok, raw = pcall(source)
  local info = ok and type(raw) == "string" and (json.decode(raw) or {}) or {}
  identity.pid = tonumber(info.process_id) or 0
  identity.boot = tostring(info.boot_id or "")
  presence_identity = identity
  return identity
end

function M.process_identity() return process_identity() end

-- WHAT THIS PROCESS LAST CLAIMED, per session: presence_beat re-takes the row with it (see there).
local presence_claims = {}

function M.presence_begin(session_id, opts)
  opts = opts or {}
  if type(session_id) ~= "string" or session_id == "" then return nil, "presence_requires_session" end
  if not presence_table() then return nil, "no_presence_table" end
  local who = process_identity()
  if who.pid == 0 then return nil, "presence_requires_process_id" end
  -- Add the lease column where the table predates it: a scratch ledger, or a database a node wrote before
  -- this round. A row with '' is not trusted for the run rule and falls back to pid+boot.
  add_column("session_presence", "lease", "TEXT NOT NULL DEFAULT ''")
  local now = host.now()
  -- The lease is the RUN, not the process (item 6 round 2): inside one `wa serve` every run shares a pid,
  -- so the pid cannot tell "my own run" from "another run in this same process".
  local lease = tostring(opts.lease or "")
  exec("INSERT INTO session_presence(session_id,pid,boot,role,lease,started_at,heartbeat_at) VALUES(?,?,?,?,?,?,?) "
    .. "ON CONFLICT(session_id) DO UPDATE SET pid=excluded.pid,boot=excluded.boot,role=excluded.role,"
    .. "lease=excluded.lease,started_at=excluded.started_at,heartbeat_at=excluded.heartbeat_at",
    {session_id, who.pid, who.boot, tostring(opts.role or ""), lease, now, now})
  presence_claims[session_id] = { role = tostring(opts.role or ""), lease = lease }
  return { pid = who.pid, boot = who.boot, lease = lease, at = now }
end

function M.presence_beat(session_id)
  if type(session_id) ~= "string" or session_id == "" then return false end
  if not presence_table() then return false end
  local who = process_identity()
  if who.pid == 0 then return false end
  exec("UPDATE session_presence SET heartbeat_at=? WHERE session_id=? AND pid=? AND boot=?",
    {host.now(), session_id, who.pid, who.boot})
  -- A BEAT THAT MOVED NO ROW IS NOT A BEAT (measured 06/12). There is ONE row per session and the last process to
  -- open the session holds it: `wa serve` opened this one, and from then on every turn the terminal's own process
  -- served updated "WHERE pid = mine" - nothing - so the heartbeat stood still while the session was working.
  -- The landing lane read that as owner_ended, rejected two proved branches and stopped itself twice. The process
  -- that is serving a step IS the live one: when the row names another process, this one takes it back with
  -- what it claimed when it opened the session.
  local claim = presence_claims[session_id]
  if claim then
    local ok, rows = pcall(query, "SELECT pid,boot FROM session_presence WHERE session_id=?", { session_id })
    local row = ok and type(rows) == "table" and rows[1] or nil
    if not row or tonumber(row.pid) ~= who.pid or tostring(row.boot or "") ~= who.boot then
      M.presence_begin(session_id, claim)
    end
  end
  return true
end

function M.presence_end(session_id)
  if type(session_id) ~= "string" or session_id == "" then return false end
  if not presence_table() then return false end
  local who = process_identity()
  presence_claims[session_id] = nil
  exec("DELETE FROM session_presence WHERE session_id=? AND pid=? AND boot=?",
    {session_id, who.pid, who.boot})
  return true
end

-- THE END AN OPERATOR ASKED FOR, AND THE ONE A DEATH LEFT (U2, measured 05/12): `wa session end` writes a
-- self_wake_pauses row kind='end'; a host that stops writes ended_at and no such row. A wake that finds the
-- session ended and no operator end is a session coming back after its host restarted - it is live, and a
-- lease that refused it as owner_ended was reading a death that was only a restart.
function M.ended_by_operator(session_id)
  if type(session_id) ~= "string" or session_id == "" then return false end
  local ok, rows = pcall(query, "SELECT 1 AS held FROM self_wake_pauses WHERE session_id=? AND kind='end'", { session_id })
  if not ok or type(rows) ~= "table" then return false end
  return rows[1] ~= nil
end

-- <session_id> <self_wake> -> bool: THE ONE PLACE A WAKE MAY REOPEN A SESSION (U2, measured 05/12). A wake
-- reopens a session its host died under; it never reopens one an operator ended by name, because that end is
-- a decision and a restart is not.
function M.reopen_after_wake(session_id, self_wake)
  if self_wake and M.ended_by_operator(session_id) then return false end
  return M.reopen_session(session_id)
end

function M.presence(session_id)
  if not presence_table() then return nil end
  add_column("session_presence", "lease", "TEXT NOT NULL DEFAULT ''")
  local rows = query("SELECT session_id,pid,boot,role,lease,started_at,heartbeat_at FROM session_presence WHERE session_id=?",
    {session_id})
  return rows[1]
end

-- The row when it is recent enough to believe and belongs to a process this node has not declared
-- dead. `max_age` is the caller's tolerance: a heartbeat is cheap, so a live worker is never older
-- than one round; a row that stopped beating is reported as stale, never as live.
function M.presence_live(session_id, max_age)
  if not presence_table() then return nil, "no_presence_table" end
  local row = M.presence(session_id)
  if not row then return nil, "no_presence" end
  local age = math.max(0, host.now() - (tonumber(row.heartbeat_at) or 0))
  if max_age and age > max_age then return nil, "stale_presence", row end
  return row
end

-- A SESSION A PROCESS OPENS AGAIN IS LIVE AGAIN (R3, Fable 03/12). `ended_at` is written by finish_session and
-- cleared HERE and nowhere else: a resumed chat or a mission amend that reopens a closed session is live, and a wake it
-- schedules must not be retired by the bound on a close that happened before it (lua/core/selfloop.lua retire_ended),
-- nor held by an end by name that came before it.
-- The one caller is lua/core/agent.lua M.new, for every opener except a subagent and a wake's own turn.
function M.reopen_session(session_id)
  if type(session_id) ~= "string" or session_id == "" then return false end
  local changed = exec("UPDATE sessions SET ended_at=NULL, updated_at=? WHERE id=? AND ended_at IS NOT NULL",
    {host.now(), session_id})
  -- AN END BY NAME DOES NOT OUTLIVE A PERSON COMING BACK (Fable 03/12): the 'end' hold `wa session end` leaves
  -- (lua/core/selfloop.lua end_session) goes with the reopen, so what the returning session schedules fires. A PARK
  -- is the operator's word and is not touched here; only `wa session release` lifts it. The table may not exist yet
  -- on a ledger that never held a wake, so the delete is never fatal.
  pcall(exec, "DELETE FROM self_wake_pauses WHERE session_id=? AND kind='end'", {session_id})
  return (tonumber(type(changed) == "table" and changed.changes) or 0) == 1
end

function M.finish_session(session_id)
  -- A row is closed by the conversation, not by a process saying goodbye. Another live process
  -- serving this session is the one fact that must win: its presence row and its run claim are
  -- what "this session is live" means now, and closing the row under it is exactly what made a
  -- live session look ended to the landing queue (10/11). Returns false and the pid, so a caller
  -- can say why instead of pretending.
  local live = M.presence_live(session_id, 900)
  local who = process_identity()
  if live and tonumber(live.pid) ~= who.pid then
    return false, "session_live_in_process:" .. tostring(live.pid)
  end
  exec("UPDATE sessions SET ended_at=?, updated_at=? WHERE id=? AND ended_at IS NULL",
       {host.now(), host.now(), session_id})
  M.journal("session", session_id, M.session(session_id))
  return true
end

-- ---------------------------------------------------------------- messages

local cached_origin = nil
local function origin()
  if cached_origin == nil then
    local ok, raw = pcall(host.node_identity)
    local identity = ok and raw and json.decode(raw) or nil
    cached_origin = (identity and identity.node_id) or ""
  end
  return cached_origin
end

-- Append a mutation to the replication journal. Every write that should reach
-- peers goes through here; applying a remote entry does NOT journal it again.
function M.journal(kind, entity_id, payload, op)
  exec("INSERT INTO journal(kind,entity_id,op,origin,payload,created_at) VALUES(?,?,?,?,?,?)",
       {kind, entity_id, op or "upsert", origin(), json.encode(payload), host.now()})
end

-- -------------------------------------------------------------------- images
-- User attachments and images returned by `read` live on disk, content-addressed
-- by sha256, and are referenced from a turn by identity. Three reasons it is a file and not a column:
--   1. `messages.content` is FTS-indexed; base64 there would poison every search.
--   2. The same screenshot pasted twice is stored once.
--   3. The path is stable, so replays and fixtures can resolve it.
--
-- The bytes are stored base64 *as text*, because the host's read_file/write_file
-- are UTF-8 text only (rust/wa-capabilities/src/host.rs). Encoding is therefore part of
-- the on-disk format, not an implementation detail to change casually.

local BASE64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

-- Renaming a thread (/sessions, r on a row): the title is the name the reader sees in every list, so it
-- is the session's own row and nothing else changes. An empty name is refused rather than stored - a
-- blank title is what an unnamed session already has, and clearing a name a reader typed is not
-- something a keypress should do quietly.
function M.rename_session(session_id, title)
  session_id, title = tostring(session_id or ""), tostring(title or "")
  title = title:gsub("^%s+", ""):gsub("%s+$", "")
  if session_id == "" or title == "" then return false end
  if #title > 200 then title = title:sub(1, 200) end
  exec("UPDATE sessions SET title = ? WHERE id = ?", { title, session_id })
  return true
end

-- One indexed first-turn lookup per requested session, in one host call.
function M.first_user_lines(ids)
  local lines = {}
  if #ids == 0 then return lines end
  local sql = "SELECT s.id, (SELECT content FROM messages WHERE session_id=s.id AND role='user' " ..
    "ORDER BY seq ASC LIMIT 1) AS content FROM sessions s WHERE s.id IN (?" .. string.rep(",?", #ids - 1) .. ")"
  for _, row in ipairs(query(sql, ids) or {}) do lines[row.id] = row.content end
  return lines
end

-- The FIRST thing a person said in a thread, for the lists that name an unnamed session by it
-- (/sessions): one row, the newest query the store has an index for. A thread with no user turn yet is
-- "" - the caller decides what to show instead.
function M.first_user_line(session_id)
  session_id = tostring(session_id or "")
  if session_id == "" then return "" end
  local rows = query("SELECT content FROM messages WHERE session_id=? AND role='user' ORDER BY seq ASC LIMIT 1",
    { session_id }) or {}
  local row = rows[1]
  return row and tostring(row.content or "") or ""
end

function M.base64_decode(text)
  if type(text) ~= "string" or text == "" then return "" end
  text = text:gsub("%s", ""):gsub("=+$", "")
  local out, buffer, bits = {}, 0, 0
  for i = 1, #text do
    local char = text:sub(i, i)
    local value = BASE64_ALPHABET:find(char, 1, true)
    if value then
      buffer = buffer * 64 + (value - 1)
      bits = bits + 6
      if bits >= 8 then
        bits = bits - 8
        -- Take the top byte and *discard* the bits it used. Keeping them would
        -- let `buffer` grow without bound: past ~13 symbols it exceeds the
        -- exact-integer range, and every later byte is silently wrong (the
        -- length stays correct, so only a byte comparison catches it).
        out[#out + 1] = string.char(math.floor(buffer / (2 ^ bits)) % 256)
        buffer = buffer % (2 ^ bits)
      end
    end
  end
  return table.concat(out)
end

function M.base64_encode(bytes)
  if type(bytes) ~= "string" or bytes == "" then return "" end
  local out = {}
  local function symbol(index) return BASE64_ALPHABET:sub(index + 1, index + 1) end
  for i = 1, #bytes, 3 do
    local remaining = #bytes - i + 1
    local a, b, c = bytes:byte(i), bytes:byte(i + 1), bytes:byte(i + 2)
    -- Pad the group to three bytes of bits, then take four 6-bit symbols. The
    -- final group's spare symbols become '='; taking them from a zeroed byte
    -- would emit a real character and corrupt the output by length alone.
    out[#out + 1] = symbol(math.floor(a / 4))
    out[#out + 1] = symbol((a % 4) * 16 + math.floor((b or 0) / 16))
    out[#out + 1] = remaining > 1 and symbol((b % 16) * 4 + math.floor((c or 0) / 64)) or "="
    out[#out + 1] = remaining > 2 and symbol(c % 64) or "="
  end
  return table.concat(out)
end

-- Extensions we accept, mapped to the mime types the provider will echo back.
-- The gateway itself accepts webp/png/jpeg/gif and rejects anything else, so the
-- check happens here rather than being discovered as a 400 mid-turn.
local IMAGE_TYPES = {
  ["image/png"] = "png", ["image/jpeg"] = "jpg", ["image/webp"] = "webp",
  ["image/gif"] = "gif",
}

function M.image_mime_supported(mime)
  return IMAGE_TYPES[tostring(mime or ""):lower()] ~= nil
end

-- Store an image and return the reference recorded on the turn.
-- A data URL or bare base64 is accepted. Decode/re-encode canonicalises equivalent
-- inputs; the digest is then taken over that canonical base64 because host.sha256's
-- current Lua argument reader is not binary-safe.
function M.store_image(entry)
  local raw = tostring(entry.data or entry.b64 or "")
  local mime = tostring(entry.mime or ""):lower()
  -- Strip a data URL envelope if one was supplied.
  local header, payload = raw:match("^data:([^;,]+);base64,(.*)$")
  if header then
    mime = header:lower()
    raw = payload
  end
  if not M.image_mime_supported(mime) then
    return nil, "unsupported_image_type: " .. (mime ~= "" and mime or "unknown")
  end
  local bytes = M.base64_decode(raw)
  if bytes == "" then return nil, "empty_image" end
  -- Hash the *base64 text*, never the decoded bytes.
  --
  -- host.sha256() reaches Lua through `CStr::from_ptr` (rust/wa-host-support/src/lua.rs),
  -- which stops at the first NUL. A PNG has a NUL at byte 9 of 70, so hashing
  -- the decoded binary hashed an 8-byte prefix: a silent, truncated content
  -- address, where two different images sharing a head would collide. The
  -- encoded form is ASCII by construction, so it hashes in full, and it is also
  -- exactly what we write to disk - so identity and stored bytes agree.
  local encoded_bytes = M.base64_encode(bytes)
  local digest = host.sha256(encoded_bytes)
  local extension = IMAGE_TYPES[mime]
  local directory = paths.data() .. "/attachments/" .. digest:sub(1, 2)
  local path = directory .. "/" .. digest .. "." .. extension
  -- Content-addressed: identical bytes already on disk are already correct.
  if not (host.read_file and host.read_file(path)) then
    local ok = host.write_file and host.write_file(path, encoded_bytes)
    if not ok then return nil, "attachment_write_failed: " .. path end
  end
  return {
    mime = mime,
    sha256 = digest,
    path = path,
    name = tostring(entry.name or (digest:sub(1, 8) .. "." .. extension)),
    bytes = #bytes,
  }
end

-- Read an image back for a provider request: {mime, b64, path, missing}.
function M.load_image(reference)
  local mime = tostring(reference.mime or "image/png")
  local path = tostring(reference.path or "")
  if path == "" and reference.sha256 then
    local extension = IMAGE_TYPES[mime] or "png"
    path = paths.data() .. "/attachments/" .. reference.sha256:sub(1, 2)
      .. "/" .. reference.sha256 .. "." .. extension
  end
  local text = host.read_file and host.read_file(path)
  if not text or text == "" then
    return { mime = mime, path = path, missing = true }
  end
  -- Stored already base64; hand it back as-is so a replay does not re-encode.
  return { mime = mime, path = path, b64 = text }
end

function M.next_seq(session_id)
  local rows = query("SELECT COALESCE(MAX(seq),0)+1 AS seq FROM messages WHERE session_id=?", {session_id})
  return rows[1] and rows[1].seq or 1
end

-- One write unit. `seq` is the transcript's order, and it used to be `MAX(seq)+1` read and then inserted
-- as two statements with no transaction: two writers - the node being replaced and the node that replaced
-- it, or two workers - could read the same MAX, so two messages could share a seq or come out ordered
-- against the turn that produced them. `BEGIN IMMEDIATE` takes the write lock for the whole append, so the
-- read-modify-write is atomic, writers are serialised, and the three writes (message, search row, session
-- touch) are one unit a kill cannot tear in half.
--
-- The lock itself is waited for now (`lua/core/sqlite_busy.lua`, `rust/wa-sqlite`). Measured 2026-11-12:
-- this function was where a RUN DIED - `lua/core/memory.lua:1056: database is locked` - because three
-- relay lanes, `serve`, the placement tick and the CLI all write the one ledger. Only the acquisition is
-- retried: a `BEGIN IMMEDIATE` that failed took no lock, so repeating it cannot half-apply a unit. `fn`
-- is never re-run here - a closure may already have done work outside the database - and a lock met
-- inside it is raised as the named error (`database_busy: ... (retryable)`) for the caller that knows its
-- own unit is safe to repeat (`M.append_turn` does).
in_transaction = function(fn)
  -- Reentrant: a write that is already inside a transaction joins it. The depth is kept on the
  -- interpreter, not in this module, because several modules load their own copy of this file and all
  -- of them share the interpreter's one connection.
  local depth = rawget(_G, "__wa_tx_depth") or 0
  if depth > 0 then return fn() end
  sqlite_busy.retry("BEGIN IMMEDIATE", function()
    local taken, problem = try_exec("BEGIN IMMEDIATE")
    if not taken then error(problem, 0) end
  end)
  rawset(_G, "__wa_tx_depth", 1)
  local ok, result, reason = pcall(fn)
  rawset(_G, "__wa_tx_depth", 0)
  if not ok then
    pcall(try_exec, "ROLLBACK")
    error(result, 0)
  end
  -- The commit is retried on its own, never the body. A `COMMIT` that returns busy has NOT committed
  -- and the transaction is still open, so repeating it is what SQLite asks for; `no transaction is
  -- active` after such a refusal means an earlier attempt landed, which is success. A commit that
  -- still cannot proceed is rolled back here, so the connection is left clean and a caller repeating
  -- the whole unit does not meet `cannot start a transaction within a transaction`.
  local committed, problem = pcall(sqlite_busy.retry, "COMMIT", function()
    local done, failure = try_exec("COMMIT")
    if done then return true end
    if failure and tostring(failure):find("no transaction is active", 1, true) then return true end
    error(failure, 0)
  end)
  if not committed then
    pcall(try_exec, "ROLLBACK")
    error(problem, 0)
  end
  return result, reason
end

local function append_turn(session_id, turn)
    local seq = turn.seq or M.next_seq(session_id)
    local id = turn.id or host.uuid()
    exec("INSERT INTO messages(id,session_id,seq,role,content,images,tool_calls,tool_call_id,tool_name," ..
         "tokens,ms,ok,debug,trace,changes,created_at,reasoning,phase,reasoning_items) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
         {id, session_id, seq, turn.role or "user", turn.content or "",
          json.encode(turn.images or {}),
          json.encode(turn.tool_calls or {}), turn.tool_call_id or "", turn.tool_name or "",
          turn.tokens or 0, turn.ms or 0, turn.ok == false and 0 or 1,
          turn.debug and 1 or 0, json.encode(turn.trace or {}),
          json.encode(turn.changes or {}), host.now(), turn.reasoning or "", turn.phase or "",
          turn.reasoning_items and json.encode(turn.reasoning_items) or ""})
    exec("INSERT INTO messages_fts(content,session_id,message_id) VALUES(?,?,?)",
         {turn.content or "", session_id, id})
    exec("UPDATE sessions SET updated_at=? WHERE id=?", {host.now(), session_id})
    M.journal("message", id, {
      id = id, session_id = session_id, seq = seq, role = turn.role or "user",
      content = turn.content or "", images = turn.images or {}, tool_calls = turn.tool_calls or {},
      tool_call_id = turn.tool_call_id or "", tool_name = turn.tool_name or "",
      tokens = turn.tokens or 0, ms = turn.ms or 0,
      ok = turn.ok == false and 0 or 1, debug = turn.debug and 1 or 0,
      trace = turn.trace or {}, created_at = host.now(), reasoning=turn.reasoning or "",
      changes=turn.changes or {}, phase=turn.phase or "",
    })
    -- A thread is named after the first thing asked in it, the way a chat is named after its opening
    -- message. Set once and never rewritten: a name that drifts as the conversation moves is worse
    -- than no name, because the reader cannot use it to find the thread they remember.
    if (turn.role or "user") == "user" then M.name_session(session_id, turn.content or "") end
    return seq
end

function M.append_turn(session_id, turn)
  -- The one write unit that is safe to repeat whole, and therefore the one that is. Everything it
  -- does - the message row, the search row, the session touch, the journal row - is inside a single
  -- transaction, so a failed attempt rolled all of it back and repeating it cannot duplicate a row.
  -- It is also the unit tonight's run died of (`memory.lua:1056`), which is why the repeat lives here
  -- and not around every caller's closure.
  return sqlite_busy.retry("append_turn", function()
    return in_transaction(function() return append_turn(session_id,turn) end)
  end)
end
M.transaction = function(fn) return in_transaction(fn) end
M.append_turn_in_transaction = append_turn

-- A name has to survive being read in a list and typed into a search box: one line, no markdown
-- furniture, and short. The first line, not the first sentence: a name that ends mid-thought reads
-- as a different name, and picking a sentence boundary needs punctuation rules nobody agrees on.
local function title_from(text)
  local first = tostring(text or ""):gsub("\r", ""):match("^[^\n]*") or ""
  local line = first:gsub("```[%s%S]-```", " ")
  line = line:gsub("[#*_`>|]+", " ")
  line = line:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  -- Removing a backtick leaves a space where it was, and "chat ?" is not how anyone writes it.
  line = line:gsub("%s+([%?%.,:;!%%%)%]}])", "%1"):gsub("%s+$", "")
  if line == "" then return "" end
  if #line > 60 then
    local cut = line:sub(1, 60)
    local space = cut:match("^.*()%s")
    if space and space > 30 then cut = cut:sub(1, space - 1) end
    line = cut .. "\u{2026}"
  end
  return line
end

-- Name a session from its first user message, unless it already has a name. "chat" is the
-- placeholder every session starts with, so it does not count as one.
function M.name_session(session_id, text)
  local rows = query("SELECT title FROM sessions WHERE id=?", {session_id})
  local current = tostring((rows[1] or {}).title or "")
  if current ~= "" and current ~= "chat" then return current end
  local title = title_from(text)
  if title == "" then return nil end
  exec("UPDATE sessions SET title=? WHERE id=?", {title, session_id})
  return title
end

-- Turns are read as a *window*, and the window is the newest ones. The old shape -
-- ORDER BY seq ASC LIMIT ? - returned the oldest 200 of a 367-turn thread and said
-- nothing about it, so a reader looking for the end of a run got its opening moves,
-- and a model asking about a long session's state got its ancient history as if it
-- were current. Nobody wants the head of a window; they want the tail.
--
-- `limit` bounds the window and `after_seq` moves its start. To know whether rows
-- were dropped, compare with M.message_count(session_id) - the tool that shows a session
-- to the model says so in words, because a silent truncation is a memory bug.
-- The reader and search must agree *before* LIMIT, not filter a page of wake/tool rows
-- down to an apparently empty session. These are presentation rules, never authorization.
-- Prefer writer phases. Older notifications and wake turns have only a reserved prefix.
local request = [[(t.role='user' AND t.phase NOT IN
  ('session_update','done_gate','finish_contract','leak_net','fake_tool_result','bash')
  AND NOT (substr(t.content,1,1)='[' AND (
    substr(t.content,1,17)='[Sentinel notice]' OR substr(t.content,1,25)='[Child completion notice]'
    OR substr(t.content,1,15)='[child_stalled]'
    OR substr(t.content,1,13)='[self-wake · ' OR substr(t.content,1,11)='[self-wake]'
    OR substr(t.content,1,13)='[run failure]' OR substr(t.content,1,21)='[done gate · harness]')))]]
local reply = [[(t.role='assistant' AND t.phase NOT IN ('commentary','fake_tool_result')
  AND t.tool_calls IN ('[]','{}','') AND t.content<>'')]]
local delegated = [[EXISTS (SELECT 1 FROM sessions child WHERE child.id=t.session_id
  AND (child.parent_session_id IS NOT NULL OR child.kind='child' OR child.objective='subagent'))]]
local filters = {
  operator = request..' AND NOT '..delegated,
  dialogue = '('..request..' OR '..reply..')',
  -- Keyword searches still find assistant commentary. Full rows remain available via scope=all.
  search = '('..request.." OR t.role='assistant')",
}
function M.history_filter(view) return filters[view] end

-- Only the selected reply can attest to its model. Do not guess from today's settings,
-- or transfer the last model from an older turn to an untraced answer.
local reply_model = [[CASE WHEN t.role='assistant' AND json_valid(t.trace) THEN
  coalesce((SELECT span.value ->> '$.model' FROM json_each(t.trace) span
    WHERE span.type='object' AND span.value ->> '$.kind'='model_call'
      AND coalesce(span.value ->> '$.ok',1)<>0 ORDER BY span.key DESC LIMIT 1),
    json_extract(t.trace,'$.model'),json_extract(t.trace,'$.context.model')) END]]
-- The field is an identifier, not an arbitrary trace payload. A malformed or
-- unreasonably long value must never displace the actual reply on a small page.
local function checked_models(rows)
  for _,row in ipairs(rows) do
    local model=row.model
    if type(model)~='string' or #model>160 or not model:match('^[%w_./:+%-]+$') then row.model=nil end
  end
  return rows
end
local dialogue_columns = [[t.id,t.seq,t.session_id,t.role,t.phase,t.ok,t.created_at,
  substr(t.content,1,1000) AS content,length(CAST(t.content AS BLOB)) AS content_bytes,
  CASE WHEN json_valid(t.images) THEN json_array_length(t.images) END AS image_count,
  ]]..reply_model..[[ AS model,CASE WHEN t.role='user' AND ]]..delegated..[[ THEN 1 END AS delegated]]

-- Enrich only the tool's authorized list, in one query. No change to replay, the
-- memory component's list contract, or the stored titles of existing threads.
function M.history_details(rows)
  if #rows==0 then return rows end
  local ids,marks,by_id={},{},{}
  for i,row in ipairs(rows) do ids[i]=row.id; marks[i]='?'; by_id[row.id]=row end
  local sql=[[SELECT s.id,t.seq,]]..reply_model..[[ AS model FROM sessions s
    LEFT JOIN messages t ON t.id=(SELECT t.id FROM messages t WHERE t.session_id=s.id AND ]]
    ..reply..[[ ORDER BY t.seq DESC LIMIT 1) WHERE s.id IN (]]..table.concat(marks,',')..')'
  for _,detail in ipairs(checked_models(query(sql,ids))) do
    local row=by_id[detail.id]
    row.last_reply_seq=detail.seq
    row.last_reply_model=detail.model
  end
  return rows
end

local TOOL_CALL_COLUMNS="id,seq,session_id,role,tool_call_id,tool_name,tool_calls,ok,ms,created_at,phase,CASE WHEN role='tool' THEN content ELSE NULL END AS content"
-- WHAT A REPLAY NEEDS, AND NOTHING ELSE (21/11). `trace` and `changes` are per-row DIAGNOSTIC JSON:
-- the tool spans a turn ran, the files it touched. The transcript a model is sent never reads them -
-- build_context turns rows into {role, content, tool_calls} and drops both - and neither does the CLI
-- replay. `SELECT *` pulled them anyway, and the loader then decoded every one of them for every row:
-- measured on a scratch session of 1502 rows carrying real-sized tool spans, 17.3 MB of trace decoded
-- at 663 ms of a 730 ms transcript load, while the same rows without those two columns loaded in
-- 181 ms. That was the size-linear cost a long session paid before its first model call, and it grew
-- with TOOL OUTPUT, which is exactly what a day of real work accumulates.
--
-- So a caller that reads rows to REPLAY them says `view='transcript'` and gets the columns it uses.
-- The two columns are still read by the callers that want them: this is an allow-list for the hot
-- path, not a change to the row.
-- `reasoning_items` is read here because a replay SENDS it: the Messages route's signed thinking blocks
-- must go back with their assistant turn (lua/core/adapters/anthropic_messages.lua).
local TRANSCRIPT_COLUMNS="id,seq,session_id,role,content,images,tool_calls,tool_call_id,tool_name,tokens,ms,ok,debug,created_at,reasoning,phase,reasoning_items"
function M.session_messages(session_id, opts)
  opts = opts or {}
  local limit = opts.limit or 200
  local sql, params
  if opts.around_seq then
    sql="SELECT * FROM (SELECT * FROM (SELECT * FROM messages WHERE session_id=? AND seq<=? ORDER BY seq DESC LIMIT ?) UNION ALL SELECT * FROM (SELECT * FROM messages WHERE session_id=? AND seq>? ORDER BY seq ASC LIMIT ?)) ORDER BY seq ASC"
    params={session_id,opts.around_seq,(opts.before or 2)+1,session_id,opts.around_seq,opts.after or 2}
  elseif opts.all then
    sql="SELECT * FROM messages WHERE session_id=? AND seq>? "..(opts.exclude_summaries and "AND role<>'summary' " or "").."ORDER BY seq ASC"
    params={session_id,opts.after_seq or 0}
  elseif opts.before_seq then
    sql="SELECT * FROM (SELECT * FROM messages WHERE session_id=? AND seq<? ORDER BY seq DESC LIMIT ?) ORDER BY seq ASC"
    params={session_id,opts.before_seq,limit}
  elseif opts.forward_after_seq then
    sql = "SELECT * FROM messages WHERE session_id=? AND seq>? ORDER BY seq ASC LIMIT ?"
    params = {session_id, opts.after_seq or 0, limit}
  elseif opts.after_seq then
    sql = "SELECT * FROM (SELECT * FROM messages WHERE session_id=? AND seq>? " ..
      "ORDER BY seq DESC LIMIT ?) ORDER BY seq ASC"
    params = {session_id, opts.after_seq, limit}
  else
    sql = "SELECT * FROM (SELECT * FROM messages WHERE session_id=? " ..
      "ORDER BY seq DESC LIMIT ?) ORDER BY seq ASC"
    params = {session_id, limit}
  end
  if filters[opts.view] then
    -- Project only the inner selects, never re-apply expressions to a projected row.
    sql=sql:gsub('SELECT %* FROM messages WHERE session_id=%?',function()
      return 'SELECT '..dialogue_columns..' FROM messages t WHERE session_id=? AND '..filters[opts.view]
    end)
    return checked_models(query(sql,params))
  end
  if opts.view=='tool_calls' then sql=sql:gsub('SELECT %*','SELECT '..TOOL_CALL_COLUMNS) end
  -- A transcript replay: the columns build_context and the CLI draw actually read. `changes` is
  -- derived from a column this view does not fetch, so it stays nil (the row-level contract already
  -- says a row with no diff topic has none), and `trace` stays nil for the same reason.
  if opts.view=='transcript' then sql=sql:gsub('SELECT %*','SELECT '..TRANSCRIPT_COLUMNS) end
  local rows = query(sql, params)
  for _, row in ipairs(rows) do
    row.tool_calls = json.decode(row.tool_calls)
    if opts.view~='tool_calls' and row.trace ~= nil then row.trace = json.decode(row.trace) end
    if row.images then row.images = decode(row.images) end
    if opts.view=='transcript' then
      local items = type(row.reasoning_items) == "string" and row.reasoning_items ~= "" and decode(row.reasoning_items) or nil
      row.reasoning_items = type(items) == "table" and items or nil
    end
    -- An older row has `{}` rather than a summary, and `{}` decodes to an empty table
    -- that is truthy in Lua - so turn it into nil here. Otherwise every turn written
    -- before this column existed would claim a diff topic and render an empty one.
    row.changes = decode(row.changes)
    if type(row.changes) ~= "table" or row.changes.files == nil then row.changes = nil end
  end
  return rows
end

function M.session_message_bounds(session_id,view)
  if filters[view] then
    local from=' FROM messages t WHERE t.session_id=? AND '..filters[view]
    return query('SELECT (SELECT MIN(seq)'..from..') AS first_seq,(SELECT MAX(seq)'..from..') AS last_seq',
      {session_id,session_id})[1] or {}
  end
  return query("SELECT MIN(seq) AS first_seq,MAX(seq) AS last_seq FROM messages WHERE session_id=?",{session_id})[1] or {}
end

-- The newest user row's seq: the boundary of the user turn the agent is answering. Callers that
-- are scoped to "this turn" (the orchestration routing floor) compare against it rather than
-- against a count of rows, which a steering note would move mid-run.
function M.latest_user_seq(session_id)
  local rows=query("SELECT MAX(seq) AS seq FROM messages WHERE session_id=? AND role='user'",{session_id})
  return tonumber((rows[1] or {}).seq) or 0
end

-- One turn, by id, with its `changes` decoded the same way session_messages decodes it.
--
-- Undo works from a turn id rather than from a position: the reader clicks a topic in the
-- transcript, and what identifies that topic has to survive a reload, a compaction and a
-- second reader. A sequence number would not - the window moves - and the id is what the
-- journal already replicates, so a peer's turn resolves here too.
function M.message(message_id, opts)
  if not message_id or message_id == "" then return nil end
  if opts and filters[opts.view] then
    return checked_models(query('SELECT '..dialogue_columns..' FROM messages t WHERE t.id=? AND '..filters[opts.view],{message_id}))[1]
  end
  local columns=opts and opts.view=='tool_calls' and TOOL_CALL_COLUMNS or '*'
  local rows = query("SELECT "..columns.." FROM messages WHERE id=?", {message_id})
  local row = rows[1]
  if not row then return nil end
  row.tool_calls = json.decode(row.tool_calls)
  if not opts or opts.view~='tool_calls' then row.trace = json.decode(row.trace) end
  if row.images then row.images = decode(row.images) end
  row.changes = decode(row.changes)
  if type(row.changes) ~= "table" or row.changes.files == nil then row.changes = nil end
  return row
end

-- The newest turn of a session that recorded a file change, with `changes` decoded like M.message's.
--
-- What a chat's /undo puts back: the last change of THIS session, not a turn the reader picked out of a
-- transcript, so it is found by the ledger's own order rather than by an id someone has to know. The row
-- is the shape M.message returns, because the caller does what the /diff route does with it
-- (changeset.normalize, then check/undo).
function M.last_change_turn(session_id)
  if not session_id or session_id == "" then return nil end
  local rows = query("SELECT * FROM messages WHERE session_id=? AND changes IS NOT NULL AND changes<>'{}' "
    .. "ORDER BY seq DESC LIMIT 1", { session_id })
  local row = rows[1]
  if not row then return nil end
  row.changes = decode(row.changes)
  -- A row whose `changes` names no file is not a change (memory writes '{}' for the rest), and an undo
  -- that treated it as one would spend a refusal on a message nobody could see.
  if type(row.changes) ~= "table" or type(row.changes.files) ~= "table" or #row.changes.files == 0 then
    return nil
  end
  return row
end

function M.search_messages(text, user_id, limit)
  limit = limit or 20
  local rows = seam_or_native("search_messages", { text = tostring(text or ""), user_id = user_id, limit = limit })
  if rows ~= nil then return rows end
  local match = M.fts_query(text)
  if match == "" then return {} end
  local sql = "SELECT t.*, s.user_id, s.title, bm25(messages_fts) AS rank FROM messages_fts " ..
              "JOIN messages t ON t.id=messages_fts.message_id JOIN sessions s ON s.id=t.session_id " ..
              "WHERE messages_fts MATCH ?"
  local params = {match}
  if user_id and user_id ~= "" then sql = sql .. " AND s.user_id=?"; params[#params + 1] = user_id end
  sql = sql .. " ORDER BY rank LIMIT ?"
  params[#params + 1] = limit
  return query(sql, params)
end

-- ------------------------------------------------------------- interruptions
-- A thread that was cut off mid-answer looks exactly like a thread whose answer
-- is still coming: the transcript just ends. A killed process cannot write a flag
-- saying it died - the exit path that would set one does not run - so the state is
-- *derived* from the ledger instead, which is appended to as the turn proceeds.
-- The last turn is therefore an exact record of how far the process got:
--
--   empty        nothing was said yet
--   answered     last turn is a reply: the thread is settled
--   failed       last turn is an assistant turn with ok=0, i.e. the model call
--                errored. That is a landed outcome, not an interruption, and
--                conflating the two would send a reader looking for lost work
--                that was never started.
--   unfinished   last message is a question, commentary, a tool result, or a step whose tools
--                have no recorded result. The process that was working on it may
--                have stopped, or it may still be working - the ledger cannot tell
--                those apart, so nothing here claims a death.
--
-- This state was called `interrupted`, and the word cost real credibility: a live
-- 426-turn run was reported as interrupted on every poll while it was demonstrably
-- writing messages. A name that asserts something we cannot observe is a claim the code
-- should not make. The durable history (`mark_unfinished`) is the part that *is*
-- observable: a thread was picked up again after being left unfinished.
--
-- Derivations are cheap and always current, but they forget: once the thread is
-- resumed the tail is an answer again and nothing says the answer came after a stop.
-- So the first time an unfinished tail is *observed* it is also recorded on the
-- session - the interrupted_* columns keep their old names to avoid a migration,
-- and hold the count and reason of those observations.

function decode_calls(raw)
  if type(raw) == "string" then
    local ok, value = pcall(json.decode, raw)
    raw = ok and value or {}
  end
  return (type(raw) == "table") and raw or {}
end

function classify(last)
  if not last then return "empty" end
  -- A `!command` the reader ran (lua/core/bash_mode.lua) is context, not a question waiting for an answer.
  if last.role == "user" and last.phase == "bash" then return "answered" end
  if last.role == "assistant" then
    if last.ok == 0 or last.ok == false then return "failed" end
    if last.phase == "commentary" then return "unfinished" end
    if #decode_calls(last.tool_calls) > 0 then return "unfinished" end
    return "answered"
  end
  return "unfinished"
end

function ago(at)
  if not at then return "at an unknown time" end
  local seconds = math.floor(host.now() - at)
  if seconds < 0 then seconds = 0 end
  if seconds < 60 then return seconds .. "s ago" end
  if seconds < 3600 then return math.floor(seconds / 60) .. "min ago" end
  if seconds < 86400 then return math.floor(seconds / 3600) .. "h ago" end
  return math.floor(seconds / 86400) .. "d ago"
end

-- `pending` is the names of the tool calls with no recorded result. When it is
-- not known (the listing, where checking every call would be one query per
-- session) all of the last turn's calls are named, and the wording says "tool
-- call(s) never reported" rather than claiming they never ran.
function detail_of(state, last, pending)
  if state == "empty" then return "no messages yet" end
  if state == "answered" then return "settled - the last message is a reply" end
  if state == "failed" then
    local failure = last and evidence.failure(last)
    if failure and failure.error ~= '' then
      return redact.text(failure.error) .. (failure.error_truncated and ' (excerpt; full error in transcript)' or '')
    end
    return "the last run failed (no error detail recorded; inspect its transcript)"
  end
  if not last then return "nothing is recorded after the last turn" end
  if last.role == "user" then return "an unanswered question, " .. ago(last.created_at) end
  if last.role == "summary" then return "stopped after a compaction, " .. ago(last.created_at) end
  if last.role == "retry" then return "provider recovery recorded but no completed answer; the run may still be reconnecting, " .. ago(last.created_at) end
  if last.role == "assistant" then
    if last.phase == "commentary" then
      return "the assistant sent commentary but no completed answer is recorded, " .. ago(last.created_at)
    end
    local names = pending
    if names == nil then
      names = {}
      for _, call in ipairs(decode_calls(last.tool_calls)) do
        names[#names + 1] = ((call["function"] or {}).name or "?")
      end
    end
    return string.format("%d tool call(s) with no recorded result: %s, %s",
      #names, #names > 0 and table.concat(names, ", ") or "unnamed", ago(last.created_at))
  end
  -- The tail is a tool result: something did report, so the interesting fact is
  -- which calls of that same step did not.
  if pending and #pending > 0 then
    return string.format("stopped after a tool result; %d call(s) of that batch have no recorded result: %s, %s",
      #pending, table.concat(pending, ", "), ago(last.created_at))
  end
  return "stopped after a tool result with no next step, " .. ago(last.created_at)
end

-- Which calls of the tail's own step never reported a result. Returns the
-- pending names and how many calls the step had (nil when there is no such
-- step), because "1 of 2 never reported" and "1 of 1 never reported" are
-- different facts about the same tail.
--
-- The tail is not always the step: a batched step writes one turn per
-- call, so a process killed between two calls leaves a *tool* turn on top with
-- its sibling never run. That is the sharpest thing recovery can tell a reader -
-- which of the batch is missing - and it is only visible by looking the step
-- up, not at the tail.
function M.pending_calls(session_id)
  local rows = query("SELECT tool_calls FROM messages WHERE session_id=? AND role='assistant' " ..
                     "AND tool_calls <> '[]' ORDER BY seq DESC LIMIT 1", {session_id})
  local step = rows[1]
  if not step then return nil, nil end
  local answered = {}
  for _, row in ipairs(query("SELECT tool_call_id FROM messages WHERE session_id=? AND role='tool'",
                             {session_id})) do
    answered[row.tool_call_id] = true
  end
  local calls, pending = decode_calls(step.tool_calls), {}
  for _, call in ipairs(calls) do
    if not answered[call.id or ""] then
      pending[#pending + 1] = ((call["function"] or {}).name or "?")
    end
  end
  return pending, #calls
end

-- Facts about one thread's last turn: the state, where it stopped, and what was
-- left unfinished. Read-only - nothing here writes, so a report can never be the
-- thing that "fixes" what it reports.
function M.session_state(session_id)
  local session = M.session(session_id)
  if not session then return nil end
  local rows = query("SELECT * FROM messages WHERE session_id=? AND " .. recovery_turn ..
    " ORDER BY seq DESC LIMIT 1", {session_id})
  local last = rows[1]
  local state = classify(last)
  local pending = nil
  if state == "unfinished" and last and (last.role == "assistant" or last.role == "tool") then
    local total
    pending, total = M.pending_calls(session_id)
    -- A tool tail whose result matches none of the step's calls: the ledger
    -- says a result arrived but not which call it answered, so the batch's state
    -- is unknown. Claiming "2 of 2 never reported" there would be a lie.
    if last.role == "tool" and pending and total and #pending == total then pending = nil end
  end
  return {
    session_id = session_id,
    title = session.title or "",
    state = state,
    seq = last and tonumber(last.seq) or 0,
    role = last and last.role or "",
    at = last and last.created_at or nil,
    pending = pending or {},
    question = (state == "unfinished" and last and last.role == "user") and (last.content or "") or "",
    detail = detail_of(state, last, pending),
    recorded_at = session.interrupted_at,
    recorded_seq = tonumber(session.interrupted_seq) or 0,
    recorded_reason = session.interrupted_reason or "",
    interruptions = tonumber(session.interrupted_count) or 0,
  }
end

function M.message_count(session_id)
  local rows = query("SELECT COUNT(*) AS n FROM messages WHERE session_id=?", {session_id})
  return tonumber(rows[1] and rows[1].n) or 0
end

-- ------------------------------------------------------- the agents one session spawned
-- THE STRIP ABOVE THE WINDOW'S STATUS BAR reads exactly this, and it reads it ONCE per session read
-- (lua/core/server.lua's wa_session), never from a poller of its own.
--
-- A line is three facts, in this order: the child's own id, the state its session row records - the row the
-- runtime writes at every transition (lua/core/child_state.lua) - and the newest thing the child SAID. That
-- last one is the child's last assistant text on ONE line: whitespace collapsed, cut to CHILD_SAY_MAX and
-- marked with an ellipsis rather than cut silently. A child that has not spoken yet gets NO commentary at
-- all, which is not the same answer as "": "" would be drawn as a gap, and the window is told to show the
-- state alone.
M.CHILD_SAY_MAX = 300

-- One line of text, at most `max` characters of it. `utf8.offset` is the rule lua/core/update_screen.lua
-- already clips its banner with: a byte slice would split a multi-byte character and put a replacement glyph
-- in the operator's row.
local function one_line(text, max)
  local s = tostring(text or ""):gsub("%s+", " ")
  s = s:gsub("^ ", ""):gsub(" $", "")
  local length = utf8.len(s) or #s
  if length <= max then return s end
  local cut = utf8.offset(s, max + 1) or (max + 1)
  return (s:sub(1, cut - 1):gsub(" $", "")) .. "\226\128\166"
end

-- The children of one parent session, newest first, as the window draws them.
--
-- "Newest" is the last thing that HAPPENED to the child - its settlement, else its last step, else its start -
-- not the row's updated_at, which a delivery or a later settle of an older child also touches. That instant
-- travels with the row as `at`, so a reader that re-sorts cannot disagree with this order.
--
-- ONE extra read per child, and it walks the ledger's own index (messages_session_idx is (session_id, seq)):
-- it starts at that session's tail and stops at the first assistant row, so a session with a dozen children
-- cannot turn its transcript read into a transcript scan. `opts.limit` bounds the list to what a strip can
-- ever show, at 24.
function M.children_of(parent_session_id, opts)
  opts = opts or {}
  local parent = tostring(parent_session_id or "")
  if parent == "" then return {} end
  local limit = tonumber(opts.limit) or 24
  if limit < 1 then return {} end
  if limit > 64 then limit = 64 end
  local max = tonumber(opts.commentary_max) or M.CHILD_SAY_MAX
  local params = opts.owner and {parent,opts.owner,limit} or {parent,limit}
  local rows = query("SELECT id, child_id, state, started_at, run_started_at, last_progress_at, settled_at "
    .. "FROM sessions WHERE kind='child' AND parent_session_id=? "
    .. (opts.owner and "AND user_id=? " or "") .. "ORDER BY "
    .. "MAX(COALESCE(settled_at,0),COALESCE(last_progress_at,0),COALESCE(run_started_at,0),COALESCE(started_at,0)) DESC,"
    .. " id ASC LIMIT ?", params)
  local children = {}
  for _, row in ipairs(rows) do
    local session_id = tostring(row.id or "")
    -- The id the child is known by and the operator types: `child_id` on a row the runtime wrote, and the
    -- session id on a row that names none, never an empty string in the row.
    local child = tostring(row.child_id or "")
    local said = query("SELECT content FROM messages WHERE session_id=? AND role='assistant' "
      .. "AND content IS NOT NULL AND content<>'' ORDER BY seq DESC LIMIT 1", { session_id })[1]
    local at = tonumber(row.settled_at) or tonumber(row.last_progress_at) or tonumber(row.run_started_at)
      or tonumber(row.started_at) or 0
    local commentary = said and one_line(said.content, max) or ""
    children[#children + 1] = {
      id = child ~= "" and child or session_id,
      session_id = session_id,
      state = tostring(row.state or "") ~= "" and tostring(row.state) or "queued",
      at = at,
      commentary = commentary ~= "" and commentary or nil,
    }
  end
  return children
end

-- Display only. A coordinator owns its workers and lifecycle; its issuer can
-- see the group without acquiring child handles, cancellation or delivery.
function M.spawn_rows(sid, opts)
  opts = opts or {}
  local limit = math.min(64, math.floor(tonumber(opts.limit) or 24))
  if limit < 1 or not sid or sid == '' then return {} end
  local issuer = M.session_owner(sid)
  if not issuer then return {} end
  local groups = query([[SELECT s.id,s.title,json_extract(m.value,'$.state') AS reported,
      json_extract(m.value,'$.delivered_at') AS delivered,
      json_extract(m.value,'$.accepted_at') AS accepted
    FROM meta m JOIN sessions s ON s.id=json_extract(m.value,'$.id')
    WHERE m.key GLOB 'coord:grant:*' AND json_valid(m.value)
      AND json_extract(m.value,'$.issuer')=? AND m.key='coord:grant:'||s.id
      AND json_extract(m.value,'$.user')=? AND s.user_id=? AND s.id<>?
      AND s.objective='coordinator' AND s.parent_session_id IS NULL AND s.kind<>'child'
    ORDER BY json_extract(m.value,'$.state')='completed',json_extract(m.value,'$.accepted_at') DESC,m.key
    LIMIT ?]], {sid,issuer.user_id,issuer.user_id,sid,limit})
  local function workers(parent,n)
    return M.children_of(parent,{owner=issuer.user_id,limit=n,commentary_max=opts.commentary_max})
  end
  local direct = workers(sid,limit)
  if #groups==0 then return direct end
  local steering = dofile('lua/core/steering.lua')
  local out = {}
  local function group(g,room)
    local state = g.reported
    if state~='completed' then
      if steering.live_target(issuer.user_id,g.id) then state='running'
      elseif state=='accepted' or state=='running' then state=g.delivered and 'idle' or 'accepted' end
    end
    out[#out+1] = {kind='coordinator',lifecycle='independent',id=g.id,session_id=g.id,issuer=sid,
      title=one_line(g.title,100),state=state,at=g.accepted}
    for _,child in ipairs(workers(g.id,room)) do
      child.coordinator_id = g.id
      out[#out+1] = child
    end
  end
  -- Keep each group together, reserving space for other live coordinators
  -- and direct children. Completed coordinators fill only unused history slots.
  local active=0
  for _,g in ipairs(groups) do if g.reported~='completed' then active=active+1 end end
  for i=1,active do group(groups[i],limit-#out-#direct-(active-i+1)) end
  for _,child in ipairs(direct) do
    if #out==limit then break end
    out[#out+1]=child
  end
  for i=active+1,#groups do
    if #out==limit then break end
    group(groups[i],limit-#out-1)
  end
  return out
end

-- Write down that a thread was picked up while unfinished, once per point where
-- that happened. Re-running the detection for the same tail must not inflate the
-- count: an agent that resumes a thread three times picked it up once at that tail.
function M.mark_unfinished(session_id, opts)
  opts = opts or {}
  local session = M.session(session_id)
  if not session then return nil end
  local state = M.session_state(session_id)
  local seq = opts.seq or (state and state.seq) or 0
  if (tonumber(session.interrupted_seq) or 0) == seq and (session.interrupted_at or 0) > 0 then
    return nil
  end
  local reason = opts.reason or (state and state.detail) or "unfinished"
  exec("UPDATE sessions SET interrupted_at=?, interrupted_seq=?, interrupted_reason=?, " ..
       "interrupted_count=COALESCE(interrupted_count,0)+1 WHERE id=?",
       {host.now(), seq, reason, session_id})
  M.journal("session", session_id, M.session(session_id))
  return reason
end

-- Threads with no recorded answer, most recent first. This is what a user (or the
-- resumed agent) needs to see, and it is derived, so a process that stops without a
-- chance to say so shows up here without anyone running a command that could notice.
function M.unfinished(user_id, limit)
  local found = {}
  for _, row in ipairs(M.list_sessions(user_id, limit or 40, { states = true })) do
    if row.state == "unfinished" then
      local state = M.session_state(row.id)
      if state then
        state.messages = tonumber(row.message_count) or 0
        found[#found + 1] = state
      end
    end
  end
  return found
end

-- Original recovery evidence is preserved; neither quiet nor compaction retires it.
function M.prune(days)
  -- Compaction/quiet does not establish that recovery consumers released originals. The component
  -- makes that decision when the seam is on (it answers the same refusal, and counts what a sweep
  -- would take if an admission existed); it never deletes.
  local plan = seam_or_native("retention", { older_than_seconds = (tonumber(days) or 0) * 86400 })
  if type(plan) == "table" and plan.refused then return nil, plan.refused end
  return nil, 'retention_evidence_admission_required'
end

-- Replication acknowledgments do not retire original recovery evidence.
function M.prune_journal(days)
  -- Peer cursors are transport acknowledgments, not recovery-evidence retirement.
  return nil, 'retention_evidence_admission_required'
end

-- A fixture: everything needed to reproduce a session, for regression tests.
function M.session_fixture(session_id)
  local session = M.session(session_id)
  if not session then return nil end
  return {
    schema = "wasm-agent.session_fixture.v1",
    session = session,
    turns = M.session_messages(session_id, { all = true }),
  }
end

function M.record_run(run_id, session_id, status, outcome, reply)
  exec("INSERT INTO runs(id,session_id,run_id,status,outcome,reply,started_at) VALUES(?,?,?,?,?,?,?) " ..
       "ON CONFLICT(id) DO UPDATE SET status=excluded.status, outcome=excluded.outcome, reply=excluded.reply",
       {run_id, session_id, run_id, status or "", outcome or "", reply or "", host.now()})
  M.journal("run", run_id, {
    -- Old peers still read turn_id. Keep the alias in the wire payload until -- naming-check: allow (a migration, or a wire key for a peer that has not migrated)
    -- every peer has migrated; the local table has only run_id.
    -- Old peers still read `turn_id`; the local table has only run_id. Kept until every peer has -- naming-check: allow (a migration, or a wire key for a peer that has not migrated)
    -- migrated, and marked because the old name is a wire key here, not a second word for a run.
    id = run_id, session_id = session_id, run_id = run_id, turn_id = run_id, status = status or "", -- naming-check: allow (wire alias for unmigrated peers)
    outcome = outcome or "", reply = reply or "", started_at = host.now(),
  })
end

-- ---------------------------------------------------------------- replication

function M.journal_head()
  local rows = query("SELECT COALESCE(MAX(id),0) AS head FROM journal")
  return rows[1] and rows[1].head or 0
end

function M.journal_since(cursor, limit)
  local rows = query("SELECT * FROM journal WHERE id>? ORDER BY id ASC LIMIT ?",
                     {cursor or 0, limit or 200})
  for _, row in ipairs(rows) do row.payload = json.decode(row.payload) end
  return rows
end

function M.cursor(peer_id)
  local rows = query("SELECT cursor FROM sync_cursors WHERE peer_id=?", {peer_id})
  return rows[1] and rows[1].cursor or 0
end

function M.set_cursor(peer_id, cursor)
  exec("INSERT INTO sync_cursors(peer_id,cursor,updated_at) VALUES(?,?,?) " ..
       "ON CONFLICT(peer_id) DO UPDATE SET cursor=excluded.cursor, updated_at=excluded.updated_at",
       {peer_id, cursor, host.now()})
end

function M.sync_peers()
  return query("SELECT peer_id, cursor, updated_at FROM sync_cursors ORDER BY updated_at DESC")
end

-- Idempotent: safe to apply the same entry twice. Never journals what it applies.
function M.apply_entry(entry)
  return in_transaction(function() return apply_entry(entry) end)
end

function apply_entry(entry)
  local payload = entry.payload
  if type(payload) == "string" then
    local ok, decoded = pcall(json.decode, payload)
    if not ok then return false end
    payload = decoded
  end
  if type(payload) ~= "table" then return false end

  -- `turn` is the name this kind carried before the rename. The journal is durable and is never
  -- rewritten, so an entry written then still has to replay now: the old name is the matcher for an
  -- era, not a second vocabulary. See `meta.journal_kind_legacy` for the boundary the migration records.
  if entry.kind == "message" or entry.kind == "turn" then -- naming-check: allow (a pre-rename journal entry)
    exec("INSERT OR REPLACE INTO messages(id,session_id,seq,role,content,tool_calls,tool_call_id," ..
         "tool_name,tokens,ms,ok,debug,trace,created_at,reasoning,images,changes,phase) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
         {payload.id, payload.session_id, payload.seq, payload.role, payload.content or "",
          json.encode(payload.tool_calls or {}), payload.tool_call_id or "", payload.tool_name or "",
          payload.tokens or 0, payload.ms or 0, payload.ok or 1, payload.debug or 0,
          json.encode(payload.trace or {}), payload.created_at or host.now(),payload.reasoning or "",
          json.encode(payload.images or {}),json.encode(payload.changes or {}),payload.phase or ""})
    exec("DELETE FROM messages_fts WHERE message_id=?", {payload.id})
    exec("INSERT INTO messages_fts(content,session_id,message_id) VALUES(?,?,?)",
         {payload.content or "", payload.session_id, payload.id})
  elseif entry.kind == "session" then
    local local_rows = query("SELECT updated_at, changed_at FROM sessions WHERE id=?", {payload.id})
    local function stamp(row) return math.max(tonumber(row.changed_at) or 0, tonumber(row.updated_at) or 0) end
    if #local_rows == 0 or stamp(payload) >= stamp(local_rows[1]) then
      -- An upsert of exactly the replicated columns. `INSERT OR REPLACE` deleted the row and wrote a new
      -- one, resetting every column it did not list (interrupted_*) to its default. NULLs travel as ""
      -- and 0 (a parameter list cannot hold nil) and are turned back into NULL here, so an open session
      -- stays open (`ended_at IS NULL`) on the replica instead of reading as ended at epoch 0.
      exec("INSERT INTO sessions(id,route_id,objective,parent_session_id,started_at," ..
           "ended_at,user_id,node_id,title,mode,summary,summarized_until,updated_at,worktree," ..
           "fork_parent_id,fork_parent_seq,workspace_required,workspace_state,workspace_branch," ..
           "workspace_base_commit,workspace_source_path,workspace_start_state,workspace_error,changed_at) " ..
           "VALUES(?,?,?,NULLIF(?,''),?,NULLIF(?,0),?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) " ..
           "ON CONFLICT(id) DO UPDATE SET route_id=excluded.route_id,objective=excluded.objective," ..
           "parent_session_id=excluded.parent_session_id,started_at=excluded.started_at,ended_at=excluded.ended_at," ..
           "user_id=excluded.user_id,node_id=excluded.node_id,title=excluded.title,mode=excluded.mode," ..
           "summary=excluded.summary,summarized_until=excluded.summarized_until,updated_at=excluded.updated_at," ..
           "worktree=excluded.worktree,fork_parent_id=excluded.fork_parent_id,fork_parent_seq=excluded.fork_parent_seq," ..
           "workspace_required=excluded.workspace_required,workspace_state=excluded.workspace_state," ..
           "workspace_branch=excluded.workspace_branch,workspace_base_commit=excluded.workspace_base_commit," ..
           "workspace_source_path=excluded.workspace_source_path,workspace_start_state=excluded.workspace_start_state," ..
           "workspace_error=excluded.workspace_error,changed_at=excluded.changed_at",
           {payload.id, payload.route_id or "", payload.objective or "",
            payload.parent_session_id or "", payload.started_at or host.now(),
            payload.ended_at or 0, payload.user_id or "master",
            payload.node_id or "", payload.title or "", payload.mode or "default",
            payload.summary or "", payload.summarized_until or 0, payload.updated_at or host.now(),
            payload.worktree or "", payload.fork_parent_id or "", payload.fork_parent_seq or 0,
            payload.workspace_required or 0, payload.workspace_state or "unbound",
            payload.workspace_branch or "", payload.workspace_base_commit or "",
            payload.workspace_source_path or "", payload.workspace_start_state or "{}",
            payload.workspace_error or "", stamp(payload)})
    end
  elseif entry.kind == "memory" and entry.op == "delete" then
    exec("UPDATE memories SET deleted_at=?, updated_at=? WHERE id=? AND deleted_at IS NULL",
         {payload.deleted_at or host.now(), payload.updated_at or host.now(), payload.id})
    exec("DELETE FROM memories_fts WHERE memory_id=?", {payload.id})
  elseif entry.kind == "memory" then
    -- A correction is journalled as a second entry for the same id, so replay has to *apply* it.
    -- `INSERT OR IGNORE` left the row holding the old text while the search row below took the new
    -- one: recall then matched the new text and returned a row that said something else. The search
    -- row is rebuilt from whatever the row holds, so re-delivering an entry is still a no-op.
    -- `updated_at` orders two entries for one id; an older entry arriving late cannot roll it back.
    exec("INSERT INTO memories(id,scope,content,tags,source,session_id,created_at," ..
         "updated_at,content_sha256) VALUES(?,?,?,?,?,?,?,?,?) " ..
         "ON CONFLICT(id) DO UPDATE SET content=excluded.content,tags=excluded.tags," ..
         "content_sha256=excluded.content_sha256,updated_at=excluded.updated_at " ..
         "WHERE excluded.updated_at>=memories.updated_at",
         {payload.id, payload.scope or "global", payload.content or "",
          type(payload.tags) == "table" and json.encode(payload.tags) or (payload.tags or "[]"),
          payload.source or "replica", payload.session_id or "", payload.created_at or host.now(),
          payload.updated_at or host.now(), payload.content_sha256 or ""})
    exec("DELETE FROM memories_fts WHERE memory_id=?", {payload.id})
    local held = query("SELECT content,tags FROM memories WHERE id=? AND deleted_at IS NULL", {payload.id})
    if held[1] then
      exec("INSERT INTO memories_fts(content,tags,memory_id) VALUES(?,?,?)",
           {held[1].content, table.concat(json.decode(held[1].tags) or {}, " "), payload.id})
    end
  elseif entry.kind == "run" then
    exec("INSERT OR REPLACE INTO runs(id,session_id,run_id,status,outcome,reply,started_at,ended_at) " ..
         "VALUES(?,?,?,?,?,?,?,?)",
         {payload.id, payload.session_id or "", payload.run_id or payload.turn_id or "", payload.status or "", -- naming-check: allow (old journal entry)
          payload.outcome or "", payload.reply or "", payload.started_at or host.now(),
          payload.ended_at or 0})
  else
    return false
  end
  return true
end

return M
