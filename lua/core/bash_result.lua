-- What a bash result carries to the caller (mission slim-tool-results, Victor 22/11).
--
-- Measured on the base of this branch, one real run block, command `echo hi`: 38 fields and 1,408 bytes
-- of JSON for 3 bytes of stdout. Over the last 200 recorded results the envelope was 2,111 bytes per
-- call median against 756 bytes of fields a caller acts on (docs/missions/reports/write-names-its-node.md),
-- and 179 of those bytes per call were the PEER's filesystem paths. pi and Claude Code both hand the model
-- the text and the exit code and keep the rest behind one pointer; this module is that pointer's local half.
--
-- The pointer already existed and this module only uses it: every field dropped here is on the
-- OPERATION RECORD, written by the operation manager before any of this runs, and
-- `operation {action="status", id=<operation_id>}` answers that record verbatim (published RPC
-- `status` -> `manager().status`, rust/wa-capabilities/src/operations.rs; the record's own fields are
-- written in rust/wa-operation/src/lib.rs). Nothing is lost - it stops being copied into the window.
--
-- AN ALLOW-LIST, because a block-list grows one measurement at a time and lets the next field through:
-- the caller receives the keys named in KEEP and nothing else. The rule behind the list:
--   * keep what a caller ACTS on - the two streams, the exit code, ok, the node, the operation id (the
--     handle), the timeout, the truncation facts and every hint or refusal sentence;
--   * drop what only describes the call - clocks (timing, *_elapsed_ms, elapsed_ms, last_output_elapsed_ms),
--     ownership (owner, owner_boot, owner_process_id, session), the launch directory (cwd, cwd_requested,
--     cwd_source, effective_cwd), containment and priority (containment, cpu_priority), cleanup
--     bookkeeping (cleanup, cleanup_budget_ms), duplicate state (state, status, process_exit_code,
--     process_exit_elapsed_ms, promoted, adopted, overdue, output_streams_closed) and the record's own
--     file paths (stdout_path, stderr_path - the peer's layout, on a remote call).
-- A result that is not a command envelope (no stdout and no code - a transport refusal, an admission
-- refusal, a `{state:"pending"}` handle) is passed through UNTOUCHED: unknown is not empty, and a shape
-- this module does not recognise is not one it may rewrite.
local M = {}

M.KEEP = {
  stdout = true, stderr = true, code = true, ok = true, node = true,
  operation_id = true, timeout_ms = true,
  stdout_truncated = true, stderr_truncated = true, output_truncated = true, output_complete = true,
  stdout_elided_bytes = true, stderr_elided_bytes = true, stdout_bytes = true, stderr_bytes = true,
  -- WHERE IT RAN (mission remote-bash-runs-in-the-project, and point C of the bash contract): on a peer call
  -- this is the one fact a caller cannot infer - the session's own directory is on ANOTHER machine - and
  -- effective_cwd is the name the contract promised. cwd_source says WHICH rule chose it (explicit,
  -- session_workspace, session_run, node, project_map, project_path), and cwd_note is the operation layer's
  -- sentence when a named or recorded directory was substituted. The local answer grows by the two short keys only;
  -- scripts/test-peer-project-cwd.lua measures the bytes on both paths.
  effective_cwd = true, cwd_source = true, cwd_note = true,
  -- Hints and refusals, which are what a caller acts on: the pointer to the omitted body, the Windows
  -- staged-script note ($0 is the file path), and the words every refusal carries.
  output_hint = true, staged_script_note = true,
  -- A refusal is what a caller acts on, and so is the name of what refused: the path guard's
  -- `blocked_by`/`blocked_reason` and a hook's `denied_by`/`permission` (scripts/test-path-guard-canary.lua
  -- asserts the first pair; a refusal that says only "no" is the round the model spends guessing).
  error = true, note = true, fix = true, normalized = true,
  -- The files this command changed, when the CALLER asked for them (chat-view-round-2, item 2): a peer's
  -- caller gets the paths and the line counts so it can draw a row per file. Absent on a local call
  -- (the watcher delivers the cards to the view instead), so the model's own answer never grows one.
  changes = true,
  blocked_by = true, blocked_reason = true, denied_by = true, permission = true,
  -- WHY IT NEVER RAN (added 23/11, found by the mission slim-settled-handle's own narrowed run): a call
  -- that timed out in the node's QUEUE is not a command that failed - `queue_state: "timed_out"` with
  -- `queue_waited_ms` is the difference between "it ran and broke" and "it never started", and
  -- `blocked_on` (kind, lock path, holder pid) is what a parked operation was waiting for
  -- (rust/wa-operation/src/lib.rs, blocked.rs). Both producers drop them today, so a script that read the
  -- queue's own name off a direct call lost it too (scripts/test-codemode-queue-timeout.lua, check 7).
  -- Absent in the normal case, so the family costs nothing until a caller needs it.
  queue_state = true, queue_waited_ms = true, blocked_on = true, blocked_note = true,
  -- `settled`: whether the work ENDED. On a failed entry it is the difference between a settled failure
  -- and an outcome nobody knows ("unknown is not yes", and scripts/test-codemode-queue-timeout.lua holds
  -- the pair `ok:false, settled:true`). On a running one it is the live-wait fact a pending handle already
  -- carries, so the word means the same thing in both shapes.
  settled = true,
}

-- One command's envelope: the streams or an exit code. Every other shape is somebody else's answer.
local function envelope(value)
  return type(value) == 'table'
    and (type(value.stdout) == 'string' or type(value.code) == 'number')
end

-- The caller's copy: the kept keys, in a fresh table, so nothing else in the process can be reached
-- through the answer it hands out.
-- `rg -r n` IS A REPLACEMENT, NOT A FLAG PAIR (23/11). Two workers spelled grep's `-rn` (recursive,
-- line numbers) into ripgrep, where -r IS --replace: the answer came back with every match replaced by the
-- letter n, one of them read rewritten code as if it were the file and built conclusions on it (ledger
-- notes 120 and 263). The mistake is the model's, so nothing here is refused or rewritten back - but an
-- answer that LOOKS like a search result and is not is the expensive part, so the answer says once what
-- the flag did. Only the shapes a grep habit produces are named: a short cluster holding r (rg reads the
-- rest of the cluster as the replacement, so -rn replaces with "n") and a bare -r followed by a one-letter
-- word. `--replace body` is named too, because a model that meant it can see it was understood.
function M.rg_replace(command)
  if type(command) ~= 'string' or command == '' then return nil end
  if not (command:match('^rg%s') or command:match('[%s;&|(]rg%s')) then return nil end
  local tokens = {}
  for word in command:gmatch('%S+') do tokens[#tokens + 1] = word end
  local function said(replacement)
    return "rg reads -r as --replace: '" .. replacement .. "' replaced every match in the output above, "
      .. "so that text is not what the files contain. For grep's -rn use rg -n (line numbers) and drop -r."
  end
  for index, word in ipairs(tokens) do
    local literal = word:match('^%-%-replace=(.*)$')
    if literal and literal ~= '' then return said(literal) end
    if word == '--replace' then
      local following = tokens[index + 1]
      if following and following ~= '' then return said(following) end
    end
    local cluster = word:match('^%-([%a][%a])$') or word:match('^%-([%a][%a][%a])$')
    local at = cluster and cluster:find('r', 1, true)
    if at then
      local replacement = cluster:sub(at + 1)
      if replacement == '' then replacement = tokens[index + 1] end
      if replacement and replacement ~= '' and replacement:sub(1, 1) ~= '-' then return said(replacement) end
    end
  end
  return nil
end

-- The caller's copy: the kept keys, in a fresh table, so nothing else in the process can be reached
-- through the answer it hands out. `args` is the call, and the one thing this asks of it is the command
-- text (`M.rg_replace` above, which adds one sentence to `note`): a rewritten answer is still an answer,
-- and the sentence is what stops a reader building a conclusion on text that is not in the file.
function M.slim(value, args)
  if not envelope(value) then return value end
  local out = {}
  for key, item in pairs(value) do if M.KEEP[key] then out[key] = item end end
  -- ONE NAME FOR THE EXIT (refusals-that-help (j)). KEEP keeps `code` and drops `process_exit_code` as a
  -- duplicate of it, but a PEER's bash answer carries only `process_exit_code` - so on the remote path the
  -- exit was dropped while the same command run here kept it, and a command that exited 1 reached the
  -- caller as a success. The fact is kept under the one name KEEP declares for it.
  if out.code == nil and type(value.process_exit_code) == 'number' then out.code = value.process_exit_code end
  -- THE HINT FOLLOWS THE TEXT (mission bash-is-true, 04/12): with both streams on the answer, the hint is what
  -- the facts say - a call that reads the part left out, or nothing. An answer whose body another layer OMITTED
  -- (a stream absent) keeps that layer's own hint untouched.
  if type(out.stdout) == 'string' and type(out.stderr) == 'string' then out.output_hint = M.hint_for(out) end
  local said = type(args) == 'table' and M.rg_replace(args.command) or nil
  if said then out.note = out.note and (out.note .. ' ' .. said) or said end
  return out
end

-- WHICH MACHINE ANSWERED, WHEN IT IS THIS ONE (mission slim-settled-handle, item 3). A peer's answer
-- names its node and a local one named nothing, so "which machine ran this" was answered by an ABSENT
-- field - an inference, and the first thing a compacted context loses. `write` and `edit` already
-- carry it on this node (mission write-names-its-node, lua/core/tools.lua `on_this_node`); this is the
-- same fact for a command, and the same measured trade: `,"node":"avell"` is 15 bytes on a 261-byte
-- direct answer (+5.7%; 12 bytes in a checkout whose directory is `wt`), against a round spent finding
-- out where a command ran. Read once per process - the name does not change inside a session - and
-- absent when it cannot be read, because a receipt never invents a node.
--
-- Only the answer to a LOCAL `bash` call gets it, decided by the call: a peer's answer keeps its own
-- node and is never relabelled, and a shape that is not a command envelope is still passed through
-- untouched - a refusal, a pending handle and a read page keep exactly the fields they had.
local function this_node()
  if M.NODE ~= nil then return M.NODE or nil end
  local ok, name = pcall(function() return dofile('lua/core/nodes.lua').node_name() end)
  M.NODE = (ok and type(name) == 'string' and name ~= '') and name or false
  return M.NODE or nil
end
M.this_node = this_node

-- Which answer is a command's, decided by the call that asked for it, never by the answer's own text:
-- `bash` here, and a peer's `bash` through `remote` - one call or an entry of a read-only batch.
-- A peer that predates this shape answers fat; the caller slims it, so an old node costs the caller
-- nothing new and the shape a script reads is the same whoever ran the command.
--
-- TWO PRODUCERS, ONE SHAPE, THREE PLACES THAT CALL THIS (mission slim-settled-handle, 23/11): the
-- dispatcher wraps every call in it (lua/core/tools.lua), a script's call is slimmed by
-- lua/core/codemode.lua, and a call RESUMED from a handle is slimmed by
-- lua/core/codemode_pending.lua (`script_result`) - so a command answers the same fields whether it
-- settled inside its wait, was collected by `wait(op)`, was announced as a settled handle or ran as a
-- direct call. The operation record keeps every field either way.
function M.slim_for(name, args, value)
  if type(value) ~= 'table' then return value end
  if name == 'bash' then
    local out = M.slim(value, args)
    -- A fresh table means this was a command envelope; anything else is somebody else's answer,
    -- returned as it arrived (see this_node above).
    if out ~= value and out.node == nil then out.node = this_node() end
    return out
  end
  if name ~= 'remote' or type(args) ~= 'table' then return value end
  if args.capability == 'bash' then return M.slim(value, args) end
  local calls, results = args.calls, value.results
  if args.capability == 'batch' and type(calls) == 'table' and type(results) == 'table' then
    local out, changed = nil, false
    for index, entry in ipairs(calls) do
      if type(entry) == 'table' and entry.capability == 'bash' then
        local slimmed = M.slim(results[index])
        if slimmed ~= results[index] then
          if not out then
            out = {}
            for key, item in pairs(value) do out[key] = item end
            out.results = {}
            for position, item in ipairs(results) do out.results[position] = item end
          end
          out.results[index] = slimmed
          changed = true
        end
      end
    end
    if changed then return out end
  end
  return value
end

-- THE VIEW OF A LONG STREAM, ON EVERY PATH THAT RE-READS IT (mission bash-is-true, 04/12).
--
-- The host's own view of a stream that passed its budget is the beginning, a marker line and the END
-- (rust/wa-operation View::text, docs/HOST.md "Exec output is bounded, and the clipping is visible"): the
-- end of a build log is where the error is. Three Lua paths threw that view away and read the stream again
-- as ONE page from offset 0 - a script's call (codemode_pending operation_result), a parallel batch
-- (tools.await_parallel_bash) and a peer's adopted command (server adopted_result). MEASURED on v0.1.4,
-- one run block: `seq 1 200000; echo THE-LAST-LINE` answered the first 24,576 bytes, no last line and no
-- marker in the text; `seq 1 200000 >&2; echo FINAL-ERROR >&2; exit 2` answered the first 8,192 bytes of
-- stderr - the final error of a failing command was the part dropped.
-- The same three paths left `output_hint` on the answer ("add output=true ... to this call") beside the
-- full text: the mark `operation await` puts on a body it OMITTED, never cleared when the body was read
-- back. bash declares no `output` argument, and the hint appeared on every command that printed anything.
--
-- ONE OWNER NOW: the budget per stream, the split, the marker's words and the hint. A stream that fits its
-- page is answered exactly as before, from one read. The budgets do not grow: stdout 24 KiB as the host
-- splits it (8 + 16), stderr 8 KiB split 2 + 6.
M.VIEW = { stdout = { page = 24 * 1024, head = 8 * 1024 }, stderr = { page = 8 * 1024, head = 2 * 1024 } }

-- The longest prefix of at most `limit` bytes that does not end inside a UTF-8 character.
local function whole_chars(text, limit)
  if #text <= limit then return text end
  local cut = limit
  while cut > 0 do
    local byte = text:byte(cut + 1)
    if not byte or byte < 0x80 or byte >= 0xC0 then break end
    cut = cut - 1
  end
  return text:sub(1, cut)
end

-- The marker line, in the host's own words (rust/wa-operation/src/lib.rs View::text). One sentence for
-- one fact: scripts/test-bash-output-view.lua reads the Rust source and fails when the two drift.
function M.elision_line(elided, head, tail, total)
  return string.format("[%d bytes elided by the host: this view keeps the first %d and last %d of %d bytes, "
    .. "and the whole stream is in the operation's output file]", elided, head, tail, total)
end

-- `read(offset, limit)` answers one `operation read` page (content, available_bytes, offset, next_offset)
-- or nil. Answers nil when the stream could not be read at all - the caller keeps what it had.
function M.stream_view(stream, read)
  local spec = M.VIEW[stream]
  local first = read(0, spec.page)
  if type(first) ~= 'table' or type(first.content) ~= 'string' then return nil end
  local total = math.floor(tonumber(first.available_bytes) or #first.content)
  if total <= spec.page then
    return { text = first.content, bytes = total, elided = 0, truncated = false }
  end
  local want = spec.page - spec.head
  local last = read(total - want, want)
  if type(last) ~= 'table' or type(last.content) ~= 'string' or last.content == '' then
    -- The end could not be read: the first page, and the truth about how much is missing after it.
    return { text = first.content, bytes = total, elided = math.max(0, total - spec.page), truncated = true,
      cut_at = spec.page }
  end
  local head = whole_chars(first.content, spec.head)
  local kept = math.floor((tonumber(last.next_offset) or 0) - (tonumber(last.offset) or 0))
  if kept <= 0 then kept = #last.content end
  local elided = math.max(0, total - #head - kept)
  return { text = head .. "\n" .. M.elision_line(elided, #head, kept, total) .. "\n" .. last.content,
    bytes = total, elided = elided, truncated = true, cut_at = #head }
end

-- ONE PAGE OF A STREAM, ASKED BY A SCRIPT (bash contract step 5, item 2): `read(op, {offset, limit, stream})`.
-- The request is the one `operation read` takes, by name and with its own bounds, so a page read through a handle
-- and the same page read through the operation tool are one answer: an undeclared option is refused by name
-- (law 6), an option left out is left out (the operation layer's own default applies, not a second copy here).
-- `node` is the one addition: the peer an id from a peer's direct answer lives on.
M.PAGE_OPTIONS = { offset = true, limit = true, stream = true, node = true }
function M.page_request(options)
  if options == nil then options = {} end
  if type(options) ~= 'table' then
    return nil, { error = 'read_options_must_be_an_object', effect = 'none',
      note = 'read(op, {offset, limit, stream}) - the second argument is an object' }
  end
  for key in pairs(options) do
    if not M.PAGE_OPTIONS[key] then
      return nil, { error = 'read_unknown_option', option = tostring(key),
        accepted = { 'offset', 'limit', 'stream', 'node' }, effect = 'none' }
    end
  end
  local stream = options.stream == nil and 'stdout' or options.stream
  if stream ~= 'stdout' and stream ~= 'stderr' then
    return nil, { error = 'invalid_read_stream', got = tostring(stream), accepted = { 'stdout', 'stderr' }, effect = 'none' }
  end
  local offset = options.offset
  if offset ~= nil and (type(offset) ~= 'number' or offset % 1 ~= 0 or offset < 0) then
    return nil, { error = 'invalid_read_offset', got = tostring(offset), effect = 'none',
      note = 'offset is a whole number of bytes from the start of the stream (next_offset of the last page)' }
  end
  local limit = options.limit
  if limit ~= nil and (type(limit) ~= 'number' or limit % 1 ~= 0 or limit < 1 or limit > M.VIEW.stdout.page) then
    return nil, { error = 'invalid_read_limit', got = tostring(limit), maximum = M.VIEW.stdout.page, effect = 'none' }
  end
  local node = options.node
  if node ~= nil and (type(node) ~= 'string' or node == '') then
    return nil, { error = 'invalid_read_node', got = tostring(node), effect = 'none' }
  end
  return { stream = stream, offset = offset, limit = limit, node = node }
end

-- The page a script receives: the operation layer's page fields, as it answered them, and the handle beside them
-- (`op`, and `node` for a peer's). Nothing else of a relay envelope travels, so a local page and a peer's page are
-- the same answer except for the node.
M.PAGE_FIELDS = { 'operation_id', 'stream', 'offset', 'next_offset', 'content', 'text_lossy', 'available_bytes',
  'content_base64', 'pending_output', 'note' }
function M.page_answer(page, op, node)
  local out = {}
  for _, key in ipairs(M.PAGE_FIELDS) do
    if type(page) == 'table' and page[key] ~= nil then out[key] = page[key] end
  end
  out.op = op
  if node ~= nil then out.node = node end
  return out
end

-- THE HINT, FROM THE FACTS ON THE ANSWER. It exists only when bytes of a stream were left out, and it names
-- a call that exists and works: the command's own operation id, the stream, and the byte where the beginning
-- stops (read back from the marker line this module writes; the first page's length when there is no marker).
-- Answers nil when nothing was left out, or when there is no id to read with.
function M.hint_for(out)
  if type(out) ~= 'table' or type(out.operation_id) ~= 'string' or out.operation_id == '' then return nil end
  for _, stream in ipairs({ 'stdout', 'stderr' }) do
    local text = out[stream]
    if type(text) == 'string' and (out[stream .. '_truncated'] == true or (tonumber(out[stream .. '_elided_bytes']) or 0) > 0) then
      local elided, head = text:match('%[(%d+) bytes elided by the host: this view keeps the first (%d+) and last')
      local offset = tonumber(head) or #text
      local missing = tonumber(out[stream .. '_elided_bytes']) or tonumber(elided) or 0
      -- The ONE spelling a model is given for reading on (bash contract step 5): read(op), routed by the handle,
      -- and on a peer's answer the node it lives on, so the call works from the answer alone.
      local peer = type(out.node) == 'string' and out.node ~= '' and out.node ~= this_node() and out.node or nil
      local node = peer and string.format(', node:"%s"', peer) or ''
      return string.format(
        '%d bytes of %s are not shown: read("%s", {stream:"%s", offset:%d%s}) reads on from the cut',
        missing, stream, out.operation_id, stream, offset, node)
    end
  end
  return nil
end

-- Put both streams on a command's answer and make the call-wide marks say what is on it.
-- `read(stream, offset, limit)` is the caller's own way to `operation read`; `op` is the id the hint names.
-- The hint exists ONLY when bytes were left out, and it is a call that exists and works, with the real id
-- and the offset of the cut. When a stream could not be read the call-wide marks are left as they were.
function M.attach_streams(out, op, read)
  local both = true
  for _, stream in ipairs({ 'stdout', 'stderr' }) do
    local view = M.stream_view(stream, function(offset, limit) return read(stream, offset, limit) end)
    if view then
      out[stream] = view.text
      out[stream .. '_bytes'] = view.bytes
      out[stream .. '_truncated'] = view.truncated
      out[stream .. '_elided_bytes'] = view.elided
      out[stream .. '_omitted'] = nil
    else
      both = false
    end
  end
  if both then
    out.output_omitted = nil
    out.output_truncated = out.stdout_truncated == true or out.stderr_truncated == true
    if out.operation_id == nil and op ~= nil then out.operation_id = tostring(op) end
    out.output_hint = M.hint_for(out)
  end
  return out
end

-- THE WAKE'S VIEW OF A SETTLED CALL (Victor 15/12): what lua/core/session_inbox.lua delivers for one op. It leads
-- with the facts a reader acts on - tool, node, op, exit code, elapsed - then the command's first line and the
-- TAIL of stdout (the end of a build is where its verdict is), then stderr's tail on a failure. Nothing that only
-- describes the call (cwd_note, env_withheld, timing) is shown: those stay on the operation record. The text is
-- bounded at handle_wake.PROMPT_BYTES and never cut below it; a longer answer says how to read the rest.
M.WAKE_STDERR_BYTES = 2 * 1024
local function tail_chars(text, limit)
  if #text <= limit then return text end
  local start = #text - limit + 1
  while start <= #text do
    local byte = text:byte(start)
    if byte < 0x80 or byte >= 0xC0 then break end
    start = start + 1
  end
  return text:sub(start)
end
function M.wake_view(record, value)
  record = type(record) == 'table' and record or {}
  local limit = dofile('lua/core/handle_wake.lua').PROMPT_BYTES
  local op = tostring(record.op or '?')
  local facts = { tostring(record.tool or 'call') }
  local node = (type(value) == 'table' and value.node) or record.node
  if node ~= nil and tostring(node) ~= '' then facts[#facts + 1] = 'on ' .. tostring(node) end
  facts[#facts + 1] = 'op ' .. op
  local code = type(value) == 'table' and tonumber(value.code) or nil
  facts[#facts + 1] = code and ('exit ' .. tostring(math.floor(code))) or tostring(record.state or 'settled')
  local started, settled = tonumber(record.started_at), tonumber(record.settled_at)
  if started and settled and settled >= started then
    facts[#facts + 1] = string.format('%ds', math.floor(settled - started + 0.5))
  end
  local lines = { table.concat(facts, ' \194\183 ') }
  local command = type(record.command) == 'string' and record.command:match('([^\n]*)') or nil
  if command and command ~= '' then lines[#lines + 1] = '$ ' .. command end
  local reason = record.state ~= 'done' and (record.error or record.reason) or nil
  if type(value) ~= 'table' then
    lines[#lines + 1] = value == nil
      and string.format('its answer could not be read back (%s); results.get(%s) may still answer it',
        tostring(record.result_error or reason or 'no_retained_result'), op)
      or tostring(value)
    return whole_chars(table.concat(lines, '\n'), limit)
  end
  if not envelope(value) then
    -- Not a command: the call's own answer, as JSON, bounded at the same limit.
    local okj, encoded = pcall(dofile('lua/vendor/json.lua').encode, value)
    lines[#lines + 1] = okj and encoded or tostring(value)
    local text = table.concat(lines, '\n')
    if #text > limit then
      text = whole_chars(text, limit) .. string.format('\n[%d of %d bytes shown; results.get(%s) reads it whole]', limit, #text, op)
    end
    return text
  end
  if reason then lines[#lines + 1] = 'reason: ' .. tostring(reason) end
  local stderr = tostring(value.stderr or '')
  local err_block = ''
  if stderr ~= '' and (code or 0) ~= 0 then
    err_block = '\nstderr (tail):\n' .. tail_chars(stderr, M.WAKE_STDERR_BYTES)
  end
  local stdout = tostring(value.stdout or '')
  local head = table.concat(lines, '\n')
  if stdout == '' then return head .. '\nstdout: (empty)' .. err_block end
  local room = math.max(256, limit - #head - #err_block - 120)
  local shown = tail_chars(stdout, room)
  local label = #shown < #stdout
    and string.format('\nstdout (last %d of %d bytes; results.get(%s) reads it whole):\n', #shown, #stdout, op)
    or '\nstdout:\n'
  return head .. label .. shown .. err_block
end

return M
