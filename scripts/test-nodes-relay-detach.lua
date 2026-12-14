-- `wa nodes` SAYS WHY PEERS ARE MISSING (docs/missions/factory-boring.md item 38).
--
-- Measured 13/12: every peer vanished from `wa nodes` with no reason; the cause - the relay poll failing on DNS
-- (EAI_AGAIN) - was only in the wa-serve journal. The relay client now writes each attach/detach beside the node
-- key (rust/wa-rendezvous/src/relay_client.rs record_link, its own unit test pins the writer), and
-- lua/core/nodes.lua relay_note reads it whenever a peer is missing. This row pins the reader on the record
-- shape the writer produces, in a scratch home: no network, no node, no rendezvous.
local json = dofile("lua/vendor/json.lua")
local scratch = host.getenv("WASM_AGENT_HOME")
assert(scratch and scratch ~= "", "this row needs the runner's scratch WASM_AGENT_HOME")
local real_getenv = host.getenv
host.getenv = function(key)
  if key == "WASM_AGENT_NODE_KEY" then return scratch .. "/node.key" end
  return real_getenv(key)
end
local nodes = dofile("lua/core/nodes.lua")
local checks, failed = 0, {}
local function check(cond, what) checks = checks + 1; if not cond then failed[#failed + 1] = what end end
local link_path = scratch .. "/relay-link.json"
check(nodes.relay_link_path() == link_path, "the link record sits beside the node key: " .. tostring(nodes.relay_link_path()))

local me = { node_id = "me", name = "avell", local_node = true, online = true }
local function peer(name, online) return { node_id = name .. "-id", name = name, online = online } end
local dns = "poll failed: io: failed to lookup address information: Temporary failure in name resolution (EAI_AGAIN)"
local function write(record) host.write_file(link_path, json.encode(record)) end

-- Every peer online and the roster read: nothing to explain.
nodes.roster_last_read = { ok = true, at = 0 }
write({ schema = 1, state = "attached", at = "2026-12-13T10:00:00Z", reason = "relay poll answered" })
check(nodes.relay_note({ me, peer("mail", true), peer("work", true) }) == nil, "all peers online: no relay note")

-- The 13/12 shape: the relay detached on DNS and every peer reads offline. The reason is in the answer.
write({ schema = 1, state = "detached", at = "2026-12-13T10:05:00Z", reason = dns,
  last_detach = { at = "2026-12-13T10:05:00Z", reason = dns } })
local note = nodes.relay_note({ me, peer("mail", false), peer("work", false) })
check(type(note) == "table", "peers offline: a relay note")
note = note or {}
check(note.state == "detached" and note.since == "2026-12-13T10:05:00Z", "the note says detached, and since when: " .. json.encode(note))
check(tostring(note.reason):find("EAI_AGAIN", 1, true) ~= nil, "the note carries the detach reason: " .. json.encode(note))
check(tostring(note.missing):find("2 peer(s) offline: mail, work", 1, true) ~= nil, "the note names the missing peers: " .. tostring(note.missing))

-- Re-attached, but no peer listed: the LAST detach is still named.
write({ schema = 1, state = "attached", at = "2026-12-13T10:09:00Z", reason = "relay poll answered",
  last_detach = { at = "2026-12-13T10:05:00Z", reason = dns } })
note = nodes.relay_note({ me }) or {}
check(note.missing == "no peer is listed", "an empty roster is a missing peer: " .. json.encode(note))
check(note.state == "attached" and tostring(note.last_detach_reason):find("EAI_AGAIN", 1, true) ~= nil,
  "after a re-attach the last detach is still named: " .. json.encode(note))

-- A failed roster read with peers kept online is missing too.
nodes.roster_last_read = { ok = false, at = 0, error = "roster_unavailable" }
note = nodes.relay_note({ me, peer("mail", true) }) or {}
check(note.missing == "the roster could not be read", "a failed roster read is explained: " .. json.encode(note))
nodes.roster_last_read = { ok = true, at = 0 }

-- No record at all: unknown, by name, with the path and where else to look - never a silent nil.
host.write_file(link_path, "")
note = nodes.relay_note({ me, peer("mail", false) }) or {}
check(note.state == "unknown" and tostring(note.note):find(link_path, 1, true) ~= nil, "no record reads unknown and names the path: " .. json.encode(note))

-- Both doors carry it: the CLI's `wa nodes` and the nodes tool.
local function source(path) local text = host.read_file(path); return type(text) == "string" and text or "" end
check(source("lua/core/init.lua"):find("relay = nodes.relay_note(list)", 1, true) ~= nil, "wa nodes prints the relay note")
check(source("lua/core/tools.lua"):find("relay = nodeslib.relay_note(drawn)", 1, true) ~= nil, "the nodes tool answers the relay note")

if #failed > 0 then error("nodes relay detach: " .. #failed .. " failed of " .. checks .. ":\n  " .. table.concat(failed, "\n  "), 0) end
print("nodes relay detach ok (" .. checks .. " checks)")
return 1
