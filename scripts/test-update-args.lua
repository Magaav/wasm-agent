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
local refusals = { "--rollback", "--tree", "--binary", "--bogus", "-x" }
for _, word in ipairs(refusals) do
  parsed = args_mod.parse({ "update", word })
  ok(parsed.ok == false and parsed.status == "unknown_flag", word .. " is refused, not ignored")
  ok(parsed.flag == word, word .. " is NAMED in the refusal")
  local text = table.concat(parsed.lines, "\n")
  ok(text:find("usage: wa update", 1, true) ~= nil, word .. " refusal carries the usage")
  ok(text:find("nothing was read, written or queued", 1, true) ~= nil, word .. " refusal says nothing was done")
end
ok(table.concat(args_mod.parse({ "update", "--rollback" }).lines, "\n"):find("rollback-node.sh", 1, true) ~= nil,
  "--rollback points at the command that does roll this node back")
-- `--accept <id>` is a real flag (the detached side of a request this node already took); its own branch
-- further down owns the value, so the parse must let it through untouched.
local accepted = args_mod.parse({ "update", "--accept", "abc" })
ok(accepted.ok == true and accepted.flag == nil, "--accept (a real flag with a value) is not refused")
ok(args_mod.parse({ "update", "nonsense" }).ok == false, "a bare word on the local form is refused")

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
  for _, word in ipairs({ "--rollback", "--bogus" }) do
    local result, text = run("update " .. word)
    ok(tonumber(result.code) == 2, "`wa update " .. word .. "` exits 2 (got " .. tostring(result.code) .. ")")
    ok(text:find(word, 1, true) ~= nil, "`wa update " .. word .. "` names the flag in its refusal")
    ok(text:find("nothing was read, written or queued", 1, true) ~= nil, "`wa update " .. word .. "` says nothing was done")
  end
  ok(requests() == before, "no deploy request was written by a refused flag (" .. before .. " before, " .. requests() .. " after)")
end

if failed > 0 then print("FAIL test-update-args: " .. failed .. " of " .. checks .. " checks failed"); os.exit(1) end
print("update args ok: " .. checks .. " checks")
