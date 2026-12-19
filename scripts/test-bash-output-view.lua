-- A LONG OUTPUT KEEPS ITS END, AND A HINT IS ONLY THERE WHEN BYTES WERE LEFT OUT (mission bash-is-true, 04/12).
--
-- Measured on v0.1.4 (c5f4bc159), one real run block:
--   `seq 1 200000; echo THE-LAST-LINE`               -> the FIRST 24,576 bytes of stdout: no last line, and no
--                                                     marker anywhere in the text;
--   `seq 1 200000 >&2; echo FINAL-ERROR >&2; exit 2` -> the FIRST 8,192 bytes of stderr: the final error of a
--                                                     failing command was the part that was dropped;
--   `echo hi`                                        -> output_hint "add output=true (max_bytes=4096) to this
--                                                     call ..." beside the whole text. bash declares no `output`
--                                                     argument, and passing one changed nothing.
-- The host promises the opposite (docs/HOST.md, rust/wa-operation View::text): the beginning, a marker line and
-- the end. Three Lua paths re-read the stream as one page from offset 0 and lost it; they now share one view
-- (lua/core/bash_result.lua stream_view / attach_streams). What this row pins:
--   1. a stream that fits its page is answered byte for byte as before, with no hint;
--   2. a long stdout keeps its first line, the marker line and its LAST line, inside the same 24 KiB budget;
--   3. a long stderr keeps its last line too, inside its 8 KiB budget;
--   4. the counts are true: bytes is the whole stream, elided is what the text does not carry;
--   5. the hint exists exactly when bytes were left out, and the call it names WORKS and reads on from the cut;
--   6. the marker is the host's own sentence (read from the Rust source: two copies must not drift);
--   7. the direct call says the same thing as the script's call;
--   8. the view itself: a cut never lands inside a UTF-8 character, and an unreadable end is said, not hidden.
-- Hermetic: its own scratch home, local commands only, no peer, no model, no network.
if not host then error('this test runs under the node (WA_SCRIPT), not plain Lua') end
local json = dofile('lua/vendor/json.lua')

local function refuse(why) print('REFUSED test-bash-output-view: ' .. why); os.exit(2) end
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-bash-output-view')
if why_home then refuse(why_home) end

local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local bash_result = dofile('lua/core/bash_result.lua')
local checks = 0
local function check(value, label) assert(value, label); checks = checks + 1 end

local sid = memory.start_session('', 'bash output view', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master', role = 'master' }
local function dispatch(name, params) return tools.dispatch(memory, name, params, 'master', ctx) end
-- The supervisor itself (mission peer-is-local P2: the `operation` tool is retired; lua/core/tools.lua supervise).
local function supervise(params) return tools.supervise(memory, params, 'master', ctx) end
-- ONE REAL RUN BLOCK: the route a model's script takes, and the value the script itself received.
local function script(command)
  local code = 'text(JSON.stringify(await tools.bash({command:' .. json.encode(command) .. ', nothrow:true})));'
  local result = tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx)
  check(type(result) == 'table' and result.ok == true,
    'the run block ran: ' .. tostring(type(result) == 'table' and (result.error or json.encode(result)) or result):sub(1, 600))
  local item = result.items and result.items[1]
  check(type(item) == 'table' and type(item.text) == 'string', 'the run block answered text')
  local ok, decoded = pcall(json.decode, item.text)
  check(ok and type(decoded) == 'table', 'the run block answered JSON: ' .. tostring(item.text):sub(1, 300))
  return decoded
end
local function has(text, needle) return type(text) == 'string' and text:find(needle, 1, true) ~= nil end
local function show(value) return json.encode(value):sub(1, 500) end

local STDOUT, STDERR = bash_result.VIEW.stdout, bash_result.VIEW.stderr
check(STDOUT.page == 24 * 1024 and STDERR.page == 8 * 1024, 'the budgets did not grow: 24 KiB of stdout, 8 KiB of stderr')

