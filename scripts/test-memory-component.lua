-- The memory seam's parity suite (docs/MEMORY.md "The memory seam"; docs/KERNEL.md "Memory as a
-- component"): the same inputs through the native Lua store and through the `memory` component over a
-- scoped `wa:kernel/sql` grant, compared field for field - remember/recall/forget/list/
-- search_messages/sessions, the FTS ranking order, and the retention decision.
--
-- Self-contained: the runner's own `--db` and a scratch WASM_AGENT_HOME, no node, no network.
-- The runtime half needs a built `memory.wasm` (rust/components/memory). When there is none the
-- parity comparisons are SKIPPED (printed as such, and reported in REPORT.md) and the fallback and
-- refusal checks still run - a skip is never counted as a pass.
local json = dofile('lua/vendor/json.lua')

local checks, comparisons, skipped = 0, 0, 0
local function check(value, label)
  checks = checks + 1
  if not value then error('MEMORY SEAM CHECK FAILED: ' .. label) end
end
local function skip(what, why)
  skipped = skipped + 1
  print('SKIP memory seam: ' .. what .. ' (' .. why .. ')')
end

local native = dofile('lua/core/memory.lua')
native.setup()
-- The native half is PINNED to the native path. Without this the module asks the resolver, and the
-- resolver answers `active_component` as soon as this tree's component is installed in the test's own
-- component directory - which is what `scripts/fast.sh` now does - so `native` was the component too and
-- "native versus component" compared it with itself (it showed up here as one wedge logged twice, once
-- by each instance).
native.seam_override = function() return false, 'seam_disabled' end

------------------------------------------------------------------ the store, built once
-- Facts through the native path (the store both halves read), and a transcript built by hand: a
-- settled thread, an unfinished one and a failed one, so the derived state and the readable detail
-- are compared for every shape `classify` produces.
local ids = {}
ids.deploy = native.remember('the deploy token lives in the vault', 'global', { 'deploy', 'secrets' })
ids.monday = native.remember('the vault rotates every Monday at noon', 'global', { 'deploy' })
ids.accent = native.remember('configuração do servidor fica em /etc', 'global', {})
ids.guest = native.remember('guest note about the vault', 'user:guest', {})
ids.reserve = native.remember('reserve a standby node for the migration', 'global', { 'ops' })
ids.repeat_text = native.remember('the deploy token lives in the vault', 'global', { 'deploy', 'secrets' })
check(ids.repeat_text == ids.deploy, 'the native store deduplicates the identical fact')

local function sql(statement, params)
  local answer = json.decode(host.sql_exec(statement, json.encode(params or {})))
  if answer.error then error(answer.error) end
  return answer
end
local now = host.now()
for _, session in ipairs({
  { id = 's-settled', user = 'master', title = 'settled thread', last_ok = 1, role = 'assistant', phase = '', calls = '[]' },
  { id = 's-unfinished', user = 'master', title = 'unfinished thread', last_ok = 1, role = 'assistant', phase = '', calls = '[{"id":"c1","function":{"name":"bash","arguments":"{}"}}]' },
  { id = 's-failed', user = 'master', title = 'failed thread', last_ok = 0, role = 'assistant', phase = '', calls = '[]' },
  { id = 's-guest', user = 'guest', title = 'guest thread', last_ok = 1, role = 'assistant', phase = '', calls = '[]' },
}) do
  sql('INSERT INTO sessions(id,route_id,objective,started_at,ended_at,user_id,node_id,title,mode,updated_at) VALUES(?,?,?,?,NULL,?,?,?,?,?)',
    { session.id, '', '', now - 100, session.user, '', session.title, 'default', now - 50 })
  sql('INSERT INTO messages(id,session_id,seq,role,content,tool_calls,tool_call_id,tool_name,ok,created_at,phase,trace) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)',
    { session.id .. '-m1', session.id, 1, 'user', 'where is the vault token for ' .. session.id, '[]', '', '', 1, now - 90, '', '[]' })
  sql('INSERT INTO messages(id,session_id,seq,role,content,tool_calls,tool_call_id,tool_name,ok,created_at,phase,trace) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)',
    { session.id .. '-m2', session.id, 2, session.role, 'the vault token is rotated', session.calls, '', '', session.last_ok, now - 80, session.phase,
      session.last_ok == 0 and '[{"kind":"llm","ok":false,"error":"provider said no"}]' or '[]' })
  sql('INSERT INTO messages_fts(content,session_id,message_id) VALUES(?,?,?)',
    { 'where is the vault token for ' .. session.id, session.id, session.id .. '-m1' })
