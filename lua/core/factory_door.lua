-- THE FACTORY'S THREE DOORS: wa factory land | release | deploy, and wa factory next (Victor 07/12).
--
-- WHY (measured 07/12, one session, one change): a top-level session took a redraw fix from a branch to this node
-- by hand through five commands that each owned a piece of the answer - landing-queue.mjs prove, lane-owner.mjs
-- request, queue.mjs approve, the release cut, wa-sentinel request deploy - and stumbled at each seam: it asked the
-- operator for a lease it could grant itself, requested a deploy of a commit that had no release, started a proof
-- that deleted a running cut's build directory, and followed its own deploy from the turn that was holding it.
-- Nothing was missing but the order, and the order lived in notes.
--
-- WHAT A DOOR IS. One command per stage that READS where that stage stands, does the ONE step that is due by
-- calling the owner that already does it, and answers in one shape:
--
--     wa factory <door> ...
--     state: <one word or phrase>
--       <the facts it read, one per line>
--     next: <the one command to run next>   # <when, and what it costs>
--
-- It never waits: a step that takes minutes is started (or found running) and the door returns. Asking again is
-- the way to follow, and asking again starts nothing twice. The last line is always "next:", addressed to whoever
-- ran the door - "next: none - <fact>" when the stage is done.
--
-- WHAT IT IS NOT (law 17). A second implementation of anything. The proof is landing-queue.mjs prove; who may
-- ask the lane is lane-lease.mjs authority; which session is asking is lane-guard.mjs callerSession; a release is
-- wa factory release; "is this commit installable" is scripts/lib/deploy-target.sh; the install is the sentinel's. The
-- doors hold the ORDER, and nothing else.
local M = {}

local json = dofile("lua/vendor/json.lua")

local function trim(value) return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function q(value) return "'" .. tostring(value or ""):gsub("'", "'\\''") .. "'" end
local function short(sha) return tostring(sha or ""):sub(1, 12) end

-- Every command the doors run goes through the factory's own runner seam (lua/core/factory.lua M.run), so a row
-- replaces one function and no door touches a real queue, lane or sentinel.
local function sh(F, command, cwd)
  local r = F.run(command, cwd) or {}
  return tonumber(r.code) or 125, trim(r.stdout), trim(r.stderr)
end

local function decode(text)
  local ok, value = pcall(json.decode, tostring(text or ""))
  if ok then return value end
  return nil
end

