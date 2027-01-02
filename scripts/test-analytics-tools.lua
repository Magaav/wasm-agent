-- Real telemetry schema in the runner's private SQLite database. No provider,
-- tool dispatch, external services, or dependence on the clock or local zone.
local analytics = dofile('lua/core/analytics_tools.lua')
local json = dofile('lua/vendor/json.lua')
local telemetry = dofile('lua/core/telemetry.lua')
assert(telemetry.setup())
local checks = 0
local function check(condition, message) assert(condition, message); checks = checks + 1 end
local function find(list, name)
  for _, row in ipairs(list) do if row.name == name then return row end end
end
local function null(x) return x ~= nil and json.encode(x) == 'null' end
local secret = 'PRIVATE_opaque_975341'
check(analytics.program('  git status ' .. secret) == 'git', 'bare executable only')
check(analytics.program('/usr/bin/rg -n "$KEY" | head') == 'rg', 'literal trusted path')
for _, bad in ipairs({false, {}, '', secret, '$PROGRAM git', '$(id)', 'git;echo', 'rg' .. secret,
    'TOKEN=' .. secret .. ' git status', '/tmp/git', './rg', '"git" status', 'git`id`', 'g\\it'}) do
  check(analytics.program(bad) == nil, 'reject unknown or dynamic executable')
end

local midnight = 1704153600 -- 2024-01-02 UTC
local a,b = secret .. 'a', secret .. 'b'
local function event(session, n, time, phase, payload, kind)
  telemetry.event(session, secret .. 'run', secret .. n, kind or 'tool', phase, payload, midnight + time)
end
local function read(first, last, top)
  return assert(analytics.snapshot({since=midnight+first, until_at=midnight+last, top=top or 100}))
end
local empty = read(-1, 1)
check(empty.complete and empty.totals.calls == 0 and json.encode(empty.daily) == '{}', 'empty range')
check(null(empty.totals.ms) and null(empty.totals.estimated_tokens) and null(empty.totals.failure_rate), 'no invented zeros')

event(a, 1, -3, 'end', {name='write',ok=true,ms=9999})
event(a, 2, -2, 'start', {name='run'})
event(a, 3, -2, 'start', {name='bash', nested=true, arguments_hash=secret})
event(a, 3, -2, 'end', {name='bash',nested=true,codemode_call=1,ok=false,ms=40,result_bytes=5,
  bash_program='rg',code=1,error=secret})
event(a, 4, -1, 'end', {name='bash',nested=true,ok=false,ms=999}, 'codemode_call')
event(a, 2, -1, 'end', {name='run',ok=false,ms=999,view_bytes=9999,error='bash_exit'})
event(a, 5, -0.1, 'end', {name='bash',ok=true,ms=0,view_bytes=0,full_bytes=9999,bash_program='rg'})
event(b, 6, 0, 'end', {name='bash',ok=true,ms=1,full_bytes=8,bash_program='git'})
event(a, 7, 0, 'end', {name='bash',ok=false,cancelled=true,outcome='cancelled_before_execution',
  error='unknown_argument:' .. secret,bash_program='git ' .. secret})
event(b, 8, 0, 'end', {name='bash',bash_program=secret,command='git status',args={command='rg ' .. secret}})
event(b, 9, 0, 'end', {name='bash',ok=true,command='git status',arguments={command='rg ' .. secret}})
event(a, 10, 0, 'start', {name='codemode'})
for n=11,12 do
  event(a, n, 0, 'start', {name='edit',arguments_hash=secret,nested=true})
  event(a, n, 0, 'end', {name='edit',ok=false,nested=true,ms=10,result_bytes=20,error='old_text_not_found'})
end
event(a, 10, 0, 'end', {name='codemode',ok=true,ms=999})
event(b, 13, 0, 'start', {name='edit',arguments_hash=secret})
event(b, 13, 0, 'end', {name='edit',ok=false,code='unknown_argument',error=secret})
event(a, 14, 0, 'end', {name='read',ok=false,error='database_busy: ' .. secret})
event(a, 15, 0, 'start', {name='ls'}) -- no end: neither a failure nor a success
event(a, 16, 0, 'end', {name=secret,error=secret,code=secret,ms=-1,result_bytes=-1})
event(a, 17, 0, 'end', {name='run',ok=false,error='SyntaxError: ' .. secret})
for n=18,19 do
  local p = {tool='read',same=n==18,arguments_hash=secret,age_s=1,ms=999}
  event(a, n, 0, 'start', p, 'codemode_repeat')
  event(a, n, 0, 'end', p, 'codemode_repeat')
end
event(b, 20, 0, 'start', {name='write'})
event(b, 20, 1, 'end', {name='write',ok=true,ms=999}) -- end excluded, not an orphan

