-- `wa factory release` -- THE CUT RUNS IN THE RELEASE LANE'S OWN UNIT (Fable 01/12, item 2).
--
-- WHY. Measured on the v0.1.3 cut (01/12): `wa factory release` could not sign at all - "no host was found that can
-- reach wa-vault's admin listener" - because the vault's URL and the token's path live in ONE file that only
-- orch-release.service reads (~/.wasm-agent/lane/release.env, EnvironmentFile=). So the cut was run BY HAND as a
-- transient user unit with that file, a PATH carrying ~/.cargo/bin (cargo, cargo-zigbuild) and ~/.local/bin (zig),
-- the gh binary from mise, and the two ADDRESSES gh needs to read its token from the desktop keyring. Every one of
-- those was a human step, and hand step 5 of that list is the one that hurts: a unit with the WRONG PATH is a cut
-- that fails after the gate, with the signing environment loaded.
--
-- WHAT THIS ROW PROVES, with fake directories and a fake environment file (never a real URL or token):
--   * the PATH it will run with is DISCOVERED - the caller's own tool dirs first, then ~/.cargo/bin and
--     ~/.local/bin, mise's gh, then the system dirs - and a directory that does not exist is not in it;
--   * the unit is named on the command line as an EnvironmentFile PATH, and the URL and token file inside it are
--     NEVER printed, quoted or passed: no secret reaches a command line, a log line or a message;
--   * it starts itself as a transient user unit with the unit marker, the keyring addresses and the log, and the
--     child carries --in-lane so no run can start a second unit in a loop;
--   * the DRY RUN prints the environment it would run in, and says BY NAME why it is not a lane unit when it is
--     not one (no systemd-run, no environment file, or already inside the unit).
--
--   WA_SCRIPT=scripts/test-release-lane-unit.lua wa --db /tmp/wa-rlu.db

local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-release-lane-unit.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local land = dofile("lua/core/land.lua")
local home = host.paths().home
local failed, n = 0, 0
local function ok(cond, what, detail)
  n = n + 1
  if cond then print("ok - " .. what)
  else failed = failed + 1; print("FAIL " .. what .. (detail and (": " .. tostring(detail)) or "")) end
end
local function sh(cmd)
  local r = land.exec(cmd, "", 120)
  return (r.stdout or ""):gsub("%s+$", ""), r.code
end
local function contains(text, want) return tostring(text or ""):find(want, 1, true) ~= nil end

-- ---------------------------------------------------------------- a scratch lane: dirs, tools, one environment file
local function tool(path)
  sh("mkdir -p " .. "'" .. path:gsub("/[^/]+$", "") .. "' && printf '#!/bin/sh\\nexit 0\\n' > '" .. path .. "' && chmod +x '" .. path .. "'")
end
local caller_dir = home .. "/caller-tools"
tool(caller_dir .. "/cargo-zigbuild")
tool(home .. "/.cargo/bin/cargo")
tool(home .. "/.local/bin/zig")
local gh_dir = home .. "/.local/share/mise/installs/gh/latest/gh_2.105.0/bin"
tool(gh_dir .. "/gh")
-- The lane's environment file: FAKE values, so the row can prove they never leave it.
local env_file = land.release_lane_env()
local fake_url, fake_token = "http://127.0.0.1:19999", "/tmp/never-a-real-token"
sh("mkdir -p '" .. land.release_lane_dir() .. "' && printf 'WA_VAULT_ADMIN_URL=%s\\nWA_VAULT_ADMIN_TOKEN_FILE=%s\\n' '" ..
  fake_url .. "' '" .. fake_token .. "' > '" .. env_file .. "' && chmod 600 '" .. env_file .. "'")
ok(env_file == host.paths().config .. "/lane/release.env", "the lane's environment file is <config>/lane/release.env", env_file)