-- 1. A stream that fits: the text, the counts, and no hint - on a success and on a failure.
-- THE TWO PATHS ARE NOT ONE SHAPE YET, and this row says where instead of hiding it: the direct call answers the
-- host's own view, which (a) carries no stdout_bytes/stderr_bytes - the total is in the marker line - and (b) gives
-- stderr the same 24 KiB the host gives stdout, where a script's call reads stderr at 8 KiB. Both are older than
-- this mission and neither is changed here; `bytes = false` and `stderr_budget` below are those two facts.
for _, call in ipairs({ { name = 'the script', run = script, bytes = true, stderr_budget = STDERR.page },
    { name = 'the direct call', bytes = false, stderr_budget = STDOUT.page,
      run = function(command) return dispatch('bash', { command = command }) end } }) do
  local short = call.run('echo hi')
  check(short.stdout == 'hi\n' and short.stderr == '' and short.code == 0, call.name .. ': a short command answers its output: ' .. show(short))
  check(short.output_hint == nil, call.name .. ': and NO hint, because nothing was left out: ' .. tostring(short.output_hint))
  check(short.stdout_truncated == false and short.output_truncated == false, call.name .. ': it is not truncated')
  check((tonumber(short.stdout_elided_bytes) or 0) == 0, call.name .. ': and nothing is elided')
  local failed = call.run('echo out; echo err >&2; exit 3')
  check(failed.stdout == 'out\n' and failed.stderr == 'err\n' and failed.code == 3,
    call.name .. ': a failing command answers both streams and its exit: ' .. show(failed))
  check(failed.output_hint == nil, call.name .. ': and no hint either: ' .. tostring(failed.output_hint))

  -- 2. A long stdout: first line, marker, LAST line, inside the budget.
  local long = call.run('seq 1 200000; echo THE-LAST-LINE')
  check(long.code == 0, call.name .. ': the long command ran: ' .. tostring(long.code))
  check(long.stdout:sub(1, 4) == '1\n2\n', call.name .. ': a long stdout keeps its beginning')
  check(long.stdout:sub(-14) == 'THE-LAST-LINE\n', call.name .. ': and its END (' .. json.encode(long.stdout:sub(-30)) .. ')')
  check(has(long.stdout, 'bytes elided by the host'), call.name .. ': and the text itself says bytes were left out')
  local total = 1288895 + 14
  check(long.stdout_bytes == (call.bytes and total or nil), call.name .. ': stdout_bytes is the whole stream'
    .. (call.bytes and '' or ' (absent on this path)') .. ': ' .. tostring(long.stdout_bytes))
  check(long.stdout_truncated == true and long.output_truncated == true, call.name .. ': and it says it is truncated')
  -- 4. The counts are true: what the text carries plus what it says is elided is the stream.
  local marker = long.stdout:match('\n(%[%d+ bytes elided by the host[^\n]*%])\n')
  check(marker ~= nil, call.name .. ': the marker is a line of its own')
  local elided, head, tail, of = marker:match('^%[(%d+) bytes elided by the host: this view keeps the first (%d+) and last (%d+) of (%d+) bytes')
  elided, head, tail, of = tonumber(elided), tonumber(head), tonumber(tail), tonumber(of)
  check(of == total and head + tail + elided == total, call.name .. ': the marker adds up: ' .. marker)
  check(long.stdout_elided_bytes == elided, call.name .. ': and stdout_elided_bytes is the same number: '
    .. tostring(long.stdout_elided_bytes) .. ' vs ' .. tostring(elided))
  check(head + tail <= STDOUT.page and #long.stdout <= STDOUT.page + #marker + 2,
    call.name .. ': the stream bytes shown stay inside the 24 KiB budget: ' .. (head + tail))
  check(tail > head, call.name .. ': more of the end is kept than of the beginning (' .. head .. ' + ' .. tail .. ')')

  -- 3. A long stderr on a FAILING command: the final error is there.
  local err = call.run('seq 1 200000 >&2; echo FINAL-ERROR >&2; exit 2')
  check(err.code == 2, call.name .. ': the failing command says its exit: ' .. tostring(err.code))
  check(err.stderr:sub(-12) == 'FINAL-ERROR\n', call.name .. ': a long stderr keeps its END (' .. json.encode(err.stderr:sub(-30)) .. ')')
  check(err.stderr:sub(1, 2) == '1\n' and has(err.stderr, 'bytes elided by the host'), call.name .. ': its beginning, and the marker')
  check(err.stderr_truncated == true and err.output_truncated == true, call.name .. ': and it says so')
  local emarker = err.stderr:match('\n(%[%d+ bytes elided by the host[^\n]*%])\n')
  local e_elided, e_head, e_tail, e_of = emarker:match('^%[(%d+) bytes elided by the host: this view keeps the first (%d+) and last (%d+) of (%d+) bytes')
  check(tonumber(e_head) + tonumber(e_tail) <= call.stderr_budget, call.name .. ': inside its ' .. call.stderr_budget .. '-byte budget: ' .. emarker)
  check(tonumber(e_head) + tonumber(e_tail) + tonumber(e_elided) == tonumber(e_of)
    and err.stderr_bytes == (call.bytes and tonumber(e_of) or nil)
    and err.stderr_elided_bytes == tonumber(e_elided), call.name .. ': and its counts are true: ' .. emarker)

  -- 5. The hint: only now, and the call it names works.
  check(type(long.output_hint) == 'string', call.name .. ': a truncated answer carries the hint')
  check(not has(long.output_hint, 'output=true'), call.name .. ': which no longer names an argument bash does not take')
  -- The one spelling a script reads on with (bash contract step 5): read(op, {stream, offset}); its page is
  -- operation read's (lua/core/codemode_pending.lua M.read), which is what answers below.
  local id, stream, offset = long.output_hint:match('read%("([^"]+)", {stream:"(%a+)", offset:(%d+)}%)')
  check(id ~= nil and stream == 'stdout', call.name .. ': it names a call, with an id and a stream: ' .. long.output_hint)
  check(id == long.operation_id, call.name .. ': the id is this command\'s own: ' .. tostring(id) .. ' vs ' .. tostring(long.operation_id))
  local page = supervise({ action = 'read', id = id, stream = stream, offset = tonumber(offset), limit = 64 })
  check(type(page) == 'table' and type(page.content) == 'string' and #page.content > 0,
    call.name .. ': and the call it names answers: ' .. show(page))
  check(tonumber(offset) == head, call.name .. ': from the byte where the beginning stops (' .. offset .. ' vs ' .. head .. ')')
  local missing = long.output_hint:match('^(%d+) bytes of stdout are not shown')
  check(tonumber(missing) == elided, call.name .. ': and it says how many bytes are missing: ' .. tostring(missing))