local function lines_of(text, limit)
  local out = {}
  for line in tostring(text or ""):gmatch("[^\r\n]+") do
    if trim(line) ~= "" then out[#out + 1] = trim(line) end
    if limit and #out >= limit then break end
  end
  return out
end

-- THE INNER COMMAND'S OWN REFUSAL (factory-boring item 3, measured 14/12: `wa factory release` answered "cut refused"
-- and nothing else, because the door kept only the inner command's `release:` lines and the refusal was not one).
-- Whenever a command a door runs exits non-zero, its last refusal line - the last line that says "refus", else its
-- last line on stderr, else on stdout - is one of the door's facts, unless the door already printed it.
function M.inner_refusal(facts, out, err)
  local said = {}
  for _, line in ipairs(lines_of(tostring(out or "") .. "\n" .. tostring(err or ""))) do said[#said + 1] = line end
  local pick
  for index = #said, 1, -1 do
    if said[index]:lower():find("refus", 1, true) then pick = said[index] break end
  end
  if not pick then
    local fallback = lines_of(err)
    if #fallback == 0 then fallback = lines_of(out) end
    pick = fallback[#fallback]
  end
  if not pick then
    facts[#facts + 1] = "refused by: the inner command printed nothing"
    return facts
  end
  pick = pick:sub(1, 300)
  for _, fact in ipairs(facts) do if fact == pick or fact:find(pick, 1, true) then return facts end end
  facts[#facts + 1] = "refused by: " .. pick
  return facts
end

-- THE SCRIPTS A DOOR RUNS ARE THE ONES ITS OWN LUA SHIPPED WITH (law 11: the same program). An installed node runs
-- the canonical checkout's; a wa started on a tree (WASM_AGENT_LUA_ROOT) runs that tree's.
function M.scripts_root(F, repo)
  local root = trim(host.getenv and host.getenv("WASM_AGENT_LUA_ROOT") or "")
  if root ~= "" and sh(F, "test -f " .. q(root .. "/scripts/lane-owner.mjs")) == 0 then return root end
  return repo
end

-- The answer, as a table a row can read: { door, state, facts, next, note, code }.
local function answer(door, state, facts, next_command, note, code)
  return { door = door, state = state, facts = facts or {}, next = next_command, note = note, code = code or 0 }
end

function M.lines(a)
  local out = { "wa factory " .. a.door, "state: " .. a.state }
  for _, fact in ipairs(a.facts) do out[#out + 1] = "  " .. fact end
  out[#out + 1] = "next: " .. a.next .. ((a.note and a.note ~= "") and ("   # " .. a.note) or "")
  return out
end

-- THE SESSION THE OPERATION SUPERVISOR EXPORTED (factory-boring item 10, measured 14/12: `wa factory land` from a
-- managed operation answered "session unknown"). A session's operation carries its id in WA_OPERATION_SESSION
-- (rust/wa-operation OPERATION_SESSION_ENV); the door's own commands run in operations that name no session, so the
-- door reads it HERE and names it to whoami. A seam, so a row can say it without an environment.
function M.exported_session()
  local value = trim(host and host.getenv and host.getenv("WA_OPERATION_SESSION") or "")
  return value ~= "" and value or nil
end

-- Who is asking (scripts/lane-owner.mjs whoami): the session, and what the lane lets it do. One call.
local function whoami(F, repo, root, named)
  named = named or M.exported_session()
  local code, out, err = sh(F, "node " .. q(root .. "/scripts/lane-owner.mjs") .. " whoami --json"
    .. (named and (" --session " .. q(named)) or ""), repo)
  local who = code == 0 and decode(out) or nil
  if type(who) ~= "table" then return { session = nil, session_why = trim(err ~= "" and err or out):sub(1, 200) } end
  return who
end

local function fetch(F, repo) return sh(F, "timeout 20 git -C " .. q(repo) .. " fetch -q origin") end

-- THE HINTS QUOTE THE LEDGER, NOT A DAY (factory-boring item 8, measured 14/12: the notes said "a proof took
-- 450-700 s (07/12)" and "a cut published in 7-13 min (07/12)" while proofs took 600-1500 s and health 36 min). Each
-- duration a door quotes is the median of the newest samples of the record that times it, named with its source:
--   proof    landing-queue.mjs history --proves (record.seconds)
--   landing  landing-queue.mjs history (enqueued -> landed, per queue id)
--   cut      <data>/land/release-*/journal.json (lua/core/release_measure.lua go_to_published)
--   health   <git dir>/wa-factory/health.log ("phases:" lines, summed)
-- No sample is said as such: a door never quotes a number nobody measured.
local LEDGER_SAMPLES = 20

local function span(seconds)
  if seconds >= 120 then return tostring(math.floor(seconds / 60 + 0.5)) .. " min" end
  return tostring(math.floor(seconds + 0.5)) .. " s"
end

-- <samples newest-last, what, source> -> the hint. Pure: the rows read it directly.
function M.median_hint(samples, what, source)
  local recent = {}
  for index = math.max(1, #samples - LEDGER_SAMPLES + 1), #samples do
    local value = tonumber(samples[index])
    if value and value >= 0 then recent[#recent + 1] = value end
  end
  if #recent == 0 then return what .. ": no measurement in " .. source .. " yet" end
  table.sort(recent)
  local mid = math.floor((#recent + 1) / 2)
  local median = #recent % 2 == 1 and recent[mid] or (recent[mid] + recent[mid + 1]) / 2
  return what .. " took a median " .. span(median) .. " over the last " .. #recent .. " (" .. source .. ")"
end

-- The proof records, as `landing-queue.mjs history --proves --json` lists them (newest first), into seconds newest-last.
local function proof_seconds(records)
  local out = {}
  for index = #(records or {}), 1, -1 do
    local record = records[index]
    if type(record) == "table" and tonumber(record.seconds) then out[#out + 1] = tonumber(record.seconds) end
  end
  return out
end

local function proof_hint(records)
  return M.median_hint(proof_seconds(records), "a proof", "landing-queue history --proves")
end

-- History can exceed the host stdout limit. Concurrent callers must never share a file,
-- including two calls for the same branch during one second.
local function history(F, repo, root, proofs)
  local dir = F.data_dir() .. "/factory"
  local kind = proofs and "proofs" or "landings"
  local code, file = sh(F, "mkdir -p " .. q(dir) .. " && mktemp " .. q(dir .. "/" .. kind .. "-XXXXXXXXXX"))
  if code ~= 0 or file == "" then return nil end
  local status = sh(F, "node " .. q(root .. "/scripts/landing-queue.mjs") .. " history "
    .. (proofs and "--proves " or "") .. "--json --limit 400 --repo " .. q(repo)
    .. (proofs and " --door-sha " .. q(proofs) or "") .. " > " .. q(file), repo)
  local text = status == 0 and F.read(file)
  sh(F, "rm -f " .. q(file))
  if type(text) ~= "string" or not text:match("^%s*%[") then return nil end
  local rows = decode(text)
  if type(rows) == "table" then return rows end
end

local function landing_hint(F, repo, root)
  local rows = history(F, repo, root, false) or {}
  local attempts, order = {}, {}
  for _, row in ipairs(type(rows) == "table" and rows or {}) do
    local id = type(row) == "table" and row.queue_id or nil
    if id then
      if not attempts[id] then attempts[id] = {}; order[#order + 1] = id end
      local a = attempts[id]
      if row.action == "enqueued" then a.start = tonumber(row.at) end
      if row.action == "landed" then a.landed = tonumber(row.at) end
    end
  end
  local samples = {}
  for _, id in ipairs(order) do
    local a = attempts[id]
    if a.start and a.landed and a.landed >= a.start then samples[#samples + 1] = { at = a.landed, s = a.landed - a.start } end
  end
  table.sort(samples, function(x, y) return x.at < y.at end)
  local seconds = {}
  for _, sample in ipairs(samples) do seconds[#seconds + 1] = sample.s end
  return M.median_hint(seconds, "a landing", "landing-queue history, enqueued to landed")
end

local function cut_hint(F)
  local dir = F.data_dir() .. "/land"
  local names = {}
  for _, name in ipairs(F.list(dir)) do
    if tostring(name):match("^release%-") then names[#names + 1] = name end
  end
  table.sort(names)
  local ok, measure = pcall(dofile, "lua/core/release_measure.lua")
  local seconds = {}
  for index = math.max(1, #names - LEDGER_SAMPLES + 1), #names do
    local journal = decode(F.read(dir .. "/" .. names[index] .. "/journal.json"))
    local s = ok and type(measure) == "table" and type(journal) == "table" and measure.go_to_published(journal) or nil
    if s then seconds[#seconds + 1] = s end
  end
  return M.median_hint(seconds, "a cut", "release journals, go to published")
end

local function health_hint(F, repo)
  local seconds = {}
  for line in tostring(F.read(repo .. "/.git/wa-factory/health.log") or ""):gmatch("[^\n]+") do
    local phases = line:match(" factory%-health: %x+ phases: (.+)$")
    if phases then
      local total = 0
      for n in phases:gmatch("(%d+)s[,%s]") do total = total + tonumber(n) end
      for n in phases:gmatch("(%d+)s$") do total = total + tonumber(n) end
      seconds[#seconds + 1] = total
    end
  end
  return M.median_hint(seconds, "a health verdict", "health.log phases")
end

-- A STOPPED LANE LANDS NOTHING, AND THE DOOR SAYS SO (factory-boring item 6, measured 14/12: `wa factory land` and
-- `--approve` said "the lane lands it next" while the lane was STOPPED, and nobody saw it for 12 min). The lane's own
-- answer (lane-owner.mjs status --json: {stopped: {at, why, request}}) is read whenever the door is about to say the
-- lane will land something; stopped, the answer names it and its clear, and the next command is that clear.
local function lane_answer(F, repo, root, door, state, facts, again, note)
  local _, out = sh(F, "node " .. q(root .. "/scripts/lane-owner.mjs") .. " status --json", repo)
  local stop = (decode(out) or {}).stopped
  if type(stop) ~= "table" then return answer(door, state, facts, again, note) end
  local request = stop.request
  if type(request) == "table" then request = request.id or request.queue_id end
  local clear = "node " .. root .. "/scripts/lane-owner.mjs clear"
  facts[#facts + 1] = "lane STOPPED since " .. tostring(stop.at or "?") .. (request and (" (#" .. tostring(request) .. ")") or "")
    .. ": " .. tostring(stop.why or "no reason recorded"):sub(1, 200) .. "; clear: " .. clear
  return answer(door, state .. ", lane STOPPED", facts, clear, "nothing lands while the lane is STOPPED; after the clear: " .. again)
end

-- WHAT HEALTH SAID ABOUT <sha> (factory-boring item 4, law 17): the record the factory reads (F.health_record, its
-- seam), judged by the ONE function `wa factory status` judges it with (lua/core/land.lua M.health_judgement).
-- -> "green" | "red" | "not judged" | nil (the record is about another commit), and the record itself.
local function health_of(F, sha)
  local record = F.health_record and F.health_record() or nil
  local ok, land = pcall(dofile, "lua/core/land.lua")
  if not ok or type(land) ~= "table" or not land.health_judgement then return nil, record or {} end
  return land.health_judgement(record, sha), record or {}
end

local function main_tip(F, repo)
  local code, sha = sh(F, "git -C " .. q(repo) .. " rev-parse origin/main")
  return code == 0 and sha:match("^%x+$") and sha or nil
end

-- A release cut that is building right now, by its unit. The cut owns its build directory: a proof started beside
-- it ran the build-cap sweep and deleted that directory under the compiler (07/12 13:19Z, cut-1796649528).
local function cut_running(F)
  -- No pipeline: awk turned a dead user bus into an idle lane. Include a unit draining its last step.
  local code, out, err = sh(F, "systemctl --user list-units 'wa-release-cut-*' --state=active,activating,reloading,deactivating --plain --no-legend --no-pager --full")
  if code ~= 0 then return nil, "release unit check failed (exit " .. code .. "): " .. err:sub(1, 180) end
  if out == "" then return nil end
  local unit = out:match("^(wa%-release%-cut%-active%.service)%f[%s%z]")
    or out:match("^(wa%-release%-cut%-%d+%.service)%f[%s%z]")
  if not unit or out:find("\n") then return nil, "ambiguous release units: " .. out:gsub("\n", "; "):sub(1, 200) end
  return unit
end

-- IS THIS COMMIT INSTALLABLE BY DOWNLOAD? scripts/lib/deploy-target.sh owns the question (the installer refuses
-- target_not_proven by it). Only exit 1 proves absence; a timeout or failed check proves neither answer.
local function proven(F, repo, root, sha)
  local code = sh(F, "timeout 45 bash -c " .. q('. "$0/scripts/lib/deploy-target.sh" || exit 2; wa_deploy_proven "$1" "$2"')
    .. " " .. q(root) .. " " .. q(repo) .. " " .. q(sha), repo)
  if code ~= 0 and code ~= 1 then return nil, code end
  return code == 0, code
end

-- ---------------------------------------------------------------------------------------------- wa factory land

-- THE BRANCH'S OWN TREE, ASKED AS ONE LINE (measured 07/12, the door's first real use: 433 worktrees on this
-- machine, 63 KB of `git worktree list --porcelain`, and the host hands a command at most 24 KB of stdout - so the
-- entry the door was looking for was never in the answer it read, and `wa factory land change/verdict-has-one-owner`
-- said "no worktree" about a branch that had one). The shell does the search, the door reads one path.
local function worktree_of(F, repo, branch)
  local _, path = sh(F, "git -C " .. q(repo) .. " worktree list --porcelain | awk -v b=" .. q("refs/heads/" .. tostring(branch))
    .. " '/^worktree /{w=substr($0,10)} $0==\"branch \" b {print w; exit}'")
  path = trim(path)
  if path ~= "" and not path:find("\n") then return path end
  return nil
end

local function prove_files(F, sha)
  local dir = F.data_dir() .. "/factory"
  return dir, dir .. "/prove-" .. short(sha) .. ".pid", dir .. "/prove-" .. short(sha) .. ".log"
end

-- A PROOF IS OF A BRANCH, AND THE PROVER MOVES THE BRANCH'S TIP (07/12, measured). `landing-queue.mjs prove` merges
-- origin/main into a branch that is behind it, so the tip the door reads a minute later is a NEW commit - and the
-- files above are named by the tip. Asked again, the door found no proof of that tip and started a SECOND proof of
-- change/built-once-per-inputs beside the first (pid 1428556, stopped by hand): the one thing a door promises not to do.
-- So a running proof also leaves a record under the BRANCH's name: its pid, when it started, the tip it began at
-- and its log.
-- WHAT AN APPROVAL READS (factory-boring item 9, measured 14/12): approving a proven branch, the tip was "the reviewed
-- commit + a merge of main" - the prover merges origin/main into a branch behind it - and nothing said so, so the
-- reader re-read a diff that was main's. When the tip has exactly two parents, the second is on origin/main, and the
-- tip's tree IS the clean merge of the two (git merge-tree --write-tree), the tip adds nothing of its own: the
-- approval prompt says "tip = <commit> + merge of main, no other change". Anything else says nothing.
local function merge_of_main_fact(F, repo, sha)
  local script = 'set -- $(git -C "$0" rev-list --parents -n1 "$1"); [ $# -eq 3 ] || exit 1;'
    .. ' git -C "$0" merge-base --is-ancestor "$3" origin/main || exit 1;'
    .. ' t=$(git -C "$0" merge-tree --write-tree "$2" "$3") || exit 1;'
    .. ' [ "$t" = "$(git -C "$0" rev-parse "$1^{tree}")" ] && echo "$2 $3"'
  local code, out = sh(F, "bash -c " .. q(script) .. " " .. q(repo) .. " " .. sha)
  local reviewed, main = out:match("^(%x+) (%x+)$")
  if code ~= 0 or not reviewed then return nil end
  return "tip = " .. short(reviewed) .. " + merge of main " .. short(main) .. ", no other change: the diff to read is " .. short(reviewed) .. "'s"
end

local function branch_pidfile(F, branch)
  -- Keep change/x compatible. Escape nested separators and literal percent signs.
  local name = branch:gsub("%%","%%25"):gsub("^change/","change-"):gsub("/","%%2F")
  if not branch:match("^change/") then name = "other-" .. name end
  return F.data_dir() .. "/factory/prove-branch-" .. name .. ".pid"
end

-- A launcher is alive during preflight and while queued. Only the slot holder's
-- since is a run clock. These are landing-queue.mjs and door-slots.mjs records;
-- none of the following observations can admit, restart or approve a proof.
local function held_slot(F, repo, kind, branch, start, pid)
  local dir = repo .. "/.git/wa-factory/" .. kind .. "-slots"
  for _, name in ipairs(F.list(dir)) do
    local slot = name:match("^slot%-(%d+)%.json$")
    local row = slot and decode(F.read(dir .. "/" .. name))
    if type(row) == "table" and row.branch == branch and type(row.pid) == "number" and row.pid > 0
        and (not pid or row.pid == tonumber(pid)) and type(row.since) == "number"
        and row.since >= start and row.since <= F.now() then
      return slot, row.since, row.pid
    end
  end
end

-- ship-check.sh writes DURATIONS of completed phases, not the running row.
-- Do not call a previous attempt's file or the last green row a live check.
local function check_phase(F, path, modified, since)
  if not modified or modified < since or modified > F.now() then return end
  local p = decode(F.read(path))
  if type(p) ~= "table" or type(p.select) ~= "number" then return end
  if not p.run then return "ship-check.sh / fast.sh" end
  if not p.charged and not p.confirm then return "ship-check.sh / " .. (p.main and "confirmation" or "result and baseline") end
end

local function prove_phases(repo, branch)
  local slug = branch:gsub("[^a-zA-Z0-9]+", "-"):gsub("^%-", ""):gsub("%-$", ""):sub(1, 60)
  return repo .. "/.git/wa-landing-queue/prove-phases-" .. (slug ~= "" and slug or "branch") .. ".json"
end

local function proof_tail(repo, branch, log)
  return "stat -c 'phase-mtime %Y' -- " .. q(prove_phases(repo, branch)) .. " 2>/dev/null; "
    .. "stat -c 'log-mtime %Y' -- " .. q(log) .. " 2>/dev/null; "
    .. "tail -n 1 " .. q(log) .. " 2>/dev/null | cut -c1-200"
end

local function proof_progress(F, facts, repo, branch, sha, pid, started, log, last)
  local start = tonumber(started)
  local age = math.max(0, F.now() - start)
  facts[#facts+1] = "proof request " .. branch .. "@" .. short(sha) .. " open for " .. age .. " s (pid " .. pid .. ")"
  local modified = last:match("^phase%-mtime (%d+)")
  if modified then last = last:gsub("^phase%-mtime %d+%s*", "") end
  local logged = tonumber(last:match("^log%-mtime (%d+)"))
  if logged then last = last:gsub("^log%-mtime %d+%s*", "") end
  local waiting = last:find("landing-queue: prove " .. branch .. ": waiting for a prove slot", 1, true) == 1
  local slot, since = held_slot(F, repo, "prove", branch, start, pid)
  if slot then
    local check = check_phase(F, prove_phases(repo, branch), tonumber(modified), since)
    facts[#facts+1] = "before slot " .. (since-start) .. " s; slot " .. slot .. " running " .. (F.now()-since) .. " s"
      .. (check and "; check: " .. check or "; check not yet reported")
    if waiting then last = "" end
  elseif waiting then
    -- takeProveSlot says this once, then writes nothing while it waits.
    local queued = logged and logged >= start and logged <= F.now() and ("queued " .. (F.now()-logged) .. " s; ") or ""
    facts[#facts+1] = queued .. "waiting for a prove slot; running 0 s"
  end
  if last ~= "" then facts[#facts+1] = "last line: " .. last end
  facts[#facts+1] = "log: " .. log
end

local function lane_progress(F, facts, repo, branch, sha, events)
  local last, queued, running = events[#events]
  if not last then return end
  for _, event in ipairs(events) do
    if event.state == "queued" then queued, running = F.utc_epoch(event.at), nil
    elseif event.state == "merging" then running = F.utc_epoch(event.at) end
  end
  local now = F.now()
  if not queued or queued > now then return end
  if last.state == "queued" then
    facts[#facts+1] = "queued " .. (now-queued) .. " s; waiting for the lane; running 0 s"
    return
  end
  if last.state ~= "merging" and last.state ~= "rows" and last.state ~= "pushing" then return end
  if not running or running < queued or running > now then return end
  facts[#facts+1] = "lane: queued " .. (running-queued) .. " s; running " .. (now-running) .. " s"
  if last.state ~= "merging" then return end
  local slot, since, pid = held_slot(F, repo, "door", branch, running)
  if not slot then return end
  local dir = repo .. "/.git/wa-landing-queue/door-proof-"
  local path = dir .. "phases-" .. short(sha) .. ".json"
  local code, stamp = sh(F, "kill -0 " .. pid .. " 2>/dev/null && stat -c %Y -- " .. q(path) .. " 2>/dev/null")
  local check = code == 0 and check_phase(F, path, tonumber(stamp), since)
  if check then
    facts[#facts+1] = "merge recheck: " .. check .. " (slot " .. slot .. " for " .. (now-since) .. " s)"
    facts[#facts+1] = "log: " .. dir .. short(sha) .. ".log (written on completion)"
  end
end

-- WHO PROVED, WHO APPROVED, WHO ACTED (session-control C, Victor 16/12: "just informative"). Measured 16/12: session
-- 19fbb350 approved and landed (#638) a proof 7b270076 had started, and 7b270076 learned it from a transcript. The
-- queue's log table owns the answer (scripts/landing-queue.mjs who): ONE line per branch, or nil when nothing is
-- recorded. It is a fact on every answer, never a gate.
local function who_line(F, repo, root, branch)
  local _, out = sh(F, "node " .. q(root .. "/scripts/landing-queue.mjs") .. " who --branch " .. q(branch) .. " --json --repo " .. q(repo), repo)
  local who = decode(out)
  return type(who) == "table" and type(who.line) == "string" and who.line ~= "" and who.line or nil
end

-- A SESSION'S ACT ON A BRANCH (approved, queued), recorded by the queue (landing-queue.mjs act), which also tells the
-- starter of the branch's proof when that is another session. Best-effort (laws 14-16): the who fact (facts[1]) is
-- the line after the act, a note that was not posted is one more fact, and nothing here changes the door's answer.
local function record_act(F, repo, root, facts, branch, action, session, id, sha)
  if not session then
    facts[#facts + 1] = "not recorded who " .. action .. " it: which session asks is unknown"
    return
  end
  local code, out = sh(F, "node " .. q(root .. "/scripts/landing-queue.mjs") .. " act --branch " .. q(branch) .. " --action " .. action
    .. " --by " .. q(session) .. (id and (" --id " .. q(id)) or "") .. " --sha " .. sha .. " --json --repo " .. q(repo), repo)
  local acted = decode(out)
  if code ~= 0 or type(acted) ~= "table" then
    facts[#facts + 1] = "not recorded who " .. action .. " it (landing-queue.mjs act exit " .. tostring(code) .. "); nothing else changed"
    return
  end
  local line = type(acted.who) == "table" and acted.who.line or nil
  if type(line) == "string" and line ~= "" then
    if facts[1] and tostring(facts[1]):find("^proof started by ") then facts[1] = line else table.insert(facts, 1, line) end
  end
  if type(acted.note_line) == "string" and acted.note_line ~= "" then facts[#facts + 1] = acted.note_line end
end

-- Subscribe BEFORE detaching: even a fast merge conflict must not race its listener.
-- A named session is not permission to schedule work for somebody else. Outside
-- the owner's managed operation the proof still leaves an event, but no auto-wake.
function M.watch_proof(who, branch, tip)
  if not who.may_ask_lane or who.session ~= M.exported_session() then return nil end
  local session = dofile('lua/core/memory.lua').session(who.session)
  if not session or session.objective == 'remote' or session.parent_session_id then return nil end
  local ctx = {session_id=session.id, user_id=session.user_id}
  local loop = dofile('lua/core/selfloop.lua')
  local attempt = host.uuid()
  local sub = loop.subscribe({event='factory.proof.*', id=attempt, delivery='inbox', timeout_seconds=6*3600,
    reason='Factory proof: ' .. branch:sub(1,320) .. ' from ' .. short(tip),
    prompt='Check the current branch, proven SHA and Factory evidence against your assignment. A proof is not a landing or approval. Reconcile independent work; do not poll.'}, ctx)
  if not sub.ok then return nil, sub.error end
  return {attempt=attempt, wake=sub.wake.id, cancel=function() return loop.cancel({id=sub.wake.id},ctx) end}
end

function M.land(F, opts)
  local branch = opts.branch
  local door = "land " .. tostring(branch or "")
  local again = "wa factory land " .. tostring(branch or "<branch>")
  if not branch or branch == "" then
    return answer("land", "usage", { "name the branch to land: a change/<name> branch with its work committed" },
      "wa factory land <branch>", nil, 2)
  end
  local repo = F.repo()
  if not repo then return answer(door, "no checkout", { "the factory's checkout is unknown (WA_FACTORY_REPO)" }, again, nil, 2) end
  local root = M.scripts_root(F, repo)
  local code, sha, detail = sh(F, "git -C " .. q(repo) .. " rev-parse --verify -q " .. q("refs/heads/" .. branch .. "^{commit}"))
  if (code ~= 0 and code ~= 1) or (code == 1 and (detail ~= "" or sha ~= "")) or (code == 0 and not sha:match("^%x+$")) then
    return answer(door, "branch lookup failed", { detail:sub(1, 240) },
      "git -C " .. q(repo) .. " status", "check the checkout and Git access before retrying", 1)
  end
  if code ~= 0 then
    return answer(door, "no such branch", { repo .. " has no branch " .. branch },
      "git -C " .. repo .. " worktree add -b " .. branch .. " <dir> origin/main", "then commit the change there and run " .. again, 1)
  end
  if opts.check then
    -- Local snapshot only. Pin both objects even if another node updates the tracking ref.
    local tip = main_tip(F, repo)
    local recheck = again .. " --check"
    if not tip then return answer(door, "missing origin/main", {}, "git -C " .. q(repo) .. " fetch origin", nil, 1) end
    local facts = { short(sha) .. " against local origin/main " .. short(tip) .. " (no fetch)" }
    local git = "git -C " .. q(repo)
    if sh(F, git .. " merge-base --is-ancestor " .. sha .. " " .. tip) == 0 then
      return answer(door, "already on local origin/main", facts, "wa factory next")
    end
    local tree = worktree_of(F, repo, branch)
    if tree then
      local status, dirty = sh(F, "git -C " .. q(tree) .. " status --porcelain")
      if status ~= 0 or dirty ~= "" then
        return answer(door, "check worktree", facts, "git -C " .. q(tree) .. " status", "only commits are proved", 1)
      end
    end
    -- Match scripts/lib/merge-drivers.mjs. Git invokes the driver through a second shell.
    local driver = "merge.wa-module-map.driver=node " .. q(root .. "/scripts/lib/module-map-merge.mjs") .. " %O %A %B"
    local rc, result, err = sh(F, git .. " -c " .. q(driver) .. " merge-tree --write-tree --name-only " .. tip .. " " .. sha)
    if rc == 1 then
      local paths = result:match("^[^\n]+\n(.-)\n\n") or result
      for _, line in ipairs(lines_of(paths, 8)) do facts[#facts + 1] = line end
      return answer(door, "merge conflict", facts, recheck, "resolve against origin/main in the branch worktree, commit, then recheck", 1)
    end
    if rc ~= 0 or not result:match("^%x+$") then
      facts[#facts + 1] = err:sub(1, 240)
      return answer(door, "merge check failed", facts, recheck, nil, 1)
    end
    if not tree then
      return answer(door, "no worktree", facts, "git -C " .. q(repo) .. " worktree add <dir> " .. q(branch), nil, 1)
    end
    facts[#facts + 1] = "merge tree " .. short(result) .. " in " .. tree
    return answer(door, "merges locally", facts, again, "the lane still checks the latest main and requires a proof")
  end
  -- While this branch's launcher holds the lock, the only useful answer is progress.
  -- Verify the PID as well. A left-over stamp alone cannot hide a completed proof.
  local branch_file = branch_pidfile(F, branch)
  local bpid, bstarted, bsha, blog = tostring(F.read(branch_file) or ""):match("^(%d+) (%d+) (%x+) ([^\n]+)")
  if bpid and not opts.approve then
    local _, _, expected = prove_files(F, bsha)
    if blog == expected then
      local live, last = sh(F, "kill -0 " .. bpid .. " 2>/dev/null || exit 1; "
        .. "test -f " .. q(branch_file .. ".lock") .. " || exit 1; "
        .. "flock -n -E 73 -s " .. q(branch_file .. ".lock") .. " true; test $? = 73 || exit 1; "
        .. proof_tail(repo, branch, blog))
      if live == 0 then
        local facts = {}
        proof_progress(F, facts, repo, branch, bsha, bpid, bstarted, blog, last)
        if bsha ~= short(sha) then facts[#facts+1] = "current branch tip " .. short(sha) .. "; proof started at " .. bsha end
        return answer(door, "proving", facts, again, "this only reads")
      end
    end
  end
  local fetched = fetch(F, repo)
  if fetched ~= 0 then
    return answer(door, "fetch failed", {"git fetch origin exited " .. fetched}, again .. " --check", "offline preview only", 1)
  end
  local tip = main_tip(F, repo)
  if not tip or #tip ~= 40 then
    return answer(door, "missing origin/main", {"cannot resolve the fetched main commit"}, again, nil, 1)
  end
  local at = branch .. "@" .. short(sha)
  local who_fact = who_line(F, repo, root, branch)
  local ancestor = sh(F, "git -C " .. q(repo) .. " merge-base --is-ancestor " .. sha .. " " .. tip)
  if ancestor ~= 0 and ancestor ~= 1 then
    return answer(door, "ancestry check failed", {"git merge-base exited " .. ancestor}, again, nil, 1)
  end
  if ancestor == 0 then
    return answer(door, "landed", { at .. " is on origin/main (" .. short(tip) .. ")", who_fact },
      "wa factory release", "main's tip is released once factory health judges it green")
  end
  local facts = { who_fact }
  local tree = worktree_of(F, repo, branch)
  if tree then
    local _, dirty = sh(F, "git -C " .. q(tree) .. " status --porcelain | wc -l")
    if (tonumber(dirty) or 0) > 0 then
      facts[#facts + 1] = dirty .. " uncommitted file(s) in " .. tree .. " are NOT part of " .. short(sha) .. ": a door lands commits"
    end
  end

  -- 1. Is it already in the lane?
  local queue_code, open_text, queue_error = sh(F, "node " .. q(root .. "/scripts/queue.mjs") .. " status --json --sha " .. q(sha), repo)
  local requests = open_text:match("^%s*%[") and decode(open_text)
  local valid = queue_code == 0 and type(requests) == "table"
  if valid then
    for _, row in ipairs(requests) do
      if type(row) ~= "table" or type(row.sha) ~= "string" or not tonumber(row.id) then valid=false; break end
    end
  end
  if not valid then
    facts[#facts+1] = queue_error ~= "" and queue_error:sub(1,240) or "invalid queue response"
    return answer(door, "queue unavailable", facts, again, "no proof or request started", 1)
  end
  for _, request in ipairs(requests) do
    if request.sha == sha then
      local _, shown = sh(F, "node " .. q(root .. "/scripts/queue.mjs") .. " show " .. tostring(request.id) .. " --json", repo)
      local detail = decode(shown) or {}
      local last = (detail.transitions or {})[#(detail.transitions or {})] or {}
      local state = tostring(last.state or "queued")
      facts[#facts + 1] = "#" .. tostring(request.id) .. " " .. at .. " is " .. state .. " since " .. tostring(last.at or request.submitted_at or "?")
      lane_progress(F, facts, repo, branch, sha, detail.transitions or {})
      -- AN ENVIRONMENT REJECTION RE-QUEUES THE SAME SHA (land-free): the door says so, with the attempt, instead of a
      -- bare "queued" that reads like nothing happened.
      if tostring(last.cause or ""):match("^re%-queued:") then facts[#facts + 1] = tostring(last.cause) end
      if state == "needs_review" then
        facts[#facts + 1] = "why: " .. tostring(last.evidence or "a reviewed path"):sub(1, 300)
        local merged = merge_of_main_fact(F, repo, sha)
        if merged then facts[#facts + 1] = merged end
        -- Top-level self-review is also available for existing size-gated requests.
        if tostring(last.evidence or ""):find("only a person", 1, true) then
          facts[#facts + 1] = "the lane-policy guard: the operator or a top-level session's own self-review approves this diff (policies/landing-policy.json person); a machine review is refused for it"
        else
          facts[#facts + 1] = "After reading the diff, a top-level session can self-review: " .. again .. " --approve"
          facts[#facts + 1] = "Alternatively, an independent machine review lands it: a reviewer that is not this session or its child reads the diff and records: node "
            .. root .. "/scripts/lane-owner.mjs review --id " .. tostring(request.id) .. " --sha " .. sha .. " --verdict APPROVE --findings '<what it read>'"
        end
        if not opts.approve then
          return answer(door, "waits for review", facts, again .. " --approve",
            "approve only a diff you have read: a top-level session's approval is a self-review and the audit line says so")
        end
        local acode, aout, aerr = sh(F, "node " .. q(root .. "/scripts/queue.mjs") .. " approve " .. q(branch) .. " " .. sha .. " --repo " .. q(repo), repo)
        for _, line in ipairs(lines_of(aout ~= "" and aout or aerr, 4)) do facts[#facts + 1] = line end
        if acode ~= 0 then M.inner_refusal(facts, aout, aerr) end
        if acode ~= 0 then return answer(door, "approval refused", facts, "node " .. root .. "/scripts/lane-owner.mjs whoami", "it says who is asking and why the review lane refused", 1) end
        record_act(F, repo, root, facts, branch, "approved", whoami(F, repo, root, opts.session).session, request.id, sha)
        return lane_answer(F, repo, root, door, "approved", facts, again, "the lane lands it next: it re-proves on a moved main; " .. landing_hint(F, repo, root))
      end
      return lane_answer(F, repo, root, door, "in the lane", facts, again, "the lane lands it by itself; " .. landing_hint(F, repo, root) .. "; this only reads")
    end
  end

  -- 2. Is there a proof of exactly this commit?
  local dir, pidfile, log = prove_files(F, sha)
  local proofs = history(F, repo, root, sha)
  if not proofs then
    return answer(door, "proof history unavailable", facts, again, "could not check prior proofs; no new work started", 1)
  end
  local proof
  for _, record in ipairs(proofs) do
    if record.sha == sha then proof = record break end
  end
  if proof and proof.verdict == "green" then
    facts[#facts + 1] = "proof of " .. short(sha) .. ": green in " .. tostring(proof.seconds or "?") .. " s"
    local who = whoami(F, repo, root, opts.session)
    if not who.session then
      facts[#facts + 1] = "which session asks is unknown: " .. tostring(who.session_why)
      return answer(door, "session unknown", facts, again .. " --session <your session id>", "the lane names its owner by it", 1)
    end
    local rcode, rout, rerr = sh(F, "node " .. q(root .. "/scripts/lane-owner.mjs") .. " request --branch " .. q(branch)
      .. " --session " .. q(who.session), repo)
    for _, line in ipairs(lines_of(rout ~= "" and rout or rerr, 4)) do facts[#facts + 1] = (line:gsub("^lane%-owner: ", "")) end
    if rcode ~= 0 then
      M.inner_refusal(facts, rout, rerr)
      return answer(door, "refused by the lane", facts, "node " .. root .. "/scripts/lane-owner.mjs whoami",
        "it says who is asking and what the lane lets that session do; nothing was queued", 1)
    end
    record_act(F, repo, root, facts, branch, "queued", who.session, (rout .. rerr):match("#(%d+)"), sha)
    if (rout .. rerr):find("WAITS FOR REVIEW", 1, true) then
      local merged = merge_of_main_fact(F, repo, sha)
      if merged then facts[#facts + 1] = merged end
      return answer(door, "waits for review", facts, again .. " --approve",
        "approve only a diff you have read: a top-level session's approval is a self-review and the audit line says so")
    end
    return lane_answer(F, repo, root, door, "requested", facts, again, "the lane lands it by itself; " .. landing_hint(F, repo, root) .. "; this only reads")
  end
  if proof and not opts.again then
    facts[#facts + 1] = "proof of " .. short(sha) .. ": " .. tostring(proof.verdict) .. " in " .. tostring(proof.seconds or "?") .. " s"
      .. ((proof.why and proof.why ~= "") and (" - " .. tostring(proof.why):sub(1, 200)) or "")
    for index, row in ipairs(type(proof.red) == "table" and proof.red or {}) do
      if index > 8 then facts[#facts + 1] = "(and " .. tostring(#proof.red - 8) .. " more)" break end
      facts[#facts + 1] = "red: " .. (type(row) == "table" and tostring(row.name or row.row or json.encode(row)) or tostring(row)):sub(1, 200)
    end
    facts[#facts + 1] = "log: " .. log
    return answer(door, "proof red", facts, again, "after a new commit on " .. branch .. " (a new commit is a new proof); " .. again .. " --again re-proves this one", 1)
  end

  -- 3. Is its proof running, or did one end without a verdict?
  -- 3a. For the BRANCH first: a live prover is this branch's proof whatever its tip has become since.
  do
    if bpid and bsha ~= short(sha) and sh(F, "kill -0 " .. bpid .. " 2>/dev/null") == 0 then
      local _, last = sh(F, proof_tail(repo, branch, blog))
      proof_progress(F, facts, repo, branch, bsha, bpid, bstarted, blog, last)
      facts[#facts + 1] = "it began at " .. bsha .. " and the prover merged origin/main into the branch: the tip is " .. short(sha) .. " now, and it is the same proof"
      return answer(door, "proving", facts, again, proof_hint(proofs) .. "; this only reads")
    end
  end
  local stamp = F.read(pidfile)
  local pid, started = tostring(stamp or ""):match("^(%d+) (%d+)")
  if pid then
    if sh(F, "kill -0 " .. pid .. " 2>/dev/null") == 0 then
      local _, last = sh(F, proof_tail(repo, branch, log))
      proof_progress(F, facts, repo, branch, sha, pid, started, log, last)
      return answer(door, "proving", facts, again, proof_hint(proofs) .. "; this only reads")
    end
  end
  if pid and not opts.again then
    local _, tail = sh(F, "tail -n 5 " .. q(log) .. " 2>/dev/null | cut -c1-240")
    facts[#facts + 1] = "the proof of " .. short(sha) .. " ended and recorded no verdict"
    for _, line in ipairs(lines_of(tail, 5)) do facts[#facts + 1] = "log: " .. line end
    return answer(door, "proof ended without a verdict", facts, again .. " --again", "it starts the proof once more; read " .. log .. " first", 1)
  end

  -- 4. Start it - unless a release cut is building.
  local cut, problem = cut_running(F)
  if problem then return answer(door, "release ownership unknown", { problem }, "wa factory status", nil, 1) end
  if cut then
    facts[#facts + 1] = cut .. " is building a release: a proof started beside a cut deleted its build directory (07/12)"
    return answer(door, "waiting for the release cut", facts, again, "when the cut has published (wa factory release says)")
  end
  if not tree then
    facts[#facts + 1] = "no worktree holds " .. branch .. ": a proof runs in the branch's own tree"
    return answer(door, "no worktree", facts, "git -C " .. repo .. " worktree add <dir> " .. branch, "then " .. again, 1)
  end
  -- A proof is owned: landing-queue.mjs prove refuses one that names no session (owner_required), so the door says
  -- so itself instead of starting a proof that ends in its first line.
  local who = whoami(F, repo, root, opts.session)
  if not who.session then
    facts[#facts + 1] = "which session asks is unknown: " .. tostring(who.session_why)
    return answer(door, "session unknown", facts, again .. " --session <your session id>", "a proof is owned by the session that asks for it", 1)
  end
  local prove = "node " .. q(root .. "/scripts/landing-queue.mjs") .. " prove --branch " .. q(branch) .. " --worktree " .. q(tree)
    .. " --owner " .. q(who.session) .. " --repo " .. q(repo)
  -- Detached, with its own log: a proof outlives the call that started it, and a door never waits.
  -- Two sessions can both read an absent PID. Acquire before detaching and let
  -- the prover inherit the lock, so the loser cannot truncate the winner's log.
  local launch = "flock -n -E 73 -F " .. q(branch_file .. ".lock")
    .. " flock -n -E 73 -F " .. q(pidfile .. ".lock") .. " setsid -f bash -c "
  local child = "set -e; exec >" .. q(log) .. " 2>&1; stamp=\"$$ $(date +%s)\"; "
    .. "echo \"$stamp\" > " .. q(pidfile) .. "; echo \"$stamp\"" .. q(" " .. short(sha) .. " " .. log)
    .. " > " .. q(branch_file) .. "; exec " .. prove
  local ok, watch, why = pcall(M.watch_proof, who, branch, sha)
  if not ok then why, watch = watch, nil end
  if watch then child = "export WA_FACTORY_PROOF_ATTEMPT=" .. q(watch.attempt) .. "; " .. child end
  local scode, _, serr = sh(F, launch .. q(child) .. " >/dev/null < /dev/null", repo)
  if scode ~= 0 and watch then
    local cancelled, result = pcall(watch.cancel)
    if not cancelled or not result.ok then facts[#facts+1] = "check unused proof wake " .. watch.wake end
  elseif scode == 0 and watch then
    facts[#facts+1] = "proof attempt " .. watch.attempt .. "; owner wake " .. watch.wake .. " (inbox, 6h deadline)"
  elseif scode == 0 then
    facts[#facts+1] = "no automatic proof wake: " .. tostring(why or 'not the managed top-level owner')
  end
  if scode == 73 then
    facts[#facts + 1] = "another caller holds the proof lock for " .. at
    return answer(door, "proving", facts, again, "read the existing proof")
  end
  if scode ~= 0 then
    facts[#facts + 1] = "the proof could not be started: " .. serr:sub(1, 200)
    return answer(door, "not started", facts, again, nil, 1)
  end
  facts[#facts + 1] = "started the proof of " .. at .. " in " .. tree
  facts[#facts + 1] = "log: " .. log
  return answer(door, "proving", facts, again, proof_hint(proofs) .. "; this only reads")
end

-- ------------------------------------------------------------------------------------------- wa factory release

local recovery = dofile("lua/core/release_recovery.lua")
local cut_target, published = recovery.target, recovery.published
local machine
local function release_machine()
  if not machine then machine = dofile("lua/core/land.lua") end
  return machine
end
local function completed(j) return recovery.completed(j, release_machine()) end

-- A failed read or stat can mean permission denied or an I/O error. Enumerate
-- each level, accepting a missing child only from a successful directory read.
local function claim_absent(F, path)
  local rc = sh(F, "cd " .. q(F.data_dir()) .. " || exit 1; "
    .. 'for dir in release-lane claims; do '
    .. 'test -x . && test -r . || exit 1; '
    .. 'entry=$(find . -mindepth 1 -maxdepth 1 -name "$dir" -print -quit) || exit 1; '
    .. 'test -n "$entry" || exit 0; test ! -L "$entry" && cd "$entry" || exit 1; done; '
    .. 'test -x . && test -r . || exit 1; '
    .. 'entry=$(find . -mindepth 1 -maxdepth 1 -name ' .. q(path:match("[^/]+$"))
    .. ' -print -quit) && test -z "$entry"')
  return rc == 0
end

local function cut_snapshot(F, sha)
  local dir = F.data_dir() .. "/land"
  local names = {}
  local entries = F.list(dir)
  if type(entries) ~= "table" or entries.error then return nil, "cannot list " .. dir end
  for _, name in ipairs(entries) do
    if name:match("^release%-") and name ~= "release-lane" and not name:match("^release%-cut%-v%d+%.db") then
      if not name:match("^release%-[%w_%-]+$") then return nil, "invalid release directory in " .. dir end
      names[#names + 1] = name
    end
  end
  -- factory.list maps host errors to {}. Confirm an empty inventory independently; a missing
  -- land directory is normal on first use, but an unreadable one is not.
  if #names == 0 then
    local rc, out = sh(F, "cd " .. q(F.data_dir()) .. " && { if test -d land; then "
      .. "find land -mindepth 1 -maxdepth 1 -name 'release-*' -type d ! -name release-lane -print -quit; "
      .. "else test ! -e land && test ! -L land; fi; }")
    if rc ~= 0 or out ~= "" then return nil, "cannot confirm empty release inventory at " .. dir end
  end
  table.sort(names, function(a, b)
    local x, y = a:match("^release%-(%d+)"), b:match("^release%-(%d+)")
    if x and y and #x ~= #y then return #x > #y end
    return a > b
  end)
  local snapshot = { names = table.concat(names, "\n") }
  for i, name in ipairs(names) do
    local text = F.read(dir .. "/" .. name .. "/journal.json")
    local j = decode(text)
    if type(j) ~= "table" or j.run ~= name then return nil, "cannot verify journal for " .. name end
    local target = cut_target(j)
    if not target then return nil, "uncertain release commit in " .. name end
    -- Never look through a newer unfinished cut to an older success. No eight-run cap
    -- on the search for an explicitly named commit.
    if i == 1 then snapshot.head = text end
    if snapshot.journal then
      -- Before resuming, check for a competing unfinished run of that same tree.
      -- A completed run separates attempts; it is not itself a resume candidate.
      if target == sha then
        if not completed(j) then return nil, "competing cuts " .. snapshot.journal.run .. " and " .. name end
        break
      end
    elseif target == sha or (i == 1 and not completed(j)) then
      snapshot.journal, snapshot.text, snapshot.target = j, text, target
      if i ~= 1 or target ~= sha or j.result ~= "stopped" then break end
    end
  end
  -- The writer can exit between linking a reservation and saving its first journal.
  -- A green health verdict or an empty unit list cannot disprove that admission.
  local path = release_machine().release_claim_path(sha, F.data_dir())
  local bytes = F.read(path)
  if bytes == nil then
    if not claim_absent(F, path) then return nil, "cannot verify release reservation at " .. path end
  else
    local owner = decode(bytes)
    if not release_machine().valid_release_claim(owner, sha) then
      return nil, "invalid release reservation at " .. path
    end
    local j = snapshot.journal
    if not j or snapshot.target ~= sha or j.run ~= owner.run or j.operation ~= owner.run
      or type(j.start) ~= "table" or (j.start.no_deploy == true) ~= owner.no_deploy then
      return nil, "release reservation for " .. owner.run .. " has no matching journal; inspect " .. path
    end
    snapshot.claim = bytes
  end
  local j = snapshot.journal
  if j and snapshot.target == sha and (j.result == "stopped" or j.result == "stopped_at_until") then
    local stop = release_machine().release_claim_path(sha, F.data_dir(), host.sha256(snapshot.text))
    if F.read(stop) ~= nil or not claim_absent(F, stop) then
      return nil, "cannot confirm an unclaimed stop for " .. j.run .. "; inspect " .. stop
    end
  end
  return snapshot
end

local function read_cut(F, sha)
  local ok, snapshot, problem = pcall(cut_snapshot, F, sha)
  if not ok then return nil, "release inventory unreadable: " .. tostring(snapshot):sub(1, 160) end
  return snapshot, problem
end

-- AN INDEX-ONLY TIP IS NOT A NEW RELEASE (factory-boring item 11, measured 14/12: `wa factory release`, asked before
-- a landing finished, started a cut of the tip a release cut had just written - releases/index-linux.json and
-- nothing else). The last release is the newest entry of the index AT <sha>; <sha> carries its code when nothing
-- differs between them but releases/index-linux.json and the PRODUCT_VERSION line of
-- lua/core/build_identity.lua (ed6aa125f, v0.1.19: the index and "0.1.19" -> "0.1.20"). Unknown (no index, a commit
-- this checkout lacks) is never "the same".
local function last_release_of(F, repo, sha)
  -- The index is ~30 KB and a host command's stdout is clipped near 24 KB (item 25): the shell keeps the one entry.
  local code, text = sh(F, "set -o pipefail && git -C " .. q(repo) .. " show " .. q(sha .. ":releases/index-linux.json")
    .. " 2>/dev/null | jq -c '.releases[0] | {tag, commit}'")
  if code ~= 0 then return nil, "release index lookup failed (exit " .. code .. ")" end
  if text == "" then return nil end
  local newest = decode(text)
  local commit = type(newest) == "table" and tostring(newest.commit or "") or ""
  if commit == sha then return nil end
  if #commit ~= #sha or not commit:match("^%x+$") then return nil, "invalid release index entry" end
  local git = "git -C " .. q(repo) .. " "
  local pair = q(commit) .. " " .. q(sha)
  local ancestor = sh(F, git .. "merge-base --is-ancestor " .. pair)
  if ancestor == 1 then return nil end
  if ancestor ~= 0 then return nil, "cannot verify release ancestry" end
  local identity = "lua/core/build_identity.lua"
  local diff = git .. "diff --no-ext-diff --no-textconv --no-renames --ignore-submodules=none "
  local changed = sh(F, diff .. "--quiet " .. pair .. " -- . ':(exclude)releases/index-linux.json' ':(exclude)" .. identity .. "'")
  if changed == 1 then return nil end
  if changed ~= 0 then return nil, "cannot compare release inputs" end
  local rc, patch = sh(F, diff .. "--no-color -U0 " .. pair .. " -- " .. identity)
  -- Accept one version assignment replacement, not extra edits, file type or mode changes.
  local version = 'M%.PRODUCT_VERSION = "%d+%.%d+%.%d+"'
  if rc ~= 0 then return nil, "cannot compare release versions" end
  if patch ~= "" and not patch:match(
    '^diff %-%-git [^\n]+\nindex %x+%.%.%x+ 100644\n%-%-%- [^\n]+\n%+%+%+ [^\n]+\n'
    .. '@@ %-%d+ %+%d+ @@[^\n]*\n%-' .. version .. '\n%+' .. version .. '$') then return nil end
  return { tag = tostring(newest.tag or "?"), commit = commit }
end

local function installed_is(F, repo, installed, commit)
  if installed == commit then return true end
  if #installed < 7 or #installed >= #commit or commit:sub(1, #installed) ~= installed then return false end
  -- Resolve abbreviations to a unique Git object, not just a matching prefix.
  local code, resolved = sh(F, "git -C " .. q(repo) .. " rev-parse --disambiguate=" .. q(installed))
  return code == 0 and resolved == commit
end

local function admitted(code, out)
  if code == 124 or code == 125 or out:find("release: unknown(release_lane_admission_unknown)", 1, true) then return nil end
  if code ~= 0 then return false end
  if out:find("release: queued", 1, true) or out:find("release: done (run ", 1, true)
    or out:find("release: resuming run ", 1, true) then return true end
  return nil
end

-- One release decision, before either door can call a download, an index, or a current
-- install a success. Only the release door may dispatch, through the existing lane.
local function released(F, repo, root, door, facts, tip, sha, installed)
  local function hold(problem, j, state)
    facts[#facts + 1] = problem
    return answer(door, state or "release unknown", facts, j and ("wa land status --run " .. j.run) or "wa factory status",
      "reconcile read-only before continuing", 1)
  end
  local unit, problem = cut_running(F)
  if problem then return hold(problem) end
  local snapshot, why = read_cut(F, sha)
  if not snapshot and not unit then return hold(why) end
  if why then facts[#facts + 1] = why end
  local j = snapshot and snapshot.journal
  if j then
    facts[#facts + 1] = "cut " .. j.run .. " of " .. snapshot.target .. ": " .. tostring(j.result or "legacy receipt")
      .. (published(j.publish) and ("; node " .. j.publish.state) or "")
    if type(j.steps) == "table" then
      for _, name in ipairs(release_machine().STEPS) do
        local step = j.steps[name]
        if type(step) == "table" and step.state == "running" then facts[#facts + 1] = "journal: " .. name .. " running" end
      end
    end
  end
  if unit then
    facts[#facts + 1] = unit .. " is cutting a release; the unit alone does not identify its commit"
    -- The writer name is reused. Do not attribute an earlier invocation's log to it.
    if unit == "wa-release-cut-active.service" then
      return answer(door, "cutting", facts, "systemctl --user status " .. unit .. " --no-pager", "inspect the current writer")
    end
    local stamp = unit:match("cut%-(%d+)")
    local _, last = sh(F, "grep '^land:' " .. q(F.data_dir() .. "/release-lane/cut-" .. stamp .. ".log") .. " 2>/dev/null | tail -n 1 | cut -c1-200")
    if last ~= "" then facts[#facts + 1] = "last step: " .. last end
    return answer(door, "cutting", facts, "journalctl --user -u " .. unit .. " -n 30 --no-pager", "read this unit, not a new cut")
  end

  -- The download and Latest probes can take seconds. A new owner, a rewritten stop, or
  -- moving main invalidates the decision. This is a read fence, not an atomic lane lock.
  local function recheck()
    local now, failure = read_cut(F, sha)
    if not now then return hold(failure) end
    if now.names ~= snapshot.names or now.head ~= snapshot.head or now.text ~= snapshot.text
      or now.claim ~= snapshot.claim or main_tip(F, repo) ~= tip then
      return hold("release journal or origin/main changed during the check")
    end
    local owner, err = cut_running(F)
    if owner or err then return hold(err or (owner .. " took the release lane during the check")) end
  end

  if j and not completed(j) then
    if j.stopped_at then
      facts[#facts + 1] = "stopped at " .. tostring(j.stopped_at) .. ": " .. tostring(j.stop_detail or ""):gsub("[\r\n]", " "):sub(1, 300)
    end
    if snapshot.target ~= sha or snapshot.head ~= snapshot.text then
      return hold("the stopped or incomplete cut is not the latest cut of the requested tree", j, "cut incomplete")
    end
    if not recovery.resumable(j, release_machine()) then return hold("no unambiguous resume of this journal", j, "cut incomplete") end
    -- Collect admitted the original tree. Never override a subsequent red verdict on it.
    if health_of(F, sha) == "red" then return hold("factory health now judges this tree red", j, "main is red") end
    local blocked = recheck()
    if blocked then return blocked end
    if door == "next" then
      return answer(door, "cut stopped", facts, "wa factory release --commit " .. sha, "continue only this cut")
    end
    -- --run inherits the original signer, ring and no_deploy; never start a fresh cut as a fallback.
    local code, out, err = sh(F, "wa factory release --run " .. q(j.run) .. " --commit " .. sha
      .. " --expected-stop " .. host.sha256(snapshot.text), repo)
    for _, line in ipairs(lines_of(out ~= "" and out or err, 6)) do facts[#facts + 1] = line end
    if admitted(code, out) == nil then
      return hold("resume outcome unknown: " .. err:sub(1, 200), j, "resume unknown")
    end
    if code ~= 0 then
      M.inner_refusal(facts, out, err)
      return hold("resume did not confirm admission", j, "resume refused")
    end
    return answer(door, "cut resumed", facts, "wa land status --run " .. j.run, "check the same journal")
  end

  local gap, gap_code
  if sha == tip then
    local code, reason = sh(F, "bash -c " .. q('. "$1" && wa_release_latest_client_gap "$2" "$3"') .. " _ "
      .. q(root .. "/scripts/lib/release-latest.sh") .. " " .. q(repo) .. " " .. q(sha))
    gap_code = code
    if code == 0 and reason ~= "" then gap = reason; facts[#facts + 1] = gap end
  end
  local how, last, proof, rc, index_problem
  if installed and not gap and (not j or j.result) then
    if installed_is(F, repo, installed, sha) or M.loads_same(F, repo, root, installed, sha) then how = "installed"
    else
      last, index_problem = last_release_of(F, repo, sha)
      if last and installed_is(F, repo, installed, last.commit) then how = "current" end
    end
  end
  if not how then
    proof, rc = proven(F, repo, root, sha)
    if proof then how = "download"
    elseif j and j.result == "done" and type(j.plan) == "table" and j.plan.lua_only then how = "lua_only"
    else
      if not installed then last, index_problem = last_release_of(F, repo, sha) end
      if last then how = "index_only" end
    end
  end
  local blocked = recheck()
  if blocked then return blocked end
  if index_problem and (not how or gap) then return hold(index_problem, j) end
  if gap_code and gap_code ~= 0 then
    facts[#facts + 1] = "GitHub Latest client coverage unknown (exit " .. gap_code .. ")"
    if not how then return hold("cannot establish release coverage", j) end
  end
  if (not how or gap) and proof == nil then return hold("download proof unknown (exit " .. tostring(rc) .. ")", j) end
  if j and not j.result and how ~= "download" then
    return hold("legacy node receipt without download proof", j, "published, not yet installable")
  end
  if j and (not how or gap) then
    return hold("the existing cut does not prove a complete download; do not cut it again", j, "published, not yet installable")
  end
  return nil, how, j, last, gap, recheck
end

function M.release(F, opts)
  local door = "release" .. (opts.commit and (" --commit " .. short(opts.commit)) or "")
  local again = "wa factory status"
  local repo = F.repo()
  if not repo then return answer(door, "no checkout", { "the factory's checkout is unknown (WA_FACTORY_REPO)" }, again, nil, 2) end
  local root = M.scripts_root(F, repo)
  local fetched = fetch(F, repo)
  local tip = main_tip(F, repo)
  if fetched ~= 0 or not tip or #tip ~= 40 then return answer(door, "main unknown", { "cannot refresh origin/main" }, again, nil, 1) end
  local sha = tip
  if opts.commit then
    local code, named = sh(F, "git -C " .. q(repo) .. " rev-parse --verify -q --end-of-options " .. q(opts.commit .. "^{commit}"))
    if code ~= 0 or #named ~= 40 or not named:match("^%x+$") or sh(F, "git -C " .. q(repo) .. " merge-base --is-ancestor " .. named .. " origin/main") ~= 0 then
      return answer(door, "not on main", { tostring(opts.commit) .. " is not a verified commit on origin/main" }, again, nil, 1)
    end
    sha = named
  end
  local facts = { "commit " .. sha .. (opts.commit and "" or " (origin/main)") }
  local response, how, journal, last, gap, recheck = released(F, repo, root, door, facts, tip, sha)
  if response then return response end
  local tag = journal and type(journal.publish) == "table" and journal.publish.tag or nil
  if not gap and how == "download" then
    facts[#facts + 1] = "a release that installs " .. short(sha) .. " by download exists" .. (tag and (" (" .. tostring(tag) .. ")") or "")
    return answer(door, "released", facts, "wa factory deploy" .. (opts.commit and (" --commit " .. sha) or ""), "it installs it on this node")
  end
  -- A LUA-ONLY RELEASE PUBLISHES NO NODE RELEASE (land.lua: the cut's lua-scripts-only set, chosen when a published
  -- release holds this host program): its signed Lua-tree record is the release, and a tree node installs it.
  if not gap and how == "lua_only" then
    facts[#facts + 1] = tostring(journal.plan.lua_only)
    facts[#facts + 1] = "cut " .. tostring(journal.run) .. " signed the Lua-tree record; no node release, 0 component bytes"
    if opts.commit then return answer(door, "released (Lua only)", facts, "wa factory status", "no exact tree deploy; do not substitute main") end
    return answer(door, "released (Lua only)", facts, "wa factory deploy",
      "it installs the tree on this node; a node installed from a release (no checkout) needs the next compiled release")
  end
  if not gap and how == "index_only" then
    facts[#facts + 1] = short(sha) .. " carries the code of the last release " .. last.tag .. " (" .. short(last.commit)
      .. "): only release metadata differs, so a cut of it would publish the same program again"
    if opts.commit then return answer(door, "nothing to release", facts, "wa factory status", "the index names another commit", 1) end
    return answer(door, "nothing to release", facts, "wa factory deploy --commit " .. short(last.commit),
      "it installs " .. last.tag .. "; the next release is cut after the next landing", 1)
  end
  -- No release and no cut: has health judged this commit? (scripts/main-health.sh writes the one record.)
  -- GREEN IS ONE RULE (mission health-confirm-runs-rows, 14/12, with factory-boring item 4): health_of asks
  -- land.health_judgement, which judges green by land.health_record_green - the same rule the cut's admission
  -- reads, so a record red in its full run is green here only with a confirmation that ran.
  local judged, record = health_of(F, sha)
  if judged == "green" then
    facts[#facts + 1] = "factory health judged " .. short(sha) .. " green at " .. tostring(record.at)
    if type(record.confirmed_alone) == "table" and type(record.confirmed_alone.rows) == "table" then
      local parts = {}
      for _, row in ipairs(record.confirmed_alone.rows) do
        parts[#parts + 1] = tostring(row.row) .. " green alone " .. tostring(row.green) .. "/" .. tostring(row.ran)
      end
      if #parts > 0 then facts[#facts + 1] = "red in the full run, confirmed green alone: " .. table.concat(parts, ", ") end
    end
    -- PEERS ARE NOT PART OF THIS NODE'S RELEASE (factory-steps-1-3 item A, measured 08/12): the last three cuts each
    -- published and then exited 1 on the openclaw peer deploy, so a release that had shipped read as failed. The
    -- cut publishes, signs and proves itself here; a peer takes the release when it is updated, and its failure is
    -- that peer's, never this release's. With the deploy skipped, canaries asks this node only ("fleet: not asked").
    local blocked = recheck()
    if blocked then return blocked end
    local ccode, cout, cerr = sh(F, "wa factory release --commit " .. sha .. " --no-deploy", repo)
    for _, line in ipairs(lines_of(cout ~= "" and cout or cerr, 12)) do
      if line:match("^release: queued") or line:match("^release: refused") or line:match("^release: unknown") then facts[#facts + 1] = line end
    end
    if admitted(ccode, cout) == nil then
      facts[#facts + 1] = "cut admission not confirmed: " .. cerr:sub(1, 200)
      return answer(door, "cut unknown", facts, "wa factory status", "check ownership before retrying", 1)
    end
    if ccode ~= 0 then
      M.inner_refusal(facts, cout, cerr)
      return answer(door, "cut refused", facts, "wa factory status", "check ownership before retrying", 1)
    end
    facts[#facts + 1] = "peers are not deployed by this release (--no-deploy): each takes it when it is updated"
    return answer(door, "cut started", facts, opts.commit and "wa factory status" or "wa factory next", cut_hint(F) .. "; this only reads")
  end
  if judged == "red" then
    facts[#facts + 1] = "factory health judged " .. short(sha) .. " red at " .. tostring(record.at)
    for index, row in ipairs(type(record.failed) == "table" and record.failed or {}) do
      if index > 8 then break end
      facts[#facts + 1] = "red: " .. (type(row) == "table" and tostring(row.row or row.name or json.encode(row)) or tostring(row)):sub(1, 200)
    end
    facts[#facts + 1] = "log: " .. tostring(record.log)
    return answer(door, "main is red", facts, "wa factory status", "a red main is not released: the health lane names what it reverted and what is left", 1)
  end
  facts[#facts + 1] = judged == "not judged" and ("factory health measured " .. short(sha) .. " and judged nothing: " .. tostring(record.reason or "no reason recorded"):sub(1, 200))
    or ("factory health has not judged " .. short(sha) .. " yet" .. (record.sha and (" (its newest verdict is for " .. short(record.sha) .. ")") or ""))
  local group = tostring(F.read(repo .. "/.git/wa-factory/health.pid") or ""):match("%d+")
  local alive = group and sh(F, "kill -0 -- -" .. group .. " 2>/dev/null")
  if alive and alive ~= 0 and alive ~= 1 then return answer(door, "health unknown", facts, again, "health owner check failed", 1) end
  if alive == 0 then
    facts[#facts + 1] = "a health run is alive (process group " .. group .. ")"
    return answer(door, "health is judging", facts, again, health_hint(F, repo) .. "; this only reads")
  end
  if opts.commit and sha ~= tip then
    return answer(door, "not judged", facts, again, "a health run on main would judge a different commit", 1)
  end
  local blocked = recheck()
  if blocked then return blocked end
  local hcode = sh(F, "setsid -f nice -n 19 bash " .. q(repo .. "/scripts/factory-health.sh") .. " --repo " .. q(repo) .. " >/dev/null 2>&1 < /dev/null")
  facts[#facts + 1] = hcode == 0 and "started factory health beside the train" or "factory health could not be started"
  return answer(door, hcode == 0 and "health started" or "health not started", facts, again,
    hcode == 0 and (health_hint(F, repo) .. "; this only reads") or nil, hcode == 0 and 0 or 1)
end

-- -------------------------------------------------------------------------------------------- wa factory deploy

-- IS THE PROTOCOL PATH SHUT BY SOMETHING THAT IS NOT THIS COMMIT? A reservation from an earlier install that never
-- settled closes it for every later protocol deploy (`prior_protocol_effect_unsettled`), and the refusal lands in the
-- request's own state a moment AFTER the request is written - so a door that asked and read the answer saw nothing
-- wrong (measured 07/12 14:44: the door asked, the sentinel wrote the file, and the refusal appeared in state.json a
-- second later; installed did not move). The sentinel publishes that fact (`protocol retirement-status`), so the door
-- reads it BEFORE it asks and never writes a request that can only fail.
local function open_reservation(F, sentinel)
  local code, out, err = sh(F, q(sentinel) .. " protocol retirement-status")
  if code ~= 0 then
    -- On a first install retirement-status has no protocol-effect.json to read. Distinguish that
    -- from a missing receipt, an unreadable reservation or a sentinel that could not answer.
    if code == 1 and err:find("(os error 2)", 1, true) then
      local dir = F.data_dir() .. "/sentinel"
      local effect = q(dir .. "/protocol-effect.json")
      local rc, absent = sh(F, "test -x " .. q(dir) .. " && ! test -e " .. effect .. " && ! test -L " .. effect .. " && echo absent")
      if rc == 0 and absent == "absent" then return nil end
    end
    return nil, "retirement-status failed (exit " .. code .. ")"
  end
  local value = decode(out)
  if type(value) ~= "table" or type(value.released) ~= "boolean" then return nil, "invalid retirement-status response" end
  if not value.released then return tostring(value.id or "unknown id") end
end

local function installed_commit()
  local update = dofile("lua/core/update.lua")
  local install = update.install_dir()
  local record = update.installed_record(install) or {}
  return trim(record.source_commit_hint or record.commit or ""), install, update
end
M.installed = installed_commit

-- Is the process running this door older than the installed tree? lua/core/update_banner.lua owns the answer
-- (running_stale); a seam here so a row can say yes without a second install.
function M.session_stale()
  local ok, banner = pcall(dofile, "lua/core/update_banner.lua")
  if not ok or type(banner) ~= "table" or type(banner.running_stale) ~= "function" then return nil end
  local answered, stale = pcall(banner.running_stale)
  return answered and stale or nil
end

-- DOES <sha> CHANGE ANYTHING THIS NODE LOADS SINCE <installed>? (factory-steps-1-3 item A, measured 08/12.) A release cut
-- writes its own commit onto main (releases/index-linux.json), and a Lua-only install records the commit its tree came
-- from, so the tip and the install differed by name forever: every `wa factory deploy` - "this only reads" - asked
-- the sentinel again for a byte-identical tree (20.9 s, 03:23Z). Comparing two complete digests cost >2s even for
-- docs and missed shipped UI, jobs and skills. Worse, a disk walk can't see a Lua file removed from the checkout.
-- Compare the two commits directly. Disable rename folding so moving a shipped file out still counts as a removal.
function M.loads_same(F, repo, root, installed, sha)
  if type(installed) ~= "string" or #installed < 7 or #installed > 40 or not installed:match("^%x+$")
    or type(sha) ~= "string" or #sha ~= 40 or not sha:match("^%x+$") then return false end
  local verdict = dofile("lua/core/deploy_verdict.lua")
  -- The pipeline and the root AGENTS documents staged by lua-tree.sh remain conservative guards in addition
  -- to the installer declaration. That declaration is itself under scripts/, so it must match at both ends.
  local script = [=[
    . "$1/scripts/lib/node-binaries.sh" || exit 2
    declare -F wa_compiled_input >/dev/null || exit 2
    cd -- "$2" || exit 2
    # rev-parse <prefix> alone would let a same-named branch override an installed object.
    a=$(git rev-parse --disambiguate="$3") || exit 2
    b=$4
    [[ "$a" =~ ^[0-9a-f]{40}$ ]] || exit 2
    [ "$(git cat-file -t "$a")" = commit ] && [ "$(git cat-file -t "$b")" = commit ] || exit 2
    git cat-file blob "$b:$5" && printf '\0' || exit 2
    git diff --no-ext-diff --no-textconv --no-renames --ignore-submodules=none --name-only -z "$a" "$b" -- |
      while IFS= read -r -d '' path; do
        case "$path" in scripts/*|AGENTS.*.md) exit 1 ;; esac
        if wa_compiled_input "$path"; then exit 1; else [ "$?" = 1 ] || exit 2; fi
        printf '%s\0' "$path" || exit 2
      done
  ]=]
  local result = F.run("timeout 60 bash -o pipefail -c " .. q(script) .. " _ " .. q(root) .. " " .. q(repo)
    .. " " .. q(installed) .. " " .. q(sha) .. " " .. q(verdict.MANIFEST))
  if not result or result.code ~= 0 or dofile("lua/core/command_output.lua").truncated(result) then return false end
  local declaration, changes = (result.stdout or ""):match("^([^%z]+)%z(.*)$")
  if not changes or (changes ~= "" and changes:sub(-1) ~= "\0") then return false end
  local paths = {}
  for path in changes:gmatch("[^%z]+") do paths[#paths + 1] = path end
  local manifest = decode(declaration)
  -- A missing list must not turn a whole class of files into a no-op.
  if type(manifest) ~= "table" then return false end
  for _, key in ipairs({ "directories", "files", "globs", "wave_closure_files" }) do
    local rules = manifest[key]
    if type(rules) ~= "table" or #rules == 0 then return false end
    for _, rule in ipairs(rules) do if type(rule) ~= "string" or rule == "" then return false end end
  end
  return verdict.decide(paths, manifest).verdict == verdict.NONE and verdict.ships(verdict.MANIFEST, manifest)
end

function M.deploy(F, opts)
  local door = "deploy" .. (opts.commit and (" --commit " .. short(opts.commit)) or "")
  local again = "wa factory deploy" .. (opts.commit and (" --commit " .. opts.commit) or "")
  -- READING IS ITS OWN COMMAND (factory-steps-1-3 item A, measured 08/12): `wa factory deploy` with no flag ASKS when the
  -- target is not installed, so a "this only reads" follow-up of the same words wrote a second request and restarted
  -- the node (03:23Z). Every follow-up this door prints is `--status`, which never writes a request.
  local repo = F.repo()
  if not repo then return answer(door, "no checkout", { "the factory's checkout is unknown (WA_FACTORY_REPO)" }, again, nil, 2) end
  local root = M.scripts_root(F, repo)
  fetch(F, repo)
  local sha = main_tip(F, repo)
  -- THE TREE PATH INSTALLS THE CHECKOUT, NOT ORIGIN/MAIN (measured 08/12): scripts/deploy.sh installs the canonical
  -- checkout's HEAD, and a release cut pushes its own commit (releases/index-linux.json) straight to origin/main,
  -- so the checkout stood at ebe2f2d43 under an origin/main of 05a218c73 - and every `wa factory deploy` asked for
  -- 05a218c73 and got ebe2f2d43 again, a node restart each time. With no --commit, the target is what the tree path
  -- will install: the checkout's HEAD when it is behind origin/main, and the answer says so. The next landing moves it.
  local head_behind = nil
  if not opts.commit and sha then
    local hcode, head = sh(F, "git -C " .. q(repo) .. " rev-parse HEAD")
    head = trim(head or "")
    if hcode == 0 and head:match("^%x+$") and #head >= 7 and head ~= sha
        and sh(F, "git -C " .. q(repo) .. " merge-base --is-ancestor " .. head .. " " .. sha) == 0 then
      head_behind = sha
      sha = head
    end
  end
  if opts.commit then
    local code, named = sh(F, "git -C " .. q(repo) .. " rev-parse --verify -q --end-of-options " .. q(opts.commit .. "^{commit}"))
    if code ~= 0 or #named ~= 40 or not named:match("^%x+$") then
      return answer(door, "unknown commit", { tostring(opts.commit) .. " did not resolve to a full commit in this checkout" },
        "git -C " .. q(repo) .. " rev-parse --verify --end-of-options " .. q(opts.commit .. "^{commit}"), "check the target before deploying", 1)
    end
    sha = named
    again = "wa factory deploy --commit " .. sha
  end
  local read_again = again .. " --status"
  if not sha then return answer(door, "main unknown", { "origin/main could not be read in " .. repo }, again, nil, 1) end
  local installed, install, update = M.installed()
  local facts = { "target " .. short(sha) .. (opts.commit and "" or (head_behind and " (the checkout's HEAD)" or " (origin/main)")) .. ", installed " .. (installed ~= "" and short(installed) or "unknown") }
  if head_behind then
    facts[#facts + 1] = "origin/main is " .. short(head_behind) .. ", ahead of the checkout: the tree path installs the checkout (scripts/deploy.sh), and the next landing moves it"
  end
  local same = update.same_commit(installed, sha)
  local verified_commit = sha
  if not opts.commit and not same and M.loads_same(F, repo, root, installed, sha) then
    same, verified_commit = true, installed
    facts[#facts + 1] = short(sha) .. " changes nothing this node loads since " .. short(installed) .. " (same compiled inputs and shipped files)"
  end
  if same then
    -- For a byte-equivalent tip the record still names the installed commit.
    -- Keep the diagnostic on that same commit, and never take tail's exit as proof.
    local verify = "bash " .. q(root .. "/scripts/verify-deployed.sh") .. " --commit " .. q(verified_commit)
    local vcode, vout = sh(F, "set -o pipefail && timeout 50 " .. verify .. " 2>&1 | tail -n 1", repo)
    local passed = vcode == 0 and vout:match("^verify%-deployed: PASS %([1-9]%d* checks%)$")
    if passed or vout:match("^verify%-deployed: FAILED ") then
      facts[#facts + 1] = vout:sub(1, 200)
    else
      facts[#facts + 1] = "no valid verification result (exit " .. vcode .. ")"
    end
    if passed then
      -- THE SESSION READING THIS IS A PROCESS TOO (factory-steps-1-3 item A): the node verifies, but the process that
      -- asked may have started before the install, and then it runs the older tree (08/12). It names itself.
      local stale = M.session_stale()
      if type(stale) == "table" and stale.stale then
        facts[#facts + 1] = stale.why
        return answer(door, "installed, this session is stale", facts, "restart this session: it runs the tree it started with")
      end
      -- THE ENGINE HALF, ADVISORY (factory-ground-up item 1 (b), 10/12): the newest signed engine release, verified and
      -- installed into a preview, compared pin by pin with the live components. It writes nothing live and never
      -- changes this answer; it is the record the switch to the engine's deploy is judged on.
      if sh(F, "test -f " .. q(root .. "/scripts/engine-deploy.sh")) == 0 then
        local _, eout = sh(F, "timeout 60 bash " .. q(root .. "/scripts/engine-deploy.sh") .. " 2>&1 | tail -n 8", repo)
        local line = eout:match("engine%-deploy compare ([^\n]+)") or eout:match("engine_deploy_failed: ([^\n]+)")
        if line then facts[#facts + 1] = "engine (advisory): " .. line:sub(1, 240) end
      end
      return answer(door, "installed", facts, "none - this node runs " .. short(verified_commit) .. " and the install verifies")
    end
    return answer(door, "installed, not verified", facts, verify, "it names each check that differs", 1)
  end

  local sentinel = install .. "/" .. update.sentinel_name()
  local _, status = sh(F, q(sentinel) .. " status 2>&1 | head -n 40")
  local waiting = status:match("waiting%s+deploy%s+target commit[^\n]*")
  if waiting and waiting:find(sha, 1, true) then
    -- The sentinel's own line, up to its advice: what the caller does next is this door's last line, once.
    facts[#facts + 1] = "the sentinel holds a request for it: " .. trim((waiting:gsub(";? ?next:.*$", ""))):sub(1, 260)
    for holder in status:gmatch("\n%s+busy%s+([^\n]+)") do facts[#facts + 1] = "held by: " .. trim(holder):sub(1, 160) end
    -- status prints the same target for a tree snapshot and an immutable expected_sha.
    if opts.commit and not opts.status then
      return answer(door, "deploy pending", facts, read_again, "a queued target does not prove a pin; check the install after it settles", 1)
    end
    return answer(door, "queued", facts, read_again,
      "it runs when no turn the NODE runs is in flight (bound 180 s, then it comes back once when the node is quiet); this only reads")
  end
  local _, unit = sh(F, "systemctl --user list-units 'wa-deploy-*' --state=active,activating --plain --no-legend 2>/dev/null | awk '{print $1}' | tail -n 1")
  if unit ~= "" then
    facts[#facts + 1] = unit .. " is installing"
    if opts.commit and not opts.status then
      return answer(door, "deploy in progress", facts, read_again, "the unit does not prove its target; check the install after it settles", 1)
    end
    return answer(door, "installing", facts, read_again, "no ledger times the sentinel's install yet, so no duration is quoted; this only reads")
  end
  -- What the last installer said about THIS commit (the sentinel's deploy.out, from its last unit header).
  local log = F.data_dir() .. "/sentinel/deploy.out"
  local _, last = sh(F, "f=" .. q(log) .. "; n=$(grep -n -- '--- deploy unit wa-deploy-' \"$f\" 2>/dev/null | tail -n 1 | cut -d: -f1); [ -n \"$n\" ] && tail -n +\"$n\" \"$f\" | grep -E '^--- deploy unit|^deploy: (refused|installed|post-swap)' | cut -c1-400")
  if last:find(short(sha), 1, true) and not opts.again then
    local refused = last:match("deploy: refused[^\n]*")
    if refused then
      facts[#facts + 1] = "the last installer refused it: " .. refused:sub(1, 320)
      facts[#facts + 1] = "log: " .. log
      return answer(door, "refused", facts, again .. " --again", "only after what the refusal names is settled: asking again as it stands is refused again", 1)
    end
  end
  if opts.status then
    facts[#facts + 1] = "not installed; --status asks nothing"
    return answer(door, "not installed", facts, again, "it asks the sentinel to install it")
  end
  local is, proof_code = proven(F, repo, root, sha)
  local who = whoami(F, repo, root, opts.session)
  if type(who.session) ~= "string" or who.session == "" then
    facts[#facts + 1] = "which session asks is unknown: " .. tostring(who.session_why)
    return answer(door, "session unknown", facts, again .. " --session <your session id>", "the sentinel reports the outcome to it", 1)
  end
  -- The owner is the node's own answer about that session (GET /session/owner), which the protocol proves it by.
  local port = status:match("port (%d+)") or "8799"
  local owner_code, owner_json = sh(F, "curl -s -m 4 -G --data-urlencode " .. q("id=" .. who.session) .. " http://127.0.0.1:" .. port .. "/session/owner")
  local binding = owner_code == 0 and decode(owner_json)
  local owner = type(binding) == "table" and type(binding.session) == "table" and binding.session.user_id
  if type(owner) ~= "string" or owner == "" then
    facts[#facts + 1] = "the node did not say who owns session " .. who.session .. " (GET /session/owner on port " .. port .. ")"
    return answer(door, "owner unknown", facts, again, "when the node answers: wa-sentinel status says whether it is up", 1)
  end
  local reason = "wa factory deploy: install " .. short(sha) .. (opts.commit and "" or " (origin/main)")
  local function request(protocol)
    local command = q(sentinel) .. " request deploy --if-no-pending"
    if protocol then command = command .. " --expected-sha " .. sha .. " --owner " .. q(owner) end
    return sh(F, command .. " --session " .. q(who.session)
      .. " --prompt " .. q("The deploy of " .. short(sha) .. " settled. Run: " .. read_again)
      .. " --reason " .. q(reason .. (protocol and "" or " (tree path: the protocol path is shut)")), repo)
  end

  local rcode, rout, rerr
  local next_check, note
  if is ~= true then
    if proof_code == 1 then
      facts[#facts + 1] = "target_not_proven: no release installs " .. short(sha) .. " by download"
      next_check, note = "wa factory release --commit " .. sha, "an exact deploy needs a downloadable release"
    else
      facts[#facts + 1] = "download proof unknown: " .. (proof_code == 124 and "timed out after 45 s" or "check exited " .. proof_code)
      next_check = "bash " .. q(root .. "/scripts/check-release-complete.sh") .. " --repo " .. q(repo) .. " " .. sha
    end
  else
    facts[#facts + 1] = "a release installs " .. short(sha) .. " by download"
    local prior, unknown = open_reservation(F, sentinel)
    if not prior and not (opts.commit and unknown) then
      facts[#facts + 1] = "asking for its exact source (--expected-sha " .. sha .. ")"
      rcode, rout, rerr = request(true)
      local said = rout .. "\n" .. rerr
      if rcode ~= 0 and said:find("prior_protocol_effect_unsettled", 1, true) then
        prior = said:match('prior_protocol_effect_unsettled:%s*"?([%w%-]+)') or "unknown id"
      end
    end
    if prior then
      facts[#facts + 1] = "prior_protocol_effect_unsettled: an earlier reservation (" .. prior .. ") blocks the protocol path"
      next_check, note = q(sentinel) .. " protocol retirement-status", "inspect the earlier effect; do not replay it"
    elseif opts.commit and unknown then
      facts[#facts + 1] = "protocol reservation unknown: " .. unknown
      next_check, note = q(sentinel) .. " protocol retirement-status", "check the reservation before requesting a deploy"
    end
  end
  if next_check then
    -- A tree request has no expected_sha. Even equality with main NOW cannot pin what runs later.
    if opts.commit then
      facts[#facts + 1] = "--commit requires --expected-sha; the tree path cannot pin " .. sha .. "; no tree request sent"
      return answer(door, "request refused", facts, next_check, note, 1)
    end
    facts[#facts + 1] = "asking for the tree path: it builds or downloads from the checkout, as wa update does"
    rcode, rout, rerr = request(false)
  end
  local file = (rout .. "\n" .. rerr):match("requested deploy:%s*([^\r\n]+)")
  if rcode ~= 0 or not file then
    for _, line in ipairs(lines_of(rerr ~= "" and rerr or rout, 3)) do facts[#facts + 1] = line:sub(1, 300) end
    return answer(door, "request refused", facts, q(sentinel) .. " status", "check for a pending request before retrying", 1)
  end
  facts[#facts + 1] = "asked the sentinel: " .. trim(file)
  return answer(door, "requested", facts, read_again,
    "the sentinel installs it when no turn the NODE runs is in flight - a turn in your own CLI holds nothing; this only reads")
end

-- ---------------------------------------------------------------------------------------------- wa factory next

-- The one command that is due on this node, from the two facts that decide it: what is installed, and whether a
-- release of main's tip exists. A branch that is not on main is its owner's to name (wa factory land <branch>).
function M.next(F)
  local repo = F.repo()
  if not repo then return answer("next", "no checkout", { "the factory's checkout is unknown (WA_FACTORY_REPO)" }, "wa factory status", nil, 2) end
  local root = M.scripts_root(F, repo)
  local fetched = fetch(F, repo)
  local sha = main_tip(F, repo)
  if fetched ~= 0 or not sha or #sha ~= 40 then return answer("next", "main unknown", { "cannot refresh origin/main" }, "wa factory status", nil, 1) end
  local installed = M.installed()
  local facts = { "origin/main " .. short(sha) .. ", installed " .. (installed ~= "" and short(installed) or "unknown") }
  local response, how, journal, last, gap = released(F, repo, root, "next", facts, sha, sha, installed)
  if response then return response end
  if not gap then
    if how == "installed" then
      return answer("next", "up to date", facts, "none - this node runs origin/main; a new change starts with: wa factory land <branch>")
    end
    if how == "current" then
      facts[#facts + 1] = "installed release " .. last.tag .. " (" .. short(last.commit) .. "); origin/main differs only in release metadata"
      return answer("next", "up to date", facts, "none - this node runs the current release; a new change starts with: wa factory land <branch>")
    end
    if how == "index_only" then
      facts[#facts + 1] = short(sha) .. " carries the code of the last release " .. last.tag .. " (" .. short(last.commit) .. "): only release metadata differs"
      return answer("next", "the last release is main's code", facts, "wa factory deploy --commit " .. short(last.commit), "it installs " .. last.tag)
    end
    if how == "download" then
      facts[#facts + 1] = "a release installs " .. short(sha) .. " by download"
      return answer("next", "a release waits to be installed", facts, "wa factory deploy")
    end
    if how == "lua_only" then
      facts[#facts + 1] = "cut " .. tostring(journal.run) .. " released " .. short(sha) .. " as a Lua-tree record (no node release)"
      return answer("next", "a Lua-only release waits to be installed", facts, "wa factory deploy",
        "it installs the tree on this node; a node installed from a release (no checkout) needs the next compiled release")
    end
    facts[#facts + 1] = "no release installs " .. short(sha) .. " by download yet"
  end
  -- A RED MAIN IS RED HERE TOO (factory-boring item 4): the same judgement `wa factory release` refuses by.
  local judged, record = health_of(F, sha)
  if judged == "red" then
    facts[#facts + 1] = "factory health judged " .. short(sha) .. " red at " .. tostring(record.at)
    return answer("next", "main is red", facts, "wa factory status", "a red main is not released: the health lane names what it reverted and what is left")
  end
  return answer("next", gap and "a public client cut is due" or "main is not released", facts, "wa factory release")
end

-- ------------------------------------------------------------------------------------------------------ the CLI

local FLAGS = {
  land = { ["--check"] = "flag", ["--session"] = "value", ["--approve"] = "flag", ["--again"] = "flag" },
  release = { ["--commit"] = "value" },
  deploy = { ["--commit"] = "value", ["--session"] = "value", ["--again"] = "flag", ["--status"] = "flag" },
  next = {},
}

-- THE FLAGS THAT ONLY MEAN "run the same verb again" ARE RETIRED (EVOLUTION-PLAN.md section 5, 12/12): --again
-- survives on land and deploy, where it means re-prove and ignore the cached proof; --resume is gone here, because a
-- door asked again continues the same work - a stopped cut, a proof in flight - and a flag for that was a second
-- spelling of the verb. Refused BY NAME: the reader is told the word that works, not only the one that does not.
local RETIRED = {
  land = { ["--resume"] = "--resume is retired: ask the door again (wa factory land <branch>) and it continues the same proof" },
  release = {
    ["--resume"] = "--resume is retired: ask the door again (wa factory release) and it continues the same stopped cut",
    ["--again"] = "--again survives on land and deploy only (it re-proves and ignores the cached proof); this door asked again continues the same cut",
  },
  deploy = { ["--resume"] = "--resume is retired: ask the door again (wa factory deploy) and it reads the same install and names the next step" },
  next = {
    ["--resume"] = "--resume is retired, and this door changes nothing: wa factory next names the one command that is due",
    ["--again"] = "--again survives on land and deploy only, and this door changes nothing: wa factory next names the one command that is due",
  },
}

-- An argument a door does not declare is refused by name (law 6): nothing is read as a branch by accident.
function M.parse(verb, args)
  local opts, known = {}, FLAGS[verb]
  local index = 3
  while args[index] do
    local arg = tostring(args[index])
    if known[arg] == "value" then
      opts[arg:sub(3)] = args[index + 1]
      if not args[index + 1] then return nil, arg .. " needs a value" end
      index = index + 1
    elseif known[arg] == "flag" then opts[arg:sub(3)] = true
    elseif type(RETIRED[verb]) == "table" and RETIRED[verb][arg] then return nil, RETIRED[verb][arg]
    elseif arg:sub(1, 1) == "-" then return nil, "unknown argument " .. arg
    elseif verb == "land" and not opts.branch then opts.branch = arg
    else return nil, "unknown argument " .. arg end
    index = index + 1
  end
  if opts.check and (opts.approve or opts.again or opts.session) then
    return nil, "--check runs alone; it does not start or approve work"
  end
  return opts
end

function M.cli(F, args)
  local verb = tostring(args[2] or "")
  local opts, problem = M.parse(verb, args)
  if not opts then
    io.stderr:write("wa factory " .. verb .. ": " .. tostring(problem) .. " (wa factory " .. verb .. " --help)\n")
    return 2
  end
  local a = M[verb](F, opts)
  print(table.concat(M.lines(a), "\n"))
  return a.code
end

return M
