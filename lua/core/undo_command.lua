-- `/undo` and `/redo`: the chat's doors to the undo and redo that already exist.
--
-- The undo itself is not here and is not new. `wa_diff` (`lua/core/server.lua`) answers "can this turn be
-- undone?" and "do it" for a topic the reader clicked, and it requires a master's browser session; the
-- CLI has neither. This module makes the SAME calls on the newest recorded turn of this session -
-- `changeset.check` then `changeset.undo`, and `changeset.redo` for the way back - so the window and the
-- chat cannot disagree about what undo does or why it refuses. Nothing here writes a file, decides a
-- version or repairs a change.
--
-- The reason this file exists at all is that the promise was ahead of the product: the `remote` tool's
-- own description told the model "the change is recorded here, so /undo restores that file there", and a
-- chat had no /undo (measured 23/11: typing it answered "unknown or incomplete command").
--
-- A file that lives on a PEER is verified and restored through the transport the route installs
-- (`lua/core/remote_files.lua`): the chat process never loads the server, so it installs the same one
-- itself. The restore is therefore the same fenced remote write the route performs, and the version it
-- checks is the peer's own read answer.
local M = {}

-- Named refusals. `changeset` refuses in words - `changed_since_turn:<path>` - and those words are the
-- useful part for whoever has to act (which file moved, on which node, and how). The NAME is what a
-- reader can decide on, so this is the one place that classifies a reason, and a reason nobody has
-- classified stays `refused` with its own text: unknown is never a pass.
local CATEGORIES = {
  { name = "nothing_to_undo", why = "this session has recorded no file change" },
  { name = "version_moved", why = "the file is not what that turn left there" },
  { name = "node_unreachable", why = "the node that holds the file could not be read" },
  { name = "not_recorded", why = "that change was not recorded well enough to put back" },
  { name = "write_failed", why = "the write that would put it back failed" },
  { name = "restore_unverified", why = "the file did not hold the expected text after the restore" },
}

