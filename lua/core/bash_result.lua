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
  -- session_workspace, session_run, node, project_map, project_path), and cwd_note is the sentence a caller
  -- acts on when the peer had no copy of the project. The local answer grows by the two short keys only;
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

return M
