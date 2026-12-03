-- AN UPDATE ENDS ON ONE LINE, SAID ONCE, ON EITHER SURFACE (C3, Fable 03/12).
--
--   WASM_AGENT_HOME=<scratch> WASM_AGENT_LUA_ROOT=<repo> WA_SCRIPT=scripts/test-update-result-line.lua wa --db <scratch>
--
-- Fabricated records in a scratch directory under WASM_AGENT_HOME (a runtime tree with two commits - v0.1.3, v0.1.4 -
-- an install dir, a sentinel box, a sidecar dir); nothing is installed, no node runs. The two surfaces are the exact
-- calls the product makes: `wa update` / `wa update --follow` call update_result.once{surface="wa update"}
-- (lua/core/init.lua), and the restarted chat calls update_result.say_owed(session) (lua/core/chat.lua).
-- Claims:
--   1. a finished update: the chat says "updated from v0.1.3 (..) to v0.1.4 (..) in 1:23, of which 0:50 waiting for
--      a running turn" ONCE; `wa update --follow` then says nothing, and the chat nothing the second time;
--   2. the other order: the follow says it, the chat says nothing;
--   3. an idle wait that was not most of it is not mentioned;
--   4. a FAILED update: "not updated: <why>; put back v0.1.3 (..) after 0:52." - what was put back, and the seconds;
--   5. NO sidecar (an older build queued it): the line WITHOUT seconds - never a wrong number;
--   6. a kept pair that another install replaced is not believed: no "from" rather than a wrong one;
--   7. no result yet: nothing is said and nothing is marked, so the line is still owed;
--   8. the shared deploy-result.json answers only for its own request id;
--   9. the wiring: init.lua stamps the start before anything else and records the sidecar, chat.lua says owed lines.
local json = dofile("lua/vendor/json.lua")
local result = dofile("lua/core/update_result.lua")

local failed, checks = 0, 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print("FAIL " .. label) end
end
local function sh(command)
  local raw = host.exec(command, "")
  local decoded = type(raw) == "string" and json.decode(raw) or raw
  return decoded
end
local function write(path, text) assert(host.write_file(path, text) == true, "write " .. path) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local home = tostring(host.getenv("WASM_AGENT_HOME") or "")
assert(home ~= "", "WASM_AGENT_HOME must name a scratch directory")
local S = home .. "/result-line"
local tree, install, config, data = S .. "/wasm-agent", S .. "/install", S .. "/config", S .. "/data"
sh("rm -rf " .. q(S) .. " && mkdir -p " .. q(tree .. "/lua/core") .. " " .. q(install) .. " " .. q(config .. "/sentinel") .. " " .. q(data))
local function commit_version(v)
  write(tree .. "/lua/core/build_identity.lua", 'local M = {}\nM.PRODUCT_VERSION = "' .. v .. '"\nreturn M\n')
  sh("cd " .. q(tree) .. " && git add -A && git -c user.name=t -c user.email=t@t commit -q -m " .. v)
  return (sh("git -C " .. q(tree) .. " rev-parse HEAD").stdout or ""):gsub("%s+", "")