end

------------------------------------------------------------------ the seam instance
-- A second instance of the same module with the `memory` feature (docs/FEATURES.md) routed to the
-- component. The switch is resolved through `lua/core/features.lua` at every call, and two instances of
-- the module share one `host.features` table - so the seam instance carries the module's own test seam
-- (`M.seam_override`) instead of a host stub, and the module's own code decides what to do with it.
local real_memory, real_log = host.memory, host.log
local logged = {}
-- The stubs stay installed until `restore()`: the module reads `host.log` when it falls back, which is
-- after the module was loaded, so a stub removed too early would be invisible to it.
local function seam_instance(memory_capability)
  host.memory = memory_capability
  logged = {}
  host.log = function(line) logged[#logged + 1] = tostring(line) end
  local module = dofile('lua/core/memory.lua')
  module.seam_override = function() return true, 'active_component' end
  return module
end
local function restore()
  host.memory, host.log = real_memory, real_log
end

-- The kernel checks the installed pin. The fast runner also supplies a development
-- override, which bypasses that loader check: verify its sidecar before executing it.
local override = host.getenv('WA_MEMORY_COMPONENT_WASM') or ''
if override ~= '' and host.path_kind(override) == 'file' then
  local pin = (host.read_file(override .. '.sha256') or ''):match('^%s*(%x+)%s*$')
  local quoted = "'" .. override:gsub('\\', '/'):gsub("'", "'\\''") .. "'"
  local digest = json.decode(host.exec('sha256sum < ' .. quoted, '', 60))
  check(pin and #pin == 64 and digest.code == 0 and digest.stdout:match('^%x+') == pin,
    'WA_MEMORY_COMPONENT_WASM must match its .sha256 pin: ' .. override)
end

-- Probe what this process actually loads, not a guessed Cargo output path.
local seam, verify
if type(real_memory) ~= 'function' then
  skip('parity', 'this binary has no host.memory capability')
else
  local probe = json.decode(real_memory(json.encode({ op = 'retention', older_than_seconds = 1 })))
  if tostring(probe.error):find('component_not_installed:', 1, true) then
    skip('parity', 'the memory component did not answer: ' .. tostring(probe.error))
  else
    check(probe.ok == true and probe.op == 'retention' and probe.result ~= nil,
      'memory component probe failed: ' .. tostring(probe.error))
    -- Observe the real reply without supplying answers or duplicating the router. Validate
    -- outside memory.lua's pcall: even a silent native bypass must fail the current case.
    local calls, raw = 0, nil
    seam = seam_instance(function(request)
      calls = calls + 1
      raw = real_memory(request)
      return raw
    end)
    verify = function(op)
      if op == 'native' then
        assert(calls == 0, 'native reference unexpectedly called host.memory')
        return
      end
      assert(calls == 1 and raw ~= nil, op .. ': expected one host.memory reply, got ' .. calls)
      local reply = json.decode(raw)
      assert(reply.op == op and reply.ok == true and reply.result ~= nil and #logged == 0,
        op .. ': expected a successful WIT reply: ' .. tostring(reply.error or logged[1]))
      calls, raw = 0, nil
      return reply.result
    end
  end
end

local function wit(op, fn, ...)
  local value, reason = fn(...)
  return value, reason, verify(op)
end

------------------------------------------------------------------ parity
local function same(label, native_value, seam_value)
  local ok_left, left = pcall(json.encode, native_value)
  local ok_right, right = pcall(json.encode, seam_value)
  if not ok_left then error('PARITY: ' .. label .. ': the native answer is not encodable: ' .. tostring(left)) end
  if not ok_right then error('PARITY: ' .. label .. ': the component answer is not encodable: ' .. tostring(right)) end
  if left ~= right then
    error(string.format('PARITY: %s differs\n  native:    %s\n  component: %s', label, left, right))
  end
end

-- Remember is compared on the *store*, not on ids the two paths mint independently: the same text
-- stored again through the other path must dedupe onto the row that is already there, which is the
-- one thing that proves both compute `content_sha256` the same way.
if seam then
  local written, _, created = wit('remember', seam.remember, 'the component wrote this fact', 'global', { 'seam' })
  check(created.written and created.id == written and type(written) == 'string' and #written == 36, 'the component answers remember with an id')
  check(#native.recall('component wrote this fact', 5) == 1, 'a fact written through the seam is readable from the store')
  check(wit('forget', seam.forget, written), 'the component retires its first fact')
  local through_seam, _, stored = wit('remember', seam.remember, 'reserve a standby node for the migration', 'global', { 'ops' })
  check(stored.written == false and stored.id == through_seam, 'a duplicate does not write again')
  same('remember deduplicates across paths', ids.reserve, through_seam)
  comparisons = comparisons + 1

  -- Each read describes one input, run once against each production path. Compare the
  -- ordered WIT rows as well as the values the production Lua router returns.
  local benchmarks = {}
  local function compare(op, label, read, project, bench)
    local expected = read(native)
    verify('native')
    local actual, _, rows = wit(op, read, seam)
    if project then expected, actual = project(expected), project(actual) end
    same(label, expected, actual)
    if op == 'sessions' then
      -- WIT carries state, not presentation. No states requested is the empty string.
      for _, row in ipairs(expected) do row.state_detail, row.state = nil, row.state or '' end
    end
    same(label .. ' (WIT)', expected, project and project(rows) or rows)
    if bench then benchmarks[#benchmarks + 1] = { name = bench, op = op, read = read } end
    comparisons = comparisons + 1
    return actual
  end

  -- Recall compares full ordered rows (including bm25): an exact term, a conversational query (the any-term pass), a scope, an exclusion, an
  -- accented word, an underscore identifier, and a query with no terms at all.
  for _, case in ipairs({
    { 'recall: exact term', bench = 'recall (single term)', text = 'vault', limit = 10 },
    { 'recall: two terms, AND then OR', text = 'deploy token', limit = 10 },
    { 'recall: conversational question', bench = 'recall (conversational)', text = 'what did I ask you to remember about the vault', limit = 5 },
    { 'recall: accented term', text = 'configuração', limit = 5 },
    { 'recall: punctuation splits terms', text = 'configuração_do_servidor', limit = 5 },
    { 'recall: guest scope shared with global', text = 'vault', limit = 10, scope = 'user:guest' },
    { 'recall: guest scope exclusive', text = 'vault', limit = 10, scope = 'user:guest', exclusive = true },
    { 'recall: limit', text = 'vault', limit = 1 },
    { 'recall: no terms', text = '   ...   ', limit = 10 },
    { 'recall: no match', text = 'nothingmatchesthis', limit = 10 },
  }) do
    local rows = compare('recall', case[1], function(m)
      return m.recall(case.text, case.limit, case.scope, case.exclusive)
    end, nil, case.bench)
    if case.text == 'vault' and not case.scope then
      check(#rows == math.min(2, case.limit), 'unscoped recall respects the limit')
      for _, row in ipairs(rows) do check(row.scope == 'global', 'unscoped recall excludes guest facts') end
    elseif case.exclusive then
      check(#rows == 1 and rows[1].id == ids.guest, 'exclusive recall sees only the guest fact')
    elseif case.scope then
      check(#rows == 3, 'shared recall sees the guest fact and both global matches')
    end
  end

  -- Only compare fields carried by both contracts (e.g. native list has no rank).
  local function fields(names)
    return function(rows)
      local out = {}
      for i, row in ipairs(rows) do
        out[i] = {}
        for key in names:gmatch('%S+') do out[i][key] = row[key] end
      end
      return out
    end
  end
  local without_rank = fields('id scope content tags source created_at updated_at')
  compare('list', 'all facts', function(m) return m.memories(nil, 50) end, without_rank)
  compare('list', 'one scope', function(m) return m.memories('global', 3) end, without_rank)

  -- search_messages: hits, order, the owning account and title.
  local hits = fields('id session_id seq role content tool_name ok rank created_at user_id title')
  compare('search_messages', 'hits', function(m) return m.search_messages('vault token', nil, 10) end, hits, 'search_messages')
  compare('search_messages', 'one account', function(m) return m.search_messages('vault token', 'guest', 10) end, hits)
  compare('search_messages', 'no terms', function(m) return m.search_messages('...', nil, 10) end, hits)

  -- sessions: the derived state and the readable detail, for a settled, an unfinished and a failed
  -- thread. `state_detail` is built by the same `detail_of` from the same last-message fields, which
  -- is what makes "failed" carry its recorded error and its redaction in both paths.
  local sessions = fields('id user_id title message_count state state_detail started_at updated_at')
  compare('sessions', 'states and details', function(m) return m.list_sessions('master', 10, { states = true }) end, sessions, 'sessions (states)')
  compare('sessions', 'without states', function(m) return m.list_sessions('master', 10) end, sessions)
  compare('sessions', 'one account', function(m) return m.list_sessions('guest', 10, { states = true }) end, sessions)

  -- forget: the same fact, forgotten through each path, leaves the same store.
  local forgotten_native = native.remember('forget me from the native path', 'global', {})
  local forgotten_seam = wit('remember', seam.remember, 'forget me from the component', 'global', {})
  check(native.forget(forgotten_native) == true, 'native forget retires the row')
  check(wit('forget', seam.forget, forgotten_native) == false, 'a row the native path retired is already gone for the component')
  check(wit('forget', seam.forget, forgotten_seam) == true, 'the component retires its own row')
  check(native.forget(forgotten_seam) == false, 'and the native path agrees it is gone')

  -- retention: the same refusal, and it deletes nothing on either path.
  local native_prune, native_reason = native.prune(30)
  verify('native')
  local seam_prune, seam_reason, plan = wit('retention', seam.prune, 30)
  check(plan.refused == native_reason, 'WIT itself refuses retention')
  same('retention: the refusal', { prune = native_prune, reason = native_reason }, { prune = seam_prune, reason = seam_reason })
  comparisons = comparisons + 1

  -- Reuse the parity inputs. Keep verification outside each timed interval so a
  -- fallback can't be reported as component latency, even during the warmup.
  local function bench(read, store, op)
    local samples = {}
    for i = 0, 15 do
      local started = host.monotonic_ms()
      read(store)
      local elapsed = host.monotonic_ms() - started
      verify(op)
      if i > 0 then samples[i] = elapsed end
    end
    table.sort(samples)
    return samples[8]
  end
  for _, case in ipairs(benchmarks) do
    local native_ms = bench(case.read, native, 'native')
    local seam_ms = bench(case.read, seam, case.op)
    print(string.format('bench %-24s native %5.1f ms   component %5.1f ms', case.name, native_ms, seam_ms))
  end
  restore()
end

------------------------------------------------------------------ the SQL grant, from the seam's side
-- The host's own tests drive the refusals statement by statement (rust/wa-kernel-runtime/src/
-- sql_host.rs); here the question is what the *caller* sees when the grant says no: a named refusal,
-- never an empty store, and a fallback that still answers.
for _, case in ipairs({
  { reason = 'sql_policy_refused:sql_read_out_of_scope', text = 'vault', limit = 5 },
  { reason = 'component_wedged:recall:interrupt', text = 'vault token', limit = 3 },
  { reason = 'component_capability_missing', text = 'vault', limit = 3, missing = true },
}) do
  local capability
  if not case.missing then capability = function() return { ok = false, error = case.reason } end end
  local fallback = seam_instance(capability)
  same(case.reason, native.recall(case.text, case.limit), fallback.recall(case.text, case.limit))
  check(#logged == 1 and logged[1]:find(case.reason, 1, true) and logged[1]:find('recall', 1, true),
    'fallback must name recall and ' .. case.reason .. ': ' .. tostring(logged[1]))
  fallback.recall('vault', 3)
  check(#logged == 1, 'the fallback reason is logged once, not on every call')
  restore()
end

local parity = seam and 'ran' or 'SKIPPED'
print(string.format('memory seam: %d checks, %d parity comparisons (%s), %d skipped', checks, comparisons, parity, skipped))
