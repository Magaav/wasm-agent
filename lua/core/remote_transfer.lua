-- ONE TRANSFER BETWEEN NODES: any file, either direction, one call (mission files-move-between-nodes).
--
-- WHAT WAS WRONG. A file could cross a node boundary two ways, and neither was a transfer: a picture
-- rode inside ONE signed answer as base64, capped at 1,000,000 bytes by the answer's own 4 MiB ceiling
-- (`lua/core/remote_image.lua`), and every other file moved as chunked base64 pasted through `remote
-- bash` - 13 model calls for one 120 KB image (measured in run-block-images-reach-model). Nothing
-- resumed, nothing checked the whole file, and a model wrote the loop.
--
-- WHAT THIS IS. The loop, moved here, one layer under the tool: `tools.remote({node, capability:"fetch",
-- path, to})` brings a file HERE and `{capability:"put", path, to}` sends one THERE. Underneath, the
-- SAME signed mesh call the rest of the fleet uses - no new port, no new trust: each piece is one
-- `fetch_chunk`/`put_chunk` call, signed and verified by `lua/core/nodes.lua` exactly like a `read`,
-- graded by the mesh as a read or as control, and admitted by the peer under the guards a read or a
-- write passes there (this file calls `secret_guard` itself, the same check `tools.dispatch` runs).
--
-- WHAT IS GUARANTEED, and how:
--   * a whole-file sha256 is checked BEFORE the file appears: the bytes are assembled in `<to>.wa-part`
--     and the final step is a rename, which the host refuses when the target exists (`host.rename_file`);
--   * every chunk is hashed: the sender states the piece's sha256, the receiver recomputes it and
--     refuses a piece that is not the one claimed (`transfer_chunk_digest_mismatch`);
--   * a drop resumes: the destination keeps its partial file and a sidecar naming the source's digest,
--     and the next call starts at the byte that is on disk - never at zero, never past what is there;
--   * memory is bounded: a chunk is at most `policy.mesh.transfer.chunk_bytes` (256 KiB by default,
--     never above 1 MiB, which is what keeps one answer under the 4 MiB body), read with
--     `host.read_range` and written with `host.append_bytes` (byte-exact: `append_file` decodes its
--     argument through UTF-8, which turned three binary bytes into nine - measured 24/11);
--   * the size and the rate are the NODE's: `policy.json` `mesh.transfer {max_bytes, chunk_bytes,
--     rate_bytes_per_s}`, enforced on both ends against each end's own policy;
--   * Esc stops it: the loop asks `host.run_cancelled` before every chunk and leaves the partial file
--     (and its sidecar) in place, so the stopped transfer is the one that resumes.
--
-- The interface is defined ONCE in `wit/mesh-transfer/transfer.wit` (the pure rules: how a size splits into
-- pieces, what a resume offset is, what makes a piece the one claimed) and this module is the native
-- twin: `M.plan`, `M.piece_at`, `M.resume_at` and `M.verify_piece` answer what the WIT world says they
-- answer, and `scripts/test-remote-transfer.lua` pins both to one table of examples.
--
-- Paths: the path on the OTHER machine must be absolute. A relative path means something different
-- there (that node's own working directory), and a transfer that guessed would move the wrong file.
-- The local half of a `fetch` (`to`) is resolved by the caller, as every local path is (`tools.lua`).
local M = {}

local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")
local memory = dofile("lua/core/memory.lua")

M.DEFAULT_CHUNK_BYTES = 256 * 1024
-- Above this a piece plus its base64 plus the signed envelope risks the mesh's 4 MiB body
-- (rust/wa-mesh/src/http.rs MAX_BODY). 1 MiB of bytes is 1.34 MiB of base64: room to spare.
M.MAX_CHUNK_BYTES = 1024 * 1024
-- The same ceiling `host.file_sha256` reads a file under (rust/wa-capabilities/src/host.rs): a digest
-- this node cannot compute is a transfer this node cannot check, so the limit is one number.
M.DEFAULT_MAX_BYTES = 512 * 1024 * 1024
M.PART_SUFFIX = ".wa-part"
M.STATE_SUFFIX = ".wa-part.json"

-- ---- the pure rules: the WIT twin (wit/mesh-transfer/transfer.wit) ----------------------------------------

-- How many pieces a file of `size` bytes travels in.
function M.plan(size, chunk_bytes)
  size, chunk_bytes = tonumber(size), tonumber(chunk_bytes)
  if not size or size < 0 then return nil, "transfer_size_invalid" end
  if not chunk_bytes or chunk_bytes <= 0 then return nil, "transfer_chunk_invalid" end
  if size == 0 then return 0 end
  return math.ceil(size / chunk_bytes)
end

-- The length of the piece that starts at `offset`: the chunk size, or what is left of the file.
function M.piece_at(offset, chunk_bytes, size)
  offset, chunk_bytes, size = tonumber(offset) or 0, tonumber(chunk_bytes) or 0, tonumber(size) or 0
  if offset < 0 or chunk_bytes <= 0 or offset >= size then return 0 end
  return math.min(chunk_bytes, size - offset)
end

-- Where a transfer resumes: at the byte the destination CONFIRMS it holds, never past the byte the
-- caller has already sent, never past the end of the file.
function M.resume_at(confirmed, offset, size)
  local at = math.min(math.max(0, tonumber(confirmed) or 0), math.max(0, tonumber(offset) or 0))
  return math.min(at, math.max(0, tonumber(size) or 0))
end

-- Is `claim` the piece this transfer asked for? `claim` is the sender's word about one piece: its
-- offset, its length and the bytes there (whose sha256 the receiver recomputes).
function M.verify_piece(claim, expected)
  claim, expected = type(claim) == "table" and claim or {}, type(expected) == "table" and expected or {}
  local offset, length, digest = tonumber(claim.offset), tonumber(claim.length or claim.bytes), claim.digest
  if not offset or not length then return nil, "transfer_piece_unreadable" end
  if offset ~= tonumber(expected.offset) then return nil, "transfer_offset_mismatch" end
  if length ~= tonumber(expected.length) then return nil, "transfer_length_mismatch" end
  if type(digest) ~= "string" or digest == "" then return nil, "transfer_piece_unsigned" end
  return true
end

-- ---- the node's policy -------------------------------------------------------------------------

-- `policy.json`'s `mesh.transfer`, bounded here as well as read: a policy that names a 100 MiB chunk
-- does not get to break the mesh's body ceiling, and a policy that names 0 bytes does not get to stop
-- every transfer silently. Absent or unreadable policy is the DEFAULT, named in the answer.
function M.policy(home_config)
  local source = home_config or paths.config()
  local read = { max_bytes = M.DEFAULT_MAX_BYTES, chunk_bytes = M.DEFAULT_CHUNK_BYTES, rate_bytes_per_s = 0 }
  local ok, raw = pcall(host.read_file, source .. "/policy.json")
  if not ok or type(raw) ~= "string" or raw == "" then return read, "policy_defaulted:unreadable" end
  local decoded, value = pcall(json.decode, raw)
  if not decoded or type(value) ~= "table" or type(value.mesh) ~= "table"
    or type(value.mesh.transfer) ~= "table" then
    return read, "policy_defaulted:no_transfer_section"
  end
  local named = value.mesh.transfer
  local function number(key, low, high, fallback)
    local n = tonumber(named[key])
    if not n then return fallback end
    return math.floor(math.max(low, math.min(high, n)))
  end
  read.max_bytes = number("max_bytes", 1, 8 * 1024 * 1024 * 1024, read.max_bytes)
  read.chunk_bytes = number("chunk_bytes", 4096, M.MAX_CHUNK_BYTES, read.chunk_bytes)
  read.rate_bytes_per_s = number("rate_bytes_per_s", 0, 1024 * 1024 * 1024, 0)
  return read
end

-- ---- small helpers -----------------------------------------------------------------------------

local function refuse(name, fields)
  local answer = { error = name, effect = "none" }
  for key, value in pairs(type(fields) == "table" and fields or {}) do answer[key] = value end
  return answer
end

local function facts_of(path)
  local raw = type(host.path_facts) == "function" and host.path_facts(path) or nil
  if type(raw) ~= "string" then return { kind = "missing" } end
  local ok, facts = pcall(json.decode, raw)
  if not ok or type(facts) ~= "table" then return { kind = "missing" } end
  return facts
end

local function size_of(path)
  local facts = facts_of(path)
  if facts.kind ~= "file" then return 0 end
  return math.floor(tonumber(facts.size) or 0)
end

local function text_of(path)
  local ok, value = pcall(host.read_file, path)
  if not ok or type(value) ~= "string" or value == "" then return nil end
  local decoded, good = pcall(json.decode, value)
  if not decoded or type(good) ~= "table" then return nil end
  return good
end

local function clock_ms()
  if type(host.monotonic_ms) == "function" then
    local value = tonumber(host.monotonic_ms())
    if value then return value end
  end
  return math.floor((tonumber(host.now()) or 0) * 1000)
end

local function cancelled()
  return type(host.run_cancelled) == "function" and host.run_cancelled() == true
end

local function throttle(bytes, policy)
  local rate = tonumber(policy.rate_bytes_per_s) or 0
  if rate <= 0 or bytes <= 0 then return end
  local ms = math.floor((bytes * 1000) / rate)
  if ms > 0 and type(host.sleep) == "function" then host.sleep(ms) end
end

local function absolute(path)
  return type(path) == "string" and path ~= "" and path:sub(1, 1) == "/"
end

-- The transport this module needs: a peer's `remote_call`. It is passed in by the caller (the tool
-- layer hands `nodes.remote_call`, a test hands a stub, and a call addressed to THIS node is served
-- in-process), so nothing here reaches for a roster of its own.
local function transport_of(given)
  if type(given) == "table" and type(given.remote_call) == "function" then return given end
  return dofile("lua/core/nodes.lua")
end

-- ---- the caller half: fetch --------------------------------------------------------------------

-- Bring `path` from the node `selector` to `to` on THIS node. Answers the same shape for a peer and
-- for this node itself: {ok, path, bytes, sha256, ms, chunks, calls, resumed_from}.
--
-- Already there? A `to` that exists is refused by name unless `options.overwrite` is true, because
-- `host.rename_file` refuses an existing target and a transfer that silently replaced a file would be
-- the one thing worse than one that refused.
function M.fetch(selector, path, to, options, given)
  options = type(options) == "table" and options or {}
  local transport = transport_of(given)
  local policy = M.policy()
  if not absolute(path) then
    return refuse("transfer_path_not_absolute", { capability = "fetch", path = path,
      note = "a transfer names a path on the OTHER machine, so it must be absolute: a relative path there means a different file, and nothing was sent." })
  end
  if type(to) ~= "string" or to == "" then
    return refuse("transfer_destination_required", { capability = "fetch", path = path,
      note = "name where the file lands on THIS node (`to`), relative to this session's working directory or absolute." })
  end
  local started = clock_ms()

  -- 1. what the peer holds: size and the whole file's digest, before one byte moves.
  local probe = transport.remote_call(selector, "fetch_chunk", { path = path, offset = 0, length = 0, probe = true })
  if type(probe) ~= "table" then return refuse("transfer_no_answer", { capability = "fetch", node = tostring(selector) }) end
  if probe.error then return probe end
  local size = tonumber(probe.size)
  local digest = tostring(probe.sha256 or "")
  if not size or size < 0 or #digest ~= 64 then
    return refuse("transfer_identity_unreadable", { capability = "fetch", node = tostring(selector),
      size = probe.size, sha256 = probe.sha256,
      note = "the peer did not name the file's size and sha256, so this node cannot check what it would receive; nothing was written." })
  end
  if size > policy.max_bytes then
    return refuse("transfer_too_large", { capability = "fetch", path = path, bytes = size,
      max_bytes = policy.max_bytes, node = tostring(selector),
      note = "that file is larger than this node's mesh.transfer.max_bytes (" .. tostring(policy.max_bytes)
        .. " bytes); nothing was sent. Move it in pieces you name, or raise the policy on the node that will receive it." })
  end

  -- 2. the destination on this node.
  local destination = facts_of(to)
  if destination.kind == "dir" then
    return refuse("transfer_destination_is_a_directory", { capability = "fetch", path = path, to = to })
  end
  if destination.kind == "file" and options.overwrite ~= true then
    return refuse("transfer_destination_exists", { capability = "fetch", path = path, to = to,
      note = "a file is already at " .. to .. ": pass overwrite:true to replace it, or name another `to`. Nothing was transferred." })
  end

  -- 3. resume: the partial file plus the sidecar that says whose bytes it holds.
  local part, state_path = to .. M.PART_SUFFIX, to .. M.STATE_SUFFIX
  local offset, resumed_from = 0, 0
  local recorded = text_of(state_path)
  local have = size_of(part)
  local same = type(recorded) == "table" and tostring(recorded.sha256) == digest
    and tonumber(recorded.size) == size and tostring(recorded.source or "") == path
  if same and have > 0 and have <= size then
    offset, resumed_from = have, have
  else
    if have > 0 then host.remove_file(part) end
    if type(recorded) == "table" then host.remove_file(state_path) end
    if not host.write_file(state_path, json.encode({ sha256 = digest, size = size, source = path,
        node = tostring(selector), at = math.floor(tonumber(host.now()) or 0) })) then
      return refuse("transfer_state_unwritable", { capability = "fetch", path = to .. M.STATE_SUFFIX })
    end
  end

  -- 4. the pieces, one signed call each. The probe above is a call too, so the count starts at one:
  -- an answer that says how many round trips a file cost has to count them all.
  local chunks, calls = 0, 1
  while offset < size do
    if cancelled() then
      return refuse("transfer_cancelled", { capability = "fetch", path = path, to = to, bytes = offset,
        total = size, resumed_at = offset, part = part,
        note = "this run was stopped, so the transfer stopped where it was: " .. tostring(offset) .. " of "
          .. tostring(size) .. " bytes are in " .. part .. " and the same call resumes there." })
    end
    local length = M.piece_at(offset, policy.chunk_bytes, size)
    local answer = transport.remote_call(selector, "fetch_chunk", { path = path, offset = offset, length = length })
    calls = calls + 1
    if type(answer) ~= "table" then
      return refuse("transfer_no_answer", { capability = "fetch", where = "fetch_chunk", offset = offset, part = part })
    end
    if answer.error then
      answer.bytes_done, answer.part = offset, part
      return answer
    end
    local bytes = memory.base64_decode(tostring(answer.base64 or ""))
    local piece_ok, why = M.verify_piece({ offset = answer.offset, length = #bytes, digest = answer.digest },
      { offset = offset, length = length })
    if not piece_ok then
      return refuse(why, { capability = "fetch", path = path, offset = offset, length = length,
        got_offset = answer.offset, got_bytes = #bytes, part = part })
    end
    if #bytes == 0 then
      return refuse("transfer_short_piece", { capability = "fetch", path = path, offset = offset,
        length = length, part = part })
    end
    if tostring(host.sha256(bytes)) ~= tostring(answer.digest) then
      return refuse("transfer_chunk_digest_mismatch", { capability = "fetch", path = path, offset = offset,
        expected = tostring(answer.digest), got = tostring(host.sha256(bytes)), part = part,
        note = "the piece the peer sent is not the piece it named, so it was not written; nothing past "
          .. tostring(offset) .. " bytes is on disk." })
    end
    if not host.append_bytes(part, bytes) then
      return refuse("transfer_part_unwritable", { capability = "fetch", path = part, offset = offset })
    end
    offset = offset + #bytes
    chunks = chunks + 1
    throttle(#bytes, policy)
  end

  -- 5. the whole file, before it appears. An EMPTY file has no piece to carry, so the partial file is
  -- made here: a transfer of silence is still a file with a digest, and a destination that never got
  -- its file must not read like one that did.
  if size == 0 and facts_of(part).kind ~= "file" then host.write_file(part, "") end
  if size_of(part) ~= size then
    return refuse("transfer_size_mismatch", { capability = "fetch", path = path, expected = size,
      got = size_of(part), part = part })
  end
  local assembled = tostring(host.file_sha256(part) or "")
  if assembled ~= digest then
    host.remove_file(part)
    host.remove_file(state_path)
    return refuse("transfer_digest_mismatch", { capability = "fetch", path = path, expected = digest,
      got = assembled,
      note = "the bytes assembled here are not the file the peer named, so the partial file was discarded and nothing appeared at " .. to .. "." })
  end
  local placed = host.rename_file(part, to)
  if not placed and options.overwrite == true then
    -- `rename_file` refuses an existing target on purpose; an overwrite that was asked for removes it
    -- first. That pair is not atomic, and the answer says so rather than pretending.
    host.remove_file(to)
    placed = host.rename_file(part, to)
  end
  if not placed then
    return refuse("transfer_rename_refused", { capability = "fetch", path = path, to = to, part = part,
      note = "the bytes are complete in " .. part .. " but could not be renamed onto " .. to
        .. " (a file appeared there meanwhile): nothing was overwritten." })
  end
  host.remove_file(state_path)
  return { ok = true, capability = "fetch", node = tostring(selector), from = path, path = to,
    bytes = size, sha256 = digest, ms = clock_ms() - started, chunks = chunks, calls = calls,
    resumed_from = resumed_from, moved = "one signed call per piece" }
end

-- ---- the caller half: put ----------------------------------------------------------------------

-- Send the local file `path` to `to` on the node `selector`.
function M.put(selector, path, to, options, given)
  options = type(options) == "table" and options or {}
  local transport = transport_of(given)
  local policy = M.policy()
  if type(path) ~= "string" or path == "" then
    return refuse("transfer_path_required", { capability = "put" })
  end
  if not absolute(to) then
    return refuse("transfer_destination_not_absolute", { capability = "put", to = to,
      note = "the destination is on the OTHER machine, so it must be absolute there: nothing was sent." })
  end
  local source = facts_of(path)
  if source.kind ~= "file" then
    return refuse("transfer_source_missing", { capability = "put", path = path, kind = tostring(source.kind),
      note = "there is no file at " .. tostring(path) .. " on this node, so there is nothing to send." })
  end
  local size = math.floor(tonumber(source.size) or 0)
  if size > policy.max_bytes then
    return refuse("transfer_too_large", { capability = "put", path = path, bytes = size, max_bytes = policy.max_bytes,
      note = "that file is larger than this node's mesh.transfer.max_bytes (" .. tostring(policy.max_bytes) .. " bytes); nothing was sent." })
  end
  local digest = host.file_sha256(path)
  if type(digest) ~= "string" or #digest ~= 64 then
    return refuse("transfer_identity_unreadable", { capability = "put", path = path, sha256 = digest,
      note = "this node cannot hash that file (missing, or past the digest ceiling), so the peer could not check what it receives." })
  end
  local started = clock_ms()

  -- 1. what the peer already holds of THIS file.
  local begin = transport.remote_call(selector, "put_chunk", { path = to, probe = true, size = size,
    file_sha256 = digest, overwrite = options.overwrite == true })
  if type(begin) ~= "table" then return refuse("transfer_no_answer", { capability = "put", node = tostring(selector) }) end
  if begin.error then return begin end
  local offset = math.max(0, math.min(tonumber(begin.confirmed) or 0, size))
  local resumed_from = offset

  local chunks, calls = 0, 1
  local last = nil
  while offset < size do
    if cancelled() then
      return refuse("transfer_cancelled", { capability = "put", path = path, to = to, node = tostring(selector),
        bytes = offset, total = size, resumed_at = resumed_from, destination = to,
        note = "this run was stopped, so the transfer stopped where it was: the peer holds " .. tostring(offset)
          .. " of " .. tostring(size) .. " bytes and the same call resumes there." })
    end
    local length = M.piece_at(offset, policy.chunk_bytes, size)
    local piece, why = host.read_range(path, offset, length)
    if type(piece) ~= "string" then
      return refuse("transfer_read_failed", { capability = "put", path = path, offset = offset,
        length = length, reason = tostring(why) })
    end
    local answer = transport.remote_call(selector, "put_chunk", { path = to, offset = offset,
      base64 = memory.base64_encode(piece), sha256 = host.sha256(piece), size = size,
      file_sha256 = digest, overwrite = options.overwrite == true })
    calls = calls + 1
    if type(answer) ~= "table" then
      return refuse("transfer_no_answer", { capability = "put", where = "put_chunk", offset = offset, destination = to })
    end
    if answer.error then
      answer.bytes_done = offset
      return answer
    end
    local confirmed = tonumber(answer.confirmed)
    if not confirmed or confirmed <= offset then
      return refuse("transfer_not_confirmed", { capability = "put", to = to, offset = offset, confirmed = answer.confirmed,
        note = "the peer did not confirm the bytes this call sent, so the transfer stops here rather than assume they arrived." })
    end
    offset = math.min(math.floor(confirmed), size)
    chunks = chunks + 1
    throttle(#piece, policy)
    last = answer
  end

  if size == 0 then
    -- An empty file has no piece to carry: one call that just finishes it.
    local answer = transport.remote_call(selector, "put_chunk", { path = to, offset = 0, base64 = "",
      sha256 = host.sha256(""), size = 0, file_sha256 = digest, overwrite = options.overwrite == true })
    calls = calls + 1
    if type(answer) == "table" and answer.error then return answer end
    last = answer
  end
  if type(last) ~= "table" or last.done ~= true then
    return refuse("transfer_not_finished", { capability = "put", path = path, to = to, node = tostring(selector),
      confirmed = offset, size = size,
      note = "the peer confirmed " .. tostring(offset) .. " of " .. tostring(size)
        .. " bytes but did not finish the file; nothing appeared at " .. tostring(to) .. " as far as this answer says." })
  end
  if tostring(last.sha256 or "") ~= digest then
    return refuse("transfer_digest_mismatch", { capability = "put", path = path, to = to,
      expected = digest, got = tostring(last.sha256),
      note = "the peer's own digest of what it assembled is not this file's, so it refused to place it." })
  end
  return { ok = true, capability = "put", node = tostring(selector), from = path, path = to,
    bytes = size, sha256 = digest, ms = clock_ms() - started, chunks = chunks, calls = calls,
    resumed_from = resumed_from, moved = "one signed call per piece" }
end

-- ---- the peer half: the two capabilities a peer serves ----------------------------------------

-- WHICH FILE a caller may take, and how much of it: the read guard, by the same name the read tool
-- runs (lua/core/secret_guard.lua), then the node's own size and piece ceilings.
function M.serve_fetch(args)
  args = type(args) == "table" and args or {}
  local policy = M.policy()
  local path = args.path
  if type(path) ~= "string" or path == "" then return refuse("transfer_path_required", { capability = "fetch_chunk" }) end
  if not absolute(path) then
    return refuse("transfer_path_not_absolute", { capability = "fetch_chunk", path = path,
      note = "a transfer names an absolute path: a relative one here would mean this node's own directory." })
  end
  local secret = dofile("lua/core/secret_guard.lua").check("read", { path = path })
  if secret then return secret end
  local source = facts_of(path)
  if source.kind ~= "file" then
    return refuse("transfer_source_missing", { capability = "fetch_chunk", path = path, kind = tostring(source.kind) })
  end
  local size = math.floor(tonumber(source.size) or 0)
  if size > policy.max_bytes then
    return refuse("transfer_too_large", { capability = "fetch_chunk", path = path, bytes = size,
      max_bytes = policy.max_bytes,
      note = "that file is larger than this node's mesh.transfer.max_bytes (" .. tostring(policy.max_bytes) .. " bytes), so it is not served." })
  end
  local digest = host.file_sha256(path)
  if type(digest) ~= "string" or #digest ~= 64 then
    return refuse("transfer_identity_unreadable", { capability = "fetch_chunk", path = path, sha256 = digest })
  end
  if args.probe == true then return { ok = true, probe = true, path = path, size = size, sha256 = digest } end
  local offset = math.max(0, math.floor(tonumber(args.offset) or 0))
  local length = math.max(0, math.floor(tonumber(args.length) or 0))
  if length > policy.chunk_bytes then
    return refuse("transfer_chunk_too_large", { capability = "fetch_chunk", length = length, max_bytes = policy.chunk_bytes })
  end
  if length == 0 then length = M.piece_at(offset, policy.chunk_bytes, size) end
  local bytes, why = host.read_range(path, offset, length)
  if type(bytes) ~= "string" then
    return refuse("transfer_read_failed", { capability = "fetch_chunk", path = path, offset = offset, reason = tostring(why) })
  end
  throttle(#bytes, policy)
  return { ok = true, offset = offset, size = size, bytes = #bytes, sha256 = digest,
    digest = host.sha256(bytes), base64 = memory.base64_encode(bytes) }
end

-- WHERE a caller may put a file, and in pieces: the write guard by the same name the write tool runs,
-- a destination that must be absolute, and the partial file this node keeps for a resume. The file
-- appears at `path` only after THIS node recomputes the whole-file sha256 and renames.
function M.serve_put(args)
  args = type(args) == "table" and args or {}
  local policy = M.policy()
  local path = args.path
  if type(path) ~= "string" or path == "" then return refuse("transfer_path_required", { capability = "put_chunk" }) end
  if not absolute(path) then
    return refuse("transfer_destination_not_absolute", { capability = "put_chunk", path = path,
      note = "a transfer writes to an absolute path: a relative one here would land in this node's own directory." })
  end
  local secret = dofile("lua/core/secret_guard.lua").check("write", { path = path })
  if secret then return secret end
  local size = math.max(0, math.floor(tonumber(args.size) or 0))
  local digest = tostring(args.file_sha256 or "")
  if size > policy.max_bytes then
    return refuse("transfer_too_large", { capability = "put_chunk", path = path, bytes = size, max_bytes = policy.max_bytes })
  end
  if #digest ~= 64 then
    return refuse("transfer_identity_unreadable", { capability = "put_chunk", path = path, sha256 = args.file_sha256,
      note = "the caller did not name the file's whole sha256, so this node could not check what it assembled." })
  end
  local part, state_path = path .. M.PART_SUFFIX, path .. M.STATE_SUFFIX
  local recorded = text_of(state_path)
  local same = type(recorded) == "table" and tostring(recorded.sha256) == digest and tonumber(recorded.size) == size
  local have = size_of(part)
  if not same then have = 0 end
  local overwrite = args.overwrite == true
  local destination = facts_of(path)
  if destination.kind == "file" and not overwrite then
    return refuse("transfer_destination_exists", { capability = "put_chunk", path = path,
      note = "a file is already at " .. path .. " on this node: pass overwrite:true to replace it. Nothing was written." })
  end
  if args.probe == true then
    if not same then
      if size_of(part) > 0 then host.remove_file(part) end
      if type(recorded) == "table" then host.remove_file(state_path) end
      if not host.write_file(state_path, json.encode({ sha256 = digest, size = size,
          at = math.floor(tonumber(host.now()) or 0) })) then
        return refuse("transfer_state_unwritable", { capability = "put_chunk", path = state_path })
      end
      have = 0
    end
    return { ok = true, probe = true, path = path, size = size, sha256 = digest, confirmed = have }
  end
  if not same then
    return refuse("transfer_not_started", { capability = "put_chunk", path = path,
      note = "this node holds no partial file for this exact file: ask with probe:true first, then send the pieces from the offset it confirms." })
  end
  local offset = math.max(0, math.floor(tonumber(args.offset) or 0))
  if have ~= offset then
    return refuse("transfer_offset_mismatch", { capability = "put_chunk", path = path, offset = offset,
      confirmed = have,
      note = "this node holds " .. tostring(have) .. " bytes of that file and the caller sent the piece at "
        .. tostring(offset) .. ": resume from the offset an answer confirms, and nothing past it is written." })
  end
  local bytes = memory.base64_decode(tostring(args.base64 or ""))
  if host.sha256(bytes) ~= tostring(args.sha256 or "") then
    return refuse("transfer_chunk_digest_mismatch", { capability = "put_chunk", path = path, offset = offset,
      expected = tostring(args.sha256), got = tostring(host.sha256(bytes)),
      note = "the piece is not the piece the caller named, so it was not written." })
  end
  if offset + #bytes > size then
    return refuse("transfer_size_mismatch", { capability = "put_chunk", path = path, offset = offset,
      bytes = #bytes, size = size, note = "this piece would pass the size the caller declared." })
  end
  if #bytes > 0 and not host.append_bytes(part, bytes) then
    return refuse("transfer_part_unwritable", { capability = "put_chunk", path = part, offset = offset })
  end
  local total = offset + #bytes
  if total < size then return { ok = true, path = path, confirmed = total, done = false, size = size } end
  if total > size then
    return refuse("transfer_size_mismatch", { capability = "put_chunk", path = path, confirmed = total, size = size })
  end
  -- THE WHOLE FILE, before it appears.
  if size == 0 and facts_of(part).kind ~= "file" then host.write_file(part, "") end
  if size_of(part) ~= size then
    return refuse("transfer_size_mismatch", { capability = "put_chunk", path = path, expected = size, got = size_of(part) })
  end
  local assembled = tostring(host.file_sha256(part) or "")
  if assembled ~= digest then
    host.remove_file(part)
    host.remove_file(state_path)
    return refuse("transfer_digest_mismatch", { capability = "put_chunk", path = path, expected = digest,
      got = assembled,
      note = "the bytes assembled here are not the file the caller named, so the partial file was discarded and nothing appeared at " .. path .. "." })
  end
  if facts_of(path).kind == "file" then
    if not overwrite then
      return refuse("transfer_destination_exists", { capability = "put_chunk", path = path })
    end
    host.remove_file(path)
  end
  if not host.rename_file(part, path) then
    return refuse("transfer_rename_refused", { capability = "put_chunk", path = path, part = part })
  end
  host.remove_file(state_path)
  return { ok = true, done = true, path = path, bytes = total, confirmed = total, size = size, sha256 = digest }
end

return M
