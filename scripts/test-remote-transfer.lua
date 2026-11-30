-- ONE TRANSFER BETWEEN NODES: the pieces, the digests, the resume and the refusals
-- (mission files-move-between-nodes, items 1-3).
--
-- WHAT WAS WRONG. A file could cross a node boundary only as a picture inside one signed answer
-- (capped at 1,000,000 bytes) or as base64 pasted through `remote bash`, which is the model writing the
-- loop: 13 calls for one 120 KB image (measured in run-block-images-reach-model). Nothing resumed,
-- nothing checked the whole file, and the size was whatever an answer happened to carry.
--
-- WHAT THIS ROW PINS, without a wire: the transfer ENGINE (`lua/core/remote_transfer.lua`) driven
-- through the same two capabilities a peer serves (`fetch_chunk`/`put_chunk`), with the transport a
-- stub that dispatches IN PROCESS - the same shape `tools.lua` uses for a call addressed to this node.
--   1. the interface is defined once in `wit/mesh-transfer/transfer.wit` and the native twin answers it: one
--      table of examples runs through `plan`/`piece_at`/`resume_at`/`verify_piece`;
--   2. a file arrives in PIECES, is checked against the whole-file sha256 the peer named, and appears
--      only at the end (the partial name and the rename); one probe plus one call per piece;
--   3. a drop at half of the file resumes where it stopped - fewer calls than a fresh transfer, and the
--      resumed file is byte-for-byte the source;
--   4. neither direction replaces a file that is already there unless it was asked to;
--   5. the ceiling is the NODE's policy (`policy.json` `mesh.transfer`), on both halves, and the refusal
--      carries both numbers;
--   6. each half runs the guard of the tool it stands for: an absolute path, an existing source, and
--      `secret_guard`'s refusal for a secret root - a transfer reaches nothing a read or a write could
--      not;
--   7. `put` sends a local file to a destination, checks the peer's own digest of what it assembled, and
--      resumes the same way an interrupted `fetch` does.
--
-- Hermetic: the row's own scratch home (see scripts/lib/test-home-guard.lua), files it creates there,
-- no node, no rendezvous, no network. The two-real-process row for the WIRE is
-- `scripts/test-two-node-transfer.lua`.
if not host then error('this test runs under the node (WA_SCRIPT), not plain Lua') end
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

local json = dofile('lua/vendor/json.lua')
local paths = dofile('lua/core/paths.lua')
local transfer = dofile('lua/core/remote_transfer.lua')

local checks = 0
local function ok(value, label)
  checks = checks + 1
  if not value then error(label, 2) end
end
local function eq(got, want, label)
  ok(got == want, label .. ': got ' .. tostring(got) .. ', want ' .. tostring(want))
end
local function sh(command)
  local ran, raw = pcall(host.exec, command, '', 60, json.encode({ tool = 'bash' }))
  if not ran or type(raw) ~= 'string' then return 1 end
  local decoded = json.decode(raw) or {}
  return tonumber(decoded.code) or 1
end

local home = tostring(os.getenv('WASM_AGENT_HOME')):gsub('[/\\]+$', '') .. '/transfer-row'
ok(sh('mkdir -p ' .. string.format('%q', home)) == 0, 'the row makes its own directory under its home: ' .. home)

-- ---- 1. ONE DEFINITION, TWO IMPLEMENTATIONS ----------------------------------------------------
local wit = host.read_file('wit/mesh-transfer/transfer.wit') or ''
ok(wit:find('interface transfer', 1, true) ~= nil, 'the interface is defined once in wit/mesh-transfer/transfer.wit')
for _, name in ipairs({ 'plan-of:', 'piece-at:', 'resume-at:', 'verify-piece:' }) do
  ok(wit:find(name, 1, true) ~= nil, 'the definition names ' .. name)
end
for _, name in ipairs({ 'size-invalid', 'piece-invalid', 'offset-mismatch', 'length-mismatch', 'digest-missing' }) do
  ok(wit:find(name .. ',', 1, true) ~= nil, 'and the refusal the native side uses: ' .. name)
end