-- ---------------------------------------------------------------- the PATH is discovered, in order, existing only
local dirs = land.release_lane_path({ home = home, path = caller_dir .. ":/usr/bin:/nowhere/at/all" })
local function has(dir) for _, entry in ipairs(dirs) do if entry == dir then return true end end return false end
ok(#dirs > 0, "the lane's PATH is not empty", #dirs)
ok(dirs[1] == caller_dir, "the caller's own tool directory comes FIRST (this node keeps cargo-zigbuild in one)", dirs[1])
ok(has(home .. "/.cargo/bin") and has(home .. "/.local/bin"), "~/.cargo/bin and ~/.local/bin are in it")
ok(has(gh_dir), "the gh the desktop keyring belongs to is in it (mise's install, not on a unit's default PATH)")
ok(has("/usr/bin"), "and the system directories are behind them")
ok(not has("/nowhere/at/all"), "a directory that does not exist is not in the PATH")
local relative, empty = false, false
for _, entry in ipairs(dirs) do
  if entry == "" then empty = true end
  if entry:sub(1, 1) ~= "/" then relative = true end
end
ok(not relative and not empty, "every entry is absolute and none is empty (an empty PATH entry is the cwd)")

-- ---------------------------------------------------------------- the plan and the command
local plan = land.release_lane_plan()
ok(plan.unit and plan.unit:sub(1, 15) == "wa-release-cut-", "the unit has its own name", plan.unit)
ok(plan.env_file == env_file, "the plan names the lane's environment file")
ok(plan.xdg_runtime_dir ~= "" and plan.xdg_runtime_dir:sub(1, 1) == "/",
  "the keyring addresses are known (XDG_RUNTIME_DIR)", plan.xdg_runtime_dir)
ok(plan.dbus_address == "unix:path=" .. plan.xdg_runtime_dir .. "/bus",
  "DBUS_SESSION_BUS_ADDRESS is an ADDRESS, never a secret", plan.dbus_address)
ok(type(plan.path) == "string" and contains(plan.path, gh_dir), "the plan carries the discovered PATH")
-- INSIDE THE LANE'S OWN UNIT (measured 05/12). The release gate runs this row from inside the cut's unit, so
-- `do_run` is false for a reason that is not a defect: this process IS the unit. The two states are different
-- questions - "this node cannot run a unit" and "this process is the unit" - and a row that cannot tell them
-- apart fails every cut it is part of.
local inside_unit = (host.getenv("WA_RELEASE_LANE_UNIT") or "") ~= ""
if inside_unit then
  ok(contains(tostring(plan.why_not), "already the release lane's unit"),
    "inside the lane's own unit, the plan says so, by name", plan.why_not)
elseif not plan.do_run then
  ok(contains(plan.why_not, "systemd-run") or contains(plan.why_not, "environment file") or contains(plan.why_not, "binary"),
    "when this node cannot run a unit, the plan says WHY, by name", plan.why_not)
end

local sha = "644df55300000000000000000000000000000000"
local argv = { "factory", "release", "--commit", sha, "--no-deploy" }
local command = land.release_lane_command(plan, argv)
ok(contains(command, "EnvironmentFile=") and contains(command, env_file), "the unit reads the environment file BY PATH", command)
ok(contains(command, "--setenv=PATH="), "the PATH travels as an assignment, not from the shell it was typed in")
ok(contains(command, "WA_RELEASE_LANE_UNIT=" .. plan.unit), "the child is marked with the unit it IS")
ok(contains(command, "XDG_RUNTIME_DIR='") and contains(command, "DBUS_SESSION_BUS_ADDRESS='") and contains(command, plan.dbus_address),
  "and gets the two keyring addresses gh needs", command)
ok(contains(command, "systemd-run --user --collect"), "it is a transient USER unit", command)
ok(contains(command, "-p StandardOutput=append:") and contains(command, plan.log), "its output goes to a log a person can read")
local function count_of(text, want)
  local total, from = 0, 1
  while true do
    local at = text:find(want, from, true)
    if not at then break end
    total, from = total + 1, at + #want
  end
  return total
end
ok(count_of(command, "'factory'") == 1 and count_of(command, "'release'") == 1,
  "`wa factory release` appears exactly once as the verb - the caller's own words, not twice", command)
ok(contains(command, "'--commit'") and contains(command, "'" .. sha .. "'") and contains(command, "'--no-deploy'"),
  "with the same arguments the caller typed", command)
ok(contains(command, "--in-lane"), "the child carries --in-lane, so no run can start a second unit in a loop")
ok(contains(command, plan.program or "//"), "and the program is this process's own binary, at a path that exists")
ok(not contains(command, "19999") and not contains(command, fake_token),
  "NOTHING from the environment file is on the command line: no URL, no token, no token path", command)

-- ---------------------------------------------------------------- the child, and the dry run's words
local saved = land.exec
local captured
land.exec = function(cmd, cwd, timeout)
  if tostring(cmd):find("systemd%-run %-%-user") then
    captured = { command = cmd, cwd = cwd }
    return { code = 0, stdout = "Running as unit: " .. plan.unit .. ".service", stderr = "" }
  end
  return saved(cmd, cwd, timeout)
end
local started, answer = land.release_lane_spawn(plan, argv)
ok(started == true and captured and captured.command == command, "the unit is started with exactly that command",
  (not started) and answer and (answer.error .. ": " .. tostring(answer.observed)) or "")
ok(started and answer.unit == plan.unit and answer.log == plan.log, "and the answer names the unit and its log")
land.exec = function(cmd) if tostring(cmd):find("systemd%-run %-%-user") then captured = { command = cmd }
  return { code = 1, stdout = "", stderr = "Failed to connect to bus: No such file or directory" } end return saved(cmd, "", 120) end
local refused, problem = land.release_lane_spawn(plan, argv)
ok(refused == false and problem.error == "release_lane_unit_failed" and contains(problem.observed, "Failed to connect to bus"),
  "a unit that did not start is a refusal by name, with systemd's own words", problem and problem.observed)
ok(contains(problem.next, "--in-lane"), "and the fix it names is the cut run here instead", problem and problem.next)
land.exec = saved

-- THE DRY RUN'S OWN LINES: printed by `wa factory release --dry-run` before any ready line.
local lines = table.concat(land.release_environment_lines(plan), "\n")
if plan.do_run then
  ok(contains(lines, "transient user unit " .. plan.unit), "the dry run names the unit the cut will run in", lines)
  ok(contains(lines, "EnvironmentFile=" .. env_file), "and the environment file it will read", lines)
  ok(contains(lines, "PATH=" .. plan.path), "and the PATH it will run with", lines)
  ok(contains(lines, "DBUS_SESSION_BUS_ADDRESS=" .. plan.dbus_address), "and the keyring addresses", lines)
  ok(not contains(lines, "19999") and not contains(lines, fake_token),
    "and it prints no value from the environment file, only its path", lines)
elseif inside_unit then
  ok(contains(lines, "IS the release lane's unit"), "inside the lane's unit, the dry run says so, in words", lines)
else
  ok(contains(lines, "NOT the release lane's unit"), "the dry run says the cut is NOT in a lane unit, in words", lines)
end
local nolane = table.concat(land.release_environment_lines({ why_not = "the release lane's environment file /x is not readable",
  env_file = "/x", path = "/usr/bin", do_run = false }), "\n")
ok(contains(nolane, "NOT the release lane's unit") and contains(nolane, "would run in this shell"),
  "a cut with no environment file says so, by name, and says where it runs instead", nolane)

-- ---------------------------------------------------------------- the door: dry runs never start one, cuts do
-- A DRY RUN ASKS ITS QUESTIONS INSIDE THE UNIT (systemd-run --wait --pipe), so its readiness rows are the ones
-- the LANE would see: asked in a plain shell they answer the 01/12 failure (signing: not ready, no vault URL).
land.exec = function(cmd, cwd, timeout)
  if tostring(cmd):find("systemd%-run %-%-user") then
    captured = { command = cmd, cwd = cwd }
    return { code = 0, stdout = "release: signing: ready (asked in the unit)\n", stderr = "" }
  end
  return saved(cmd, cwd, timeout)
end
captured = nil
local entered = land.release_lane_enter({ "factory", "release", "--dry-run" })
land.exec = saved
if inside_unit then
  -- INSIDE THE LANE'S UNIT THERE IS NO CHILD TO START (measured 05/12): the dry run asks its questions in THIS
  -- process, which is exactly what the release gate runs. Asserting the spawn path here failed every cut that
  -- ran this row, so the two states are asked differently - and the spawn stays asserted where it can happen.
  ok(entered == nil and captured == nil,
    "inside the lane's unit, --dry-run asks here and starts no second unit", tostring(entered))
else
  ok(entered == 0 and captured and contains(captured.command, "--wait --pipe"),
    "--dry-run asks its questions inside the unit, in the foreground, and returns its exit code", tostring(entered))
  ok(captured and contains(captured.command, "--dry-run") and contains(captured.command, "--in-lane"),
    "the unit runs the same dry run, marked so it cannot start another", captured and captured.command)
  if tostring(plan.db or "") ~= "" then
    ok(captured and contains(captured.command, "--db") and contains(captured.command, plan.db),
      "and the child opens the SAME ledger (--db is read before the verb, so a Lua argv cannot carry it)",
      captured and captured.command)
  end
end
-- The forwarding itself, on a plan that names one: the child is `wa --db <ledger> factory release ...`.
local db_plan = {}
for key, value in pairs(plan) do db_plan[key] = value end
db_plan.db = "/tmp/the-same-ledger.db"
local db_command = land.release_lane_command(db_plan, argv, "wait")
ok(contains(db_command, "--db") and contains(db_command, "/tmp/the-same-ledger.db"),
  "a --db named for the lane travels with the child, before the verb the host reads it at", db_command)
captured = nil
entered = land.release_lane_enter({ "factory", "release", "--in-lane" })
ok(entered == nil and captured == nil, "--in-lane asks for the cut HERE, and starts nothing")
if plan.do_run then
  captured = nil
  land.exec = function(cmd, cwd, timeout)
    if tostring(cmd):find("systemd%-run %-%-user") then
      captured = { command = cmd, cwd = cwd }
      return { code = 0, stdout = "Running as unit: " .. plan.unit .. ".service", stderr = "" }
    end
    return saved(cmd, cwd, timeout)
  end
  local code = land.release_lane_enter(argv)
  land.exec = saved
  ok(code == 0 and captured and contains(captured.command, [['--commit']]) and contains(captured.command, sha),
  "a real cut starts the unit and returns its start (exit 0)", captured and captured.command or tostring(code))
  ok(captured and contains(captured.command, "--in-lane"), "the unit's own child is marked, so it cannot start another")
end
land.exec = saved

-- Already inside a unit: the plan says so, and the cut does not start a second one.
local saved_in = land.release_in_lane
land.release_in_lane = function() return "wa-release-cut-1796000000" end
local inside = land.release_lane_plan()
ok(inside.do_run == nil and contains(inside.why_not, "already the release lane's unit"),
  "a process that IS the lane's unit does not start another", inside.why_not)
ok(contains(table.concat(land.release_environment_lines(inside), "\n"), "this process IS the release lane's unit"),
  "and the dry run says it is already INSIDE the unit, not that it has none")
ok(land.release_lane_enter(argv) == nil, "and the door then runs the cut in place")
land.release_in_lane = saved_in

-- The CLI knows the flag, and the door is what `wa factory release` goes through.
local source = io.open("lua/core/land.lua"):read("a") or ""
ok(contains(source, 'flag == "--in-lane" then'), "the CLI parses --in-lane")
ok(contains(source, "local entered = M.release_lane_enter(argv)"), "and `wa factory release` asks the lane before it forwards anything")

print("release-lane-unit: " .. n .. " checks, " .. failed .. " failed")
os.exit(failed == 0 and 0 or 1)
