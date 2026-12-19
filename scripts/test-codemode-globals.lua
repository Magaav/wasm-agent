-- Drive the real sandbox through dispatch, with a scratch ledger and no external calls.
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua'); local policy = dofile('lua/core/codemode_policy.lua')
local sid = memory.start_session('', 'sandbox globals', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master' }; policy.pin(memory, 'master', ctx)
local checks = 0
local function run(code) return tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx) end
local function check(r, ok, label)
  if not ok then
    error(label .. ': ' .. json.encode({ ok = r.ok, code = r.code, line = r.line,
      value = r.value, error = r.error, fix = r.fix }):sub(1, 1000), 2)
  end
  checks = checks + 1
end
local function has(text, part) return type(text) == 'string' and text:find(part, 1, true) ~= nil end
local function value(r)
  if r.ok ~= true or type(r.value) ~= 'string' then return nil end
  local ok, v = pcall(json.decode, r.value)
  if ok then return v end
end
local function fields(r)
  local v = value(r)
  return type(v) == 'table' and v or {}
end
local function refuses(r, code, text)
  return r.ok == false and r.code == code and has(r.error, text or code)
end
local function at_least(n, min) return type(n) == 'number' and n >= min end

-- Check the standard byte encodings independently of round trips (which could hide two wrong inverses).
local r = run([[return [btoa("hi"), atob("aGk="),
  [btoa("a"), btoa("ab"), btoa("abc"), atob("YQ=="), atob("YWI="), atob("YWJj")],
  btoa("café"), atob(btoa(unescape(encodeURIComponent("café"))))];]])
local v = fields(r)
check(r, v[1] == 'aGk=', 'btoa encodes hi')
check(r, v[2] == 'hi', 'atob decodes hi')
check(r, json.encode(v[3]) == '["YQ==","YWI=","YWJj","a","ab","abc"]', 'one, two and three bytes pad and decode')
check(r, v[4] == 'Y2Fm6Q==', 'btoa treats é as one byte')
check(r, v[5] == 'cafÃ©', 'UTF-8 round trip returns the byte string')
r = run('return btoa("中")')
check(r, refuses(r, 'TypeError', 'encodeURIComponent'), 'non-byte text names the UTF-8 route')
r = run('return atob("not base64!")')
check(r, refuses(r, 'TypeError', 'base64 text'), 'malformed base64 is refused')

r = run('const t=Date.now(); const s=await sleep(150); return {...s, ms:Date.now()-t};')
v = fields(r)
check(r, v.slept_ms == 150 and v.paused_ms == 150, 'sleep reports its duration and debit')
check(r, at_least(v.ms, 120), 'sleep really pauses')
r = run('await sleep(9000)')
check(r, refuses(r, 'codemode_sleep_too_long') and has(r.fix, 'wait_s'), 'sleep past the cap names wait_s')
r = run('await sleep("soon")')
check(r, refuses(r, 'codemode_sleep_requires_milliseconds') and has(r.fix, 'await sleep(ms)'), 'sleep requires milliseconds')

r = run([[
  const order = [];
  setTimeout(() => order.push("timer"), 0);
  order.push("now");
  let cancelledRan = false;
  clearTimeout(setTimeout(() => { cancelledRan = true; }, 30));
  const t = Date.now();
  const args = await new Promise(done => setTimeout((a,b) => done([a,b]), 120, "x", "y"));
  return {types: [typeof setTimeout, typeof clearTimeout], elapsed: Date.now()-t, args, order, cancelledRan};
]])
v = fields(r)
check(r, json.encode(v.types) == '["function","function"]', 'timeout globals are functions')
check(r, at_least(v.elapsed, 90), 'the timeout promise really pauses')
check(r, json.encode(v.order) == '["now","timer"]', 'zero-delay callback fires after synchronous code')
check(r, v.cancelledRan == false, 'clearTimeout prevents the callback after its due time')
check(r, json.encode(v.args) == '["x","y"]', 'timeout forwards callback arguments')

r = run([[
  const t = Date.now();
  await new Promise(done => setTimeout(done, 60));
  const elapsed = Date.now()-t;
  let ticks = 0, seen = false, cancelled = false;
  setTimeout(() => { seen = true; }, 10);
  clearTimeout(setTimeout(() => { cancelled = true; }, 20));
  const id = setInterval(() => { ticks++; }, 10);
  await sleep(80);
  clearInterval(id);
  const before = ticks;
  await sleep(40);
  const immediate = await new Promise(done => setImmediate(done, "immediate"));
  return {elapsed, seen, cancelled, before, after: ticks, immediate};
]])
v = fields(r)
check(r, at_least(v.elapsed, 50), '60 ms timeout pauses')
check(r, v.seen == true and v.cancelled == false, 'explicit sleep fires only the live callback')
check(r, at_least(v.before, 2), 'setInterval repeats')
check(r, v.after == v.before, 'clearInterval stops later ticks')
check(r, v.immediate == 'immediate', 'setImmediate delivers its callback')
r = run('setTimeout("not a function", 10)')
check(r, refuses(r, 'TypeError', 'setTimeout takes a function'), 'setTimeout refuses non-functions')

