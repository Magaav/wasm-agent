-- THE TWO SENTENCES OF SESSION CONTROL (session-control A2, Victor 16/12).
--
--   * search_messages told the model "session around_seq reads neighbouring context" - a word that is a tool name
--     and an argument read as a phrase. It now names the tool and the argument: "To read around a hit, call the
--     session tool with its session_id and around_seq." (no alias). FAILS on origin/main.
--   * the re-arm keeper's prompt (selfloop.rearm_stopped_loops) names both stops - notes starting with
--     `waiting-on-operator:` and `wa session end <id>` - and is delivered whole (selfloop.turn_content), never
--     truncated. MEASURED on origin/main: already true there; this half pins it so it cannot regress.
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
local home_guard = dofile("scripts/lib/test-home-guard.lua")
local guard_reason = home_guard.reason({ home = os.getenv("WASM_AGENT_HOME") or "",
  scratch = os.getenv("GATE_ROOT") or os.getenv("TMPDIR") or "" })
if guard_reason then error("this test writes a ledger: it refuses to run (" .. guard_reason .. ")") end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local selfloop = dofile('lua/core/selfloop.lua'); selfloop.setup()
local tools = dofile('lua/core/tools.lua')

local checks, failed = 0, 0
local function check(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print('FAIL ' .. label) end
end

-- ---- search_messages ----------------------------------------------------------------------------
local description
for _, item in ipairs(tools.catalog('master')) do
  local fn = item['function'] or {}
  if fn.name == 'search_messages' then description = fn.description end
end
check(type(description) == 'string', 'search_messages is in the catalogue')
description = tostring(description)
check(description:sub(-#'To read around a hit, call the session tool with its session_id and around_seq.')
  == 'To read around a hit, call the session tool with its session_id and around_seq.',
  'it ends naming the tool and the argument: ' .. description)
check(not description:find('session around_seq reads', 1, true), 'the old phrase is gone (no alias)')

-- ---- the re-arm keeper's prompt -------------------------------------------------------------------
local sid = memory.start_session('', 'rearm-text', { user_id = 'master', node_id = '', title = 'rearm-text' })
selfloop.notes_write({ text = 'goal: keep the lane green' }, { session_id = sid, user_id = 'master' })
local now = host.now()
host.sql_exec([[INSERT INTO self_wakes(id,owner,session_id,status,reason,prompt,on_topics,probe,probe_result,event_json,
  fired_at,created_at,updated_at,attempts,last_error,boot) VALUES(?,?,?,'delivered','an earlier wake','x','[]','','','',?,?,?,1,'','')]],
  json.encode({ 'rearm-text-earlier', 'master', sid, now - 300, now - 300, now - 300 }))
local out = selfloop.rearm_stopped_loops(now, { idle_seconds = 0 })
check(out.rearmed == 1, 'the keeper re-arms the stopped loop: ' .. json.encode(out))
local raw = host.sql_query("SELECT * FROM self_wakes WHERE session_id=? AND reason=?", json.encode({ sid, selfloop.REARM_REASON }))
local row = (type(raw) == 'string' and json.decode(raw) or raw)[1]
check(row ~= nil, 'its wake row exists')
local prompt = tostring(row and row.prompt or '')
check(prompt:find('start your notes with `waiting-on-operator:`', 1, true) ~= nil, 'it names the waiting-on-operator stop')
check(prompt:find('`wa session end ' .. sid .. '`', 1, true) ~= nil, 'it names `wa session end <id>` with this id')
local content = selfloop.turn_content(row or {}, { now = now })
check(tostring(content):find(prompt, 1, true) ~= nil, 'the turn delivers the whole prompt, untruncated (' .. #prompt .. ' bytes)')

print(string.format('ok session-control-texts: %d checks, %d failed', checks, failed))
if failed > 0 then error('session-control-texts failed') end