end
sh("git init -q " .. q(tree))
local A = commit_version("0.1.3")
local B = commit_version("0.1.4")
ok(#A == 40 and #B == 40, "the fixture tree has two commits")
write(install .. "/runtime-worktree.txt", tree .. "\n")
local P = result.paths({ config = config, data = data, install = install })
local SESSION = "sess-c3-row"
local NOW = math.floor(host.now())

-- one finished deploy: <id>, its sidecar (or none), its result, installed.txt, and the kept pair
local function deploy(id, o)
  write(install .. "/installed.txt", "commit=" .. (o.installed or B) .. "\nvia=upgrade.sh\n")
  write(install .. "/rollback/installed.txt", "commit=" .. (o.kept or A) .. "\n")
  write(install .. "/rollback/kept.txt", "kept_utc=x\nreplaced_by=" .. (o.replaced_by or B) .. "\n")
  if o.sidecar ~= false then
    assert(result.record({ request = config .. "/sentinel/requests/" .. id .. ".json", started_at = o.started or NOW - 100,
      session_id = o.session or SESSION, from_commit = A, from_version = "0.1.3", surface = "test", paths = P }))
  end
  if o.result ~= false then
    local r = { verdict = o.verdict or "installed", ok = (o.verdict or "installed") ~= "failed", request_id = id,
      detail = o.detail or ("installed " .. B), at_epoch = o.at_epoch or (NOW - 100 + 90),
      idle_wait_s = o.idle, healthy_epoch = o.healthy, phases = o.phases or {} }
    local target = o.shared and (install .. "/deploy-result.json") or (config .. "/sentinel/deploy-protocol/" .. id .. "/result.json")
    write(target, json.encode(r))
  end
end
local short_a, short_b = A:sub(1, 8), B:sub(1, 8)
local function chat() return result.say_owed(SESSION, { paths = P }) end
local function follow(id) return result.once({ id = id, surface = "wa update", paths = P }) end

-- 1. chat first, then the follow, then the chat again
deploy("1800000001-aa", { idle = 50, healthy = NOW - 100 + 83 })
local said = chat()
local want1 = "updated from v0.1.3 (" .. short_a .. ") to v0.1.4 (" .. short_b .. ") in 1:23, of which 0:50 waiting for a running turn"
ok(#said == 1 and said[1] == want1, "1: the chat says the line once: " .. tostring(said[1]))
local again, why = follow("1800000001-aa")
ok(again == nil and why == "said", "1: the follow then says nothing (" .. tostring(why) .. ")")
ok(#chat() == 0, "1: the chat says nothing the second time")
print("  1 chat   | " .. tostring(said[1]))

-- 2. the follow first, then the chat
deploy("1800000002-bb", { idle = 50, healthy = NOW - 100 + 83 })
local line2 = follow("1800000002-bb")
ok(line2 == want1, "2: the follow says the line: " .. tostring(line2))
ok(#chat() == 0, "2: the chat then says nothing")
local twice = follow("1800000002-bb")
ok(twice == nil, "2: the follow says nothing the second time")
print("  2 follow | " .. tostring(line2))

-- 3. a short idle wait is not the story
deploy("1800000003-cc", { idle = 10, healthy = NOW - 100 + 83 })
local line3 = follow("1800000003-cc")
ok(line3 == "updated from v0.1.3 (" .. short_a .. ") to v0.1.4 (" .. short_b .. ") in 1:23", "3: no idle clause for 10 of 83 s: " .. tostring(line3))

-- 4. a failed update: what was put back, and the seconds
deploy("1800000004-dd", { verdict = "failed", installed = A, replaced_by = "0000000000000000000000000000000000000000",
  detail = "the new binary did not come up. putting the previous one back", at_epoch = NOW - 100 + 52, idle = 3,
  phases = { { name = "installing", ms = 49000 } } })
local line4 = follow("1800000004-dd")
ok(line4 == "not updated: the new binary did not come up; put back v0.1.3 (" .. short_a .. ") after 0:52.", "4: the failure line: " .. tostring(line4))
print("  4 failed | " .. tostring(line4))
deploy("1800000014-dd", { verdict = "failed", installed = A, detail = "refused(build_failed): the build failed", at_epoch = NOW - 100 + 30 })
local line14 = follow("1800000014-dd")
ok(line14 == "not updated: refused(build_failed): the build failed; v0.1.3 (" .. short_a .. ") still runs after 0:30.", "4: a failure before the swap: " .. tostring(line14))

-- 5. no sidecar: no seconds, never a wrong number
deploy("1800000005-ee", { sidecar = false, idle = 50, healthy = NOW - 100 + 83 })
local line5 = follow("1800000005-ee")
ok(line5 == "updated from v0.1.3 (" .. short_a .. ") to v0.1.4 (" .. short_b .. ")", "5: no sidecar, no seconds: " .. tostring(line5))
ok(line5 and not line5:find("%d:%d%d"), "5: no clock in the line")
print("  5 no sidecar | " .. tostring(line5))
deploy("1800000015-ee", { sidecar = false, verdict = "failed", installed = A, detail = "the new binary did not come up", phases = { { name = "installing", ms = 1 } } })
local line15 = follow("1800000015-ee")
ok(line15 == "not updated: the new binary did not come up; put back v0.1.3 (" .. short_a .. ").", "5: a failure with no sidecar: " .. tostring(line15))

-- 6. a kept pair another install replaced is not believed
deploy("1800000006-ff", { sidecar = false, replaced_by = "1111111111111111111111111111111111111111", healthy = NOW })
local line6 = follow("1800000006-ff")
ok(line6 == "updated to v0.1.4 (" .. short_b .. ")", "6: no proved pair, no from: " .. tostring(line6))

-- 7. no result yet: owed, nothing marked
deploy("1800000007-gg", { result = false })
ok(#chat() == 0, "7: no result, the chat says nothing")
ok(#result.owed(SESSION, { paths = P }) == 1, "7: and the line is still owed")
ok(not result.said({ id = "1800000007-gg", paths = P }), "7: nothing was marked said")
write(config .. "/sentinel/deploy-protocol/1800000007-gg/result.json", json.encode({ verdict = "installed", request_id = "1800000007-gg", healthy_epoch = NOW - 100 + 61, idle_wait_s = 0 }))
local late = chat()
ok(#late == 1 and late[1]:find(" in 1:01$"), "7: once the result lands, the chat says it: " .. tostring(late[1]))

-- 8. the shared result answers only for its own request id
sh("rm -rf " .. q(config .. "/sentinel/deploy-protocol"))
deploy("1800000008-hh", { shared = true, healthy = NOW - 100 + 83, idle = 0 })
ok(follow("1800000099-zz") == nil, "8: another request id does not take the shared result")
ok(follow("1800000008-hh") == "updated from v0.1.3 (" .. short_a .. ") to v0.1.4 (" .. short_b .. ") in 1:23", "8: its own id does")

-- 8b. a result from an older deploy.sh (no at_epoch, no healthy_epoch) counts to its ISO `at`
local at_iso = os.date("!%Y-%m-%dT%H:%M:%SZ", NOW - 100 + 75)
write(config .. "/sentinel/deploy-protocol/1800000010-ii/result.json", json.encode({ ok = true, request_id = "1800000010-ii", at = at_iso }))
assert(result.record({ request = "1800000010-ii", started_at = NOW - 100, session_id = "", paths = P }))
local line10 = follow("1800000010-ii")
ok(line10 and line10:find(" in 1:15$"), "8b: an older result counts to its ISO at: " .. tostring(line10))
-- 8c. from == to is not printed as a move
assert(result.record({ request = "1800000011-jj", started_at = NOW - 100, session_id = "", from_commit = B, paths = P }))
write(install .. "/rollback/kept.txt", "kept_utc=x\nreplaced_by=0000000000000000000000000000000000000000\n")
write(config .. "/sentinel/deploy-protocol/1800000011-jj/result.json", json.encode({ verdict = "installed", request_id = "1800000011-jj", healthy_epoch = NOW - 90 }))
local line11 = follow("1800000011-jj")
ok(line11 == "updated to v0.1.4 (" .. short_b .. ") in 0:10", "8c: no 'from X to X': " .. tostring(line11))

-- 8d. update-asked/ does not grow forever: record() prunes pairs older than 7 days, keeps the rest
local old = NOW - 8 * 86400
write(data .. "/update-asked/1700000000-old.json", json.encode({ id = "1700000000-old", started_at = old }))
write(data .. "/update-asked/1700000000-old.said", json.encode({ at = old + 60 }))
write(data .. "/update-asked/1700000001-oldsaid.said", json.encode({ at = old }))
write(data .. "/update-asked/1700000002-noage.json", json.encode({ id = "1700000002-noage" }))
assert(result.record({ request = "1800000012-kk", started_at = NOW, session_id = "", paths = P }))
local function present(name) return host.read_file(data .. "/update-asked/" .. name) ~= nil end
ok(not present("1700000000-old.json") and not present("1700000000-old.said"), "8d: a pair older than 7 days is pruned on record()")
ok(not present("1700000001-oldsaid.said"), "8d: an old said-marker with no sidecar is pruned")
ok(present("1700000002-noage.json"), "8d: an entry with no age is left alone")
ok(present("1800000012-kk.json") and present("1800000001-aa.said"), "8d: fresh sidecars and markers are kept")

-- 9. the wiring
local function src(path) return tostring(host.read_file(path) or "") end
local init, chat_src, slash = src("lua/core/init.lua"), src("lua/core/chat.lua"), src("lua/core/update_slash.lua")
local stamp_at = init:find("local command_started = ", 1, true)
local screen_at = init:find('local screen = dofile("lua/core/update_screen.lua")', 1, true)
ok(stamp_at and screen_at and stamp_at < screen_at, "9: wa update stamps its start before it loads or reads anything")
ok(init:find('update_result.lua").record', 1, true) and init:find('started_at = command_started', 1, true), "9: wa update records the sidecar")
ok(init:find('module.once({ request = report.request, surface = "wa update" })', 1, true), "9: wa update / --follow say the line through once()")
ok(slash:find('update_result.lua").record', 1, true) and slash:find("session_id = o.session_id", 1, true), "9: /update records the sidecar with its session")
ok(chat_src:find("update_owed.module.say_owed, agent.session_id", 1, true) and chat_src:find("update_owed.due()", 1, true), "9: the chat says owed lines at start and at the idle prompt")
-- the owed line goes through the transcript writer (view:line, then ui.say), never a bare print/io.write
local owed_block = chat_src:match("local update_owed = %b{}.-function update_owed%.due%(%).-\n  end\n") or ""
ok(owed_block ~= "" and owed_block:find("view:line(redact.text(text))", 1, true) and owed_block:find("update_owed.write(", 1, true), "9: the owed line is written by view:line/update_owed.write")
ok(owed_block ~= "" and not owed_block:find("[^%w_:.]print%(") and not owed_block:find("io%.write"), "9: no bare print or io.write in the owed-line block")
ok(chat_src:find("update_owed.write = ui.say", 1, true) ~= nil, "9: once the overlay exists the owed line goes through ui.say")

sh("rm -rf " .. q(S))
if failed > 0 then print("FAIL test-update-result-line: " .. failed .. " of " .. checks .. " checks failed"); os.exit(1) end
print("update result line ok: " .. checks .. " checks (said once on both surfaces; failed and no-sidecar lines)")
