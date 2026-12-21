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
ok(problem.next == "wa factory status", "a failed start never proposes a direct cut", problem.next)
land.exec = saved

-- Simulate a lost admission response and a second submission while the first
-- writer is still present. Only systemd's name exclusion is atomic here.
do
  local retry = land.release_lane_plan()
  local occupied, starts = {}, 0
  land.exec = function(cmd)
    if cmd:find("mkdir -p ", 1, true) == 1 then return { code = 0 } end
    local unit = assert(cmd:match("%-%-unit '([^']+)'"))
    if occupied[unit] then return { code = 1, stderr = "Unit already exists" } end
    occupied[unit], starts = true, starts + 1
    return { code = 124, stderr = "reply lost" }
  end
  local first, lost = land.release_lane_spawn(plan, argv)
  local second, busy = land.release_lane_spawn(retry, argv)
  land.exec = saved
  ok(plan.unit == "wa-release-cut-active" and retry.unit == plan.unit and starts == 1,
    "one writer slot across all release requests", starts)
  ok(plan.log ~= retry.log and plan.attempt ~= retry.attempt, "each attempt has a distinct log, even within a second")
  ok(not first and lost.error == "release_lane_admission_unknown" and lost.next == "wa factory status",
    "a timeout does not mean the writer was refused", lost.error)
  ok(not second and busy.next == "wa factory status" and not contains(busy.next, "--in-lane"),
    "the competing request must check status, never bypass the lane", busy.next)
  local question = land.release_lane_command(plan, { "factory", "release", "--dry-run" }, "wait")
  local rendered = table.concat(land.release_environment_lines(plan, true), "\n")
  if inside_unit then
    ok(contains(rendered, plan.inside) and not contains(rendered, plan.check_unit) and not contains(rendered, plan.log),
      "a dry run already inside the lane uses that unit, not a new child or log")
  elseif plan.do_run then
    ok(contains(rendered, plan.check_unit) and not contains(rendered, plan.log) and not contains(rendered, plan.unit),
      "the dry run reports its own unit and does not advertise a writer log")
  end
  ok(contains(question, "WA_RELEASE_LANE_UNIT=" .. plan.check_unit) and plan.check_unit ~= retry.check_unit,
    "each foreground child carries its own non-writer identity")
  ok(contains(question, "--unit 'wa-release-check-") and not contains(question, "--unit '" .. plan.unit .. "'"),
    "a dry run never occupies the writer's name")
  ok(contains(command, "WA_RELEASE_LANE_ATTEMPT=" .. tostring(plan.attempt)), "the writer knows its own attempt")
end