-- The table of examples. Both halves answer these; the WIT world is where they are written down.
eq(transfer.plan(5 * 1024 * 1024, 256 * 1024), 20, '5 MiB in 256 KiB pieces is 20 pieces')
eq(transfer.plan(0, 262144), 0, 'an empty file has no piece to carry')
eq(select(2, transfer.plan(-1, 1024)), 'transfer_size_invalid', 'a negative size is refused by name')
eq(select(2, transfer.plan(10, 0)), 'transfer_chunk_invalid', 'a zero piece size is refused by name')
eq(transfer.piece_at(0, 262144, 1000), 1000, 'the first piece of a short file is the whole file')
eq(transfer.piece_at(19 * 262144, 262144, 5 * 1024 * 1024), 262144, 'the last full piece is a piece')
eq(transfer.piece_at(5 * 1024 * 1024, 262144, 5 * 1024 * 1024), 0, 'at the end there is no piece, which is an answer')
eq(transfer.resume_at(50, 100, 200), 50, 'a resume is what the destination confirmed')
eq(transfer.resume_at(100, 50, 200), 50, 'never past what the sender already sent')
eq(transfer.resume_at(500, 500, 200), 200, 'never past the end of the file')
ok(transfer.verify_piece({ offset = 0, length = 4, digest = ('a'):rep(64) },
  { offset = 0, length = 4 }) == true, 'a piece at the expected offset and length verifies')
eq(select(2, transfer.verify_piece({ offset = 4, length = 4, digest = ('a'):rep(64) },
  { offset = 0, length = 4 })), 'transfer_offset_mismatch', 'a piece from elsewhere is refused by name')
eq(select(2, transfer.verify_piece({ offset = 0, length = 2, digest = ('a'):rep(64) },
  { offset = 0, length = 4 })), 'transfer_length_mismatch', 'a short piece is refused by name')
eq(select(2, transfer.verify_piece({ offset = 0, length = 4 }, { offset = 0, length = 4 })),
  'transfer_piece_unsigned', 'a piece with no digest at all is refused by name')

-- ---- the source: random per block, so a swapped or repeated piece cannot pass --------------------
local source = home .. '/source.bin'
math.randomseed(20261124)
local per_block = 4096
local alphabet = {}
for i = 1, per_block do alphabet[i] = string.char(math.random(0, 255)) end
local base = table.concat(alphabet)
ok(host.write_file(source, '') == true, 'the source file starts empty')
local blocks = 0
for block = 1, 384 do
  -- A counter header on every block: two blocks of the same bytes would otherwise be interchangeable,
  -- and an offset bug would pass a digest check of the wrong piece.
  -- BYTES, not text: `append_file` decodes its argument through UTF-8 and turned three binary bytes
  -- into nine on this node (measured 24/11), so a source built with it would not be the source this row
  -- means to send. `append_bytes` is the byte-exact append the transfer itself assembles with.
  ok(host.append_bytes(source, string.format('%08d', block) .. base) == true, 'block ' .. block .. ' of the source')
  blocks = blocks + 1