local function starts(reason, prefix)
  return reason:sub(1, #prefix) == prefix
end

-- Which category a reason belongs to. Order matters only in that the first match wins; every rule is a
-- positive match on a reason this tree produces, so a new reason falls through to `refused` and is
-- printed rather than guessed at.
function M.category(reason)
  reason = tostring(reason or "")
  if reason == "nothing_to_undo" or reason == "nothing_to_redo" then return "nothing_to_undo" end
  -- The two answer a second command says about its own work: nothing is wrong, there is just nothing left
  -- to do. They are ANSWERS, not refusals (mission undo-polish).
  if reason == "already_put_back" or reason == "already_applied" then return "nothing_to_undo" end
  if starts(reason, "changed_since_turn:") or starts(reason, "missing_since_turn:")
    or starts(reason, "changed_since_undo:") or starts(reason, "missing_since_undo:") then return "version_moved" end
  if starts(reason, "node_unreadable:") or starts(reason, "no_node_transport")
    or reason:find("node_no_answer", 1, true) or reason:find("remote_unreachable", 1, true)
    or reason:find("peer_offline", 1, true) then return "node_unreachable" end
  if starts(reason, "too_large_to_undo:") or starts(reason, "too_large_to_redo:")
    or starts(reason, "previous_text_missing:") or starts(reason, "recorded_text_missing:")
    or reason:find("peer_sent_no_change_text", 1, true) then return "not_recorded" end
  if reason:find("write_failed", 1, true) then return "write_failed" end
  if starts(reason, "restore_unverified:") then return "restore_unverified" end
  return "refused"
end

local function sentence_for(category)
  for _, row in ipairs(CATEGORIES) do
    if row.name == category then return row.why end
  end
  return "the undo did not run"
end

-- The refusal as the reader sees it: the name and the plain sentence on one row, the harness's own words
-- on the next. Two rows because a reason carries a path (`changed_since_turn:/a/long/path`), and a single
-- row is what a narrow terminal cuts in half - the half a reader needs to know which file moved on.
local function refused(reason, to)
  local category = M.category(reason)
  return { ok = false, reason = reason, category = category,
    lines = { string.format("  %s: refused (%s) - %s", tostring(to or "undo"), category, sentence_for(category)),
      string.format("    %s", tostring(reason)) } }
end

M.refused = refused

-- What the file holds NOW, as a version: a peer is asked for its digest (one small call), a local file is
-- read and hashed. `nil` and the reason when it cannot be told - and that is a refusal, never a pass.
local function current_version(file, given)
  local remote_files = dofile("lua/core/remote_files.lua")
  if type(file.node) == "string" and file.node ~= "" then
    local transport = remote_files.transport(file.node, given)
    if type(transport) ~= "table" or type(transport.digest) ~= "function" then
      return nil, "no_node_transport:" .. tostring(file.path)
    end
    local digest, why = transport.digest(file.path)
    if digest == nil then return nil, "node_unreadable:" .. tostring(why or "unknown") .. ":" .. tostring(file.path) end
    return digest
  end
  if type(host.read_file) ~= "function" then return nil, "no_host:" .. tostring(file.path) end
  local text = host.read_file(file.path)
  if text == nil then return nil, "missing_since_turn:" .. tostring(file.path) end
  return host.sha256(text)
end

local function where(file)
  if type(file.node) == "string" and file.node ~= "" then return "on " .. file.node end
  return "this node"
end

-- Does every file of the entry already hold `which` - "before" or "after"?
--
-- The store addresses every text by its own sha256, so the recorded address IS the version to compare: no
-- blob is read, and a peer is asked for its digest exactly as the undo itself asks.
-- Unknown is not yes: a file the record could not keep, one a caller marked with its own reason, or one a
-- node will not answer for, answers false and the command keeps its honest refusal.
local function all_hold(entry, given, which)
  for _, file in ipairs(entry.files) do
    if not file.recorded then return false end
    if type(file.reason) == "string" and file.reason ~= "" then return false end
    local want = file[which]
    if type(want) ~= "string" or want == "" then return false end
    local now = current_version(file, given)
    if now == nil or now ~= want then return false end
  end
  return true
end

-- One row per file, verdict first (see `rows` below).
--
-- THE NODE COMES BEFORE THE PATH. `rows`' own note says the verdict, the version and the node come before
-- the path so that a narrow frame cannot cut the fact the row exists for - and the node was still last,
-- behind the longest part of the line. MEASURED 01/12 in a real pty from a mission worktree whose path is
-- 57 characters (`/home/victor/Work/missions/every-block-follows-the-width/.wa-scratch/.../demo.txt`):
-- `undo`'s "nothing to undo" row was cut at "(this", so the row said nothing about WHICH MACHINE the
-- change it had already put back was on - and the same commit on a short path passed the same check.
local function place(file)
  return string.format("%s, %s", where(file), tostring(file.path))
end

-- THE ANSWER ROWS, WITH WHAT WAS RESTORED FIRST.
--
-- MEASURED (mission undo-polish, 23/11): the row read `<path> (<where>) - version <hex>`, so a long path
-- put the version - the one fact this row exists for - at the end, where a narrow terminal (a 60-column
-- window, a 110-column pty) keeps it off the row a reader sees. The verdict, the version and the node now
-- come BEFORE the path: whatever the width does to the rest, what was restored is on the row.
local function rows(to, verb, entry, verified)
  local lines = {}
  if #verified == 1 then
    local row = verified[1]
    local rest = row.file.created and " - that turn created it, so undo restores text and never deletes" or ""
    lines[1] = string.format("  %s: %s version %s (%s)", to, verb,
      tostring(row.version):sub(1, 12), place(row.file))
    if rest ~= "" then lines[1] = lines[1] .. rest end
    return lines
  end
  lines[1] = string.format("  %s: %s %d files", to, verb, #verified)
  for _, row in ipairs(verified) do
    lines[#lines + 1] = string.format("    version %s (%s)", tostring(row.version):sub(1, 12), place(row.file))
  end
  return lines
end

-- Check the result against the record rather than believing the write: every text in the store is
-- addressed by its own sha256, so `file.before` / `file.after` IS the version the file has to hold now. A
-- file whose version is something else is named, and the answer is a failure - a write that reported ok
-- is not the effect.
local function verified_rows(entry, given, which)
  local rows_out = {}
  for _, file in ipairs(entry.files) do
    local now, cannot = current_version(file, given)
    if now == nil then return nil, cannot end
    if now ~= file[which] then
      return nil, "restore_unverified:" .. tostring(file.path) .. ":" .. tostring(now)
    end
    rows_out[#rows_out + 1] = { file = file, version = now }
  end
  return rows_out
end

-- "Nothing left to do" as an ANSWER: the second /undo (or /redo) of the same change, when every file
-- already holds the text that command would write. Nothing went wrong, so nothing is refused - the row
-- says so, names every file and the machine it lives on, and no file is touched.
local function nothing_left(to, entry, given, which)
  if not all_hold(entry, given, which) then return nil end
  local lines = {}
  local what = to == "undo" and "put back" or "applied"
  if #entry.files == 1 then
    lines[1] = string.format("  %s: nothing to %s - the last change is already %s (%s)",
      to, to, what, place(entry.files[1]))
  else
    lines[1] = string.format("  %s: nothing to %s - the last change is already %s (%d files)",
      to, to, what, #entry.files)
    for _, file in ipairs(entry.files) do
      lines[#lines + 1] = string.format("    (%s)", place(file))
    end
  end
  return { ok = false, category = "nothing_to_undo",
    reason = to == "undo" and "already_put_back" or "already_applied", lines = lines }
end

-- The newest recorded change of a session, merged as it is read.
--
-- The ledger keeps one row per write and an older row may hold a path twice, so the entry is merged here
-- - exactly as the route does it, for the reason stated there: without the merge, undo would restore an
-- intermediate state and call it success.
local function newest_entry(opts, session_id)
  local memory = opts.memory or dofile("lua/core/memory.lua")
  local changeset = opts.changeset or dofile("lua/core/changeset.lua")
  local nodeslib = opts.nodes or dofile("lua/core/nodes.lua")
  -- Installed on every call, and cheap: the route does the same, and a chat that never loaded the server
  -- has to reach the peer the change was made on.
  dofile("lua/core/remote_files.lua").install(changeset, nodeslib)
  if session_id == "" then return nil end
  local turn = memory.last_change_turn(session_id)
  if not turn then return nil end
  return changeset.normalize(turn.changes), changeset, nodeslib
end

-- Undo the last recorded change of this session.
--
--   opts.session_id  the session whose newest recorded change is put back (required)
--   opts.memory      the memory module (a test passes the one it seeded)
--   opts.changeset   the changeset module (a test passes the one its run recorded into)
--   opts.nodes       the nodes module to reach a peer with (default: this build's own)
--
-- Returns { ok, category, reason, lines }: `lines` are the sentences the chat prints, and nothing here
-- prints. The caller owns the terminal.
function M.run(opts)
  opts = opts or {}
  local session_id = tostring(opts.session_id or "")
  local entry, changeset, nodeslib = newest_entry(opts, session_id)
  if not entry then return refused("nothing_to_undo") end

  local can, why = changeset.check(entry)
  if not can then
    -- A SECOND /undo of the same change. The only thing the guard can find is that the file is not what
    -- the turn left there - true, and not a failure: every file already holds its "before" text. That is
    -- answered as an ANSWER (nothing_to_undo); anything less certain keeps the refusal.
    if starts(why, "changed_since_turn:") or starts(why, "missing_since_turn:") then
      local left = nothing_left("undo", entry, nodeslib, "before")
      if left then return left end
    end
    return refused(why)
  end

  local done, undone_why = changeset.undo(entry)
  if not done then return refused(undone_why) end

  local verified, cannot = verified_rows(entry, nodeslib, "before")
  if not verified then return refused(cannot) end
  local verb = "restored"
  if #entry.files == 1 and entry.files[1].created then verb = "emptied" end
  pcall(function() dofile('lua/core/feature_record.lua').real('undo', { detail = 'undone' }) end)
  return { ok = true, category = "undone", lines = rows("undo", verb, entry, verified) }
end

-- Redo the last recorded change of this session: apply it again, after an undo, and verify it the way the
-- undo verifies its own work. The guard lives in `changeset.redo` (`changed_since_undo`) and reads each
-- file on the node that HOLDS it (`changeset.lua`, `unchanged`); this is the door, not a second rule.
function M.redo(opts)
  opts = opts or {}
  local session_id = tostring(opts.session_id or "")
  local entry, changeset, nodeslib = newest_entry(opts, session_id)
  if not entry then return refused("nothing_to_redo", "redo") end

  local done, why = changeset.redo(entry)
  if not done then
    -- A second /redo, or a redo of a change nobody undid: every file already holds its "after" text, so
    -- the guard's "the file is not what the undo put back" is true and means nothing is left to do.
    if starts(why, "changed_since_undo:") or starts(why, "missing_since_undo:") then
      local left = nothing_left("redo", entry, nodeslib, "after")
      if left then return left end
    end
    return refused(why, "redo")
  end

  local verified, cannot = verified_rows(entry, nodeslib, "after")
  if not verified then return refused(cannot, "redo") end
  return { ok = true, category = "redone", lines = rows("redo", "applied", entry, verified) }
end

return M