-- Keep the opt-in coverage of the production total, independent of the small fixture limits below.
local pending = dofile('lua/core/codemode_pending.lua')
local old_pause, old_total = pending.PAUSE_MS_MAX, pending.MAX_WAIT_S
assert(old_pause == 5000 and old_total == 300, 'default pause and total in codemode_pending')
local total_refusal = 'codemode_sleep_total_too_long'
if os.getenv('WA_TIMERS_SLOW') == '1' then
  -- The interval may also debit this budget. Explicit sleeps alone must exceed it.
  r = run('let n=0; setInterval(() => { n++; }, 5000); for (let i=0; i<61; i++) await sleep(5000); return n;')
  check(r, refuses(r, total_refusal), 'the default budget stops an uncleared timer with sleeps')
end

-- Probe missing names without calling an ambient module loader or making a request if one leaks in.
for _, case in ipairs({
  {'HOME',     'return HOME;',                  1, 'printenv HOME'},
  {'require',  '// probe line 2\nreturn require;', 2, 'This is not Node'},
  {'location', 'return location.href;',         1, 'There is no browser in a script'},
  {'fetch',    'return fetch;',                 1, 'curl -s'},
}) do
  local name, source, line, hint = table.unpack(case)
  r = run(source)
  check(r, refuses(r, 'ReferenceError', name .. ' is not defined'), name .. ' is actually missing')
  check(r, r.line == line and has(r.fix, hint), name .. ' reports the source line and fix')
end
r = run('return wt.value;')
check(r, refuses(r, 'ReferenceError', 'wt is not defined') and r.line == 1
  and type(r.fix) == 'string' and r.fix:find('Change line 1 and run the script again.', 1, true) == 1,
  'an unknown name gets only the generic guidance')
r = run('const b = Buffer.from("x");\nreturn b;')
check(r, refuses(r, 'ReferenceError', 'Buffer is not defined') and r.line == 1, 'Buffer refusal and source line')
local fix = type(r.fix) == 'string' and r.fix or ''
local first = fix:match('^(.-)%. ') or fix
local b64, write = fix:find('btoa and atob', 1, true), fix:find('tools.write', 1, true)
check(r, has(fix, 'There is no Buffer in this sandbox') and has(fix, 'raw.script'), 'Buffer explains the body route')
check(r, b64 and write and b64 < write and has(first, 'btoa and atob')
  and has(first, 'tools.at("<node>").write({path, content})'), 'Buffer prioritizes base64 and peer write in the first sentence')

-- The outer tool facade is fenced in both loops. No name or arguments are supplied to dispatch.
r = run('await tools.tool_call({});')
check(r, refuses(r, 'codemode_target_not_available: tool_call runs outside code mode'), 'nested facade is refused')
local tail = 'No call had succeeded yet.'
local pos = type(r.fix) == 'string' and r.fix:find(tail, 1, true)
check(r, pos and r.fix:sub(pos) == tail, 'the no-success sentence appears exactly once, at the end')

pending.PAUSE_MS_MAX, pending.MAX_WAIT_S = 1000, 2
r = run('await sleep(1500)')
check(r, refuses(r, 'codemode_sleep_too_long'), 'the shared per-pause limit refuses sleep(1500)')
r = run('const t=Date.now(); await new Promise(done => setTimeout(done, 1500)); return {...await sleep(0), elapsed:Date.now()-t};')
v = fields(r)
check(r, v.slept_ms == 0 and at_least(v.paused_ms, 750) and v.paused_ms <= 1000 and v.elapsed < 1300,
  'the same limit clamps the host pause used by a timeout')

pending.MAX_WAIT_S = 1
r = run('await sleep(600); return await sleep(400);')
v = fields(r)
check(r, v.paused_ms == 1000 and v.slept_ms == 400, 'sleep can reach the exact shared total')
r = run('await sleep(600); await sleep(400); await sleep(1);')
check(r, refuses(r, total_refusal), 'the next millisecond is refused')
-- An interval that fires during an explicit sleep proves nothing about timer-driven pauses.
-- Await the timer first: without its debit, the subsequent 700 ms sleep would fit.
r = run('await new Promise(done => setTimeout(done, 700)); await sleep(700);')
check(r, refuses(r, total_refusal), 'a timer-driven pause debits the same total as sleep')

r = run('setInterval(() => {}, 600); await sleep(600); await sleep(400); await sleep(1);')
pending.PAUSE_MS_MAX, pending.MAX_WAIT_S = old_pause, old_total
check(r, refuses(r, total_refusal), 'the sleep budget still applies with a live interval')

local real_cancel, asked = host.run_cancelled, 0
local swapped = pcall(function()
  host.run_cancelled = function() asked = asked + 1; return json.encode({ cancelled = asked > 2 }) end
end)
if swapped and host.run_cancelled ~= real_cancel then
  r = run('await sleep(200); await sleep(200); await sleep(200); return "done";')
  pcall(function() host.run_cancelled = real_cancel end)
  check(r, r.ok == false and has(r.error, 'run_cancelled'), 'cancellation stops the sleeping script')
  check(r, asked >= 3, 'the loop polled through the cancellation')
else
  pcall(function() host.run_cancelled = real_cancel end)
  print('SKIP codemode-globals: this node does not let a test replace host.run_cancelled, so cancellation between two sleeps cannot be driven here')
end

-- A different fenced name cannot stand in for the code-mode door.
r = run('await tools.run({code: "const a = ;"});')
check(r, refuses(r, 'codemode_target_not_available: run runs outside code mode'), 'nested run is direct-only')
local at = type(r.fix) == 'string' and r.fix:find(tail, 1, true)
check(r, at and r.fix:sub(at) == tail, 'nested run reports no success exactly once')
print(json.encode({ ok = true, checks = checks }))