-- Real files in the scratch home, no manager, network, signer or cut. A caller
-- delayed until after unit collection must still lose to the original request.
do
  local json = dofile("lua/vendor/json.lua")
  local function request(id, pin, previous)
    return { id = id, fresh = previous == nil, source = previous, journal = { run = id, tree_commit = pin } },
      { release = true, release_commit = pin, no_deploy = true, named_release = previous ~= nil }
  end
  local one, opts = request("release-1", sha)
  local accepted = land.claim_release(one, opts)
  ok(accepted and one.journal.operation == one.id and one.journal.attempt, "admission binds the run and first attempt")
  local two, other = request("release-2", sha)
  local claimed, owner = land.claim_release(two, other)
  ok(not claimed and owner == one.id, "delayed duplicate finds the first operation before its journal exists", owner)
  other.no_deploy = nil
  claimed, owner = land.claim_release(two, other)
  ok(not claimed and owner == one.id, "another scope never starts a competing cut", owner)
  local record = json.decode(host.read_file(land.release_claim_path(sha)))
  ok(record.run == one.id and record.commit == sha and record.no_deploy == true and record.attempt == one.journal.attempt,
    "the immutable claim keeps the exact target, scope and attempt")
  local lost, lost_opts = request("release-3", ("a"):rep(40))
  local links = 0
  land.exec = function(cmd, ...)
    local result = saved(cmd, ...)
    if contains(cmd, "ln -T ") then links = links + 1; return { code = 124 } end
    return result
  end
  local maybe = land.claim_release(lost, lost_opts)
  land.exec = saved
  local replay, original = land.claim_release(request("release-4", lost_opts.release_commit))
  ok(links == 1 and not maybe and not replay and original == lost.id, "lost link acknowledgment never authorizes a second writer")
  -- A rehearsal stops before signing. It must not take the production slot.
  local rehearsal, bounded = request("release-rehearsal", ("e"):rep(40))
  bounded.until_step = "artifacts"
  ok(land.claim_release(rehearsal, bounded) and not host.read_file(land.release_claim_path(bounded.release_commit)),
    "a pre-sign rehearsal leaves the commit available")
  local signing, production = request("release-production", bounded.release_commit)
  production.until_step = "sign"
  ok(land.claim_release(signing, production) and not land.claim_release(request("release-other", bounded.release_commit)),
    "the sign boundary itself requires exclusive admission")
  local malformed, retry = request("release-broken", ("f"):rep(40), "stopped")
  local broken = land.release_claim_path(retry.release_commit)
  assert(host.write_file(land.journal_path(malformed.id), malformed.source))
  assert(host.write_file(broken, json.encode({ schema = 1, run = malformed.id, commit = retry.release_commit, no_deploy = true })))
  ok(not land.claim_release(malformed, retry) and not host.read_file(broken .. ".stop-" .. host.sha256(malformed.source)),
    "a matching name cannot authorize a retry from a reservation missing its attempt")
  local legacy, request_opts = request("release-legacy", ("9"):rep(40), "legacy stop")
  assert(host.write_file(land.journal_path(legacy.id), legacy.source))
  land.exec = function(cmd, ...)
    local result = saved(cmd, ...)
    if contains(cmd, "ln -T ") and not contains(cmd, ".stop-") then return { code = 124 } end
    return result
  end
  local uncertain = land.claim_release(legacy, request_opts)
  land.exec = saved
  ok(not uncertain and not host.read_file(land.release_claim_path(request_opts.release_commit, nil, host.sha256(legacy.source))),
    "a lost first claim reply on a legacy continuation must not be mistaken for a previous owner")
  local conflict, restricted = request(one.id, sha, "new stop")
  assert(host.write_file(land.journal_path(one.id), conflict.source))
  restricted.no_deploy = nil
  ok(not land.claim_release(conflict, restricted), "a named continuation cannot widen a reserved no-deploy scope")
  local resume, again = request(one.id, sha, "stopped revision one")
  host.write_file(land.journal_path(one.id), resume.source)
  ok(land.claim_release(resume, again), "one writer can continue the original stop")
  ok(not land.claim_release(request(one.id, sha, resume.source)), "two continuations of one revision cannot both run")
  host.write_file(land.journal_path(one.id), "stopped revision two")
  ok(not land.claim_release(request(one.id, sha, resume.source)), "a stale decision cannot overwrite a changed journal")
  local later, new_opts = request(one.id, sha, "stopped revision two")
  new_opts.expected_stop = host.sha256(resume.source)
  ok(not land.claim_release(later, new_opts), "a delayed command cannot continue a different stop")
  new_opts.expected_stop = host.sha256(later.source)
  ok(land.claim_release(later, new_opts) and later.journal.operation == one.id, "a later approved stop retains the same operation")
  local factory = dofile("lua/core/factory.lua")
  ok(land.release_claim_path(sha, factory.data_dir()) == land.release_claim_path(sha), "door and writer see the same claim")
  -- Stop before even attempting preflight. No command in this fixture may start a release.
  local id, preflights = "release-inherited", 0
  local bytes = json.encode({ schema = 1, run = id, start = { release = true, no_deploy = true },
    release = true, result = "in_progress", tree_commit = sha, steps = {} })
  assert(host.write_file(land.journal_path(id), bytes))
  local preflight = land.release_preflight
  land.release_preflight = function() preflights = preflights + 1; return {}, false end
  local inherited = land.cli({ "land", "--run", id, "--resume" })
  local unnamed = land.cli({ "land", "--release", "--resume" })
  land.release_preflight = preflight
  ok(inherited == 2 and unnamed == 2 and preflights == 0 and host.read_file(land.journal_path(id)) == bytes,
    "a CLI landing or unbound --resume cannot enter a release through the journal", preflights)
end

-- Inspect every published journal revision as a competing reader would. Stop
-- the retry at the gate; no real step or production directory is involved.
do
  local lane = dofile("lua/core/land.lua")
  local json = dofile("lua/vendor/json.lua")
  local recovery = dofile("lua/core/release_recovery.lua")
  local id, pin = "release-journal-visibility", ("c"):rep(40)
  local path = lane.journal_path(id)
  local stopped = { schema = 1, run = id, release = true, result = "stopped", stopped_at = "gate",
    updated_at = 123, tree_commit = pin, start = { release = true, release_commit = pin, no_deploy = true },
    steps = { collect = { state = "done" }, plan = { state = "done" }, review = { state = "skipped" },
      merge = { state = "skipped" }, gate = { state = "failed" }, report = { state = "done" } } }
  local source = json.encode(stopped)
  assert(host.write_file(path, source))
  local writes, write = {}, host.write_file
  host.write_file = function(file, bytes)
    if file == path then writes[#writes + 1] = json.decode(bytes) end
    return write(file, bytes)
  end
  lane.release_preflight = function() return {}, true end
  lane.impl = { gate = function() return false, { error = "fixture" } end, report = function() return true end }
  local code = lane.release_cli({ "factory", "release", "--in-lane", "--run", id, "--commit", pin,
    "--expected-stop", host.sha256(source) })
  host.write_file = write
  local exposed = 0
  for i = 1, #writes - 1 do if recovery.resumable(writes[i], lane) then exposed = exposed + 1 end end
  local final = json.decode(host.read_file(path))
  ok(code == 1 and #writes > 1 and exposed == 0 and recovery.resumable(final, lane)
    and final.steps.gate.error == "fixture", "only the final revision of a failed retry is resumable", exposed)
  ok(final.prior_stops and final.prior_stops[1].at == 123, "resuming keeps the original stop time")
end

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
