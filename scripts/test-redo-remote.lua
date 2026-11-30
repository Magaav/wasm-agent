-- `/redo`'s guard reads the NODE THAT HOLDS THE FILE (mission undo-polish, 23/11).
--
-- Measured on the base commit (4287aae1): `changeset.redo` checked every file with
-- `host.read_file(file.path)` - a LOCAL read - and skipped the check when that local read answered
-- nothing. So the redo of a change made on a PEER compared a local file that happened to have the same
-- path, and when there was no such local file the guard passed and the peer's file was overwritten with
-- no check at all. No chat exposed /redo yet, which is why it was a hole rather than an incident.
--
--   WASM_AGENT_LUA_ROOT=$PWD WASM_AGENT_HOME=<scratch> WA_SCRIPT=scripts/test-redo-remote.lua \
--     wa --db <scratch>/t.db
--
-- THE FIXTURE KEEPS THE PEER'S FILES IN A TABLE, not on this disk, and that is the whole point: "the
-- peer's copy" and "a local file of the same path" have to be able to disagree for this bug to be
-- measurable at all. WA_PEER_DISPATCH cannot do that here (it reads and writes this filesystem, which is
-- exactly what the base commit's guard did by accident).
-- So `nodes.remote_call` is a hand-written stand-in for the two capabilities `lua/core/remote_files.lua`
-- uses - `read` answering a `version`, `write` answering `ok` - rather than a host stub: the shared
-- contract fake (scripts/lib/contract-host.lua) covers `host`, and this seam is not a host capability.
-- It accepts nothing the real route refuses: an unknown capability answers an error, and a path the
-- peer does not hold answers `not_found`, which is what `wa_peer_dispatch`'s read answers for a missing
-- file. Nothing here reaches another node (no rendezvous, no relay, no `wa call`, no live fleet).
do
  local home = tostring(host.getenv("WASM_AGENT_HOME") or "")
  local trimmed = home:gsub("[/\\\\]+", "")
  local scratch = trimmed:find("scratch", 1, true) ~= nil or trimmed:find("tmp", 1, true) ~= nil
    or trimmed:find("temp", 1, true) ~= nil or trimmed:find("TMP", 1, true) ~= nil
    or trimmed:match("^/var/folders/") ~= nil
  local real_node = trimmed:match("[/\\\\]%%.wasm%%-agent$") ~= nil
  if home == "" or not scratch or real_node then
    print("refusing to run: WASM_AGENT_HOME must be a scratch or temp directory, and never the node's own ~/.wasm-agent (got "
      .. tostring(home) .. ")")
    os.exit(2)
  end
end

local json = dofile("lua/vendor/json.lua")
-- One module instance for this script and for `undo_command`, so the transport installed below is the one
-- the doors call (scripts/test-undo-command.lua's pattern).
local original_dofile = dofile
local nodes = original_dofile("lua/core/nodes.lua")
local shared = {}
dofile = function(path)
  if path == "lua/core/nodes.lua" then return nodes end
  local module = original_dofile(path)
  if path == "lua/core/changeset.lua" and not shared.changeset then shared.changeset = module end
  return module
end
local paths = original_dofile("lua/core/paths.lua")
local memory = original_dofile("lua/core/memory.lua"); memory.setup()
local changeset = original_dofile("lua/core/changeset.lua")
local remote_files = original_dofile("lua/core/remote_files.lua")
local undo = original_dofile("lua/core/undo_command.lua")

host.http = function() error("network forbidden in this fixture") end
host.http_stream = host.http

local checks = 0
local function check(value, label) assert(value, label); checks = checks + 1 end
local function contains(text, part) return tostring(text):find(part, 1, true) ~= nil end

-- THE PEER, as two capabilities and its own copies of the files. Nothing here is this disk.
local PEER, PEER_ID = "fixture-peer", "fixture-peer-id"
local peer = { files = {}, calls = {} }
nodes.find = function(name)
  if tostring(name) ~= PEER then return nil end
  return { name = PEER, node_id = PEER_ID, online = true, endpoints = { "http://127.0.0.1:9" } }
end
nodes.operator_status = function() return nil end
nodes.mesh_enabled = function() return false end
nodes.remote_call = function(selector, capability, args, options)
  peer.calls[#peer.calls + 1] = { node = tostring(selector), capability = capability, args = args }
  if tostring(selector) ~= PEER then return { error = "unknown_node", node = tostring(selector) } end
  args = args or {}
  if capability == "read" then
    local text = peer.files[tostring(args.path)]
    if text == nil then return { error = "not_found", node = PEER } end
    return { ok = true, node = PEER, path = args.path, version = host.sha256(text) }
  end
  if capability == "write" then
    peer.files[tostring(args.path)] = tostring(args.content or "")
    return { ok = true, node = PEER, path = args.path }
  end
  return { error = "unsupported_capability", node = PEER }
end
-- The transport the undo and the redo both use is the shipping one, installed the way the route and the
-- chat install it. Only the `nodes` answers underneath it are the fixture's.
check(remote_files.install(changeset, nodes) == true, "the shipping transport installs onto changeset")

local function count(capability)
  local n = 0
  for _, call in ipairs(peer.calls) do if call.capability == capability then n = n + 1 end end
  return n
end
local function reset() peer.calls = {} end

-- 1. THE LOCAL FILE OF THE SAME PATH. The change was made on the peer, its undo put the peer's copy
--    back, and a local file with the peer's path holds something else entirely - which is exactly what
--    the old guard read. The redo must ask the peer, succeed, and leave the local file alone.
local root = paths.data() .. "/redo-remote"
local A = root .. "/a/notes.txt"
local entry_a = changeset.new()
changeset.record(entry_a, A, "alpha\nbeta\n", "alpha\nBETA\n", PEER)
check(entry_a.files[1].node == PEER, "the record names the node the change was made on")
peer.files[A] = "alpha\nBETA\n"
local undone, undone_why = changeset.undo(entry_a)
check(undone == true, "the undo puts the peer's copy back: " .. tostring(undone_why))
check(peer.files[A] == "alpha\nbeta\n", "and the peer's copy holds the previous text")
local decoy = "a local file of this path, and not the peer's copy\n"
assert(host.write_file(A, decoy))
reset()
local redone, redone_why = changeset.redo(entry_a)
check(redone == true, "the redo asks the peer rather than a local file of the same path: "
  .. tostring(redone_why))
check(peer.files[A] == "alpha\nBETA\n", "and the peer's copy holds the change again")
check(count("read") >= 1, "the guard read the file ON the node that holds it")
check(count("write") == 1, "and the redo was one write capability call")
check(host.read_file(A) == decoy, "the local file of that path was not written by the redo")

-- 2. THE PEER'S COPY MOVED AND NO LOCAL FILE EXISTS. This is the case the base commit let through with
--    no check at all (`now == nil` skipped it) and then overwrote: the redo must refuse by name, and the
--    text somebody else left on the peer must still be there.
local B = root .. "/b/notes.txt"
local entry_b = changeset.new()
changeset.record(entry_b, B, "one\ntwo\n", "one\nTWO\n", PEER)
peer.files[B] = "one\nTWO\n"
local undone_b, undone_b_why = changeset.undo(entry_b)
check(undone_b == true, "a second change on the peer is undone: " .. tostring(undone_b_why))
peer.files[B] = "someone else's text\n"
reset()
local refused_b, why_b = changeset.redo(entry_b)
check(refused_b == nil, "a peer file that moved refuses the redo: " .. json.encode({ ok = refused_b }))
check(contains(why_b, "changed_since_undo:"), "by name, saying the file is not what the undo put back: "
  .. tostring(why_b))
check(peer.files[B] == "someone else's text\n", "and the text somebody else left on the peer is intact")
check(count("write") == 0, "no write crossed to the peer at all")
check(count("read") >= 1, "the refusal came from the peer's own answer, not from a local file")

-- 3. THE DOOR. `/redo` in the chat is `undo_command.redo`, so the same two facts are asserted through it:
--    the answer names the version, the file and the NODE, and a second /redo says there is nothing left
--    to do rather than refusing something that went wrong.
local C = root .. "/c/notes.txt"
local entry_c = changeset.new()
changeset.record(entry_c, C, "red\ngreen\n", "red\nGREEN\n", PEER)
peer.files[C] = "red\nGREEN\n"
local sid = memory.start_session("", "redo remote door", { user_id = "master" })
memory.append_turn(sid, { id = host.uuid(), role = "assistant", content = "edited it there",
  changes = changeset.summary(entry_c) })
local back = undo.run({ session_id = sid, memory = memory, changeset = changeset, nodes = nodes })
check(back.ok == true, "the door's undo puts the peer's copy back: " .. json.encode(back))
check(peer.files[C] == "red\ngreen\n", "and the peer's copy holds the previous text")
local forward = undo.redo({ session_id = sid, memory = memory, changeset = changeset, nodes = nodes })
check(forward.ok == true and forward.category == "redone", "the door's redo applies it again: " .. json.encode(forward))
check(peer.files[C] == "red\nGREEN\n", "and the peer's copy holds the change")
local row = tostring(forward.lines[1])
check(contains(row, "redo"), "the answer says which door answered: " .. row)
check(contains(row, host.sha256("red\nGREEN\n"):sub(1, 12)), "and names the version the peer now holds: " .. row)
check(contains(row, "on " .. PEER), "and the node it was applied on: " .. row)
check(contains(row, C), "and the file: " .. row)
local twice = undo.redo({ session_id = sid, memory = memory, changeset = changeset, nodes = nodes })
check(twice.ok == false and twice.category == "nothing_to_undo",
  "a second /redo is an answer, not a failure: " .. json.encode(twice))
check(contains(twice.lines[1], "nothing to redo"), "and says so in words: " .. tostring(twice.lines[1]))
check(contains(twice.lines[1], PEER), "and names the node that already holds it: " .. tostring(twice.lines[1]))
check(peer.files[C] == "red\nGREEN\n", "with the peer's copy untouched by the second /redo")

-- 4. THE CLASSIFICATION of the two reasons the guard can now produce for a peer entry, plus the two
--    "nothing left to do" answers: a reason nobody classified would be printed as `refused`.
check(undo.category("changed_since_undo:" .. A) == "version_moved")
check(undo.category("missing_since_undo:" .. A) == "version_moved")
check(undo.category("already_applied") == "nothing_to_undo")
check(undo.category("already_put_back") == "nothing_to_undo")

print("redo remote ok (" .. checks .. " checks)")
