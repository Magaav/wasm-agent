-- A peer bash adopted with budget_ms is the SAME call as a local one, field by field
-- (mission adoption-carries-every-field, items 1 and 2).
--
-- Adoption is the one route where a bash call is not simply forwarded: the peer hands the call to its own
-- `operation start` (lua/core/server.lua, adopt_bash), which reads a different schema. The previous mission
-- made every DECLARED field of bash travel to that start; this row measures what a caller actually gets, which
-- is not the same question. Measured on bd37681f through the real executor, the three routes disagreed on the
-- meaning of a field that had travelled:
--   * `stdin = 5`            local and peer answered invalid_stdin (nothing ran); ADOPTED ran `cat`;
--   * 1048577 bytes of stdin local and peer answered stdin_too_large; ADOPTED fed the command the text;
--   * `timeout_seconds = 0`  local and peer answered invalid_timeout_seconds; ADOPTED ran under the node's
--                             900 s ceiling - a number the caller never asked for.
-- So a field travels WITH ITS RULE (lua/core/tools.lua field_refusal, asked by the bash handler, the operation
-- start arm and the adoption wrapper), and this row is the proof: for every field bash declares, one local
-- call, one peer call and one adopted call, compared by the EFFECT they produce - the same answer, or the same
-- refusal by the same name with nothing run.
--
-- THE TIMEOUT OUTCOME HAS ONE OWNER (mission bash-field-parity-timeout-race, Fable 01/12, #286). The
-- `timeout_seconds` rows answered two codes 1 s apart, red twice in the landing queue and green twice on
-- main: `deadline_exceeded` from the operation's own settle, `operation_supervisor_overdue` from a
-- waiter's alarm that rang at `deadline + CLEANUP_MS` - EARLIER than the settle the operation is allowed
-- to take (rust/wa-operation/src/lib.rs: SETTLE_AFTER_DEADLINE_MS, OVERDUE_MARGIN_MS). The alarm now rings
-- only after that allowance, so the code is the same on every route by construction. The forced late poll
-- below is the row that proves it, on this machine, rather than waiting for the race to be lost.
--
-- It fails when a field is declared and not carried, in three ways, all by name:
--   1. a field `bash` declares and this table does not name (the row is not covering the new field);
--   2. a field this table names and `operation` does not declare (the adoption could not carry it: the
--      start would refuse the launch, or adopt_bash would answer peer_bash_field_not_adoptable);
--   3. the three routes answering differently for a field that is named and declared - the case above.
--
-- It needs the executor, not a stub: the effects are real commands through the node's own operation manager,
-- so run it with this tree's binary (`wa`), like the other rows the fast path gives a component directory.
-- Hermetic: its own scratch home (the guard below refuses anything else) and only commands that write inside it.
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
dofile('lua/core/server.lua')   -- defines wa_peer_dispatch, the seam a verified peer reaches
local home = host.paths().home
local ctx = { user_id = 'master' }
local caller = { node_id = 'peer-field-parity', role = 'master' }
local checks, failed = 0, 0
local function check(ok, label) checks = checks + 1; if not ok then failed = failed + 1; print('FAIL ' .. label) end end

-- THE THREE ROUTES. A local call is the tool itself; a peer call is the same dispatch one hop away (no
-- budget: the peer runs it and answers); an adopted call is the peer's supervised operation, which is the
-- route this mission is about. The budget is generous so a refused call is refused, never trimmed by the wait.
local function local_call(args) return tools.dispatch(memory, 'bash', args, 'master', ctx) end
local function peer_call(args) return wa_peer_dispatch('bash', args, caller, 'master') end
local function adopted_call(args)
  local carried = {}
  for key, value in pairs(args) do carried[key] = value end
  carried.budget_ms = 8000
  return wa_peer_dispatch('bash', carried, caller, 'master')
end
local ROUTES = { { 'local', local_call }, { 'peer', peer_call }, { 'adopted', adopted_call } }

-- WHAT THE CALL DID, in one line: the refusal it answered by name, or the exit code and the bytes. Two routes
-- have the same effect exactly when these lines are equal.
local function effect(answer)
  if type(answer) ~= 'table' then return 'not_a_table:' .. tostring(answer) end
  if answer.error ~= nil then return 'error:' .. tostring(answer.error) end
  return 'code:' .. tostring(answer.code) .. ' stdout=' .. json.encode(tostring(answer.stdout or ''))
end
local function effects_equal(a, b) return effect(a) == effect(b) end
-- The comparator has to be able to say NO, or every check below is vacuous.
check(not effects_equal({ code = 0, stdout = 'one' }, { code = 0, stdout = 'two' }),
  'the comparator notices two different effects (a control, so the parity checks below can fail)')
check(not effects_equal({ error = 'invalid_stdin', effect = 'none' }, { code = 0, stdout = '' }),
  'and tells a refusal apart from a run that did nothing')

-- ONE CASE PER FIELD `bash` DECLARES, keyed by the field name (both directions are checked below, so this
-- table cannot quietly stop covering a field that is added, or keep one that was removed).
--   parity  - the field carried: the same command, with this field set, on all three routes.
--   refused - a value one route must refuse, and all three must refuse by the SAME name with nothing run.
--   writes  - the refused case would write a marker file if it ran; the runner substitutes the command with
--             that write, so "the command did not run" is observed rather than assumed.
local CASES = {
  command = {
    parity = { args = { command = 'printf carried-command' } },
    refused = { args = { command = '' } },
  },
  cwd = {
    parity = { args = { command = 'pwd', cwd = home } },
  },
  stdin = {
    parity = { args = { command = 'cat', stdin = 'carried-stdin\n' } },
    refused = { args = { command = 'cat', stdin = 5 }, error = 'invalid_stdin' },
    too_large = { args = { stdin = string.rep('x', tools.STDIN_MAX_BYTES + 1) }, writes = true,
      error = 'stdin_too_large' },
  },
  timeout_seconds = {
    -- A deadline the three routes must agree on: the command outlives it on every route and is stopped on
    -- every route. (The refusal below is the other half: a value bash never accepts.)
    parity = { args = { command = 'sleep 5; printf carried-late', timeout_seconds = 1 },
      error = 'deadline_exceeded' },
    -- THE FORCED LATE POLL (#286). The case above settles about 50 ms past its deadline, so it cannot show
    -- which code a caller is given when it looks LATER than that - and the tree answered both. This command
    -- CANNOT settle before `deadline + CLEANUP_MS` (2 s here): `setsid` leaves the process group the
    -- deadline kills, so the sleep it starts holds the operation's output pipe past the drain allowance,
    -- and `trap '' TERM` makes the stop spend its whole grace before the KILL. The operation names its own
    -- outcome - `deadline_exceeded` - on all three routes, and no waiter's alarm may be what the caller is
    -- told. Needs `setsid`; a node whose children cannot leave their process group says so by name below.
    late = { args = { command = "trap '' TERM; setsid sleep 3 & sleep 30", timeout_seconds = 1 },
      error = 'deadline_exceeded' },
    refused = { args = { command = 'printf carried-timeout', timeout_seconds = 0 },
      error = 'invalid_timeout_seconds' },
  },
}

-- 1. THE FIELDS THEMSELVES: every field bash declares is covered here AND can be carried by the adoption.
--    This is what makes peer_bash_field_not_adoptable unreachable for a declared field instead of merely
--    unobserved: the start the adoption dispatches to declares the field, so the wrapper has it to forward.
local bash_fields, operation_fields = {}, {}
for field in pairs((tools.parameters('bash', 'master') or {}).properties or {}) do bash_fields[field] = true end
for field in pairs((tools.parameters('operation', 'master') or {}).properties or {}) do operation_fields[field] = true end
local declared = {}
for field in pairs(bash_fields) do declared[#declared + 1] = field end
table.sort(declared)
check(#declared >= 4, 'bash declares its fields: ' .. table.concat(declared, ', '))
for _, field in ipairs(declared) do
  check(CASES[field] ~= nil,
    'the parity row covers every field bash declares: ' .. field .. ' has a case')
  check(operation_fields[field] == true,
    'the operation start declares ' .. field .. ', so an adopted call can carry it')
end
for field in pairs(CASES) do
  check(bash_fields[field] == true,
    'a case in this row belongs to a field bash still declares: ' .. field)
end

-- 2. THE REFUSALS: one value each route must refuse, by the same name, with nothing run. A route that answers
--    a different name (or code) is the bug this mission measured - and a route that RUNS the command leaves
--    its marker behind.
local function runner_for(case, label)
  local args = {}
  for key, value in pairs(case.args) do args[key] = value end
  local marker = home .. '/ran-' .. label
  if case.writes then args.command = 'printf ran > ' .. marker end
  return args, marker, case.writes == true
end
for _, field in ipairs(declared) do
  local case = CASES[field] or {}
  local wanted = case.refused and case.refused.error
  if wanted then
    local first_label, first_effect = nil, nil
    for _, route in ipairs(ROUTES) do
      local name, call = route[1], route[2]
      local args, marker, writes = runner_for(case.refused, field .. '-refused-' .. name)
      if writes and host.read_file(marker) ~= nil then os.remove(marker) end
      local answer = call(args)
      check(type(answer) == 'table' and answer.error == wanted,
        field .. ' refused by name on the ' .. name .. ' route (' .. wanted .. '): '
          .. json.encode(answer):sub(1, 200))
      check(type(answer) ~= 'table' or answer.effect == nil or answer.effect == 'none',
        field .. ' refused on the ' .. name .. ' route has effect none: ' .. json.encode(answer):sub(1, 160))
      if writes then
        check(host.read_file(marker) == nil,
          field .. ': the refused command did not run on the ' .. name .. ' route')
      end
      if first_effect == nil then first_label, first_effect = name, effect(answer)
      else
        check(effect(answer) == first_effect,
          field .. ' answers the same on the ' .. name .. ' route as on the ' .. first_label
            .. ': ' .. tostring(first_effect) .. ' vs ' .. effect(answer))
      end
    end
  end
end
-- The stdin bound has a second refusal (too much text), kept apart because its command is the marker write.
for _, route in ipairs(ROUTES) do
  local name, call = route[1], route[2]
  local case = CASES.stdin.too_large
  local args, marker, writes = runner_for(case, 'stdin-too-large-' .. name)
  if writes and host.read_file(marker) ~= nil then os.remove(marker) end
  local answer = call(args)
  check(type(answer) == 'table' and answer.error == 'stdin_too_large'
      and tonumber(answer.bytes) == tools.STDIN_MAX_BYTES + 1
      and tonumber(answer.max_bytes) == tools.STDIN_MAX_BYTES,
    'more stdin than the schema declares is refused on the ' .. name .. ' route: '
      .. json.encode(answer):sub(1, 200))
  check(host.read_file(marker) == nil,
    'and the command that would have read it did not run on the ' .. name .. ' route')
end

-- 3. THE CALL AS MADE: the same command with the field set, three routes, one effect. A field that is
--    declared and carried but MEANS something different on one route fails here.
for _, field in ipairs(declared) do
  local case = CASES[field] and CASES[field].parity
  if case then
    local results = {}
    for _, route in ipairs(ROUTES) do
      local name, call = route[1], route[2]
      local args = {}
      for key, value in pairs(case.args) do args[key] = value end
      local answer = call(args)
      results[#results + 1] = { route = name, answer = answer, effect = effect(answer) }
      -- The field must have been CARRIED, not refused by the wrapper on the way to the operation.
      local refusal = type(answer) == 'table' and tostring(answer.error or '') or ''
      check(refusal ~= 'peer_bash_field_not_adoptable' and refusal ~= 'operation_unknown_field',
        field .. ' is carried into the operation on the ' .. name .. ' route: ' .. json.encode(answer):sub(1, 200))
      if case.error then
        check(refusal == case.error,
          field .. ': the ' .. name .. ' route answers ' .. case.error .. ': ' .. json.encode(answer):sub(1, 200))
      else
        check(refusal == '', field .. ': the ' .. name .. ' route ran the call: ' .. json.encode(answer):sub(1, 200))
      end
    end
    for index = 2, #results do
      check(results[index].effect == results[1].effect,
        field .. ': the ' .. results[index].route .. ' route has the same effect as the ' .. results[1].route
          .. ' one (' .. results[1].effect .. ' vs ' .. results[index].effect .. ')')
    end
  end
end

-- 4. THE FORCED LATE POLL: a command that can only settle AFTER `deadline + CLEANUP_MS`, so the question
--    "which of the two timeout codes does the caller get" has an answer on this machine every run instead
--    of once in a while. Nothing charges a route that answers a different name - the parity case above
--    cannot see it, and that is the whole finding of #286.
--    `setsid` is what leaves the process group the deadline kills, so a node without it cannot build the
--    case (a Windows Job Object cannot be left at all): that is said as a SKIP by name, never as a pass.
local late = CASES.timeout_seconds.late
-- host.exec answers JSON TEXT, not a table (lua/core/tools.lua decodes it the same way): a probe that
-- compared the string against a table would report every node as having no setsid.
local probed, probe_raw = pcall(host.exec, 'command -v setsid', '', 10)
local probe = probed and type(probe_raw) == 'string' and json.decode(probe_raw) or nil
if type(probe) ~= 'table' or tonumber(probe.code) ~= 0 then
  print('SKIP the forced late poll: no setsid on this node (a command cannot leave its process group)')
else
  local first_label, first_effect = nil, nil
  for _, route in ipairs(ROUTES) do
    local name, call = route[1], route[2]
    local args = {}
    for key, value in pairs(late.args) do args[key] = value end
    local answer = call(args)
    local refusal = type(answer) == 'table' and tostring(answer.error or '') or ''
    check(refusal == late.error,
      'a command that can only settle after the drain allowance still answers ' .. late.error
        .. ' on the ' .. name .. ' route (and not a waiters alarm): ' .. json.encode(answer):sub(1, 240))
    if first_effect == nil then first_label, first_effect = name, effect(answer)
    else
      check(effect(answer) == first_effect,
        'the forced late poll answers the same on the ' .. name .. ' route as on the ' .. first_label
          .. ': ' .. tostring(first_effect) .. ' vs ' .. effect(answer))
    end
  end
end

print(('bash field parity: %d check(s), %d failed'):format(checks, failed))
if failed > 0 then os.exit(1) end
