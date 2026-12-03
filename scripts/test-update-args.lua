-- A flag this node's own `wa update` does not know REFUSES BY NAME, and a refusal installs nothing.
--
--   WASM_AGENT_LUA_ROOT=<repo> WA_SCRIPT=scripts/test-update-args.lua wa --db <scratch>
--
-- The defect this pins (measured 03/12 on avell, mission wa-update-is-as-plain-as-mise-upgrade, gap 11): the
-- local parse loop had no `else`, so `wa update --rollback` was read as a plain `wa update` and queued a
-- deploy. Two halves are checked here and they are the same rule seen twice: the pure parse a caller uses
-- (lua/core/update_args.lua) and the process an operator actually types - the binary, loading this tree's
-- Lua, in a scratch home. Nothing may be written by either.
local args_mod = dofile("lua/core/update_args.lua")

local failed, checks = 0, 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print("FAIL " .. label) end
end

-- ---- the parse ------------------------------------------------------------------------------------
local parsed = args_mod.parse({ "update" })
ok(parsed.ok == true and parsed.check == false, "a bare `wa update` parses")
parsed = args_mod.parse({ "update", "--check", "--verbose" })
ok(parsed.ok == true and parsed.check == true and parsed.verbose == true, "the flags the command has are read")
parsed = args_mod.parse({ "update", "--detach" })
ok(parsed.ok == true and parsed.detach == true, "--detach parses")
-- `--rollback` is NOT in this list since it became a real flag of this node's update (its own row,
-- scripts/test-update-rollback.lua, proves what it does); the words here are the ones that belong to another
-- form of the verb, or to nothing at all.
local refusals = { "--tree", "--binary", "--commit", "--bogus", "-x" }
for _, word in ipairs(refusals) do
  parsed = args_mod.parse({ "update", word })
  ok(parsed.ok == false and parsed.status == "unknown_flag", word .. " is refused, not ignored")
  ok(parsed.flag == word, word .. " is NAMED in the refusal")
  local text = table.concat(parsed.lines, "\n")
  ok(text:find("usage: wa update", 1, true) ~= nil, word .. " refusal carries the usage")
  ok(text:find("nothing was read, written or queued", 1, true) ~= nil, word .. " refusal says nothing was done")
end
-- THE FLAG BECAME REAL, AND THIS ROW FOLLOWS IT (03/12): `--rollback` is parsed as a local flag now, so what
-- has to be true here is that it is accepted and marked - never silently dropped into a deploy.
local rollback_flag = args_mod.parse({ "update", "--rollback" })
ok(rollback_flag.ok == true and rollback_flag.rollback == true, "--rollback is a flag of this node's update")
ok(args_mod.ELSEWHERE["--rollback"] == nil, "--rollback is not also listed as some other form's flag")
-- `--accept <id>` is a real flag (the detached side of a request this node already took); its own branch
-- further down owns the value, so the parse must let it through untouched.
local accepted = args_mod.parse({ "update", "--accept", "abc" })
ok(accepted.ok == true and accepted.flag == nil, "--accept (a real flag with a value) is not refused")
ok(args_mod.parse({ "update", "nonsense" }).ok == false, "a bare word on the local form is refused")
-- FLAG COMBINATIONS REFUSE BY NAME (C1 read fix 3, Fable 03/12): the same law as an unknown flag.
local reasoned = args_mod.parse({ "update", "--rollback", "--reason", "bad install" })
ok(reasoned.ok == true and reasoned.values["--reason"] == "bad install", "--rollback --reason <text> is accepted and carries the text")
local combos = {
  { { "update", "--reason", "why" }, "--reason" },
  { { "update", "--check", "--reason", "why" }, "--reason" },
  { { "update", "--rollback", "--reason" }, "--reason" },
  { { "update", "--rollback", "--reason", "--check" }, "--reason" },
  { { "update", "--rollback", "--check" }, "--rollback --check" },
  { { "update", "--check", "--rollback" }, "--rollback --check" },
  { { "update", "--rollback", "--follow" }, "--rollback --follow" },
  { { "update", "--rollback", "--detach" }, "--rollback --detach" },
}
for _, case in ipairs(combos) do
  local label = table.concat(case[1], " ", 2)
  parsed = args_mod.parse(case[1])
  ok(parsed.ok == false and parsed.status == "flag_conflict", "`wa update " .. label .. "` is refused, not run")
  ok(parsed.flag == case[2], "`wa update " .. label .. "` names " .. case[2] .. " (got " .. tostring(parsed.flag) .. ")")
  ok(table.concat(parsed.lines or {}, "\n"):find("nothing was read, written or queued", 1, true) ~= nil, "`wa update " .. label .. "` says nothing was done")
