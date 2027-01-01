-- Discovery is counted even if a script discards every result. Scratch database only.
local guard = dofile('scripts/lib/test-home-guard.lua')
local why = guard.reason({home=os.getenv('WASM_AGENT_HOME') or '', root=os.getenv('WA_ROW_SCRATCH_ROOT'),
  scratch=os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or ''})
assert(not why, why)
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local counters = dofile('lua/core/counters.lua')
local misses = dofile('lua/core/tool_misses.lua')
local json = dofile('lua/vendor/json.lua')
local sql = dofile('lua/core/sql_answer.lua')
local checks = 0
local function check(ok, message) assert(ok, message); checks = checks + 1 end
local function session()
  return {session_id=memory.start_session('', 'discovery counts', {user_id='master'}), user_id='master'}
end
local a, b = session(), session()
local function search(ctx, args, role)
  return tools.dispatch(memory, 'tool_search', args, role or 'master', ctx)
end
check(#assert(misses.snapshot()).rows == 0, 'no backfill on an empty ledger')
local script = tools.dispatch(memory, 'run', {code=[=[
  await searchTools('select:read,missing_quill,missing_quill,missing_ink');
  await searchTools('missing_quill');
  await describeTool('missing_quill');
  await searchTools('select:integrate,wait,read_many,graph,tool_call');
  await searchTools('wait');
  await searchTools('*');
  return 1;
]=]}, 'master', a)
check(script.ok, 'guest did not run: ' .. json.encode(script):sub(1,300))
local mixed = search(a, {names={'read','missing_quill','missing_ink','missing_ink'}})
check(mixed.matches == 1 and #mixed.missing == 2, 'mixed facade answer is unchanged')
check(search(b, {query='missing_quill'}).matches == 0, 'keyword miss')
check(search(a, {query='read'}).matches > 0, 'keyword hit')
check(search(a, {names={'tool_call','tool_search','route_task'}}).matches == 0, 'hidden facade names')
check(search(a, {query='zqx_secret zxq_text'}).matches == 0, 'free text')
search(a, {names={string.rep('x',65),'ghp_' .. string.rep('Z',32)}})
local scoped = session()
local guest = search(scoped, {names={'guest_hidden'}}, 'guest')
check(guest.missing and #guest.missing == 1, 'guest actually received a miss')
scoped.subagent = {allowed={tool_search=true,read=true}}
local child = search(scoped, {names={'bash','child_hidden'}})
check(child.missing and #child.missing == 2, 'child actually searched a filtered catalogue: ' .. json.encode(child):sub(1,200))
local peer = session()
peer.remote = true
search(peer, {names={'peer_hidden'}})
local invalid = search(a, {names={'invalid_search'},query='invalid_query'})
check(invalid.error ~= nil, 'an invalid query is not a miss')
local result = assert(misses.snapshot())
local rows = result.rows
check(#rows == 2, 'only two eligible names: ' .. json.encode(rows))
check(rows[1].name == 'missing_quill' and rows[1].searches == 5 and rows[1].exact == 3 and rows[1].keyword == 2
  and rows[1].sessions == 2 and rows[1].last_seen > 0, 'count, reach, exact vs keyword: ' .. json.encode(rows))
check(rows[2].name == 'missing_ink' and rows[2].searches == 2 and rows[2].sessions == 1, 'duplicates in one batch count once')
check(#assert(misses.snapshot({top=1})).rows == 1, 'top limit')
check(not json.encode(rows):find(a.session_id,1,true), 'session IDs are not displayed')

-- Report multiple calendar days without sleeping or changing the node clock.
local now = host.now()
local noon = os.date('*t', math.floor(now))
noon.hour, noon.min, noon.sec = 12, 0, 0
local yesterday = os.time(noon) - 86400
misses.record(a.session_id, {missing_quill={exact=1, keyword=0}}, yesterday)
check(misses.snapshot({days=2, now=now}).rows[1].sessions == 2, 'sessions deduplicated across days')
check(misses.snapshot({days=1, now=now}).rows[1].searches == 5, 'yesterday outside the one-day window')
check(misses.snapshot({days=2, now=now}).rows[1].searches == 6, 'yesterday counted in two-day window')
misses.record(a.session_id, {stale_name={exact=1,keyword=0}}, now-32*86400)
misses.record(a.session_id, {missing_ink={exact=1,keyword=0}}, now)
local stored = assert(sql.run('sql_query','SELECT name,session_hash FROM tool_search_misses'))
check(#stored == 4 and not json.encode(stored):find(a.session_id,1,true), 'expired rows pruned and session hashed')

-- A write refusal cannot break discovery or turn a miss into a tool failure.
assert(sql.run('sql_exec', [[CREATE TRIGGER reject_counter BEFORE INSERT ON tool_search_misses
  BEGIN SELECT RAISE(ABORT,'counter fixture'); END;]]))
local refused = search(a, {names={'miss_while_busy'}})
assert(sql.run('sql_exec', 'DROP TRIGGER reject_counter'))
check(refused.missing and refused.missing[1].name == 'miss_while_busy' and #misses.snapshot().rows == 2,
  'telemetry write refusal does not change the answer')
local printed, old_print = {}, print
print = function(line) printed[#printed+1] = line end
local status = counters.cli({'counters','--tool-misses','--top','1','--days','2','--json'})
local bad_days = counters.cli({'counters','--tool-misses','--days','31'})
local bad_top = counters.cli({'counters','--tool-misses','--top','0'})
print = old_print
check(bad_days == 2 and bad_top == 2, 'bounds are enforced')
local cli = json.decode(printed[1])
check(status == 0 and #cli.rows == 1 and cli.rows[1].searches == 6 and cli.days == 2, 'CLI reads the same report')
print('tool misses ok (' .. checks .. ' checks; ' .. (script.sandbox_calls and 'component' or 'native') .. ')')