end

-- 6. One sentence for one fact: the marker's words are the host's.
local source = host.read_file('rust/wa-operation/src/lib.rs') or ''
check(has(source, 'bytes elided by the host: this view keeps the first {} and last {} of {} bytes, and the whole stream is in the operation\'s output file]'),
  'the Rust view still writes the sentence this module copies (rust/wa-operation/src/lib.rs View::text)')
check(bash_result.elision_line(7, 1, 2, 10)
  == "[7 bytes elided by the host: this view keeps the first 1 and last 2 of 10 bytes, and the whole stream is in the operation's output file]",
  'and the Lua copy is word for word that sentence')

-- 8. The view itself, on a stream this test controls.
local function reader(body, fail_tail)
  return function(offset, limit)
    if fail_tail and offset > 0 then return nil end
    local content = body:sub(offset + 1, offset + limit)
    return { content = content, available_bytes = #body, offset = offset, next_offset = offset + #content }
  end
end
local fits = string.rep('a', STDERR.page)
local whole = bash_result.stream_view('stderr', reader(fits))
check(whole.text == fits and whole.truncated == false and whole.elided == 0, 'a stream of exactly the page is whole')
local over = bash_result.stream_view('stderr', reader(fits .. 'Z'))
check(over.truncated == true and over.text:sub(-1) == 'Z' and over.elided == 1, 'one byte more, and the end is still there: elided ' .. tostring(over.elided))
-- A two-byte character straddling the cut of the beginning: the beginning stops before it.
local straddle = string.rep('a', STDERR.head - 1) .. '\195\169' .. string.rep('b', STDERR.page)
local cut = bash_result.stream_view('stderr', reader(straddle))
check(cut.cut_at == STDERR.head - 1, 'the beginning stops BEFORE a character the cut would split: ' .. tostring(cut.cut_at))
check(cut.text:sub(1, STDERR.head - 1) == string.rep('a', STDERR.head - 1) and cut.text:sub(STDERR.head, STDERR.head) == '\n',
  'so no half character is left in the text')
check(#straddle == cut.cut_at + (STDERR.page - STDERR.head) + cut.elided, 'and the count still adds up: ' .. tostring(cut.elided))
local unread = bash_result.stream_view('stderr', reader(fits .. fits, true))
check(unread.truncated == true and unread.elided == STDERR.page and unread.text == fits,
  'an end that cannot be read is SAID: the first page, and the rest counted as elided')
check(bash_result.stream_view('stdout', function() return nil end) == nil, 'a stream that cannot be read at all answers nil, and the caller keeps what it had')
-- attach_streams: the call-wide marks follow the streams.
local stale = { output_hint = 'add output=true', output_omitted = true, stdout_omitted = 3, operation_id = 'op-x' }
bash_result.attach_streams(stale, 'op-x', function(stream, offset, limit) return reader('ok\n')(offset, limit) end)
check(stale.output_hint == nil and stale.output_omitted == nil and stale.stdout_omitted == nil and stale.stdout == 'ok\n',
  'a stale "omitted" mark and its hint are cleared once the text is on the answer: ' .. show(stale))
local kept = { output_hint = 'the mark another layer set', output_omitted = true }
bash_result.attach_streams(kept, 'op-x', function(stream, offset, limit)
  if stream == 'stderr' then return nil end
  return reader('ok\n')(offset, limit)
end)
check(kept.output_hint == 'the mark another layer set' and kept.output_omitted == true,
  'when a stream could not be read the call-wide marks are left as they were')

print(json.encode({ ok = true, checks = checks }))
