-- A deploy has to replace the node, and a turn runs inside that node: the swap kills it wherever it
-- is. The old answer was an idle gate that waited for every turn to END, which starved deploys behind
-- long sessions (measured on wasm_the_first: 14 min, 37 min, and a 15-minute watchdog calling the
-- deploy "silent" while it was only waiting). The other answer - kill the turn and announce it - is
-- what wave 2b made visible and still loses the turn.
--
-- This module is the third answer, and the one that was chosen by measurement: the installer writes a
-- named `deploy pending` marker BEFORE it waits, the turn loop asks at each step boundary (between
-- decisions, never mid-call), and a session that sees it pauses after the current step, writes a
-- checkpoint to its notes, schedules ONE wake to resume the same request, and ends the turn cleanly -
-- a paused turn, not a failed one. The node then reaches idle within one step instead of one turn's
-- lifetime, the swap happens inside its bound, and the session continues from its own transcript when
-- the node is back.
--
-- What makes it safe:
--   * the marker carries its writer, its time and a BOUND; a marker older than the bound is ignored, so
--     a crashed installer cannot freeze every session on the node;
--   * a subagent child pauses at its own boundary too (24/11, `M.child_boundary`), and the RUNTIME that started
--     it keeps the promise - it re-runs the same task after the swap from the child's own session, so a child
--     cannot strand itself and its result still reaches the parent that asked for it;
--   * the pause schedules at most one wake per run (`self.deploy_pause`), and a wake it cannot schedule
--     is said out loud, never swallowed;
--   * the request is replayed from the transcript and the notes checkpoint, not invented: the wake's
--     prompt is the session's own request, marked as an automated continuation.
local json = dofile("lua/vendor/json.lua")

local M = {}

M.FILE = "deploy-pending.json"
M.DEFAULT_BOUND = 900
-- How soon a turn paused for a WAITING REQUEST asks to be looked at again (see resume_seconds).
M.WAIT_RESUME_SECONDS = 60
M.WAKE_MARK = "[deploy pending]"
-- The reason a paused turn gives the one wake it schedules. It is a constant because it is also the KEY a
-- later reader matches on: `selfloop.tick` releases exactly these rows when the install ends (release_due).
M.RESUME_REASON = "deploy pending: resume after the node swap"

function M.path()
  local ok, paths = pcall(dofile, "lua/core/paths.lua")
  if not ok then return nil end
  return paths.data() .. "/" .. M.FILE
end

-- Decode and judge a marker. Pure: `now` and `read` are arguments so a test needs no filesystem.
-- Returns nil, reason when there is nothing to honour; the marker table when there is.
function M.decode(text, now, bound_default)
  if type(text) ~= "string" or text == "" then return nil, "absent" end
  local ok, marker = pcall(json.decode, text)
  if not ok or type(marker) ~= "table" then return nil, "unreadable" end
  local since = tonumber(marker.since) or 0
  if since <= 0 then return nil, "no_since" end
  local bound = tonumber(marker.bound_seconds) or tonumber(bound_default) or M.DEFAULT_BOUND
  if bound <= 0 then return nil, "no_bound" end
  if now > since + bound then return nil, "expired" end
  if marker.state ~= nil and marker.state ~= "deploy_pending" then return nil, "not_a_deploy" end
  marker.since = since
  marker.bound_seconds = bound
  return marker
end

function M.read(now, read)
  local path = M.path()
  if not path then return nil, "no_path" end
  local reader = read or (host and host.read_file)
  if type(reader) ~= "function" then return nil, "unreadable" end
  local ok, text = pcall(reader, path)
  if not ok then return nil, "unreadable" end
  return M.decode(text, now or os.time(), M.DEFAULT_BOUND)
end

-- THE OTHER HALF OF THE SIGNAL: A REQUEST THAT IS STILL WAITING (22/11).
--
-- The marker above is written by the INSTALLER, and the installer only runs after the sentinel has
-- performed the request - so it covers the swap and never the wait. Measured twice on this laptop (22/11
-- 09:43Z and 10:01Z, ~/.wasm-agent/sentinel/sentinel.log): a deploy request waited 34 and 30 minutes with
-- "held: node busy" while three workers ran, because while a request is merely held there is no marker, so
-- no running turn was asked to pause, and every resume wake was released at once ("the marker is gone").
-- lua/core/deploy_wait.lua reads the sentinel's own request box, which is there for the whole wait.
--
-- One predicate, so no caller can honour half of it: an install and a waiting request are the same answer
-- to "must this node start a turn?".
local request_module
-- A RECORD WITH NO COMMIT SAYS AN INSTALL IS STARTING (25/11): the alive record is written before COMMIT is resolved,
-- and "unknown" is not a commit anybody waits for.
local function no_commit(sha)
  local s = tostring(sha or "")
  return s == "" or s == "unknown"
end

local function request_reader()
  if request_module == nil then
    local loaded, module = pcall(dofile, "lua/core/deploy_wait.lua")
    request_module = (loaded and type(module) == "table") and module or false
  end
  return request_module or nil
end

-- THE DEPLOY THAT IS RUNNING IS AN INSTALL IN PROGRESS (r8c 21:15-21:27Z, Fable 24/11).
--
-- MEASURED on this node: the sentinel CLAIMED the request for 39e862d6 and started deploy.sh detached, moving the
-- request to `done/` 8 s later; deploy.sh then fetched and COMPILED for 430 s and wrote the deploy-pending marker
-- only after the build (it belongs to scripts/upgrade.sh, which runs then). For those 430 s there was no request, no
-- claimed request and no marker, so release_due concluded the install was over: two paused sessions were released,
-- each ran a paid resume turn that found installed.txt unchanged and was told "[deploy] the update did not happen",
-- and the marker then paused them again for a second release and a second paid turn. One install, two turns each.
--
-- The deploy's own state closes that hole (scripts/lib/deploy-alive.sh writes it at the start of scripts/deploy.sh
-- and its exit trap clears it). It is not a second state machine: `M.waiting` treats it as one more reason an
-- install is in progress, so every caller that already refuses or pauses for a waiting build does so for a running
-- one too, and release_due releases only when there is no request, no claimed request, no marker AND no live deploy.
M.ALIVE_FILE = "deploy-alive.json"
-- How long a recorded deploy may hold a session when the reader CANNOT look at the process table (no /proc). The
-- installer's own wait is 1800 s (scripts/upgrade.sh DEPLOY_IDLE_BOUND), and a compile is minutes (430 s measured),
-- so this is the same bound: a killed deploy on such a host holds a session for at most this long, and then the
-- release says the update did not happen, which by then is true.
M.ALIVE_BOUND = 1800

function M.alive_path()
  local ok, paths = pcall(dofile, "lua/core/paths.lua")
  if not ok then return nil end
  return paths.data() .. "/" .. M.ALIVE_FILE
end