end
local size = math.floor(tonumber(json.decode(host.path_facts(source)).size) or 0)
eq(size, blocks * (per_block + 8), 'the source is what the row wrote: ' .. tostring(size) .. ' bytes')
local digest = host.file_sha256(source)
ok(type(digest) == 'string' and #digest == 64, 'and this node can name its digest: ' .. tostring(digest))

-- The transport a call addressed to THIS node uses (`lua/core/tools.lua`): the two capabilities, in
-- process. The wire is `scripts/test-two-node-transfer.lua`.
local function inproc()
  return { remote_call = function(_, capability, args)
    if capability == 'fetch_chunk' then return transfer.serve_fetch(args) end
    return transfer.serve_put(args)
  end }
end
-- The same transport, with the link cut after `allow` calls: what a drop looks like to this module.
local function cutting(allow)
  local served = 0
  return { remote_call = function(_, capability, args)
    served = served + 1
    if served > allow then
      return { error = 'transfer_interrupted', note = 'the link dropped after ' .. tostring(allow) .. ' calls' }
    end
    return inproc().remote_call(_, capability, args)
  end }
end

-- ---- 2. THE FILE ARRIVES, IN PIECES, CHECKED ---------------------------------------------------
local landed = home .. '/copy.bin'
local fetched = transfer.fetch('this-node', source, landed, {}, inproc())
ok(fetched.ok == true, 'the file arrives in one call: ' .. json.encode(fetched):sub(1, 500))
eq(tonumber(fetched.bytes), size, 'the answer names the byte count')
eq(tostring(fetched.sha256), digest, 'and the whole-file sha256 it checked before the file appeared')
eq(host.file_sha256(landed), digest, 'the file on disk is that digest')
ok(tonumber(fetched.chunks) >= 5, 'it travelled in pieces, not as one string: ' .. tostring(fetched.chunks))
eq(tonumber(fetched.calls), tonumber(fetched.chunks) + 1, 'one probe and one signed call per piece')
eq(host.path_kind(landed .. transfer.PART_SUFFIX), 'missing', 'the partial name is gone once the file is placed')
eq(host.path_kind(landed .. transfer.STATE_SUFFIX), 'missing', 'and so is its sidecar')

-- ---- 3. BOUNDED: NO PIECE IS BIGGER THAN THE POLICY ALLOWS -------------------------------------
local policy = transfer.policy()
local biggest_length, biggest_b64 = 0, 0
local watched = { remote_call = function(self, capability, args)
  if type(args) == 'table' then
    if tonumber(args.length) then biggest_length = math.max(biggest_length, tonumber(args.length)) end
    if type(args.base64) == 'string' then biggest_b64 = math.max(biggest_b64, #args.base64) end
  end
  return inproc().remote_call(self, capability, args)
end }
local watched_answer = transfer.fetch('this-node', source, home .. '/watched.bin', {}, watched)
ok(watched_answer.ok == true, 'the watched transfer completes: ' .. json.encode(watched_answer):sub(1, 300))
ok(biggest_length > 0 and biggest_length <= policy.chunk_bytes,
  'no piece asked for is bigger than the policy piece size (' .. tostring(biggest_length) .. ' <= ' .. tostring(policy.chunk_bytes) .. ')')
ok(biggest_b64 <= math.floor(policy.chunk_bytes * 4 / 3) + 8,
  'and no piece CARRIED is bigger than that, in base64 (' .. tostring(biggest_b64) .. ')')

-- ---- 4. A CUT AT HALF RESUMES WHERE IT STOPPED -------------------------------------------------
local half = home .. '/half.bin'
local pieces = transfer.plan(size, policy.chunk_bytes)
local stop_after = math.max(2, math.floor(pieces / 2))
local cut = transfer.fetch('this-node', source, half, {}, cutting(stop_after))
eq(cut.error, 'transfer_interrupted', 'a dropped link stops the transfer by name: ' .. json.encode(cut):sub(1, 300))
local done_bytes = tonumber(cut.bytes_done) or 0
ok(done_bytes > 0 and done_bytes < size, 'the answer says how much arrived: ' .. tostring(done_bytes))
eq(host.path_kind(half), 'missing', 'and no file appeared at the destination')
eq(math.floor(tonumber(json.decode(host.path_facts(half .. transfer.PART_SUFFIX)).size) or 0), done_bytes,
  'what arrived is in the partial file, byte for byte')
local resumed = transfer.fetch('this-node', source, half, {}, inproc())
ok(resumed.ok == true, 'the same call finishes it: ' .. json.encode(resumed):sub(1, 400))
eq(tonumber(resumed.resumed_from), done_bytes, 'and it resumed at the byte the destination held')
eq(host.file_sha256(half), digest, 'the resumed file is byte-for-byte the source')
ok(tonumber(resumed.calls) < tonumber(fetched.calls), 'it asked for fewer pieces than a fresh transfer: '
  .. tostring(resumed.calls) .. ' < ' .. tostring(fetched.calls))

-- ---- 5. NEITHER DIRECTION REPLACES A FILE IT WAS NOT ASKED TO REPLACE --------------------------
local refused = transfer.fetch('this-node', source, landed, {}, inproc())
eq(refused.error, 'transfer_destination_exists', 'a destination that exists is refused by name')
eq(host.file_sha256(landed), digest, 'and the file that was there is untouched')
local replaced = transfer.fetch('this-node', source, landed, { overwrite = true }, inproc())
ok(replaced.ok == true, 'overwrite:true places it: ' .. json.encode(replaced):sub(1, 300))
eq(host.file_sha256(landed), digest, 'over the same bytes')

-- ---- 6. THE CEILING IS THE NODE'S POLICY, ON BOTH HALVES ---------------------------------------
local config = tostring(paths.config())
local previous_policy = host.read_file(config .. '/policy.json')
ok(sh('mkdir -p ' .. string.format('%q', config)) == 0, 'the row has a config directory of its own')
ok(host.write_file(config .. '/policy.json', json.encode({ version = 1,
  mesh = { transfer = { max_bytes = 1024, chunk_bytes = 8192 } } })) == true,
  'the row writes its own mesh.transfer policy')
local capped = transfer.fetch('this-node', source, home .. '/capped.bin', {}, inproc())
eq(capped.error, 'transfer_too_large', 'a file past the policy ceiling is refused by name')
eq(tonumber(capped.bytes), size, 'the refusal names the size it refused')
eq(tonumber(capped.max_bytes), 1024, 'and the ceiling that refused it')
eq(transfer.serve_fetch({ path = source, probe = true }).error, 'transfer_too_large',
  'the serving half refuses the same file under the same policy, so neither end is the only check')
eq(host.path_kind(home .. '/capped.bin'), 'missing', 'and nothing was written')
if type(previous_policy) == 'string' and previous_policy ~= '' then
  host.write_file(config .. '/policy.json', previous_policy)
else
  host.remove_file(config .. '/policy.json')
end
ok(tonumber(transfer.policy().max_bytes) ~= 1024, 'the row puts its own policy back')

-- ---- 7. EACH HALF RUNS THE GUARD OF THE TOOL IT STANDS FOR -------------------------------------
eq(transfer.serve_fetch({ path = 'relative.bin', probe = true }).error, 'transfer_path_not_absolute',
  'the serving half refuses a relative path: it would mean this node\'s own directory')
eq(transfer.serve_fetch({ path = home .. '/absent.bin', probe = true }).error, 'transfer_source_missing',
  'and a path that holds nothing')
local secret = transfer.serve_fetch({ path = tostring(paths.data()) .. '/keys/anything.key', probe = true })
eq(secret.error, 'secret_path_denied', 'a transfer may read nothing the read tool may not: ' .. json.encode(secret):sub(1, 240))
eq(transfer.serve_put({ path = 'relative.bin', probe = true, size = 1, file_sha256 = ('a'):rep(64) }).error,
  'transfer_destination_not_absolute', 'the receiving half refuses a relative destination too')
eq(transfer.serve_put({ path = tostring(paths.data()) .. '/keys/anything.key', probe = true, size = 1,
  file_sha256 = ('a'):rep(64) }).error, 'secret_path_denied', 'and a secret root as a destination')
eq(transfer.serve_put({ path = home .. '/x.bin', probe = true, size = 1 }).error,
  'transfer_identity_unreadable', 'a caller that names no whole-file digest is refused: nothing to check against')

-- ---- 8. PUT: THIS NODE'S FILE LANDS THERE, AND A CUT RESUMES THE SAME WAY -----------------------
local put_landed = home .. '/landed.bin'
local sent = transfer.put('this-node', source, put_landed, {}, inproc())
ok(sent.ok == true, 'the file is sent in one call: ' .. json.encode(sent):sub(1, 400))
eq(tonumber(sent.bytes), size, 'the answer names the byte count')
eq(tostring(sent.sha256), digest, 'and this node\'s digest of it')
eq(host.file_sha256(put_landed), digest, 'the far end assembled exactly the file this node sent')
local put_cut = transfer.put('this-node', source, home .. '/landed2.bin', {}, cutting(stop_after + 1))
eq(put_cut.error, 'transfer_interrupted', 'a drop in the middle of a put stops it by name')
eq(host.path_kind(home .. '/landed2.bin'), 'missing', 'and nothing appeared at the destination the peer was told')
local put_resumed = transfer.put('this-node', source, home .. '/landed2.bin', {}, inproc())
ok(put_resumed.ok == true, 'the same call finishes the put: ' .. json.encode(put_resumed):sub(1, 400))
ok(tonumber(put_resumed.resumed_from) > 0, 'and it resumed rather than started again: '
  .. tostring(put_resumed.resumed_from))
eq(host.file_sha256(home .. '/landed2.bin'), digest, 'the resumed file is byte-for-byte the source')
local put_again = transfer.put('this-node', source, put_landed, {}, inproc())
eq(put_again.error, 'transfer_destination_exists', 'a destination that exists is refused by name')
eq(host.file_sha256(put_landed), digest, 'and is untouched')

-- ---- 9. AN EMPTY FILE IS STILL A FILE WITH A DIGEST ---------------------------------------------
local empty = home .. '/empty.bin'
ok(host.write_file(empty, '') == true, 'the row writes an empty source')
local empty_fetch = transfer.fetch('this-node', empty, home .. '/empty.copy', {}, inproc())
ok(empty_fetch.ok == true, 'an empty file travels: ' .. json.encode(empty_fetch):sub(1, 300))
eq(tonumber(empty_fetch.bytes), 0, 'as zero bytes')
eq(host.file_sha256(home .. '/empty.copy'), host.file_sha256(empty), 'with the empty file\'s own digest')
local empty_put = transfer.put('this-node', empty, home .. '/empty.landed', {}, inproc())
ok(empty_put.ok == true, 'and in the other direction: ' .. json.encode(empty_put):sub(1, 300))
eq(host.file_sha256(home .. '/empty.landed'), host.file_sha256(empty), 'digest and all')

sh('rm -rf ' .. string.format('%q', home))
print(string.format('remote transfer ok (%d checks)', checks))
