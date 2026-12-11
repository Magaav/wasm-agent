-- wasm-agent memory schema (SQLite, WAL). Ledger = source of truth; *_fts = index.
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);

CREATE TABLE IF NOT EXISTS memories (
  id             TEXT PRIMARY KEY,
  scope          TEXT NOT NULL DEFAULT 'global',
  content        TEXT NOT NULL,
  tags           TEXT NOT NULL DEFAULT '[]',
  source         TEXT NOT NULL DEFAULT 'user',
  session_id     TEXT,
  created_at     REAL NOT NULL,
  updated_at     REAL NOT NULL,
  deleted_at     REAL,
  content_sha256 TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS memories_scope_idx ON memories(scope, deleted_at);
CREATE UNIQUE INDEX IF NOT EXISTS memories_dedupe_idx
  ON memories(scope, content_sha256) WHERE deleted_at IS NULL;
CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(
  content, tags, memory_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2');

CREATE TABLE IF NOT EXISTS sessions (
  id TEXT PRIMARY KEY, route_id TEXT NOT NULL DEFAULT '', objective TEXT NOT NULL DEFAULT '',
  parent_session_id TEXT, started_at REAL NOT NULL, ended_at REAL);
-- A SUBAGENT IS A SESSION (subagent redesign, phase 1): its lifecycle columns - kind ('main'|'child'), child_id,
-- profile, state, result, error, run_started_at, settled_at, lease_until, last_progress_at, delivered_at,
-- delivered_via, timeout_s, host_pid, host_boot (phase 1) and child_spec (step 5: the turn's own input - the
-- prompt, the locks and the tool set the child was admitted with) - are added with their defaults by lua/core/memory.lua (migrate),
-- like every other sessions column, so an existing ledger and a fresh one end with the same shape.

-- Who is running this session right now, as a process - not as a row's `ended_at`. A session that a
-- node restart, a wake or a child `wa chat` closed is still live while a process that owns it is
-- alive (measured 10/11: the landing queue refused a live session because its row was closed; a
-- piped `wa chat` closed its caller's own row). The row is written by the process that serves the
-- session, refreshed while it works and deleted by its owner; a reader (scripts/lib/landing-queue.mjs)
-- treats it as one more claim, never as the only evidence.
-- @@lease@@ is the RUN that holds the row, not the process: inside one @@wa serve@@ every run shares one
-- pid, so a pid cannot tell "this run is already serving it" from "another run is" (session isolation,
-- item 6 round 2). A row written before this column existed has '' and the old pid+boot rule still
-- decides about it.
CREATE TABLE IF NOT EXISTS session_presence (
  session_id TEXT PRIMARY KEY,
  pid INTEGER NOT NULL,
  boot TEXT NOT NULL DEFAULT '',
  role TEXT NOT NULL DEFAULT '',
  lease TEXT NOT NULL DEFAULT '',
  started_at REAL NOT NULL,
  heartbeat_at REAL NOT NULL);

CREATE TABLE IF NOT EXISTS runs (
  id TEXT PRIMARY KEY, session_id TEXT NOT NULL, run_id TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT '', outcome TEXT NOT NULL DEFAULT '', reply TEXT NOT NULL DEFAULT '',
  started_at REAL NOT NULL, ended_at REAL);
CREATE INDEX IF NOT EXISTS runs_session_idx ON runs(session_id, started_at);

CREATE TABLE IF NOT EXISTS run_links (
  run_id TEXT NOT NULL, entity_type TEXT NOT NULL, entity_id TEXT NOT NULL,
  PRIMARY KEY (run_id, entity_type, entity_id));

CREATE TABLE IF NOT EXISTS child_completions (
  child_id TEXT PRIMARY KEY, target_id TEXT NOT NULL, owner TEXT NOT NULL, parent_session TEXT NOT NULL,
  state TEXT NOT NULL, boot TEXT NOT NULL DEFAULT '', run_id TEXT NOT NULL DEFAULT '',
  detail TEXT NOT NULL DEFAULT '', packet TEXT NOT NULL DEFAULT '');

-- Node-local steering control; never replicated as authority.
CREATE TABLE IF NOT EXISTS steering_runs (
  session_id TEXT PRIMARY KEY, owner TEXT NOT NULL, run_id TEXT NOT NULL,
  boot TEXT NOT NULL, state TEXT NOT NULL, updated_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS steering_inbox (
  ordinal INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
  owner TEXT NOT NULL, session_id TEXT NOT NULL, run_id TEXT NOT NULL,
  request_key TEXT NOT NULL, text TEXT NOT NULL, images TEXT NOT NULL DEFAULT '[]',
  attribution TEXT NOT NULL,
  state TEXT NOT NULL DEFAULT 'queued', created_at REAL NOT NULL,
  read_at REAL, message_seq INTEGER, detail TEXT NOT NULL DEFAULT '',
  UNIQUE(owner,session_id,request_key));
CREATE INDEX IF NOT EXISTS steering_target ON steering_inbox(owner,session_id,run_id,state,ordinal);

-- ---------------------------------------------------------------- transcript
-- The agent's OWN dialogue: one row per stored message (a user turn, an assistant turn, a tool
-- result, a summary).
-- `runs` stays an effect/settlement record; `messages` is the conversation, and `trace` on each
-- assistant message is the observability payload.
--
-- It was called `turns`, which was the ambiguity ARCHITECTURE.md section 6 settles: a *turn* is one
-- speaker's contribution, a *run* is the ask-and-answer, and a *message* is one stored row - which
-- is what this table holds.
CREATE TABLE IF NOT EXISTS messages (
  id           TEXT PRIMARY KEY,
  session_id   TEXT NOT NULL,
  seq          INTEGER NOT NULL,
  role         TEXT NOT NULL,
  content      TEXT NOT NULL DEFAULT '',
  tool_calls   TEXT NOT NULL DEFAULT '[]',
  tool_call_id TEXT NOT NULL DEFAULT '',
  tool_name    TEXT NOT NULL DEFAULT '',
  tokens       INTEGER NOT NULL DEFAULT 0,
  ms           INTEGER NOT NULL DEFAULT 0,
  ok           INTEGER NOT NULL DEFAULT 1,
  debug        INTEGER NOT NULL DEFAULT 0,
  trace        TEXT NOT NULL DEFAULT '[]',
  created_at   REAL NOT NULL,
  phase        TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS messages_session_idx ON messages(session_id, seq);
CREATE INDEX IF NOT EXISTS messages_time_idx ON messages(created_at);
CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
  content, session_id UNINDEXED, message_id UNINDEXED,
  tokenize = 'unicode61 remove_diacritics 2');

-- ------------------------------------------------------------- replication
-- An append-only journal of local mutations. Peers pull/push "everything after
-- cursor N", so sync is a diff, not a dump; applying an entry is idempotent and
-- entries carry their origin so they are never echoed back.
CREATE TABLE IF NOT EXISTS journal (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  kind       TEXT NOT NULL,
  entity_id  TEXT NOT NULL,
  op         TEXT NOT NULL DEFAULT 'upsert',
  origin     TEXT NOT NULL DEFAULT '',
  payload    TEXT NOT NULL,
  created_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS journal_time_idx ON journal(created_at);

CREATE TABLE IF NOT EXISTS sync_cursors (
  peer_id    TEXT PRIMARY KEY,
  cursor     INTEGER NOT NULL DEFAULT 0,
  updated_at REAL NOT NULL
);

-- Placement belongs to the node, never to a window. A destination is written
-- before dispatch so an uncertain delivery can only retry that same node/key.
CREATE TABLE IF NOT EXISTS orchestration_policy (
  owner TEXT PRIMARY KEY, policy TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS orchestration_tasks (
  id TEXT PRIMARY KEY, owner TEXT NOT NULL, request_key TEXT NOT NULL,
  args TEXT NOT NULL, context TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'queued',
  destination TEXT NOT NULL DEFAULT '', receipt TEXT NOT NULL DEFAULT '{}',
  detail TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL,
  UNIQUE(owner, request_key)
);
-- One atomic, node-local selection document; never replicated with transcripts.
CREATE TABLE IF NOT EXISTS node_selection (
  node TEXT PRIMARY KEY,
  revision INTEGER NOT NULL,
  selections TEXT NOT NULL
);
-- A session owns its selection; node_selection above is only the default a new session starts from
-- (lua/core/state.lua). Node-local like it, never replicated with transcripts.
CREATE TABLE IF NOT EXISTS session_selection (
  session TEXT PRIMARY KEY,
  selections TEXT NOT NULL,
  origin TEXT NOT NULL DEFAULT ''
);