end

-- ---- the process ----------------------------------------------------------------------------------
local home = host.getenv("WASM_AGENT_HOME")
local root = host.getenv("WASM_AGENT_LUA_ROOT")
local info = host.runtime_info()
local binary = host.getenv("WA_FAST_BIN") or host.getenv("WA_BIN") or (type(info) == "table" and info.binary_path) or nil
if not (home and home ~= "" and root and root ~= "" and binary) then
  print("FAIL test-update-args: this row needs WASM_AGENT_HOME, WASM_AGENT_LUA_ROOT and the node binary " ..
    "(WA_BIN/WA_FAST_BIN or runtime_info().binary_path) - without them it cannot check the process")
  failed = failed + 1
else
  local box = home .. "/.wasm-agent/sentinel/requests"
  local function requests()
    local seen = 0
    local listing = host.exec("ls -1 '" .. box .. "' 2>/dev/null", "")
    for _ in tostring((listing or {}).stdout or ""):gmatch("[^\\r\\n]+") do seen = seen + 1 end
    return seen
  end
  local before = requests()
  -- `host.exec` answers the operation wrapper as JSON on this host (lua/core/update.lua's `shell` decodes it
  -- the same way); a build that answers a table is accepted too, so the row does not pin one shape.
  local json = dofile("lua/vendor/json.lua")
  local function decode(answer)
    if type(answer) == "table" then return answer end
    local ok, value = pcall(json.decode, tostring(answer or ""))
    return (ok and type(value) == "table") and value or {}
  end
  local function run(words)
    local command = "WASM_AGENT_LUA_ROOT='" .. root .. "' WASM_AGENT_HOME='" .. home .. "' '" .. binary .. "' " .. words .. " 2>&1"
    local result = decode(host.exec(command, ""))
    return result, tostring(result.stdout or "") .. tostring(result.stderr or "")
  end
  -- Only words this command must REFUSE here. `--rollback` is a real flag now and the process answers it with a
  -- rollback (scripts/test-update-rollback.lua proves what it does); what this row still checks about it is the
  -- parse above: accepted, marked, and never treated as a deploy.
  -- { the words typed, the words the refusal must name }
  for _, case in ipairs({ { "--bogus", "--bogus" }, { "--tree", "--tree" }, { "--reason why", "--reason" },
                          { "--rollback --check", "--rollback --check" }, { "--rollback --detach", "--rollback --detach" } }) do
    local word, named = case[1], case[2]
    local result, text = run("update " .. word)
    ok(tonumber(result.code) == 2, "`wa update " .. word .. "` exits 2 (got " .. tostring(result.code) .. ")")
    ok(text:find(named, 1, true) ~= nil, "`wa update " .. word .. "` names " .. named .. " in its refusal")
    ok(text:find("nothing was read, written or queued", 1, true) ~= nil, "`wa update " .. word .. "` says nothing was done")
  end
  ok(requests() == before, "no deploy request was written by a refused flag (" .. before .. " before, " .. requests() .. " after)")
end

if failed > 0 then print("FAIL test-update-args: " .. failed .. " of " .. checks .. " checks failed"); os.exit(1) end
print("update args ok: " .. checks .. " checks")