-- The start time a pid began at (field 22 of /proc/<pid>/stat, clock ticks since boot) and its state letter, or
-- nil when the file cannot be read. A pid on its own is NOT enough: pids are recycled, and a recycled one would hold
-- every session for the life of a stranger - so the record carries the start time and the reader compares it.
function M.pid_start(pid, opts)
  pid = tonumber(pid)
  if not pid or pid <= 0 then return nil end
  opts = opts or {}
  local reader = opts.read_file or (type(host) == "table" and host.read_file or nil)
  if type(reader) ~= "function" then return nil end
  local ok, body = pcall(reader, "/proc/" .. tostring(math.floor(pid)) .. "/stat")
  if not ok or type(body) ~= "string" or body == "" then return nil end
  -- `comm` may contain spaces and parentheses: everything up to the LAST ')' is the pid and the command, and the
  -- fields after it start at field 3 (state); starttime (field 22) is the 20th of them.
  local tail = body:match("%)%s*(.*)$")
  if not tail then return nil end
  local fields = {}
  for word in tail:gmatch("%S+") do fields[#fields + 1] = word end
  local start = tonumber(fields[20])
  if not start then return nil end
  return start, fields[1]
end

-- Can this machine's process table be read at all? `/proc/1/stat` is on every Linux, and absent on Windows and in a
-- sandbox that hides /proc; the answer decides whether a missing pid means "the deploy is gone" (release now) or
-- "cannot tell" (hold until the record's own bound).
function M.proc_available(opts)
  if opts and opts.proc_available ~= nil then return opts.proc_available == true end
  return M.pid_start(1, opts) ~= nil
end

-- The deploy's own running state, or nil and why there is none. The same shape the marker and a claimed request
-- answer in (`to`, `since`, `bound_seconds`, `source`), so no caller can tell them apart in the wrong way.
function M.alive(now, opts)
  opts = opts or {}
  now = tonumber(now) or os.time()
  local path = opts.alive_path or M.alive_path()
  if not path then return nil, "no_path" end
  local reader = opts.read_file or (type(host) == "table" and host.read_file or nil)
  if type(reader) ~= "function" then return nil, "unreadable" end
  local ok, body = pcall(reader, path)
  if not ok or type(body) ~= "string" or body == "" then return nil, "absent" end
  local decoded_ok, state = pcall(json.decode, body)
  if not decoded_ok or type(state) ~= "table" then return nil, "unreadable" end
  local since = tonumber(state.since) or 0
  local bound = tonumber(state.bound_seconds) or M.ALIVE_BOUND
  if bound <= 0 then bound = M.ALIVE_BOUND end
  if since <= 0 then return nil, "no_since" end
  if now > since + bound then return nil, "expired" end
  local pid = tonumber(state.pid)
  if not pid or pid <= 0 then return nil, "no_pid" end
  local answer = { source = "deploy", to = tostring(state.commit or state.to or ""), since = since,
    bound_seconds = bound, by = "the deploy's own running state", pid = pid }
  local measured, proc_state = M.pid_start(pid, opts)
  if measured ~= nil then
    -- A LIVE PID IS ONLY THIS DEPLOY IF IT IS THE SAME PROCESS (start time) AND NOT A ZOMBIE (a killed child its
    -- parent has not reaped yet is on the table but is not running).
    if proc_state == "Z" then return nil, "zombie" end
    local recorded = tonumber(state.pid_start)
    if recorded ~= nil and measured ~= recorded then return nil, "pid_recycled" end
    return answer
  end
  if M.proc_available(opts) then return nil, "not_running" end
  -- NO PROCESS TABLE TO ASK: the record's own bound is the only thing that can end this hold, and the answer says so
  -- rather than pretending the deploy is proven alive.
  answer.unverified = true
  return answer
end


function M.waiting(now, opts)
  opts = opts or {}
  now = tonumber(now) or os.time()
  local marker = (opts.read or M.read)(now)
  if marker then return marker end
  local module = request_reader()
  if module then
    local read = opts.read_request or module.read
    local found = read(now, opts.request)
    if found then return found end
  end
  -- AND A DEPLOY THAT IS RUNNING IS AN INSTALL IN PROGRESS (r8c 21:15Z): the request file has left the box and the
  -- installer's marker is not written until its build is done, so this is the only thing that says the install is
  -- still coming. `M.alive` answers the same shape the other two do, so every caller treats it the same way.
  return M.alive(now, opts)
end

-- How long after the pause the session asks to continue. Long enough for a swap and a restart, short
-- enough that a deploy that failed still gives the session its turn back; the marker's own bound wins.
function M.resume_seconds(marker, now)
  -- A pause for a REQUEST is not a pause for a swap that is already under way: the install has not started,
  -- so the honest arm is the shortest one - the node looks again in a minute. It does not lose the promise:
  -- while the deploy is still waiting or claimed or installing, lua/core/selfloop.lua's tick starts no turn
  -- and run_wake gives the row back with a new time, so the wait is a poll of one row a minute, not a
  -- half-hour of idle work (the 22/11 measurement that made release_due exist).
  if marker.source == "request" or marker.source == "claimed" then return M.WAIT_RESUME_SECONDS end
  local left = (tonumber(marker.since) or 0) + (tonumber(marker.bound_seconds) or M.DEFAULT_BOUND) - (now or os.time())
  return math.max(60, math.min(math.floor(left) + 30, 1800))
end

function M.prompt(request, marker)
  local asked = tostring(request or ""):sub(1, 7000)
  return table.concat({
    M.WAKE_MARK .. " The node is installing a new build (" .. tostring(marker.to or marker.commit or "a new commit")
      .. "), so this turn paused after its current step - nothing was cut mid-call.",
    "This is an automated continuation of the same request, not a new one. Re-establish the real state",
    "from the machine first (files, `git status`, processes), then continue the request below and say",
    "plainly what had already been done before the pause.",
    "",
    asked,
  }, "\n")
end

-- THE LINE A RELEASED SESSION READS WHEN NO UPDATE HAPPENED (r8c 1, Fable 24/11).
--
-- MEASURED (deploy-hold-never-fails-our-load/paused-evidence.log, 24/11): seven sessions sat 20-37 minutes after a
-- pause whose install never swapped anything (16:48Z and 17:06Z were a TEST LEAK writing the node's real
-- deploy-pending.json, not an install), and their resume wakes stayed pending until the watchdog. A pause is a
-- promise to continue; when the thing it waited for DID NOT HAPPEN the continuation must say so in the machine's
-- own words - a model that reads "the node is installing a new build" and then finds no new build has to invent
-- what happened, which is exactly the kind of guess this tree refuses to make.
M.NOT_HAPPENED = "[deploy] the update did not happen"
M.INSTALLED = "[deploy] installed"

-- THE THIRD ANSWER: WHEN THE FACTS ARE NOT THERE, SAY THAT (Fable 24/11).
--
-- `install_moved` answers nil when either side is missing: a pause record with no `installed_tree`/`installed_commit`
-- - which is every record written by the code that ran BEFORE this change, and therefore every session paused by THIS
-- very install - or an install record that cannot be read. Falling through to the did-not-happen line in that case
-- told those sessions "nothing was installed" right after it installed: the same lie, in the other direction. So the
-- release says only what it can see: the pause ended, the tree this node runs now, and that what it ran before was
-- not recorded, so this line cannot say whether an install completed.
M.UNKNOWN = "[deploy] the pause ended"
M.UNREADABLE = "an install whose record could not be read"
function M.unknown_text(now)
  local named = M.UNREADABLE
  if type(now) == "table" then
    if type(now.tree) == "string" and now.tree ~= "" then named = now.tree:sub(1, 12)
    elseif type(now.commit) == "string" and now.commit ~= "" then named = now.commit:sub(1, 12) end
  end
  return table.concat({
    M.UNKNOWN .. ": this node runs " .. named
      .. ". What it ran before the pause was not recorded, so this line cannot say whether an install completed.",
    "This is the same request continuing, not a new one: verify the machine (`wa --version`, `git status`) before you claim anything about what was installed.",
  }, "\n")
end


-- THE INSTALLED RECORD IS THE FACT A RELEASE IS DECIDED BY (Fable 24/11, the blocker).
--
-- MEASURED (avell, 24/11): `host.build_identity` is the BINARY's commit, and a scripts-only install does not move it
-- (9a0c589a before and after ffb5153e; fe108a8c and 42507780 today). Comparing it before and after a pause therefore
-- answers "the binary did not change" on most real installs, and every resumed worker was told "[deploy] the update did
-- not happen: nothing was installed" - the opposite of what had just happened. The fact that DOES move is the installed
-- record: `installed.txt`'s `lua_tree=` (the tree a Lua fast-path or prebuilt deploy swaps) and its `commit=` (the
-- bytes) - the same pair `change/version-names-the-tree` prints, read through the ONE reader of that file
-- (lua/core/update.lua's `installed_record`), so a release and `wa --version` cannot disagree about it.
--
-- RECORDED AT THE PAUSE AND READ AGAIN AT THE RELEASE, and the facts are the ones `wa --version` names (25/11).
--
-- MEASURED on this node: `wa --version` answers `wasm-agent v0.1.2 - va1857d15 - tree 70eb209d` - the PROGRAM (the
-- bytes' own build label) beside the TREE. The release line named only the tree, so a Lua-only install, which moves
-- the tree and not the bytes, told a worker "this node now runs <tree>" while the program was unchanged, and a compile
-- install said the same while the program had moved too. One of the two facts is not something a reader can check, so
-- the pause records BOTH and the release names both.
--
-- The facts are the record's own, read through the one reader of installed.txt (lua/core/update.lua's
-- `installed_record`), because that file is what a deploy writes and both sides of the comparison are about it:
--
--   * `program` - the bytes this install runs, in the shape `wa --version` prints first: `binary_commit=` (the commit
--     the kept bytes are a build of - deploy.sh writes it for a fast path, which keeps an older binary, and for a
--     prebuilt install), else `binary_release=`, else - for a record that is a full build's - `commit=` itself,
--     because a full build's bytes ARE that commit;
--   * `tree` - `lua_tree=`, else `commit=` (a release install writes no `lua_tree=`; scripts/deploy.sh writes it on
--     every deploy since the Lua fast path);
--   * `sha256` - the installed binary's digest: the fact that moves when the bytes are rebuilt for the same commit,
--     which no commit id can show.
--
-- AN INTERIM RECORD IS NOT WHAT THE NODE RUNS (25/11). scripts/upgrade.sh writes `record_role=interim` while the bytes
-- are being swapped (and a deploy killed before its record step leaves that interim record as the last word), so a
-- pause taken inside that window would record the INCOMING commit as if the node already ran it - and the release,
-- comparing it with the finished record, sees no movement and says "the update did not happen" after a real install,
-- on every release that follows. That is the replay the brief names. An interim record therefore answers nil: this
-- line cannot say what ran, and the release says exactly that instead of guessing.
local function record_field(record, key)
  local value = type(record) == "table" and record[key] or nil
  if type(value) ~= "string" then return "" end
  value = value:gsub("^%s+", ""):gsub("%s+$", "")
  if value == "unknown" then return "" end
  return value
end

function M.installed_identity(opts)
  opts = opts or {}
  local record = opts.record
  if type(record) ~= "table" then
    local loaded, update = pcall(dofile, "lua/core/update.lua")
    if not loaded or type(update) ~= "table" or type(update.installed_record) ~= "function" then return nil end
    local dir = opts.install
    if type(dir) ~= "string" or dir == "" then
      local named_ok, named = pcall(function() return update.install_dir() end)
      if named_ok and type(named) == "string" and named ~= "" then dir = named end
    end
    if type(dir) ~= "string" or dir == "" then return nil end
    local read_ok, answer = pcall(update.installed_record, dir)
    if not read_ok or type(answer) ~= "table" then return nil end
    record = answer
  end
  if record_field(record, "record_role") == "interim" then return nil end
  local commit = record_field(record, "commit")
  local tree = record_field(record, "lua_tree")
  if tree == "" then tree = commit end
  local program = record_field(record, "binary_commit")
  if program == "" then program = record_field(record, "binary_release") end
  if program == "" and record_field(record, "lua_fast_path") ~= "1" then program = commit end
  local sha256 = record_field(record, "sha256")
  if tree == "" and commit == "" and program == "" and sha256 == "" then return nil end
  return { tree = tree, commit = commit, program = program, sha256 = sha256 }
end

-- Did the installed record MOVE between the pause and the release? True only for two records that both name a fact and
-- disagree in one of them - `lua_tree=` alone is enough, so a deploy that swaps only the tree still counts. nil is
-- "cannot tell" (one side has no record), and nil is NEVER read as installed: unknown is not yes.
function M.install_moved(was, now)
  if type(was) ~= "table" or type(now) ~= "table" then return nil end
  local function differs(key)
    local a, b = was[key], now[key]
    if type(a) ~= "string" or type(b) ~= "string" or a == "" or b == "" then return false end
    return a ~= b
  end
  -- EVERY FACT THE INSTALL CAN MOVE (25/11): the tree (a Lua-only install), the commit (the bytes' source), the
  -- program (a rebuild of the same commit, or a prebuilt install's own bytes) and the binary's digest (a rebuild that
  -- moves no commit id). One that moved is an install; all equal is "the update did not happen".
  for _, key in ipairs({ "tree", "commit", "program", "sha256" }) do
    if differs(key) then return true end
  end
  return false
end

-- What this session's pause record says the installed record was, or nil when it names none (a record written before
-- this change, or an install directory that could be read at neither moment).
--
-- The reader is `opts.read_file` and NOT `opts.read`: in the release path `opts.read` is the DEPLOY MARKER reader
-- (selfloop.tick passes its own), so the earlier version of this read was handed a path and answered a marker.
function M.paused_identity(session_id, opts)
  opts = opts or {}
  local dir = opts.dir or M.paused_dir()
  if not dir or type(session_id) ~= "string" or session_id == "" then return nil end
  local reader = opts.read_file or (type(host) == "table" and host.read_file or nil)
  if type(reader) ~= "function" then return nil end
  local safe = session_id:gsub("[^%w%-_]", "")
  if safe == "" then return nil end
  local ok, body = pcall(reader, dir .. "/" .. safe .. ".json")
  if not ok or type(body) ~= "string" or body == "" then return nil end
  local decoded_ok, record = pcall(json.decode, body)
  if not decoded_ok or type(record) ~= "table" then return nil end
  local tree = type(record.installed_tree) == "string" and record.installed_tree or ""
  local commit = type(record.installed_commit) == "string" and record.installed_commit or ""
  local program = type(record.installed_program) == "string" and record.installed_program or ""
  local sha256 = type(record.installed_sha256) == "string" and record.installed_sha256 or ""
  if tree == "" and commit == "" and program == "" and sha256 == "" then return nil end
  return { tree = tree, commit = commit, program = program, sha256 = sha256 }
end

-- THE INSTALLED LINE, naming the two facts `wa --version` names - the PROGRAM and the TREE - both read from the
-- installed record and never guessed off the node, with what the pause recorded beside them.
function M.installed_text(was, now)
  local NOT_RECORDED = "not recorded"
  local function field(identity, key)
    if type(identity) ~= "table" then return NOT_RECORDED end
    local value = identity[key]
    if type(value) ~= "string" or value == "" then return NOT_RECORDED end
    return value
  end
  -- The rule `wa --version` prints a label by (rust/wa-host/src/build_info.rs, `display_label`): a commit label gets
  -- a `v`, a release tag and a label already carrying one are printed as they are. Same rule as lua/core/cli_view.lua's
  -- welcome line, so the two surfaces cannot spell one install two ways.
  local function program(identity)
    local value = field(identity, "program")
    if value == NOT_RECORDED then return value end
    if value:sub(1, 1) == "v" or value:sub(1, 5) == "node-" then return value end
    return "v" .. value:sub(1, 12)
  end
  local function tree(identity)
    local value = field(identity, "tree")
    if value == NOT_RECORDED then value = field(identity, "commit") end
    if value == NOT_RECORDED then return value end
    return value:sub(1, 12)
  end
  return table.concat({
    M.INSTALLED .. ": this node now runs program " .. program(now) .. ", tree " .. tree(now)
      .. " (was program " .. program(was) .. ", tree " .. tree(was) .. ").",
    "The pause this turn took was for that install and it completed, so the work continues on the new build.",
    "This is the same request continuing, not a new one: verify the machine (`wa --version`) before you claim",
    "anything about what was installed.",
  }, "\n")
end

-- THE "DID NOT HAPPEN" LINE, and it names the target the marker carried and how far past its bound the release is.
function M.not_happened_text(marker, now)
  marker = marker or {}
  now = tonumber(now) or os.time()
  local target = tostring(marker.to or marker.commit or "")
  local since = tonumber(marker.since) or 0
  local bound = tonumber(marker.bound_seconds) or M.DEFAULT_BOUND
  local how = since > 0 and string.format(" (the marker asked at %s, bound %ds, %ds past it)",
    os.date("!%Y-%m-%dT%H:%M:%SZ", since), bound, math.max(0, now - (since + bound))) or ""
  return table.concat({
    M.NOT_HAPPENED .. ": nothing was installed" .. (target ~= "" and (" (target commit " .. target:sub(1, 12) .. ")") or "") .. how .. ".",
    "The pause this turn took was for an install that did not complete, so there is no new build to prove and no",
    "interrupted work to redo: this is the same request continuing on the same bytes. Verify the machine",
    "(`wa --version`, `git status`) before you claim anything about what was installed.",
  }, "\n")
end

-- The marker on disk AS DATA, expiry ignored: the release line has to describe the install it waited for even when
-- the reason it is releasing is that the marker went stale (r8c 1). A marker that cannot be read is no marker,
-- which is the honest answer - the line then says the update did not happen and names no target.
function M.marker_on_disk(opts)
  opts = opts or {}
  -- `opts.read_file`, never `opts.read`: in the release path `opts.read` is the DEPLOY MARKER reader
  -- (selfloop.tick passes `opts.deploy_marker`), so a file reader under that name was handed a path and answered a
  -- marker - this line therefore named no target at all from the tick. The row asserts the target is named.
  local reader = opts.read_file or (host and host.read_file)
  local path = opts.path or M.path()
  if type(reader) ~= "function" or not path then return nil end
  local ok, body = pcall(reader, path)
  if not ok or type(body) ~= "string" or body == "" then return nil end
  local decoded_ok, marker = pcall(json.decode, body)
  if not decoded_ok or type(marker) ~= "table" then return nil end
  marker.since = tonumber(marker.since) or 0
  marker.bound_seconds = tonumber(marker.bound_seconds) or M.DEFAULT_BOUND
  return marker
end

function M.say(marker)
  local left = math.max(0, (tonumber(marker.since) or 0) + (tonumber(marker.bound_seconds) or M.DEFAULT_BOUND) - os.time())
  return "deploy pending: the node is installing a new build; paused after this step and scheduled a resume"
    .. (marker.to and (" (target commit " .. tostring(marker.to):sub(1, 12) .. ")") or "")
    .. string.format("; the install bound is %ds, %ds left", tonumber(marker.bound_seconds) or M.DEFAULT_BOUND, left)
end

-- What a paused turn says. An INSTALL keeps the sentence it always had (an operator and a test both read
-- it); a WAITING request says the thing a reader has to be told - "waiting for the install of <sha>" -
-- because nothing is being installed yet: the node is waiting to be allowed to.
function M.say_wait(marker, now)
  now = tonumber(now) or os.time()
  if marker.source ~= "request" and marker.source ~= "claimed" then return M.say(marker) end
  local module = request_reader()
  local described = module and module.say(marker, now)
    or (no_commit(marker.to) and "waiting for an install that is starting"
      or ("waiting for the install of " .. tostring(marker.to)))
  return "deploy waiting: " .. described .. "; this turn paused after its step and scheduled a resume, so the"
    .. " node can go idle and the install can start"
    .. string.format(" (the wait is bounded: %ds from the request)", tonumber(marker.bound_seconds) or M.DEFAULT_BOUND)
end

-- The hook the turn loop calls at the top of a round. Returns nil when there is nothing to honour, or
-- a table {text=..., wake=..., wake_error=...} that the caller turns into the run's clean ending.
-- `opts` exists for the test (scripts/test-deploy-pause.lua) and for nothing else: a real caller passes
-- nothing, so the marker is the host's file, the schedule is selfloop's, and the clock is os.time().
function M.at_boundary(self, request, opts)
  opts = opts or {}
  if not self then return nil end
  -- A CHILD PAUSES TOO, AT ITS OWN STEP BOUNDARY (24/11). The old rule - "a subagent never pauses, its parent
  -- owns the continuation" - was true of the PARK (a parked session is resumed by a person), and false of a
  -- deploy: MEASURED (the follow-up of deploy-never-starved, and re-measured 24/11 02:39Z on a stub node): a
  -- deploy request waited behind ONE running child, `status` said
  -- `(no session named)  1 subagent(s) running, 0 queued for an unrecorded time`, and past its bound the request
  -- could not be passed over it either - a child that never pauses is a bound that never arrives, for as long as
  -- the child runs. The child answers the same predicate its parent does; what differs is WHO keeps the promise:
  -- the runtime that started it re-runs the same task after the swap from its own session (M.child_boundary).
  if self.deploy_pause then return nil end -- one pause per run, a child's included
  if self.subagent then return M.child_boundary(self, request, opts) end
  local now = opts.now or os.time()
  -- AN OPERATOR'S TURN IS PAUSED ONLY FOR THE REAL SWAP (22/11, review MUST 2).
  --
  -- The two signals are not the same emergency. A REQUEST that is only waiting needs the node to stop starting
  -- turns - not to cut the turn a person is in the middle of: their multi-step work would be ended after every
  -- step for as long as the wait lasts (minutes), and a person who is present can finish a step and let go.
  -- The INSTALLER's marker is the launch sequence itself, and that pauses everybody, as it always did. So an
  -- `operator_present` run asks the marker alone here, and everything automatic asks both.
  local marker
  if self.operator_present then
    marker = (opts.read or M.read)(now)
  else
    marker = M.waiting(now, opts)
  end
  if not marker then return nil end
  self.deploy_pause = marker
  local text = M.say_wait(marker, now)
  -- WHERE THIS SESSION SAID IT PAUSED (22/11). A pause ends the turn, so the node's own health cannot say
  -- afterwards which sessions paused and which simply kept working - and the sentinel's status has to name
  -- the holders that keep the node busy AND tell a paused holder from a working one, because the sentinel's
  -- 3-minute bound may only pass over sessions that are already paused. One file per session, written where
  -- the pause is decided: <data>/deploy-paused/<session>.json (read by rust/wa-sentinel/src/main.rs).
  if not opts.no_record then pcall(M.record_pause, marker, now, self.session_id, self.user, opts) end
  -- The checkpoint the resumed turn reads: the goal, where it stopped and what it had already done.
  local notes = opts.notes or function()
    local selfloop = dofile("lua/core/selfloop.lua")
    return selfloop.notes_append({ text = table.concat({
      "## Deploy pause " .. os.date("!%Y-%m-%dT%H:%M:%SZ"),
      "- paused after a step boundary for a node install (marker " .. tostring(marker.by or "upgrade.sh")
        .. ", target " .. tostring(marker.to or "unknown") .. ")",
      "- the turn ended cleanly and one wake was scheduled to resume the same request",
      "- goal (the user's request): " .. tostring(request or ""):gsub("%s+", " "):sub(1, 400),
    }, "\n") }, { session_id = self.session_id, user_id = self.user })
  end
  pcall(notes)
  local wake, wake_error
  local schedule = opts.schedule or function(args)
    local selfloop = dofile("lua/core/selfloop.lua")
    return selfloop.schedule(args, { session_id = self.session_id, user_id = self.user })
  end
  local ok, answer = pcall(schedule, {
      in_seconds = M.resume_seconds(marker, now),
      reason = M.RESUME_REASON,
      prompt = M.prompt(request, marker),
    })
  if ok and type(answer) == "table" and type(answer.wake) == "table" then wake = answer.wake
  else wake_error = tostring(ok and (type(answer) == "table" and (answer.error or json.encode(answer)) or answer) or answer) end
  M.last_wake = wake
  if wake_error then text = text .. "; the resume wake could NOT be scheduled: " .. wake_error:sub(1, 200) end
  return { text = text, wake = wake, wake_error = wake_error, marker = marker }
end

-- A SUBAGENT CHILD THAT PAUSED FOR A DEPLOY (24/11).
--
-- Everything the turn's own pause does, minus the one thing a child cannot do: it does not schedule a TURN wake in
-- its session. A child is not a session a reader resumes by hand - it is a task the runtime admitted, with a
-- receipt, an idempotency key and a completion owed to its parent. So the promise is kept by the runtime: this
-- pause ends the child's run with state `paused` (never `completed` - the reply is not an answer), the record
-- keeps the resume prompt, and the node's own tick gives the SAME run back (`host.subagent('resume')`,
-- lua/core/completions.lua) once no deploy waits. The parent's `await` answers at once with the paused receipt
-- instead of blocking until the node is replaced, and its completion arrives, as it always does, when the resumed
-- run settles.
--
-- `opts` exists for the test (scripts/test-deploy-pause.lua) and for nothing else.
function M.child_boundary(self, request, opts)
  opts = opts or {}
  local now = opts.now or os.time()
  -- BOTH SIGNALS, unlike an operator's turn: a child is work, and work stops for a request that waits as well as
  -- for the launch sequence. There is no reader to finish a step for and nobody to be considerate of.
  local marker = M.waiting(now, opts)
  if not marker then return nil end
  self.deploy_pause = marker
  local text = M.say_child_pause(marker, now)
  -- The same record the turn writes, under the CHILD's session: the sentinel's status can then say the child
  -- paused rather than merely went away, and a reader can see which session let go for which request.
  if not opts.no_record then pcall(M.record_pause, marker, now, self.session_id, self.user) end
  local notes = opts.notes or function()
    local selfloop = dofile("lua/core/selfloop.lua")
    return selfloop.notes_append({ text = table.concat({
      "## Deploy pause (child run) " .. os.date("!%Y-%m-%dT%H:%M:%SZ"),
      "- paused after a step boundary for a node install (marker " .. tostring(marker.by or "upgrade.sh")
        .. ", target " .. tostring(marker.to or "unknown") .. ")",
      "- this run is given back after the swap by the runtime that started it, from this session",
      "- task: " .. tostring(request or ""):gsub("%s+", " "):sub(1, 400),
    }, "\n") }, { session_id = self.session_id, user_id = self.user })
  end
  pcall(notes)
  local resume = M.child_resume_prompt(request, marker)
  self.deploy_pause_resume = resume
  return { text = text, child = true, marker = marker, resume_prompt = resume }
end

-- What a child that paused says. The prefix is `deploy waiting: `/`deploy pending: ` like every other pause
-- sentence, because lua/core/deploy_pause.lua's `is_refusal` and the runner's own guard read that prefix to tell a
-- wait from a failure.
function M.say_child_pause(marker, now)
  now = tonumber(now) or os.time()
  local install = marker.source ~= "request" and marker.source ~= "claimed"
  local described
  if install then
    described = "the node is installing a new build (" .. tostring(marker.to or marker.commit or "a new commit") .. ")"
  else
    local module = request_reader()
    described = module and module.say(marker, now) or ("waiting for the install of " .. tostring(marker.to or "an unnamed commit"))
  end
  return "deploy " .. (install and "pending: " or "waiting: ") .. described
    .. "; this child run paused at its own step boundary, so the node can go idle and the install can start"
    .. "; nothing is lost - the runtime that started it gives the same run back after the swap, from its own"
    .. " session, and its result still reaches the parent that asked for it"
end

-- What the child is told when the runtime gives it back: the same run, continued - so it must re-establish the
-- machine's real state rather than believe its own last message, exactly as a resumed turn does.
function M.child_resume_prompt(request, marker)
  return table.concat({
    M.WAKE_MARK .. " This child run paused at its step boundary because the node was waiting for, or installing, a"
      .. " new build (" .. tostring(marker and (marker.to or marker.commit) or "a new commit") .. "), and the node is"
      .. " back. This is the SAME child run, continued - not a new task and not a fresh start: this session holds"
      .. " everything it had already done.",
    "Re-establish the real state from the machine first (files, `git status`, processes), then continue the task",
    "below and say plainly what had already been done before the pause.",
    "",
    tostring(request or ""):sub(1, 7000),
  }, "\n")
end

-- WHEN THE RESUME HAPPENS. A pause is a promise to continue when the INSTALL ends, not when the installer's
-- own idle BOUND runs out - and those are different numbers by a factor of a deploy. `resume_seconds` has to
-- guess before it knows (it arms one wake with a clock, because a paused turn is about to end), so the wake is
-- armed for `left + 30` where `left` comes from the marker's bound: upgrade.sh writes 1800s, and on 22/11 that
-- meant every worker paused by a four-minute deploy sat idle for another half hour - which the orchestrator
-- read as "the scheduled resume never fires" and fixed by hand (00:26Z). The honest moment is observable, so
-- it is read instead of guessed: the installer removes the marker on exit (upgrade.sh's trap), and the node's
-- own tick - not the paused process, which is gone under `wa chat --once` - makes those rows due the moment
-- the marker is no longer there. Whatever shape the paused run had, the resume is performed by the node.
--
-- The sentence a turn that did NOT start returns, or nil when nothing is waiting. One function, so the chat
-- refusal, the wake deferral and the run-time gate cannot say different things: the words are
-- lua/core/deploy_wait.lua's `refusal`, and this is only where they are found from.
function M.refuse(now, opts)
  local wait = M.waiting(now, opts)
  if not wait then return nil end
  local module = request_reader()
  local text = module and module.refusal and module.refusal(wait, now) or nil
  if not text then
    text = no_commit(wait.to) and "deploy_waiting: waiting for an install that is starting"
      or ("deploy_waiting: waiting for the install of " .. tostring(wait.to):sub(1, 12))
      .. ". This node starts no new turn while a build is waiting for it or being installed - a turn in"
      .. " flight is exactly what keeps the node from going idle - and this turn did not start. Nothing was"
      .. " lost: this is a wait, not a failure. "
      .. ((request_reader() and request_reader().RETRY) or "retry when idle")
  end
  return text, wait
end

-- A RUN WHOSE SESSION CLAIM IS BUSY WHILE A BUILD WAITS OR IS BEING INSTALLED (23/11).
--
-- MEASURED (avell, 23/11 ~14:2xZ): the pause ENDED the workers components-calls-cheap (d2d69ff3) and
-- release-linux-reads-the-receipt (0b8c9d78), and both ended rc=1 with
-- `run_resource_refused: {"error":"resource_busy", "key":"session:0b8c9d78-..."}` while the node held each
-- session after the pause. The harness's auto-continues hit that claim until they ran out, so a worker that had
-- paused to let the install happen was DEAD when it ended - the opposite of what the pause promised it.
--
-- The claim belongs to the turn the deploy paused, and the install is what ends it. So this is the same answer
-- the pre-run gate gives: a wait, not a failure. The caller decides what to do with it (nothing ran, so nothing
-- is lost and the same request runs again after the swap); it is here, in the one module that knows what
-- "a build is waiting" means, so no caller can invent a second spelling of it.
--
-- `opts` exists for the test (scripts/test-deploy-pause.lua) and for nothing else.
function M.claim_wait(claimed, now, opts)
  opts = opts or {}
  -- ONLY A BUSY CLAIM: every other refusal (`resource_store_failed`, a claim the host could not grant) is a
  -- different fact and stays the caller's failure. unknown is not yes, and a wrong claim is not a wait.
  if type(claimed) ~= "table" or claimed.error ~= "resource_busy" then return nil end
  local refused = M.refuse(now, opts)
  if not refused then return nil end
  return refused
end

-- THE ONE TEST FOR "the node refused this run because a build is waiting for it or being installed".
--
-- Both sentences start with the same two words spelled two ways: `deploy_waiting:` is lua/core/deploy_wait.lua's
-- (the pre-run gate, the scripted CLI's exit 2) and `deploy waiting:` is M.say_wait's (a turn that paused at its
-- own step). The CLI's exit code and the wake's deferral have to agree about which refusals are a WAIT, so the
-- test is here and both of them ask it - a second spelling of it is how the two would drift.
function M.is_refusal(text)
  if type(text) ~= "string" then return false end
  return text:match("^deploy[_ ]wait") ~= nil
end

-- WHERE THE SESSION SAID IT PAUSED, for the sentinel's own bound.
--
-- The node's `/health` says which sessions are BUSY; it cannot say which of them stopped on purpose, because a
-- paused turn has ended. The sentinel needs exactly that distinction: after its bound (3 minutes) it may pass
-- over holders that are already paused, and it must not pass over a holder that is still working. One small
-- file per session, written at the moment the pause is decided and named after the session, so two sessions
-- pausing at once never write the same file. The reader is `wa-sentinel status` and its dispatcher
-- (rust/wa-sentinel/src/main.rs), and both only trust a record at or after the request they are holding - a
-- record left by an earlier deploy says nothing about this one.
function M.paused_dir()
  local ok, paths = pcall(dofile, "lua/core/paths.lua")
  if not ok then return nil end
  return paths.data() .. "/" .. (request_reader() and request_reader().PAUSE_SUBDIR or "deploy-paused")
end

-- A PAUSE HAS TO BE COUNTABLE LATER. The per-session record above answers "is this holder paused", which is
-- the sentinel's question; it cannot answer "how many sessions did that install pause, and how long did each
-- wait", because a paused session and an abandoned one leave the same file and nothing removes it (measured
-- 24/11: eight records from one day, none cleaned). So the two moments a later reader needs are appended to
-- one small log beside them - one JSON row per event, never rewritten:
--
--   paused    at the moment the pause is decided: session, when, which request, which source, which target
--   released  when the install has ended and the node releases the resume (M.release_due): when the wait ended
--
-- Best effort on purpose. A log that cannot be written must never stop a pause or a resume: the pause is what
-- keeps the install inside its bound, and a file is not worth a turn (the same rule as telemetry's spool).
function M.log_path()
  local dir = M.paused_dir()
  if not dir then return nil end
  return dir .. "/pauses.jsonl"
end

-- opts.path / opts.append exist for the test that cannot touch this node's own data directory: a writer
-- handed in is the writer used, and every production caller passes none and gets host.append_file.
function M.note(event, session_id, fields, opts)
  if type(session_id) ~= "string" or session_id == "" then return nil end
  opts = opts or {}
  local path = opts.path or M.log_path()
  if not path then return nil end
  local append = opts.append or (type(host) == "table" and host.append_file or nil)
  if type(append) ~= "function" then return nil end
  local row = { at = os.time(), event = event, session = session_id }
  if type(fields) == "table" then for key, value in pairs(fields) do if value ~= nil then row[key] = value end end end
  local ok, encoded = pcall(json.encode, row)
  if not ok or type(encoded) ~= "string" then return nil end
  local wrote, answer = pcall(append, path, encoded .. "\n")
  if not wrote or answer ~= true then return nil end
  return path
end

function M.record_pause(marker, now, session_id, user, opts)
  opts = opts or {}
  -- THE INSTALLED RECORD AS IT STANDS WHEN THE PAUSE IS TAKEN (Fable 24/11): the release decides 'installed' by
  -- comparing this with the record it reads then, so the fact is written here rather than inferred later. The first
  -- version stored an `opts.build` and never wrote it into the file, so no release could ever say 'installed'.
  local identity = opts.installed
  if type(identity) ~= "table" then identity = M.installed_identity(opts) end
  if type(session_id) ~= "string" or session_id == "" then return nil end
  opts = opts or {}
  local dir = opts.dir or M.paused_dir()
  if not dir then return nil end
  local writer = opts.write or (type(host) == "table" and host.write_file or nil)
  if type(writer) ~= "function" then return nil end
  local safe = session_id:gsub("[^%w%-_]", "")
  if safe == "" then return nil end
  local path = dir .. "/" .. safe .. ".json"
  local ok = pcall(writer, path, json.encode({
    session = session_id,
    since = tonumber(now) or os.time(),
    -- A RECORD WITH NO COMMIT LEAVES "to" EMPTY (25/11, Fable): alive-first writes the deploy record before COMMIT is
    -- resolved, its commit reads "unknown", and that string used to land here - so pauses.jsonl said "to":"unknown"
    -- and every reader repeated it. An empty value is the honest one: the reader says an install is starting.
    to = no_commit(marker.to) and "" or tostring(marker.to),
    source = marker.source or "install",
    request = marker.id,
    by = tostring(user or marker.owner or ""),
    -- THE FACTS A RELEASE COMPARES (see M.installed_identity): the tree and the bytes the installed record named when
    -- this pause was taken. Absent when the record names neither - and absent is never read as 'installed'.
    installed_tree = type(identity) == "table" and identity.tree or nil,
    installed_commit = type(identity) == "table" and identity.commit or nil,
    -- The two facts the installed line names (25/11): the program the node ran when this pause was taken and the
    -- digest of its bytes, so the release can say what MOVED rather than only what the tree was.
    installed_program = type(identity) == "table" and identity.program or nil,
    installed_sha256 = type(identity) == "table" and identity.sha256 or nil,
  }))
  if ok then
    M.note("paused", session_id, {
      since = tonumber(now) or os.time(), to = marker.to, source = marker.source or "install",
      request = marker.id, by = tostring(user or marker.owner or ""),
    }, opts)
    return path
  end
  return nil
end

-- A RESUME THAT IS NOT PENDING IS A DEBT THE NODE PAYS (23/11).
--
-- MEASURED on avell, three times in one evening: session 603425eb paused for the install of 7e38abe9 at
-- 19:29:43Z and sat TWO HOURS; 66c0d5c1 paused at 20:19:38Z and sat the same; this mission's own session paused
-- at ~22:0xZ and was resumed by the orchestrator and no node. Each had scheduled its resume, the request it
-- paused for reached the sentinel's `done/`, and `wa session status` then answered `0 wakes pending`: the resume
-- row was cut by the very install it paused for and left `unknown` ("dispatch interrupted; not replayed"), which
-- is by design never replayed.
--
-- The debt is read from the ledger once nothing waits, and paid under FOUR rules, each of which was a defect
-- Fable found in the first version (23/11 ~22:35Z) and each of which is tested:
--
--   1. A WINDOW (M.RESUME_WINDOW_SECONDS, 6 h) on the row's own `created_at`, and only for a session that still
--      exists and is not parked. Without it the first tick after an install on EVERY node at G would wake every
--      session that ever lost a resume - paid model turns, days later, acting on stale requests. Rows older than
--      the window are retired ONCE by a migration that says how many it retired;
--   2. A CHAIN of at most M.RESUME_MAX_REARMS (2) re-arms per pause, counted on the row's own `attempts` and
--      spaced by a backoff. The re-armed wake is itself a resume row, so without the cap a session that can
--      never run (gone, provider down) is re-armed every tick for ever; after the cap the row is
--      `resume_abandoned`, its pause record says so, and the health line counts it;
--   3. AN OPERATOR'S CANCEL IS FINAL. `cancelled` is re-armed only when the NODE cancelled it - the run's own
--      'cancelled before execution' (lua/core/selfloop.lua, the dispatch cut before it started) - and never a
--      bare 'cancelled', which is what `wa wake cancel` and an escalation write (lua/core/selfloop.lua:612, :822).
--      Re-arming over a person's decision would override them, which no repair may do;
--   4. NOTHING IS RE-ARMED WHILE A BUILD WAITS OR INSTALLS: that is the phase the pause is for.

-- ONE LINE A PERSON SEES, NEVER A MODEL TURN (r7-add, Fable 24/11).
--
-- When the re-arm chain is spent the row becomes `resume_abandoned` and the pause record says
-- `abandoned: true` - but the person opening the session saw an ordinary thread and nothing else, so the
-- session simply stopped and nothing said so. This is the one visible line: read from the record when the
-- session is opened (`wa chat --continue` / `--resume` / `--session`, the TUI and the plain view alike),
-- printed before any prompt, and MARKED SHOWN in the same record so it is said once per abandoned pause.
-- It costs no provider call: it is a file read and a file write, and nothing here can reach the agent.
M.ABANDONED_TEXT = "this session was paused by an update and could not be resumed automatically; send any message to continue"

-- Returns the text once and nil afterwards; nil for a session that never paused, resumed normally, or is
-- still waiting. `opts.now` is only for a test; the record carries its own times.
function M.abandoned_notice(session_id, opts)
  if type(session_id) ~= "string" or session_id == "" then return nil end
  local dir = M.paused_dir()
  if not dir then return nil end
  if type(host) ~= "table" or type(host.read_file) ~= "function" or type(host.write_file) ~= "function" then
    return nil
  end
  local safe = session_id:gsub("[^%w%-_]", "")
  if safe == "" then return nil end
  local path = dir .. "/" .. safe .. ".json"
  local ok, body = pcall(host.read_file, path)
  if not ok or type(body) ~= "string" or body == "" then return nil end
  local decoded = json.decode(body)
  if type(decoded) ~= "table" or decoded.abandoned ~= true or decoded.abandoned_shown == true then return nil end
  decoded.abandoned_shown = true
  decoded.abandoned_shown_at = tonumber((opts or {}).now) or os.time()
  pcall(host.write_file, path, json.encode(decoded))
  return { session = session_id, text = M.ABANDONED_TEXT, abandoned_at = decoded.abandoned_at }
end

-- The count and the age of the oldest, for `wa status` and `wa health`: a session abandoned and never opened
-- is a debt nobody sees, and the number is what makes it visible without opening each one.
function M.abandoned_count(opts)
  opts = opts or {}
  local dir = M.paused_dir()
  if not dir then return { count = 0 } end
  local lister = opts.list or (type(host) == "table" and host.list_dir) or nil
  if type(lister) ~= "function" then return { count = 0 } end
  local ok, listing = pcall(lister, dir)
  if not ok then return { count = 0 } end
  -- `host.list_dir` answers a JSON text (`{entries:[...]}`), the same shape the sweep reads at :768.
  local entries = listing
  if type(entries) == "string" then
    local decoded = json.decode(entries)
    entries = type(decoded) == "table" and (decoded.entries or decoded) or nil
  elseif type(entries) == "table" then
    entries = entries.entries or entries
  end
  if type(entries) ~= "table" then return { count = 0 } end
  local count, oldest = 0, nil
  local now = tonumber(opts.now) or os.time()
  for _, entry in ipairs(entries) do
    local name = type(entry) == "string" and entry or (type(entry) == "table" and entry.name) or nil
    if name and name:match("%.json$") then
      -- A lister may answer bare names or paths; both have to read, so a path is not joined twice.
      local path = name:match("^/") and name or (dir .. "/" .. name)
      local read_ok, body = pcall(host.read_file, path)
      local rec = read_ok and type(body) == "string" and json.decode(body) or nil
      if type(rec) == "table" and rec.abandoned == true then
        count = count + 1
        local at = tonumber(rec.abandoned_at) or tonumber(rec.since)
        if at and (not oldest or at < oldest) then oldest = at end
      end
    end
  end
  return { count = count, oldest_age_seconds = oldest and math.max(0, now - oldest) or nil }
end

M.RESUME_WINDOW_SECONDS = 6 * 3600

-- HOW LONG A RESUME ROW MAY BE `dispatching` BEFORE IT COUNTS AS LOST (r5c, Fable, 24/11). 300 s, and it is this
-- module's own number: `selfloop.M.stale_seconds()` (1800 s) stays the bound for every OTHER wake, because at 1800 s
-- the operator's watchdog (~20 min) would beat the node to a lost dispatch. Named here, not hardcoded at the use site.
-- HOW LONG A RESUME ROW MAY BE `dispatching` BEFORE IT COUNTS AS LOST: 300 s, and it is deliberately SHORTER than
-- `selfloop.M.stale_seconds()` (1800 s, the bound reconcile uses for every other wake). The two answer different
-- questions: reconcile asks "was this dispatch interrupted?" for any row, while this asks "is the node going to resume
-- this paused session without the operator's watchdog?" - and the watchdog fires on a paused marker older than 15 min
-- plus its own 600 s, i.e. at 1500 s. A resume bound at or above that would make the watchdog, not the node, the thing
-- that resumes the session, which is exactly what this mission exists to prevent. Claim and messages still gate it:
-- a row whose turn is alive (claim held) or which has written anything is never reclaimed.
M.RESUME_DISPATCH_BOUND_SECONDS = 300

M.RESUME_MAX_REARMS = 2
M.RESUME_BACKOFF_SECONDS = 30
M.MIGRATION_MARKER = "resume-migration-1"

-- The lost rows this module is allowed to act on: `unknown` and `failed` always, and `cancelled` only when the
-- NODE cancelled the dispatch. The predicate is here, in one place, because the migration and the per-tick pass
-- must agree about which rows are debts.
local LOST_WHERE = "reason=? AND (status IN ('unknown','failed') OR (status='cancelled' AND last_error LIKE 'cancelled before execution%'))"

local function sweep_stamp_path()
  local ok, paths = pcall(dofile, "lua/core/paths.lua")
  if not ok then return nil end
  return paths.data() .. "/pause-sweep.last"
end

-- ROWS FROM THE HOST, WHATEVER SHAPE IT ANSWERS (r5d, 24/11). `host.sql_rows` answers JSON *text*; an injected fake
-- in a test answers a table. Requiring a table meant that on the live node EVERY lookup here read as failed - the
-- reclaim never ran - while the tests passed. The normalisation is one place, so no caller can half-read an answer.
local function rows_of(answer)
  if type(answer) == "table" then return answer end
  if type(answer) == "string" then
    local ok, decoded = pcall(json.decode, answer)
    if ok and type(decoded) == "table" then return decoded end
  end
  return nil
end

-- IS A RUN CLAIM HELD FOR THIS SESSION? ASKED OF THE STORE THAT HOLDS IT (r5d, 24/11).
--
-- The claims are NOT in the ledger: they are `<data>/resources/claims.sqlite` (`resources.rs:354-361`), and their
-- `boot` is the uuid `Store::open` mints, not `runtime_info().boot_id`. So neither a SQL select here nor a boot
-- comparison in this module can answer it; the store can, because `inventory_at` (resources.rs:281-321) computes
-- each claim's liveness itself: "held" (its own boot), "lease_released" (that process is gone), "unavailable",
-- "unverifiable".
--
-- Returns "held" | "free" | "unknown", and ONLY "free" may unblock a reclaim: no capability, a raise, a shape this
-- code does not know, or an unknown liveness all answer "unknown", which keeps the row.
local function claim_state_of(session, opts)
  opts = opts or {}
  if type(opts.claim_state) == "function" then return opts.claim_state(session) end
  if type(host) ~= "table" or type(host.resource) ~= "function" then return "unknown" end
  local asked, raw = pcall(host.resource, "list", "{}")
  if not asked or type(raw) ~= "string" then return "unknown" end
  local decoded_ok, decoded = pcall(json.decode, raw)
  if not decoded_ok or type(decoded) ~= "table" or type(decoded.claims) ~= "table" then return "unknown" end
  local key = "session:" .. tostring(session or "")
  for _, entry in ipairs(decoded.claims) do
    if tostring(entry.key or "") == key then
      local liveness = tostring(entry.liveness or "")
      if liveness == "lease_released" then return "free" end
      if liveness == "held" or liveness == "held_or_unavailable" then return "held" end
      return "unknown"
    end
  end
  return "free"
end

-- The same answer, for a caller that is not a resume sweep: `lua/core/selfloop.lua` asks it before a wake spends a
-- turn (r7c, 24/11) - a wake whose session another run is working must defer, not queue a node-thread behind a
-- person's turn. One implementation, asked of the store that holds the claim (the r5d rule), so the sweep and the
-- wake can never disagree about who is running a session.
M.claim_state = function(session, opts) return claim_state_of(session, opts or {}) end

local function marker_path()
  local ok, paths = pcall(dofile, "lua/core/paths.lua")
  if not ok then return nil end
  return paths.data() .. "/" .. M.MIGRATION_MARKER
end

local function migrated(opts)
  if type(opts.migrated) == "function" then return opts.migrated() end
  local path = marker_path()
  if not path then return true end -- no path: nothing to migrate against, and never migrate twice-blind
  local reader = host and host.read_file
  if type(reader) ~= "function" then return true end
  local ok, text = pcall(reader, path)
  return ok and type(text) == "string" and text ~= ""
end

local function record_migrated(opts, count)
  if type(opts.migrate) == "function" then return opts.migrate(count) end
  local path = marker_path()
  if not path then return end
  local writer = host and host.write_file
  if type(writer) ~= "function" then return end
  pcall(writer, path, json.encode({ at = os.time(), retired = count }))
end

-- Every pause record the node owes, abandoned ones included, for the health line's `abandoned: n`.
function M.mark_abandoned(session, reason, opts)
  opts = opts or {}
  local dir = M.paused_dir()
  if not dir then return nil end
  local reader = opts.read_file or (host and host.read_file)
  local writer = opts.write_file or (host and host.write_file)
  if type(reader) ~= "function" or type(writer) ~= "function" then return nil end
  local safe = tostring(session or ""):gsub("[^%w%-_]", "")
  if safe == "" then return nil end
  local path = dir .. "/" .. safe .. ".json"
  local ok, text = pcall(reader, path)
  local record = {}
  if ok and type(text) == "string" then
    local decoded_ok, decoded = pcall(json.decode, text)
    if decoded_ok and type(decoded) == "table" then record = decoded end
  end
  record.session = session
  record.abandoned = true
  record.abandoned_reason = tostring(reason or ""):sub(1, 300)
  record.abandoned_at = os.time()
  pcall(writer, path, json.encode(record))
  return path
end

-- `opts` exists for the test (scripts/test-deploy-pause.lua): exec, query, schedule, the session check, the
-- migration marker and the clock are injected; a real caller passes nothing and gets the host's ledger,
-- selfloop's scheduler and os.time().
-- THE INVARIANT ENFORCED HERE, IN THIS ORDER (r5d, 24/11): every resume row reaches a terminal state inside the
-- window. One function, one set of facts, and every lookup is pcall'ed: a lookup that fails or cannot be made
-- KEEPS the row (a duplicate resume turn is the expensive direction).
function M.ensure_resumes(now, opts)
  opts = opts or {}
  now = tonumber(now) or os.time()
  -- THE HOST TAKES ITS PARAMS AS JSON TEXT, a test seam takes a table (r5e, 24/11). memory.lua and selfloop.lua wrap
  -- `host.sql_exec`/`host.sql_rows` with json.encode for exactly this reason; this module passed a Lua table straight
  -- to the host, so its statements carried no bound values and matched nothing - the reclaim computed every fact
  -- right and then wrote nothing (measured: stale=1, seen=0, claims=[], `reclaimed=0`).
  local raw_exec = opts.exec or host.sql_exec
  local raw_query = opts.query or host.sql_rows
  if type(raw_exec) ~= "function" or type(raw_query) ~= "function" then
    return { error = "no_ledger", rearmed = 0 }
  end
  -- How many rows a statement CHANGED, from either shape of answer (the host answers JSON text).
  local function changes_of(answer)
    if type(answer) == "table" then return tonumber(answer.changes) or 0 end
    if type(answer) == "string" then
      local ok, decoded = pcall(json.decode, answer)
      if ok and type(decoded) == "table" then return tonumber(decoded.changes) or 0 end
    end
    return 0
  end
  -- THE HOST TAKES ITS PARAMS AS JSON TEXT; A SEAM TAKES A TABLE (r5g, 24/11). The contract is decided by WHICH
  -- function is used, not by comparing function values: a host function is a fresh closure on every access, so
  -- `fn == host.sql_rows` was never true, `encode_for` handed the host a Lua table, and EVERY statement in this
  -- module ran with its WHERE values unbound - `reason=?` matched nothing, `COUNT(*) ... created_at>=?` counted 0
  -- (so a running turn looked quiet), and the reclaim's UPDATE carried no id. Measured with the probe: the same
  -- statement standalone returned the row, inside the call it returned none.
  local exec = function(statement, params)
    if opts.exec then return raw_exec(statement, params) end
    return raw_exec(statement, json.encode(params or {}))
  end
  local query = function(statement, params)
    if opts.query then return raw_query(statement, params) end
    return raw_query(statement, json.encode(params or {}))
  end
  local cutoff = now - M.RESUME_WINDOW_SECONDS

  -- 1. THE ONE-TIME MIGRATION: rows older than the window are retired, and it says how many.
  local migration = 0
  if not migrated(opts) then
    local retired = exec([[UPDATE self_wakes SET status='superseded', last_error='superseded: too old to resume',
      updated_at=? WHERE ]] .. LOST_WHERE .. [[ AND created_at<?]], { now, M.RESUME_REASON, cutoff })
    migration = changes_of(retired)
    record_migrated(opts, migration)
    if type(host) == "table" and type(host.log) == "function" then
      pcall(host.log, string.format(
        "deploy pause: migration: %d lost resume row(s) older than %ds marked superseded (too old to resume)",
        migration, M.RESUME_WINDOW_SECONDS))
    end
  end

  -- 2. A `dispatching` ROW THAT NOTHING HAPPENED TO IS LOST, at this module's own 300 s bound.
  --
  -- A resume row leaves `dispatching` at the END of its turn, not at the start (`selfloop.lua:1200`/`:1509` claim it
  -- before the turn; `:1214`/`:1355` finish it after), so age is a filter and never the evidence. Three facts, and
  -- only one answer may unblock a reclaim:
  --   * the RUN CLAIM, asked of the store that holds it - `host.resource("list")`, whose `inventory_at`
  --     (rust/wa-capabilities/src/resources.rs:281-321) computes liveness itself: "held" (the store's own boot),
  --     "lease_released" (that process is gone), "held_or_unavailable", "unverifiable". The claims are NOT in the
  --     ledger (they are `<data>/resources/claims.sqlite`), and their `boot` is the uuid Store::open mints, not
  --     `runtime_info().boot_id` - two mistakes measured on the live node on 24/11; asking the store answers both;
  --   * ZERO messages for the session at or after the row's `updated_at`;
  --   * both lookups must ANSWER: a raise, a missing capability, an unknown shape or an unknown liveness keeps the row.
  local bound = tonumber(opts.stale_seconds) or M.RESUME_DISPATCH_BOUND_SECONDS
  local reclaimed = 0
  local stale_ok, stale_answer = pcall(query, [[SELECT id, session_id, updated_at FROM self_wakes
    WHERE reason=? AND status='dispatching' AND updated_at<?]], { M.RESUME_REASON, now - bound })
  local stale_rows = stale_ok and rows_of(stale_answer) or nil
  if type(stale_rows) == "table" then
    do
      local seen, dbg = pcall(host.getenv, "WA_PAUSE_DEBUG")
      if seen and type(dbg) == "string" and dbg ~= "" then
        local encoded_ok, encoded = pcall(json.encode, stale_rows)
        pcall(host.log, string.format("debug stale: ok=%s n=%s bound=%s now=%s threshold=%s params=%s rows=%s",
          tostring(stale_ok), tostring(#stale_rows), tostring(bound), tostring(now),
          tostring(now - bound), json.encode({ M.RESUME_REASON, now - bound }),
          encoded_ok and encoded:sub(1, 200) or tostring(stale_answer)))
      end
    end
    for _, row in ipairs(stale_rows) do
      local session = tostring(row.session_id or "")
      local dispatched_at = tonumber(row.updated_at) or 0
      if session ~= "" then
        local answered, state = pcall(claim_state_of, session, opts)
        if not answered or type(state) ~= "string" then state = "unknown" end
        local seen_ok, seen_answer = pcall(query,
          [[SELECT COUNT(*) AS n FROM messages WHERE session_id=? AND created_at>=?]], { session, dispatched_at })
        local seen = seen_ok and rows_of(seen_answer) or nil
        local quiet_known = type(seen) == "table" and type(seen[1]) == "table"
        local quiet = quiet_known and (tonumber(seen[1].n) or 0) == 0
        do
          local seen, dbg = pcall(host.getenv, "WA_PAUSE_DEBUG")
          if seen and type(dbg) == "string" and dbg ~= "" then
            pcall(host.log, string.format("debug loop: row=%s state=%s quiet=%s known=%s seen=%s dispatched_at=%s now=%s",
              tostring(row.id), tostring(state), tostring(quiet), tostring(quiet_known),
              tostring(seen and "?"), tostring(dispatched_at), tostring(now)))
          end
        end
        if state == "free" and quiet_known and quiet then
          local changed = exec([[UPDATE self_wakes SET status='unknown',
            last_error='dispatch interrupted; not replayed', updated_at=? WHERE id=? AND status='dispatching']],
            { now, row.id })
          reclaimed = reclaimed + changes_of(changed)
        end
      end
    end
  end

  -- 3. A `pending` ROW OVERDUE PAST THE WINDOW CAN NEVER FIRE (the 22/11 row): retired, not re-stamped for ever.
  -- It runs BEFORE the waiting gate, because a deploy that never ends must not hold a dead row hostage.
  pcall(exec, [[UPDATE self_wakes SET status='superseded', due_at=NULL, last_error='superseded: too old to fire',
    updated_at=? WHERE reason=? AND status='pending' AND created_at<?]], { now, M.RESUME_REASON, cutoff })

  if M.waiting(now, opts) then
    return { waiting = true, rearmed = 0, migration = migration, reclaimed = reclaimed }
  end

  -- 4. A LOST ROW INSIDE THE WINDOW IS RE-ARMED under the chain rule; outside it, the migration has retired it.
  local lost = query([[SELECT id, session_id, owner, resume_chain, run_id FROM self_wakes WHERE ]] .. LOST_WHERE
    .. [[ AND created_at>=?]], { M.RESUME_REASON, cutoff })
  lost = rows_of(lost) or {}
  -- THE PROBE (24/11): the query, its ENCODED params and the raw answer, from inside the call.
  do
    local seen, dbg = pcall(host.getenv, "WA_PAUSE_DEBUG")
    if seen and type(dbg) == "string" and dbg ~= "" then
      local params = json.encode({ M.RESUME_REASON, cutoff })
      local encoded_ok, encoded = pcall(json.encode, lost)
      local all_ok, all = pcall(json.encode, host.sql_rows([[SELECT id, status, reason, created_at FROM self_wakes]], json.encode({})))
      all = all_ok and all or tostring(all)
      pcall(host.log, string.format("debug lost: n=%s raw=%s params=%s now=%s ALL=%s",
        tostring(#(rows_of(lost) or {})), encoded_ok and encoded:sub(1, 200) or tostring(encoded),
        params, tostring(now), tostring(all):sub(1, 400)))
    end
  end
  local schedule = opts.schedule
  if type(schedule) ~= "function" then
    schedule = function(args, session, user)
      return dofile("lua/core/selfloop.lua").schedule(args, { session_id = session, user_id = user })
    end
  end
  local exists = opts.session_exists
  if type(exists) ~= "function" then
    exists = function(session)
      local loaded, row = pcall(function() return dofile("lua/core/memory.lua").session(session) end)
      if not loaded then return nil end
      return type(row) == "table"
    end
  end
  local rearmed, abandoned = 0, 0
  -- A DIAGNOSTIC THE NEXT PROBE USES (24/11): `WA_PAUSE_DEBUG=1` prints how many rows the re-arm pass sees and the
  -- two bounds. MEASURED with it in scripts/test-selfloop-pause.lua's live-shaped case: `lost=0` there, while the same
  -- statement run standalone against the same ledger returns the row - so the remaining defect is in what this call
  -- passes to the query (or what it sees at that instant), not in the SQL, the window or the row. Off by default.
  if type(host) == "table" and type(host.getenv) == "function" then
    local seen, dbg = pcall(host.getenv, "WA_PAUSE_DEBUG")
    if seen and type(dbg) == "string" and dbg ~= "" then
      pcall(host.log, string.format("debug ensure_resumes: lost=%d cutoff=%s now=%s reason=%s",
        #lost, tostring(cutoff), tostring(now), tostring(M.RESUME_REASON)))
    end
  end
  for _, row in ipairs(lost) do
    local session = tostring(row.session_id or "")
    local alive = exists(session)
    if session ~= "" and alive == true then
      local parked = query("SELECT session_id FROM self_wake_pauses WHERE session_id=? LIMIT 1", { session })
      parked = rows_of(parked) or {}
      local live = query([[SELECT id FROM self_wakes WHERE session_id=? AND reason=?
        AND status IN ('pending','dispatching') LIMIT 1]], { session, M.RESUME_REASON })
      live = rows_of(live) or {}
      if type(host) == "table" and type(host.getenv) == "function" then
        local dbg = pcall(host.getenv, "WA_PAUSE_DEBUG")
        if dbg then
          local shown = ""
          for _, entry in ipairs(live) do shown = shown .. tostring(entry.id) .. "," end
          pcall(host.log, string.format("debug ensure_resumes: session=%s alive=%s parked=%d live=%d [%s] chain=%s window=%s",
            tostring(session), tostring(alive), #parked, #live, shown, tostring(row.resume_chain), tostring(tonumber(row.created_at))))
        end
      end
      -- A RESUME WHOSE RUN IS QUEUED OR RUNNING IS LIVE, NOT LOST (r8a, Fable 24/11). MEASURED live: runs 1350,
      -- 1351 and 1352 of session 587c16b6 sat QUEUED on node-thread 2 while the reclaim re-armed a duplicate that
      -- queued BEHIND - two more paid turns for one pause. `run_id` on the row says which run it became (written by
      -- selfloop's dispatch), and host.run_state says whether that run is still queued or running; no clock is
      -- involved, and a genuine loss (unknown) is still repaired below. (8) also holds: a session whose OWN run is
      -- running holds its claim, and claim_state reports that, so it is live too.
      local live_run = nil
      local ask_state = opts.run_state or (type(host) == "table" and host.run_state) or nil
      if row.run_id ~= nil and type(ask_state) == "function" then
        local asked, answer = pcall(ask_state, tonumber(row.run_id))
        if asked and type(answer) == "string" then
          local ok_state, decoded = pcall(json.decode, answer)
          local state = ok_state and type(decoded) == "table" and tostring(decoded.state) or "unknown"
          if type(answer) == "string" and (answer == "running" or answer == "queued") then state = answer end
          if state == "queued" or state == "running" then live_run = state end
        end
      end
      local held_by_own_run = false
      if live_run == nil then
        local asked, state = pcall(function() return M.claim_state(session, opts) end)
        held_by_own_run = asked and state == "held"
      end
      if #parked == 0 and #live == 0 and live_run == nil and not held_by_own_run then
        local chain = (tonumber(row.resume_chain) or 0) + 1
        if chain > M.RESUME_MAX_REARMS then
          pcall(exec, [[UPDATE self_wakes SET status='resume_abandoned', last_error=?, updated_at=? WHERE id=?]],
            { string.format("resume_abandoned: %d re-arm(s) and no turn", chain - 1), now, row.id })
          pcall(M.mark_abandoned, session, "the resume could not run after " .. tostring(chain - 1) .. " re-arm(s)", opts)
          if type(host) == "table" and type(host.log) == "function" then
            pcall(host.log, string.format(
              "deploy pause: ABANDONED the resume of session %s after %d re-arm(s) (wake %s); the pause record says so",
              session, chain - 1, tostring(row.id)))
          end
          abandoned = abandoned + 1
        else
          local armed = schedule({
            in_seconds = M.RESUME_BACKOFF_SECONDS * chain,
            reason = M.RESUME_REASON,
            prompt = M.resume_prompt(),
          }, session, tostring(row.owner or "master"))
          local wake = type(armed) == "table" and armed.wake or nil
          if wake and wake.id then
            pcall(exec, "UPDATE self_wakes SET resume_chain=? WHERE id=?", { chain, wake.id })
            pcall(exec, [[UPDATE self_wakes SET status='superseded', last_error=?, updated_at=? WHERE id=?]],
              { "a newer resume was armed: " .. tostring(wake.id), now, row.id })
            rearmed = rearmed + 1
            pcall(M.say_rearmed, session, row.id, wake.id)
          end
        end
      end
    end
  end
  return { rearmed = rearmed, abandoned = abandoned, migration = migration, reclaimed = reclaimed }
end

-- Said once, on the log an operator reads, every time a lost resume is re-armed. Cheap on purpose: the fact is
-- rare (twice in one evening, 23/11) and it is the only trace a re-arm leaves besides its ledger row.
function M.sweep_records(now, opts)
  opts = opts or {}
  now = tonumber(now) or os.time()
  local dir = M.paused_dir()
  if not dir then return 0 end
  local listing = opts.list or (host and host.list_dir)
  if type(listing) ~= "function" then return 0 end
  local ok, raw = pcall(listing, dir)
  if not ok or type(raw) ~= "string" then return 0 end
  local decoded_ok, decoded = pcall(json.decode, raw)
  if not decoded_ok or type(decoded) ~= "table" then return 0 end
  -- THREE ANSWERS, because two were not enough (24/11, Fable's review of r4): true = live, false = POSITIVELY gone,
  -- nil = the lookup itself failed (a locked ledger, a module error). A failed lookup is not a fact, and a record is
  -- only deleted on a fact.
  local exists = opts.session_exists
  if type(exists) ~= "function" then
    exists = function(session)
      local loaded, row = pcall(function() return dofile("lua/core/memory.lua").session(session) end)
      if not loaded then return nil end
      return type(row) == "table"
    end
  end
  -- THE CAPABILITY THAT EXISTS (r5, 24/11). This asked for `host.delete_file`, which the host does not have (the
  -- name is `host.remove_file`, rust/wa-capabilities/src/host.rs:1690), so `remover` was nil on every live tick and
  -- the sweep silently closed nothing, for nine minutes and 39 stale records. A sweep that cannot remove is a
  -- fact an operator must read once, not a silent 0.
  local remover = opts.remove or (host and host.remove_file)
  if type(remover) ~= "function" then
    if type(host) == "table" and type(host.log) == "function" then
      pcall(host.log, "deploy pause: the sweep has no host.remove_file, so no pause record can be closed")
    end
    return 0
  end
  local closed = 0
  for _, entry in ipairs(decoded.entries or {}) do
    local name = tostring(entry.name or "")
    if name:sub(-5) == ".json" then
      local path = dir .. "/" .. name
      local reader = opts.read_file or (host and host.read_file)
      local record = nil
      if type(reader) == "function" then
        local read_ok, text = pcall(reader, path)
        if read_ok and type(text) == "string" then
          local parsed_ok, parsed = pcall(json.decode, text)
          if parsed_ok and type(parsed) == "table" then record = parsed end
        end
      end
      local since = tonumber(record and record.since) or 0
      local session = tostring((record and record.session) or name:sub(1, -6))
      -- A RECORD IS CLOSED ONLY ON A POSITIVE FACT (24/11, Fable's review of r4):
      --   * dated and older than the window: closed;
      --   * undated or unreadable (a record caught mid-write): judged by the FILE's own age, so a young one is kept;
      --   * its session is provably gone: closed. A lookup that raised is not a fact and keeps the record.
      local by_age
      if since > 0 then
        by_age = (now - since) > M.RESUME_WINDOW_SECONDS
      else
        local modified = tonumber(entry.modified) or 0
        by_age = modified > 0 and ((now - modified) > M.RESUME_WINDOW_SECONDS) or false
      end
      -- A RECORD THAT CANNOT BE DATED IS JUDGED ONLY BY ITS FILE (24/11, Fable's rule): with no `since` there is no
      -- session to be sure of either - the name may belong to a file caught mid-write - so "gone" may not close it.
      local looked, verdict = pcall(exists, session)
      local gone = since > 0 and looked and verdict == false
      if (by_age or gone) and type(remover) == "function" then
        if pcall(remover, path) then closed = closed + 1 end
      end
    end
  end
  -- A SWEEP THAT RAN MUST BE VISIBLE (r5, Fable's Q1): `closed 0` and `never ran` were the same output for nine
  -- minutes on the live node. One line a day even when it closes nothing, so `/health`'s counts and the log can be
  -- compared with a fact.
  local day = math.floor(now / 86400)
  local stamp_reader = opts.read_file or (host and host.read_file)
  local stamp_writer = opts.write_file or (host and host.write_file)
  local last_day = opts.last_sweep_day
  if last_day == nil and type(stamp_reader) == "function" then
    local ok, text = pcall(stamp_reader, sweep_stamp_path())
    last_day = ok and tonumber(text) or nil
  end
  if tonumber(last_day) ~= day and type(stamp_writer) == "function" then
    pcall(stamp_writer, sweep_stamp_path(), tostring(day))
    if type(host) == "table" and type(host.log) == "function" then
      pcall(host.log, string.format("deploy pause: sweep ran: %d record(s) seen, %d closed", #(decoded.entries or {}), closed))
    end
  end
  if closed > 0 and type(host) == "table" and type(host.log) == "function" then
    pcall(host.log, string.format(
      "deploy pause: closed %d pause record(s) that can never be resumed (older than %ds, or their session is gone)",
      closed, M.RESUME_WINDOW_SECONDS))
  end
  return closed
end

-- Said once, on the log an operator reads, every time a lost resume is re-armed. Cheap on purpose: the fact is
-- rare (twice in one evening, 23/11) and it is the only trace a re-arm leaves besides its ledger row.
function M.say_rearmed(session, lost_id, new_id)
  if type(host) ~= "table" or type(host.log) ~= "function" then return end
  pcall(host.log, string.format(
    "deploy pause: re-armed the LOST resume of session %s (wake %s had no outcome, new wake %s)",
    tostring(session), tostring(lost_id), tostring(new_id)))
end

-- What the re-armed resume says. A NEW sentence (it goes to a model, so it is listed for approval): the session's
-- own checkpoint is where the request it was doing is kept, and this wake carries no request text of its own.
function M.resume_prompt()
  return table.concat({
    M.WAKE_MARK .. " The deploy this session paused for is OVER, and the resume that was armed for it was lost",
    "(a dispatch cut by the install it was waiting for). Nothing was replayed and nothing was cut mid-call.",
    "Re-establish the real state from the machine first (files, `git status`, processes, and this session's own",
    'notes checkpoint under "Deploy pause"), then continue the request you were already working on and say',
    "plainly what had already been done before the pause.",
  }, "\n")
end

-- Returns how many rows it made due now. `opts.read` and `opts.query`/`opts.exec` are injected by the test
-- (scripts/test-deploy-resume.lua); a real caller passes nothing and gets the host's own file and ledger.
function M.release_due(now, opts)
  opts = opts or {}
  now = tonumber(now) or os.time()
  local exec = opts.exec
  local query = opts.query
  if type(exec) ~= "function" or type(query) ~= "function" then return 0 end
  -- Still installing OR still only waiting: the schedule keeps its own time. A marker past its bound is NOT a
  -- live install (the reader ignores it, and a crashed installer must not hold a session for ever), so it
  -- releases too. A waiting REQUEST counts here as well (22/11): releasing a paused session's resume while
  -- the deploy has not even started is what let a turn run again, keep the node busy, and starve the install
  -- for half an hour. The request is in the box until the swap is done, so its absence is the end.
  if M.waiting(now, opts) then return 0 end
  -- EVERY PENDING RESUME, DUE OR NOT (r8c 21:15Z, measured by scripts/test-deploy-alive-hold.sh): the release used to
  -- look only at rows whose `due_at` was still in the future, so a pause whose 60 s poll came due DURING a long compile
  -- was dispatched after the install ended by the ordinary due path - with the pause-time words ("the node is
  -- installing a new build") and none of the release's line. The release is "nothing waits any more": it stamps every
  -- pending resume of the session, due or not, and makes it due now.
  local waiting = query([[SELECT id, session_id FROM self_wakes WHERE status='pending' AND reason=? LIMIT 8]],
    { M.RESUME_REASON })
  if type(waiting) ~= "table" or #waiting == 0 then return 0 end
  -- A HELD SESSION IS NOT WAITING FOR THIS INSTALL (Fable 24/11). `self_wake_pauses` holds a session for a reason of
  -- its own - a park (a mission stopped on purpose, 22/11) or an interrupt - and the node's tick dispatches none of
  -- its rows. A release must therefore neither supersede those rows nor make them due: a parked session's resume
  -- fires once, after ITS release, which is the whole promise session_park makes. Read by the same statement the
  -- tick reads, so the two cannot disagree about which sessions are held.
  local held = {}
  for _, row in ipairs(query("SELECT session_id FROM self_wake_pauses", {}) or {}) do
    if type(row) == "table" and tostring(row.session_id or "") ~= "" then held[tostring(row.session_id)] = true end
  end
  local function is_held(session) return session ~= "" and held[session] == true end

  -- ONE RESUME ROW PER SESSION - PER SESSION, NOT PER TABLE (Fable 24/11, the blocker).
  --
  -- MEASURED in review of 9a7edd49: this statement's first version kept the earliest pending resume in the WHOLE
  -- TABLE (`... LIMIT 1` with no session in it), so on a node with eight paused sessions SEVEN lost their only
  -- resume at the first release - and the rows of PARKED sessions, which were not waiting for this install at all,
  -- were superseded with them - all of it inside a pcall, so nothing said a word. The rule is one row per SESSION
  -- inside the queue a release is about: each session keeps its own oldest pending resume (the row released below),
  -- every other row of THAT session is superseded, and a held session is not touched. The statement stays under a
  -- pcall - an install must not fail because a queue could not be tidied - but a failure is now SAID on the log and
  -- the release below still runs: a released row is better than none, and silence is not a choice this tree makes.
  local collapsed, collapse_error = pcall(exec, [[UPDATE self_wakes SET status='superseded',
      last_error='superseded: one resume row per paused session', updated_at=?
    WHERE status='pending' AND reason=?
      AND session_id IS NOT NULL AND session_id<>''
      AND session_id NOT IN (SELECT session_id FROM self_wake_pauses)
      AND id NOT IN (
        SELECT w.id FROM self_wakes w
        WHERE w.status='pending' AND w.reason=?
          AND w.id = (SELECT x.id FROM self_wakes x
            WHERE x.status='pending' AND x.reason=? AND x.session_id=w.session_id
            ORDER BY x.due_at, x.created_at, x.id LIMIT 1))]],
    { now, M.RESUME_REASON, M.RESUME_REASON, M.RESUME_REASON })
  if not collapsed and type(host) == "table" and type(host.log) == "function" then
    pcall(host.log, "deploy pause: the per-session resume collapse FAILED (the release still runs): "
      .. tostring(collapse_error))
  end
  -- A RELEASE IS ONE RESUME TURN PER SESSION, AND IT SAYS WHAT THE PAUSE WAITED FOR (r8c 1). The marker this
  -- node read is passed in (`opts.released_marker`): the tick knows whether it saw an expired marker or none at
  -- all, and the line it stamps is the machine's own statement - "the update did not happen" - not a silence a
  -- model would have to fill in. `prompt` is prepended, so the continuation the model was already given stays
  -- below it, exactly as written when the pause was taken.
  -- WHICH LINE IS A FACT, NOT A GUESS (Fable 24/11, the blocker): this same function releases after a REAL swap
  -- ("deploy ended: resumed now"), so prepending "nothing was installed" to every row told every resumed worker the
  -- opposite of what had just happened. The line is decided PER SESSION from two facts: the build recorded when
  -- that session's pause was taken, and the build this node runs now. A different build is the swap and names both;
  -- the same build (or none recorded) is the did-not-happen text Fable approved.
  -- THE TWO RECORDS, both read through the one installed-record reader: what this session's pause recorded and what
  -- the install directory says now. `install_moved` is true only for two records that disagree; nil (cannot tell) is
  -- never read as installed.
  local now_identity = M.installed_identity(opts)
  -- THE STAMP IS ONCE PER RELEASE, BECAUSE THE ROW'S OWN PROMPT IS THE MARK (Fable 24/11, the blocker).
  --
  -- MEASURED in review of 6ae677dd: taking the `due_at > now` filter off made EVERY pending resume selectable, and
  -- `release_due` runs on every tick (2 s). A released row that stays pending - its session's lane busy with a kept
  -- message, the plan's limit, anything - was therefore stamped again every tick: a 10-minute busy lane is ~300
  -- copies of the line, ~100 KB of prompt, a paid turn on that, and a "released" log line per tick.
  --
  -- The mark is the first line of `prompt`: the release PREPENDS its line ([deploy] installed / [deploy] the update did
  -- not happen / [deploy] the pause ended - all of them start with `[deploy] `), and a later pause of the same session
  -- REWRITES the prompt through `selfloop.schedule` ("SET status='pending', prompt=?..."), which is what clears the
  -- mark for the next cycle - the same write that re-arms the row. `last_error` was NOT used: the dispatcher writes
  -- it on a pending row every time it defers (`lua/core/selfloop.lua:1594`, :1654, :1826, :1976), so the mark would be
  -- erased by a refusal and the line stamped twice. No new column: the store's grant is read/write on this table's
  -- rows, not DDL.
  local released = query([[SELECT id, session_id FROM self_wakes WHERE status='pending' AND reason=?
    AND substr(coalesce(prompt,''),1,9)<>'[deploy] '
    ORDER BY due_at, created_at]], { M.RESUME_REASON })
  local changes = 0
  for _, row in ipairs(type(released) == "table" and released or {}) do
    local session = tostring(row.session_id or "")
    -- A held session's row is neither released nor stamped: its own release decides when it fires.
    if not is_held(session) then
      local was_identity = M.paused_identity(session, opts)
      -- THREE ANSWERS, NEVER TWO (Fable 24/11): moved is true (the record moved: an install), false (both identities
      -- known and equal: the update did not happen), or nil (one side missing: UNKNOWN, and it says so instead of
      -- claiming the did-not-happen that would be a lie after a real install).
      local moved = M.install_moved(was_identity, now_identity)
      local text
      if moved == true then
        text = M.installed_text(was_identity, now_identity)
      elseif moved == false then
        text = M.not_happened_text(opts.released_marker or M.marker_on_disk(opts), now)
      else
        text = M.unknown_text(now_identity)
      end
      local changed = exec([[UPDATE self_wakes SET due_at=?, updated_at=?, last_error='deploy ended: resumed now',
        prompt = ? || char(10) || char(10) || prompt
        WHERE id=? AND status='pending']], { now, now, text, tostring(row.id) })
      local stamped = tonumber(type(changed) == "table" and changed.changes or 0) or 0
      changes = changes + stamped
      -- The other half of the pause log (M.note): the wait this session paid ends HERE, and here is once per
      -- release - a row already stamped is not selected above, so a busy lane writes no second line.
      if stamped > 0 then M.note("released", session, { wake = row.id, at = now }) end
    end
  end
  return changes
end


return M