local exec, writes = host.sql_exec, 0
host.sql_exec = function() writes = writes + 1; error('snapshot attempted to write') end
local r = read(-2, 1)
check(writes == 0 and r.complete and #r.errors == 0, 'read-only successful snapshot')
host.sql_exec = exec
local t = r.totals
check(t.calls == 13 and t.attempts == 9 and t.failures == 6 and t.cancelled == 1 and t.unknown == 3, 'leaf calls in half-open window')
check(t.sessions == 2 and t.failure_rate == 6/9, 'global measured rate')
check(t.ms == 61 and t.ms_calls == 5 and t.estimated_tokens == 14 and t.token_calls == 5, 'one measured size per call, including real zeroes')
check(r.daily['2024-01-01'].calls == 2 and r.daily['2024-01-02'].calls == 11 and r.daily['2024-01-02'].sessions == 2, 'UTC buckets')
check(r.used[1].name == 'bash' and r.used[1].calls == 6 and r.used[1].sessions == 2 and r.used[1].failure_rate == 1/4, 'measured denominator')
check(r.failures[1].name == 'edit' and r.failures[1].failure_rate == 1 and r.failures[1].failures == 3, 'failure rate and support tie break')
check(r.time[1].name == 'bash' and r.tokens[1].name == 'edit' and #r.tokens == 2, 'different measured rankings')
check(t.repeated_failures == 1 and r.failures[1].repeated_failures == 1, 'repeated failure, not across sessions')
check(t.agent_failures == 4 and t.environmental_failures == 1 and t.unknown_failures == 1, 'no blame for infrastructure or generic exit')
check(r.mistakes[1].name == 'edit_mismatch' and r.mistakes[1].calls == 2 and find(r.mistakes,'invalid_arguments') and find(r.mistakes,'script_error'), 'fixed probable causes')
check(t.repeats == 2 and t.unchanged_repeats == 1 and find(r.mistakes,'unchanged_read').calls == 1, 'only unchanged read markers are probable mistakes')
check(#r.bash == 2 and r.bash[1].name == 'rg' and r.bash[1].calls == 2 and r.bash[2].calls == 1, 'revalidate program, never infer it from historical commands')
local orphan = find(r.used,'ls')
check(orphan.unknown == 1 and null(orphan.failure_rate) and null(orphan.ms) and null(orphan.estimated_tokens), 'unknown is not measured zero')
check(not json.encode(r):find(secret,1,true), 'no identifiers, arguments, error excerpts or arbitrary names')
check(json.encode(r) == json.encode(read(-2,1)), 'deterministic readback')
check(read(-1, 0).totals.calls == 1, 'wrapper with a child before the reporting window is still transport')
local top = read(-2, 1, 1)
for _, key in ipairs({'used','failures','time','tokens','mistakes','bash'}) do
  check(#top[key] == 1 and json.encode(top[key][1]) == json.encode(r[key][1]), 'limit after grouping: ' .. key)
end

for n=21,25 do event(b, n, 3, 'end', {name='bash',ok=n>22,code=n>22 and 0 or 127}) end
event(a, 26, 3, 'end', {name='read',ok=false,error='not_found'})
local rate = read(3,4,1)
check(rate.failures[1].name == 'read' and rate.totals.environmental_failures == 2,
  'one of one outranks two of five; no blame for missing executables')
-- Cross pages in one session, then change session. The late winner must not
-- be pruned by top=1, and the next append must wait for the next snapshot.
for n=1,540 do event(a, 30+n, 5, 'end', {name=n<=260 and 'read' or 'grep',ok=true}) end
event(b, 600, 5, 'end', {name='grep',ok=true})
local key = host.sql_rows and 'sql_rows' or 'sql_query'
local native, pages, interrupt = host[key], 0, false
host[key] = function(q, p)
  if q:find('FROM harness_events',1,true) and q:find('payload',1,true) then
    pages = pages + 1
    if interrupt and pages == 2 then error(secret) end
    if not interrupt and pages == 1 then event(b, 601, 5, 'end', {name='read',ok=true}) end
  end
  return native(q,p)
end
local paged = read(5,6,1)
check(pages > 1 and paged.complete and paged.totals.calls == 541, 'paged and pinned before append')
check(paged.used[1].name == 'grep' and paged.used[1].sessions == 2 and paged.used[1].calls == 281, 'exact across pages')
interrupt, pages = true, 0
local partial = read(5,6)
check(not partial.complete and #partial.errors > 0 and not json.encode(partial):find(secret,1,true), 'safe partial result on later page failure')
host[key] = native
check(read(5,6).totals.calls == 542, 'next snapshot includes append')
local bad = json.decode(host.sql_exec([[INSERT INTO harness_events(id,session_id,run_id,span_id,kind,phase,at,payload)
  VALUES('bad','bad','','bad','tool','end',?,'not-json')]],json.encode({midnight+5})))
assert(not bad.error,bad.error)
local damaged = read(5,6)
check(not damaged.complete and #damaged.errors > 0 and damaged.totals.calls == 542, 'corrupt payload does not hide good history')
print('analytics tools ok (' .. checks .. ' checks)')
