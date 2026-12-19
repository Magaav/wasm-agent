-- `/update`: deploy this node's own tree through the gate.
--
-- The node cannot replace itself. The stop is the last command a run executes, and `deploy.sh` /
-- `upgrade.sh` refuse to run inside a run for exactly that reason. So nothing here updates
-- anything: it answers whether there is a runtime tree, whether the sentinel that could perform the
-- deploy is installed, and whether the tree is in a state the gate will accept - and, when the
-- answer is "deploy it", writes exactly one request into the sentinel's drop-box. The sentinel
-- performs it when the node is idle.
--
-- The request is a *deploy*, not an `upgrade --binary`, and that distinction is the whole of it: an
-- upgrade installs the node and the UI, while a deploy installs the node, the UI, the sentinel, the scripts
-- and the job templates as ONE commit, and records that commit. What a deploy does to the bytes (read from
-- scripts/deploy.sh, 03/12): it takes a published build of this commit when one is accepted, or compiles it
-- (`cargo build --release --offline`); it stages the Lua tree and the pinned components; and before it goes
-- near the running node it PROVES THE CANDIDATE ALIVE, which is not a test suite - the embedded-runtime check
-- (scripts/check-embedded-runtime.lua, skipped when the shipping build's receipt already proved these bytes),
-- the staged-component proof, and `wa serve` on a scratch port and scratch home that must answer `/health`
-- and `/` within ~10 s (`wa_phase proving`). deploy.sh and upgrade.sh run no scripts/test*, no fast.sh and no
-- gate: the factory proves a commit before it lands, the node only proves the bytes start and answer.
-- `/update` used to write the upgrade form, and that left a mixed install behind - measured: a new
-- binary with the scripts of an older install, one of them (`deploy.sh`) ten lines behind the tree,
-- and a record whose commit was only a hint (`source_provenance=unverified-binary`).
--
-- Which is why the answer says `queued` and never `updated`. A queued request that never appears
-- in the sentinel's `done/` did not happen, and a command that says "updated" before that is a
-- claim nobody can support. `next` always says where the record will land.
--
-- The decision is a pure function of the facts, so it is testable without a tree, a build or a
-- sentinel: `M.verdict(facts)` takes what was observed and returns what to say.
local M = {}

local json = dofile("lua/vendor/json.lua")
local platform = dofile("lua/core/platform.lua")
local paths = dofile("lua/core/paths.lua")
local release = dofile("lua/core/release.lua")
-- Loaded at module load, never lazily: a row that swaps host for a stub after loading this module would
-- otherwise resolve the dofile through the stub (lua_root_unreadable, factory-boring item 25).
local exec_stdout = dofile("lua/core/exec_stdout.lua")
-- The pins store (lua/core/pins.lua): the one record of "this node was put here on purpose".
local pins = dofile("lua/core/pins.lua")
local hooks = dofile("lua/core/hooks.lua")

-- The sentinel owns the other side of replacement, so it is also the only actor that can prove the
-- new node came back before resuming the conversation. Keep this server-owned: a browser may choose
-- which of its threads to continue, but it may not inject a different post-deploy instruction.
M.CONTINUATION_PROMPT = "The update request settled; report its result, verify the node if it changed, and continue this session."

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function slashes(path)
  -- A recorded Windows path (`C:\a\b`) is unusable by the POSIX shell this node runs commands in,
  -- and `\` inside a single-quoted word is a literal backslash that bash then hands to a native
  -- git as an escape. Forward slashes are read by both.
  return (tostring(path or ""):gsub("\\", "/"))
end

local function quote(value)
  return "'" .. tostring(value or ""):gsub("'", "'\\''") .. "'"
end

local function first_line(text)
  return (tostring(text or ""):match("^%s*([^\r\n]*)") or "")
end

local function read(path)
  if not path then return nil end
  local ok, text = pcall(host.read_file, path)
  return (ok and text) or nil
end

local function exists(path)
  if not path or path == "" then return false end
  -- Answered WITHOUT reading the file. `read` goes through `host.read_file`, which is
  -- `std::fs::read_to_string`: it decodes UTF-8, so reading a compiled binary always fails and returns
  -- nil. This module asked "is anything built?" and "is the sentinel installed?" by reading exactly those
  -- binaries, so it reported `nothing_built` while its own build sat in the tree, and no /update could
  -- install anything on any machine. A shell test asks the same question and never looks at the bytes.
  -- `host.exec` returns the operation wrapper as JSON, whose `code` says whether the command succeeded.
  if not host.exec then return read(path) ~= nil end
  local ok, raw = pcall(host.exec, "test -s \"" .. tostring(path) .. "\"", "")
  if not ok or type(raw) ~= "string" then return read(path) ~= nil end
  return raw:find('"code":0', 1, true) ~= nil
end

local function shell(command)
  local ok, raw = pcall(host.exec, command, "")
  if not ok then return nil end
  local ok2, decoded = pcall(json.decode, raw)
  return (ok2 and type(decoded) == "table") and decoded or nil
end

local function lines(text)
  local count = 0
  for line in tostring(text or ""):gmatch("[^\r\n]+") do
    if trim(line) ~= "" then count = count + 1 end
  end
  return count
end

-- ---- who can perform a request ---------------------------------------------

-- `wa-sentinel request` writes a file and returns. The *watcher* is what performs it, so a request
-- written while no watcher is running is a claim with no actor - and that is the shape this file used
-- to report as `queued`. Measured on this machine: a deploy request sat in the box for over an hour
-- while the install stayed on the old commit, and the command that wrote it had already said the
-- sentinel would deploy the tree.
--
-- The sentinel proves its own OS-held lifetime lock without asking this node's
-- health route. Unknown/legacy identity is a refusal, never a recycled-PID claim.
local function watcher_probe(binary)
  local result = shell(quote(binary) .. " preflight")
  if not result or result.code ~= 0 then return nil, result and trim(result.stderr or result.stdout) or "preflight unavailable" end
  local ok, probe = pcall(json.decode, exec_stdout.full(result) or "")
  if not ok or type(probe) ~= "table" or probe.schema ~= 1 or probe.ownership ~= "watcher_lifetime_lock" or
     not probe.capabilities or not probe.capabilities.health_free or not probe.capabilities.atomic_deploy_dedupe then
    return nil, "sentinel lacks verified health-free preflight and atomic deploy admission"
  end
  return probe
end

-- ---- where things are ------------------------------------------------------

-- The install directory, by the same rule the sentinel uses to find the node it restarts. The two
-- disagreeing about which binary is "the node" is the kind of bug that reads as a working update.
function M.install_dir()
  local explicit = host.getenv and host.getenv("WA_INSTALL_DIR")
  if explicit and explicit ~= "" then return slashes(explicit) end
  if platform.os() == "windows" then
    local base = host.getenv and host.getenv("LOCALAPPDATA")
    if base and base ~= "" then return slashes(base) .. "/wasm-agent" end
  end
  return slashes(paths.home()) .. "/.local/bin"
end

function M.binary_name() return platform.os() == "windows" and "wa.exe" or "wa" end

function M.sentinel_name() return platform.os() == "windows" and "wa-sentinel.exe" or "wa-sentinel" end

-- The tree this node is running from. `runtime-worktree.txt` is written at install time and is the
-- authority; a node started straight out of a checkout (dev mode) has no such record, and there the
-- working directory is the only evidence there is. It says which one it used rather than implying
-- the first.
function M.runtime_tree(install)
  local recorded = trim(first_line(read(install .. "/runtime-worktree.txt")))
  if recorded ~= "" then return slashes(recorded), "runtime-worktree.txt" end
  local cwd = slashes(platform.cwd())
  if cwd ~= "" and exists(cwd .. "/rust/Cargo.toml") then return cwd, "working-directory" end
  return nil, nil
end

local function git(tree, arguments)
  local result = shell("git -C " .. quote(tree) .. " " .. arguments .. " 2>/dev/null")
  if not result or result.code ~= 0 then return nil end
  return tostring(result.stdout or "")
end

local function installed_record(install)
  local record = {}
  for line in tostring(read(install .. "/installed.txt") or ""):gmatch("[^\r\n]+") do
    local key, value = line:match("^([^=]+)=(.*)$")
    if key then record[trim(key)] = trim(value) end
  end
  return record
end

-- Exported for the release check: what this install *says* it is (`commit=`, and `release=` since the
-- release feed landed). It stays the one reader of `installed.txt`, so the version a check compares
-- and the version a deploy writes cannot drift apart.
function M.installed_record(install)
  return installed_record(install or M.install_dir())
end

-- ---- what was observed ------------------------------------------------------

-- Everything the verdict needs, gathered once. IO lives here and nowhere else, so `verdict` stays
-- a function a test can call with a table. `options.install` names the install directory explicitly,
-- which is what `WA_INSTALL_DIR` does for a node and what lets a test point the whole path - facts,
-- verdict and the request it writes - at a fixture instead of at the machine's real node.
function M.facts(options)
  local install = (options and options.install) or M.install_dir()
  -- The sentinel's own state directory: `<config>/sentinel` by the rule the sentinel uses to find its
  -- request box. `options.sentinel_dir` names it explicitly, the way `options.install` names the
  -- install, so a test can point the whole path at a fixture instead of at this machine's real state.
  local sentinel_dir = (options and options.sentinel_dir) or (slashes(paths.config()) .. "/sentinel")
  local facts = {
    install = install,
    binary = install .. "/" .. M.binary_name(),
    sentinel = install .. "/" .. M.sentinel_name(),
    sentinel_dir = sentinel_dir,
  }
  facts.tree, facts.tree_source = M.runtime_tree(install)
  if facts.tree then
    facts.candidate = facts.tree .. "/rust/target/release/" .. M.binary_name()
    facts.candidate_bytes = exists(facts.candidate) and 1 or nil
    local head = git(facts.tree, "rev-parse --short HEAD")
    facts.tree_commit = head and trim(head) or nil
    facts.dirty = lines(git(facts.tree, "status --porcelain")) or 0
  end
  local record = installed_record(install)
  facts.installed_commit = record.source_commit_hint or record.commit
  facts.installed_sha256 = record.sha256
  facts.installed_at = record.at
  facts.sentinel_present = exists(facts.sentinel)
  facts.stop_file = sentinel_dir .. "/stop"
  facts.pid_file = sentinel_dir .. "/sentinel.pid"
  facts.sentinel_stopped = exists(facts.stop_file)
  local probe, probe_error = watcher_probe(facts.sentinel)
  facts.sentinel_probe_error = probe_error
  facts.sentinel_pid = probe and probe.watcher_pid or nil
  facts.sentinel_running = probe and probe.watcher == "running" or false
  facts.sentinel_stopped = facts.sentinel_stopped or (probe and probe.stop_file) or false
  facts.pending_deploys = probe and probe.pending_deploys or {}
  facts.inventory_verified = probe and probe.inventory_verified == true or false
  facts.inventory_error = probe and probe.inventory_error or probe_error
  return facts
end

-- Two short commits, either a prefix of the other. Anything shorter than seven hex is no evidence (the rule
-- `lua/core/update_follow.lua` compares by, kept here so the fast path does not depend on the follower).
local function same_commit(left, right)
  local a, b = trim(left):lower(), trim(right):lower()
  if #a < 7 or #b < 7 then return false end
  return a:sub(1, #b) == b or b:sub(1, #a) == a
end
M.same_commit = same_commit

-- IS THIS NODE ALREADY WHAT AN UPDATE WOULD INSTALL? (the mission's budget 8: "already up to date", the
-- whole command under 1 s and ONE request - no git fetch, no sentinel round trip).
--
-- MEASURED 25/11 with the old path: `wa update` on a tree node queued a full deploy - build, the scratch-port
-- liveness proof, the swap - even when the tree WAS the installed commit, and it paid a git fetch and a sentinel
-- `preflight` before it could say anything (1.2-1.6 s to the first line on a fixture with no network).
--
-- THREE FACTS HAVE TO AGREE, and anything less is UNKNOWN - never "already up to date":
--   * the install record's commit, the tree's HEAD and origin's main are the same commit;
--   * the tree has nothing uncommitted (the gate refuses a dirty tree anyway);
--   * origin answered. `git ls-remote` is ONE request and fetches no objects; a fetch, the sentinel and the
--     pre-update backup all belong to the slow path, which is what an unknown falls back to.
function M.up_to_date(options)
  local o = options or {}
  local install = o.install or M.install_dir()
  local tree = o.tree or M.runtime_tree(install)
  if type(tree) ~= "string" or tree == "" then
    return { known = false, reason = "this node has no runtime tree, so only the release updater can answer" }
  end
  local record = installed_record(install)
  local installed = trim(record.source_commit_hint or record.commit or "")
  local head = trim(git(slashes(tree), "rev-parse HEAD") or "")
  if installed == "" or head == "" then
    return { known = false, reason = "the installed commit or the tree's HEAD could not be read" }
  end
  if not same_commit(installed, head) then
    return { known = false, reason = "the tree is not at the commit this node runs", installed = installed, head = head }
  end
  local dirty = lines(git(slashes(tree), "status --porcelain")) or 0
  if dirty > 0 then
    return { known = false, reason = "the tree has uncommitted changes", dirty = dirty }
  end
  if o.offline == true or (o.offline == nil and (host.getenv and (host.getenv("WA_OFFLINE") or "") ~= "")) then
    return { known = false, reason = "this node is offline, so the newest main cannot be confirmed", commit = head }
  end
  local answered = shell("timeout 5 git -C " .. quote(slashes(tree)) .. " ls-remote --heads origin main 2>/dev/null")
  if not answered or (answered.code or 1) ~= 0 then
    return { known = false, reason = "origin did not answer, so the newest main is unknown", commit = head, asked_origin = true }
  end
  local newest = trim(tostring(answered.stdout or ""):match("^(%x+)") or "")
  if newest == "" then
    return { known = false, reason = "origin named no main branch", commit = head, asked_origin = true }
  end
  if not same_commit(newest, head) then
    return { known = false, reason = "main has moved on origin", commit = head, origin = newest }
  end
  return { known = true, current = true, commit = head }
end


-- WHICH BRANCH THE RUNTIME TREE IS ON PURPOSE: the one it TRACKS (its upstream, `main` for origin/main), never
-- its folder name. The folder rule ("wasm-agent" means main, any other folder names its own branch) refused avell
-- as installed (03/12 rehearsal): its runtime tree is /home/victor/wasm-agent/checkout, on main, so every
-- `wa update` asked for a branch called `checkout` and stopped at runtime_branch_mismatch. A tree with no
-- upstream is held to `main`, the only branch a deploy installs.
function M.tracked_branch(tree)
  local upstream = trim(git(slashes(tree), "rev-parse --symbolic-full-name " .. quote("@{upstream}")) or "")
  local name = upstream:match("^refs/remotes/[^/]+/(.+)$") or upstream:match("^refs/heads/(.+)$")
  return (name and name ~= "") and name or "main"
end

-- Bring the node-owned worktree to the source the deploy gate will build. `/update` used to queue
-- a deploy from whichever branch happened to be checked out; the gate then refused it after the
-- user had already been told it was queued. Only an explicit `/update` runs this, and only on a
-- clean tree. Switch to the worktree's own lane, fetch, and fast-forward when that is provably safe.
-- A diverged lane is reported for integration; it is never reset or force-moved.
-- ONE BOUNDED FETCH (Fable 03/12). An origin that answers `git ls-remote` and then stalls on the fetch held
-- `wa update` with no end: the fetch had no bound. It is bounded at 120 s - a slow link still finishes, a stalled one
-- is named - and WA_UPDATE_FETCH_SECONDS overrides it (scripts/test-update-first-line.sh uses 2 s). A killed fetch
-- moves no ref, so the answer is exact: nothing was changed. Returns the shell result, or nil plus the sentence.
function M.fetch_seconds()
  local n = tonumber(host.getenv and host.getenv("WA_UPDATE_FETCH_SECONDS") or "")
  if n and n >= 1 then return math.floor(n) end
  return 120
end
function M.fetch_origin(tree)
  local seconds = M.fetch_seconds()
  local fetched = shell("timeout " .. seconds .. " git -C " .. quote(tree) .. " fetch --quiet origin 2>&1")
  if fetched and (fetched.code == 124 or fetched.code == 137) then
    return nil, "the fetch stopped after " .. seconds .. " s; nothing was changed"
  end
  return fetched
end

function M.sync_source(tree, expected_branch)
  tree = slashes(tree)
  local branch = trim(git(tree, "branch --show-current") or "")
  if branch == "" then return { ok=false, error="detached_runtime_tree", observed="the runtime worktree has no checked-out branch" } end
  if expected_branch and branch ~= expected_branch then
    -- REFUSE, NEVER GUESS (Fable 03/12): `--no-guess` so an update never CREATES a local branch out of a remote one
    -- and moves the tree onto it. Only a local lane that already exists is switched to; anything else is refused by
    -- name, with the tree's HEAD and branch exactly as they were.
    local switched = shell("git -C " .. quote(tree) .. " switch --quiet --no-guess " .. quote(expected_branch) .. " 2>&1")
    if not switched or switched.code ~= 0 then
      local upstream = trim(git(tree, "rev-parse --abbrev-ref " .. quote("@{upstream}")) or "")
      return { ok=false, error="runtime_branch_mismatch", branch=branch, expected=expected_branch,
        observed="this tree is on " .. branch .. ", which " ..
          (upstream ~= "" and ("tracks " .. upstream) or "tracks no remote branch") ..
          "; wa update installs " .. expected_branch .. " and will not move your branch: git switch " .. expected_branch ..
          " (or point the node at a tree on " .. expected_branch .. ")",
        git=switched and trim(tostring(switched.stdout or "") .. " " .. tostring(switched.stderr or "")) or nil }
    end
    branch = expected_branch
  end

  local fetched, stopped = M.fetch_origin(tree)
  if stopped then return { ok=false, error="source_fetch_failed", timed_out=true, observed=stopped } end
  if not fetched or fetched.code ~= 0 then
    return { ok=false, error="source_fetch_failed", observed=trim(fetched and (fetched.stderr ~= "" and fetched.stderr or fetched.stdout) or "git fetch returned no result") }
  end
  local counts = git(tree, "rev-list --left-right --count HEAD...origin/main")
  local ahead, behind = tostring(counts or ""):match("^(%d+)%s+(%d+)")
  ahead, behind = tonumber(ahead), tonumber(behind)
  if not ahead or not behind then
    return { ok=false, error="origin_main_unavailable", observed="origin/main is not available after fetching origin" }
  end
  if ahead > 0 then
    return { ok=false, error="runtime_branch_not_integrated", observed=branch .. " is " .. ahead .. " commit(s) ahead and " .. behind ..
      " commit(s) behind origin/main; the deploy gate requires the source commit to be integrated" }
  end
  if behind > 0 then
    -- What the node builds and then runs - as whatever user it runs as - is whatever origin/main says.
    -- With WASM_AGENT_UPDATE_REQUIRE_SIGNED=1 the commit must carry a signature git trusts
    -- (gpg.ssh.allowedSignersFile or the gpg keyring), so a push by someone who took over the account
    -- or the remote is not deployed to every node. Off by default: the history is not signed today.
    if tostring(host.getenv("WASM_AGENT_UPDATE_REQUIRE_SIGNED") or "") == "1" then
      local verified = shell("git -C " .. quote(tree) .. " verify-commit origin/main 2>&1")
      if not verified or verified.code ~= 0 then
        return { ok=false, error="unsigned_source", observed="origin/main does not carry a trusted signature: " ..
          trim(verified and (verified.stderr ~= "" and verified.stderr or verified.stdout) or "git verify-commit returned no result") }
      end
    end
    local merged = shell("git -C " .. quote(tree) .. " merge --ff-only --quiet origin/main 2>&1")
    if not merged or merged.code ~= 0 then
      return { ok=false, error="runtime_fast_forward_failed", observed=trim(merged and (merged.stderr ~= "" and merged.stderr or merged.stdout) or "git merge returned no result") }
    end
  end
  return { ok=true, branch=branch, behind=behind, synchronized=behind > 0 }
end

-- ---- the decision -----------------------------------------------------------

-- The check that was missing before a request is written: is there a watcher that can perform it?
-- `verdict` calls this immediately before it says "queued", and `run` calls it before it synchronizes
-- anything, so a request nothing can perform is refused *before* it is written and before the tree is
-- moved for it. Pure: every fact it reads is in the table.
--
-- Three refusals, each with the same shape as the rest of this module's answers, and each naming the
-- one command that changes it. Nothing here starts a watcher: an intentional stop must stay stopped,
-- and a second watcher must not be started beside a running one.
function M.preconditions(facts)
  if facts.sentinel_stopped then
    return {
      ok = false, status = "sentinel_stopped", error = "sentinel_stopped", tree = facts.tree,
      message = "the sentinel was stopped on purpose - its stop file is present - so a request nothing " ..
                "would perform was not queued.",
      observed = "stop file at " .. tostring(facts.stop_file),
      next = "start it when you want this deploy, then ask again: " .. M.start_command(facts) ..
             ". /update does not clear a stop you made.",
    }
  end
  if not facts.sentinel_running then
    return {
      ok = false, status = "no_watcher", error = "no_watcher", tree = facts.tree,
      message = "no sentinel watcher ownership was verified, so nothing can safely accept this deploy: the request " ..
                "was not queued.",
      observed = "no verified watcher ownership for " .. tostring(facts.pid_file) .. (facts.sentinel_probe_error and ("; " .. facts.sentinel_probe_error) or "") ..
                 ((facts.pending_deploys and #facts.pending_deploys > 0)
                   and ("; a deploy is already waiting there: " .. table.concat(facts.pending_deploys, ", "))
                   or ""),
      -- THE FIX COMES FIRST, AND IT IS ONE COMMAND (Fable 26/11, work). MEASURED there: `wa update` answered "no
      -- sentinel watcher ownership was verified ... inspect the watcher/service outside this node", and the operator's
      -- next move was a guess - while the whole fix was one command that the line named LAST, after a sentence that sent
      -- them looking somewhere else. The INSTALLER is named only where it is the fact: a node whose install directory
      -- has no sentinel has nothing to start, and that shape is `facts.sentinel_present`. For every other node the
      -- installer would be an unnecessary instruction, so it is not there.
      next = (facts.sentinel_present
        and (M.start_command(facts)
          .. " - that is the one command that fixes this: it starts the watcher this node expects, so ask again once it answers. If the watcher is meant to be supervised, inspect the service outside this node.")
        or ("this node's install has no sentinel to start (" .. tostring(facts.sentinel)
          .. "): install the current sentinel through the deployment gate, then start it with its absolute path and ask again.")),
    }
  end
  if facts.inventory_verified == false then
    return {ok=false,status="unknown_inventory",error="unknown_inventory",tree=facts.tree,
      message="pending sentinel intent could not be verified, so this update wrote nothing.",
      observed=tostring(facts.inventory_error or "inventory proof unavailable"),
      next="inspect and reconcile the named queued/claimed evidence outside this run; preserve uncertain effects before retrying"}
  end
  if facts.pending_deploys and #facts.pending_deploys > 0 then
    return {
      ok = false, status = "already_pending", error = "already_pending", tree = facts.tree,
      pending = facts.pending_deploys[1],
      message = "a deploy request is already waiting in the sentinel's box (" .. facts.pending_deploys[1] ..
                "), so this /update wrote nothing.",
      observed = #facts.pending_deploys .. " deploy request(s) waiting in " .. tostring(facts.sentinel_dir) .. "/requests",
      next = "let it run: the record lands in " .. tostring(facts.sentinel_dir) .. "/done/ or failed/, " ..
             "and " .. tostring(facts.sentinel_dir) .. "/sentinel.log says what happened to it",
    }
  end
  return nil
end

-- How to start a watcher that is not running, spelled out for the machine this is. The Windows task
-- is the one `scripts/install-sentinel-task.ps1` registers, and it is what starts the supervisor again
-- after a logon; the binary beside the node is what a human at a shell would run now.
function M.start_command(facts)
  local command = tostring(facts.sentinel) .. " start"
  if platform.os() == "windows" then
    command = command .. " (or the registered logon task: schtasks /Run /TN wasm-agent-sentinel)"
  end
  return command
end

-- Three answers and no others. Each carries `message` (one sentence for a human), `observed` (what
-- was seen) and - where there is somewhere to go - `next`.
--
-- There is no `nothing_built` answer any more, and no `already_current` one. Both belonged to the
-- older shape, where this module installed a build that already existed in the tree:
--
--   * a deploy *builds*, so "the tree has nothing built in it" is no longer a reason to refuse;
--   * and "the tree is at the installed commit" is no longer a reason to do nothing, because the
--     commit does not describe the install. Measured on this machine: `installed.txt` read
--     `commit=unknown` while the shipped `scripts/deploy.sh` was ten lines behind the tree, so a
--     short-circuit on the commit answered "nothing to do" about a node whose scripts were stale.
--     A deploy of the same commit is idempotent, and it is how the install is made to match the tree.
--
-- A dirty tree is refused here rather than queued: the gate refuses one, so a request would be
-- written only to fail. That is the one precondition this module checks, because it is the one it
-- already knows; the rest belong to `deploy.sh`, and two implementations of the same precondition
-- are two things to keep in step.
function M.verdict(facts, options)
  -- `options` was read here without ever being a parameter: this function referenced an UNDEFINED GLOBAL, so the
  -- pin check below raised "attempt to index a nil value (global 'options')" on every /update that reached it and
  -- the local update path could not answer at all. The parameter is explicit now, and every caller passes it.
  options = type(options) == 'table' and options or {}
  if not facts.tree then
    return {
      ok = false, status = "no_runtime_tree", error = "no_runtime_tree",
      message = "there is no tree to update from: this node has no runtime-worktree.txt and its working directory is not a checkout.",
      observed = "looked for " .. (facts.install or "?") .. "/runtime-worktree.txt and for rust/Cargo.toml in the working directory",
      next = "install this node with scripts/deploy.sh, or start it from its checkout (WASM_AGENT_LUA_ROOT / scripts/dev-agent.cmd)",
    }
  end
  if not facts.sentinel_present then
    return {
      ok = false, status = "no_sentinel", error = "no_sentinel", tree = facts.tree,
      message = "the sentinel is not installed beside this node, and it is the only process that can replace it.",
      observed = "no binary at " .. tostring(facts.sentinel),
      next = "a fresh install needs wa-sentinel beside wa (see skills/self-update); until then, run scripts/deploy.sh from outside the node",
    }
  end
  if (facts.dirty or 0) > 0 then
    return {
      ok = false, status = "tree_dirty", error = "tree_dirty", tree = facts.tree, dirty = facts.dirty,
      message = "this tree has " .. facts.dirty .. " uncommitted change(s) and the gate refuses a dirty tree, " ..
                "so a deploy would fail instead of installing.",
      observed = "git status --porcelain reported " .. facts.dirty .. " path(s) in " .. tostring(facts.tree),
      next = "commit or stash them, then ask again: a deploy installs a commit, not a working copy",
    }
  end
  -- The last question before the answer that costs something: a request nothing can perform must not
  -- be written, and an answer of "queued" must not be given for one.
  -- A PINNED NODE DOES NOT MOVE ITSELF FORWARD EITHER. The pin is this node's own record that it was put
  -- where it is on purpose (lua/core/pins.lua); a local update that ignored it would undo the rollback an
  -- operator recorded, which is the failure the remote path is gated against in the same words.
  local ok_name, local_name = pcall(function() return dofile("lua/core/nodes.lua").node_name() end)
  local ok_identity, identity = pcall(function() return dofile("lua/core/nodes.lua").identity() end)
  local local_id = (ok_identity and type(identity) == "table") and tostring(identity.node_id or "") or ""
  -- A node answers to its name AND its id, and a pin written under either has to gate this path: the node's own
  -- store names both, and an operator may have recorded only one of them.
  local pin = pins.active(ok_name and tostring(local_name or "") or "", local_id)
  if pin then
    local target = trim(git(facts.tree or "", "rev-parse HEAD") or "")
    local released = target ~= "" and pins.released(pin, target, facts.tree or "") or nil
    if not (released and released.released == true) then
      if options.force == true and trim(options.reason) == "" then
        return {
          ok = false, status = "override_reason_required", error = "override_reason_required", tree = facts.tree, pin = pin,
          observed = pins.summary_line(pin),
          message = "this node carries an active pin, and --force overrides a record that says it was put somewhere on purpose: say why.",
          next = "say why (recorded): --force --reason <text>, or " .. pins.escape_hatch(local_name, pin),
          installed_commit = facts.installed_commit, candidate = facts.candidate,
        }
      end
      if options.force ~= true then
        return {
          ok = false, status = "node_pinned", error = "node_pinned", tree = facts.tree, pin = pin,
          observed = pins.summary_line(pin) .. (released and released.why and ("; " .. tostring(released.why)) or ""),
          message = "this node carries an active pin, so its own update was refused.",
          next = pins.escape_hatch(local_name, pin),
          installed_commit = facts.installed_commit, candidate = facts.candidate,
        }
      end
    end
  end
  local blocked = M.preconditions(facts)
  if blocked then return blocked end
  return {
    ok = true, queued = true, status = "queue", tree = facts.tree,
    commit = facts.tree_commit or facts.installed_commit,
    dirty = 0,
    message = "queued: the sentinel will deploy this tree through the gate once the node is idle - " ..
              "fetch or build, a liveness proof on a scratch port, then the node, UI, sentinel and scripts. This is not done yet.",
    observed = "the tree is at " .. tostring(facts.tree_commit) .. " with nothing uncommitted; " ..
               "the install records " .. tostring(facts.installed_commit) .. "; " ..
               (facts.sentinel_pid
                 and ("a watcher is running (pid " .. tostring(facts.sentinel_pid) .. ")")
                 or "a watcher answered as running"),
  }
end

-- ---- the request the sentinel wrote ------------------------------------------

-- Where the sentinel keeps its box on this node.
local function request_root(facts)
  return facts.sentinel_dir or (slashes(paths.config()) .. '/sentinel')
end

-- The request files in one box directory, as full paths. A box that cannot be read answers "nothing":
-- a narrower answer than "no request was written", and the refusal below says which one it got (the
-- count is reported, never guessed).
local function request_names(dir, into)
  local answer = shell('ls -1 -- ' .. quote(dir) .. ' 2>/dev/null')
  for line in tostring(answer and answer.stdout or ''):gmatch('[^\r\n]+') do
    line = trim(line)
    if line ~= '' and line:sub(-5) == '.json' then into[dir .. '/' .. line] = true end
  end
  return into
end

-- The box before a request is written, so a file that appears during the call is *this* call's and a
-- request that was already waiting is not mistaken for one.
function M.request_box(facts)
  local root = request_root(facts)
  local box = { root = root, files = {} }
  request_names(root .. '/requests', box.files)
  request_names(root .. '/claimed', box.files)
  return box
end

-- The requests that appeared since `before`; a count is always available, so a refusal can say how
-- many it saw instead of "unverifiable".
function M.new_requests(before)
  local after = M.request_box({ sentinel_dir = before.root })
  local fresh = {}
  for path in pairs(after.files) do
    if not before.files[path] then fresh[#fresh + 1] = path end
  end
  table.sort(fresh)
  return fresh, after.files
end

-- One bounded line of the sentinel's own words, for a refusal that has to carry them.
local function bounded(text, limit)
  local one = trim(tostring(text or '')):gsub('[\r\n]+', ' | ')
  if #one > (limit or 240) then one = one:sub(1, limit or 240) .. '...' end
  return one
end


local function reason_for(facts)
  local where = facts.tree or "an unknown tree"
  return trim("/update: deploy " .. where .. " through the gate")
end

-- The exact command line handed to the shell for a queued install. Pure, so a test can read it:
-- every path and the reason are single-quoted (this node runs commands through `bash -c`), and a
-- quote inside a reason must not be able to end the quoting early.
function M.request_command(facts, reason, continuation, force)
  -- A deploy, not an `upgrade --binary`: the gate builds the tree itself, so there is no candidate
  -- to name, and it is the only path that installs the sentinel, the scripts and the job templates
  -- and records a commit it verified.
  local command = {
    quote(facts.sentinel), "request", "deploy", "--if-no-pending",
    "--reason", quote(reason),
  }
  -- A FORCE THAT STOPPED HERE WAS NOT A FORCE (round-3 item 5). The Sentinel is what runs deploy.sh, and
  -- deploy.sh refuses a pinned node before it builds anything; a request that leaves the reason behind asks for
  -- an ordinary deploy one step later. The flag travels with the reason it needs, or it is not sent at all.
  if force == true and trim(reason) ~= "" then
    command[#command + 1] = "--force"
  end
  local session_id = trim(continuation and continuation.session_id)
  if session_id ~= "" then
    command[#command + 1] = "--session"
    command[#command + 1] = quote(session_id)
    command[#command + 1] = "--prompt"
    command[#command + 1] = quote(trim(continuation.prompt) ~= "" and continuation.prompt or M.CONTINUATION_PROMPT)
  end
  return table.concat(command, " ")
end

-- ---- undoing an install: ONE OWNER, THE SCRIPT THAT ALREADY DOES IT ------------------------------

-- `wa update --rollback` on THIS node (gap 11 + the rollback brief, Fable 03/12 13:28Z).
--
-- BEFORE THIS THE FLAG DID NOT EXIST LOCALLY. The remote form owns `wa update <node> --rollback`
-- (lua/core/remote_update.lua, request_rollback), and a local `wa update --rollback` was silently read as a
-- plain update and queued a deploy - measured 03/12, STEP 0 of this mission. lua/core/update_args.lua now
-- refuses a flag it does not know; this is the flag that stops being refused by BECOMING real.
--
-- WHAT IT IS NOT: a second implementation of a rollback. scripts/rollback-node.sh owns "put back the pair
-- the last install replaced" - it reads <install>/rollback (or <install>/.prev), swaps the binary and the
-- sentinel, swaps the matching Lua tree, restarts the unit that serves and proves the serving pid executes
-- the restored file. This function decides only whether the request can be honoured here, and hands THAT
-- script to the Sentinel, which performs it outside the node's own control group: a node cannot replace
-- itself, and a rollback that ran inside one would be killed by the restart it performs.
M.ROLLBACK_SCRIPT = "scripts/rollback-node.sh"

-- The pair the last install kept, and the record beside it. Two shapes and both are real: a tree install
-- keeps <install>/rollback/, a release install keeps <install>/.prev/ (scripts/linux/bootstrap.sh).
function M.rollback_pair(install)
  for _, name in ipairs({ "rollback", ".prev" }) do
    local dir = slashes(install) .. "/" .. name
    if exists(dir .. "/wa") and exists(dir .. "/wa-sentinel") then
      local record = {}
      for line in tostring(read(dir .. "/installed.txt") or ""):gmatch("[^\r\n]+") do
        local key, value = line:match("^([^=]+)=(.*)$")
        if key then record[trim(key)] = trim(value) end
      end
      return dir, record
    end
  end
  return nil
end

function M.rollback(options)
  local o = options or {}
  local facts = M.facts(o)
  local install = slashes(facts.install)
  local script = install .. "/" .. M.ROLLBACK_SCRIPT
  local out = { install = install, script = script, sentinel = facts.sentinel, sentinel_dir = facts.sentinel_dir }
  local pair, record = M.rollback_pair(install)
  if not pair then
    out.ok, out.status, out.error = false, "rollback_unavailable", "rollback_unavailable"
    out.observed = "neither " .. install .. "/rollback/wa nor " .. install .. "/.prev/wa is there"
    out.message = "this install kept no previous pair, so there is nothing to put back."
    out.next = "a fresh install is the only way forward from here: the copy is written by the install that " ..
      "replaces a pair (scripts/deploy.sh keeps <install>/rollback/, a release install keeps <install>/.prev/)"
    return out
  end
  out.pair = pair
  out.restores_commit = record.commit or record.source_commit_hint
  out.replaces_commit = facts.installed_commit
  -- The copy that ACTS is the INSTALL's own: a rollback may be needed precisely because the checkout is gone
  -- or behind, and running another tree's script against this install is how two owners appear.
  if not exists(script) then
    out.ok, out.status, out.error = false, "rollback_script_missing", "rollback_script_missing"
    out.observed = script .. " is not there (the install holds the pair, but not the script that restores it)"
    out.message = "this install has no " .. M.ROLLBACK_SCRIPT .. " beside its binary, so there is nothing here to hand the Sentinel."
    out.next = "run the checkout's copy against this install by hand: bash <checkout>/" .. M.ROLLBACK_SCRIPT ..
      " --install " .. install .. " --reason '<why>' (and install a build whose scripts ship beside the binary)"
    return out
  end
  local blocked = M.preconditions(facts)
  if blocked then
    -- The pair IS on disk, so the command that performs it by hand is the truth the operator needs most:
    -- after a botched update, the restore matters more than the supervision.
    blocked.install, blocked.script, blocked.pair = install, script, pair
    blocked.manual = "bash " .. script .. " --install " .. install .. " --reason '<why>'"
    return blocked
  end
  local reason = trim(o.reason or "")
  if reason == "" then reason = "operator rollback from `wa update --rollback`" end
  local command = table.concat({
    quote(facts.sentinel), "request", "run", "--script", quote(script), "--reason", quote("/update: " .. reason),
  }, " ")
  out.command = command
  local box_before = M.request_box(facts)
  local result = shell(command)
  if not result then
    out.ok, out.status, out.error = false, "sentinel_unreachable", "sentinel_unreachable"
    out.observed = "calling " .. tostring(facts.sentinel) .. " produced no answer"
    out.message = "the Sentinel did not answer, so no rollback was queued."
    out.manual = "bash " .. script .. " --install " .. install .. " --reason '<why>'"
    return out
  end
  if (result.code or 0) ~= 0 then
    out.ok, out.status, out.error = false, "sentinel_refused", "sentinel_refused"
    out.observed = "the Sentinel exited " .. tostring(result.code) .. ": " .. trim(result.stderr ~= "" and result.stderr or result.stdout)
    out.message = "the Sentinel refused the rollback request, so nothing was queued."
    out.next = "read its log (" .. tostring(facts.sentinel_dir) .. "/sentinel.log); the restore can also be done by hand: bash " .. script .. " --install " .. install
    return out
  end
  local output = tostring(result.stdout or "")
  out.request = output:match("requested run:%s*([^\r\n]+)")
  if out.request then out.request = trim(out.request) end
  if not out.request then
    -- No line printed: the durable question is whether a request appeared, and the box can answer it.
    local fresh = M.new_requests(box_before)
    if #fresh == 1 then
      local ok, request = pcall(json.decode, tostring(read(fresh[1]) or ""))
      if ok and type(request) == "table" and request.verb == "run" then out.request = fresh[1] end
    end
  end
  if not out.request then
    out.ok, out.status, out.error = false, "sentinel_unverifiable", "sentinel_unverifiable"
    out.observed = "the Sentinel exited " .. tostring(result.code) .. " naming no run request"
    out.message = "the Sentinel named no durable request, so it is unknown whether a rollback was queued."
    out.next = "inspect " .. tostring(facts.sentinel_dir) .. "/requests and " .. tostring(facts.sentinel_dir) ..
      "/sentinel.log on this node; the restore can also be done by hand: bash " .. script .. " --install " .. install
    return out
  end
  out.ok, out.queued, out.status = true, true, "queue"
  local from = trim(tostring(out.replaces_commit or ""))
  local to = trim(tostring(out.restores_commit or ""))
  out.message = "queued: the Sentinel will put back " .. (#to > 0 and (to:sub(1, 12) .. " (" .. pair .. ")") or ("the kept pair " .. pair)) ..
    " over " .. (#from > 0 and from:sub(1, 12) or "the installed build") .. " once this node is idle - " ..
    M.ROLLBACK_SCRIPT .. " restores the binary, the Sentinel and their Lua tree, restarts the node and proves the serving pid executes the restored file."
  out.next = "the record lands in " .. tostring(facts.sentinel_dir) .. "/done/ or failed/, and installed.txt names the restored build once it is done."
  return out
end

-- Gather, decide, and - only in the queueing case - write one request for the sentinel.
local function decorate(verdict, facts)
  verdict.tree = verdict.tree or facts.tree
  verdict.installed_commit = verdict.installed_commit or facts.installed_commit
  verdict.candidate = facts.candidate
  verdict.installed_sha256 = facts.installed_sha256
  verdict.installed_at = facts.installed_at
  -- Read from the cache only: a deploy request is the wrong place to wait on GitHub.
  verdict.release = release.check({
    installed = release.installed(installed_record(facts.install)),
    cache_only = true,
  })
  return verdict
end

-- ---- a node installed from a published bundle (no tree) --------------------------------------------
-- `scripts/linux/bootstrap.sh` installs a release bundle and records `via=linux-bootstrap`. Such a node
-- has no tree for the deploy path to build, so `/update` used to stop at `no_runtime_tree` and the node
-- could only be updated by re-pasting the bootstrap line by hand. The bootstrap is already the
-- idempotent, verifying updater (same bundle: nothing replaced), so `/update` runs it - first as a
-- read-only `--check` (which bundle, current or not), then for real in a transient systemd unit, because
-- the update stops `wa-sentinel.service` and must not be a child of the processes it replaces.
--
-- THE UPDATER IS A NEIGHBOUR OF THE BINARY (11/11). A Linux bundle now carries `scripts/install.sh` (the
-- one-command front door) and `scripts/linux/bootstrap.sh` (the core it runs) as ordinary verified
-- members - files.sha256 covers them and the index entry pins the core - and the core installs them into
-- `<install>/scripts/`. So a node installed that way is updated by the bytes it was installed with: no
-- clone, no git, no fetch of `main`, and no second answer to "what is published" that can disagree with
-- the one that installed it. An install from before that (a bootstrap clone in <home>) keeps the clone
-- path below, unchanged, because that is where its updater is.
M.BOOTSTRAP_DIR_NAME = "wasm-agent-bootstrap"

function M.release_install(record)
  return type(record) == "table" and record.via == "linux-bootstrap"
end

-- The installed front door, when this node has one. Presence, not a version test: the bundle either
-- shipped it (and files.sha256 verified it with every other member) or it did not.
-- THE VERSION A COMMIT DECLARES, read from the tree that carries it (mission update-is-one-line):
-- the last line of `wa update` says "updated to v0.1.2 . 82f57859", and v0.1.2 is the version the
-- INSTALLED build declares - not this command's own (they differ exactly when an update installed a
-- different version than the one running the command). `lua/core/build_identity.lua` is the one place the
-- tree spells the product version; `git show` reads it at that commit, from objects already on disk (no
-- fetch, no network). A commit the tree does not carry, or a file without the line, answers nil and the
-- caller prints the commit alone - never an invented number.
function M.version_at(tree, commit)
  local sha = trim(commit)
  if type(tree) ~= "string" or tree == "" or sha == "" then return nil end
  if not sha:match("^%x+$") then return nil end
  local result = shell("git -C " .. quote(tree) .. " show " .. quote(sha .. ":lua/core/build_identity.lua") .. " 2>/dev/null")
  if not result or (result.code or 1) ~= 0 then return nil end
  local version = tostring(result.stdout or ""):match('PRODUCT_VERSION%s*=%s*"([^"]+)"')
  version = trim(version or "")
  return version ~= "" and version or nil
end

-- WHAT THIS NODE RUNS AND WHAT AN UPDATE WOULD INSTALL, BEFORE ANYTHING IS DONE (C2 a, 03/12): the facts behind
-- the line `from v0.1.3 (81611d2a) -> v0.1.4 (75077892)` (lua/core/update_screen.lua M.from_to draws it, for
-- `wa update` and `/update` alike). Reads only: installed.txt, `git show` from objects already on disk, and the
-- ONE `git ls-remote` the fast path already made (`options.quick`, M.up_to_date's answer) - asked again only when
-- that answer did not reach origin. Nothing is fetched, merged, backed up or written.
--
-- What is NOT knowable before the work is said, never guessed (`to_note`):
--   * a release node (no tree): the target is the bundle the installer's own check names, and that check is the
--     install's first step (published_bundle / run_release), so the line says so;
--   * a tree node whose origin moved to a commit this tree has not fetched: the commit is known (ls-remote) but
--     its version is a file inside it, which only the fetch brings here;
--   * origin did not answer, or the node is offline: the target is named after the fetch.
-- THE FROM HALF, AND NOTHING THAT CAN WAIT ON A NETWORK (Victor 27/11: the first line is "instantaneous"; Fable 03/12:
-- /update ran an ls-remote before its first line). installed.txt, the runtime tree's record and `git show` from objects
-- on disk: MEASURED 03/12 on a scratch node, 6 ms to load this module and 68 ms for the first `git show` (which starts the
-- operations supervisor), so the first line of `wa update` and of /update lands ~160 ms after the process starts,
-- with origin unreachable. M.from_to adds the target to it.
function M.from_facts(options)
  local o = options or {}
  local install = o.install or M.install_dir()
  local record = installed_record(install)
  local tree = o.tree or M.runtime_tree(install)
  local answer = { from_commit = trim(record.source_commit_hint or record.commit or ""), tree = tree }
  if type(tree) == "string" and tree ~= "" and answer.from_commit ~= "" then
    answer.from_version = M.version_at(tree, answer.from_commit)
  end
  if not answer.from_version then
    local stated = trim(record.version or record.release or "")
    if stated:match("^v?%d+%.%d+") then answer.from_version = stated end
  end
  return answer
end

function M.from_to(options)
  local o = options or {}
  local answer = o.from or M.from_facts(o)
  local tree = answer.tree
  if type(tree) ~= "string" or tree == "" then
    answer.to_note = "the newest published bundle; the installer names it after its own check"
    return answer
  end
  local quick = type(o.quick) == "table" and o.quick or {}
  if quick.known == true and quick.current == true then
    answer.to_commit, answer.to_version = answer.from_commit, answer.from_version
    return answer
  end
  local origin = trim(quick.origin or "")
  -- ORIGIN IS ASKED ONCE. When the fast path already asked and got no answer, asking again doubled the wait on a dead
  -- network (measured 03/12: 3 s + 3 s with a hanging transport before the line appeared).
  if origin == "" and quick.asked_origin == true then
    answer.to_note = "origin/main did not answer, so the target is named after the fetch"
    return answer
  end
  if origin == "" then
    local offline = o.offline == true or (o.offline == nil and host.getenv and (host.getenv("WA_OFFLINE") or "") ~= "")
    if offline then
      answer.to_note = "origin/main, not asked: this node is offline"
      return answer
    end
    local asked = shell("timeout 5 git -C " .. quote(slashes(tree)) .. " ls-remote --heads origin main 2>/dev/null")
    origin = trim(asked and (asked.code or 1) == 0 and tostring(asked.stdout or ""):match("^(%x+)") or "")
  end
  if origin == "" then
    answer.to_note = "origin/main did not answer, so the target is named after the fetch"
    return answer
  end
  answer.to_commit = origin
  answer.to_version = M.version_at(tree, origin)
  if not answer.to_version then answer.to_note = "its version is read once the fetch brings that commit here" end
  return answer
end

function M.installed_updater(install)
  if type(install) ~= "string" or install == "" then return nil end
  local path = slashes(install) .. "/scripts/install.sh"
  local probe = shell("test -f " .. quote(path) .. " 2>/dev/null")
  if probe and probe.code == 0 then return path end
  return nil
end

-- ONE HOME, RESOLVED ONCE, AND CARRIED INTO THE UPDATE UNIT (mission installer-writes-only-its-own-home, 02/12).
--
-- WHAT WENT WRONG (01/12, avell): `wa update` starts the installer in a transient `systemd-run --user` unit so
-- the node can replace its own image. A transient USER unit does NOT inherit the caller environment: it runs
-- with the USER MANAGER one, whose HOME is the PASSWD home. So a run started with HOME=/scratch and
-- --prefix /scratch/.local/bin installed into /scratch and then wrote its dotfiles, its sentinel unit and its
-- env file into the operator REAL home (the unit it installed crash-looped 3226 times on
-- refused(foreign_home) - the sentinel guard held, the installer writers had none).
--
-- The fix is not to ask the manager where the home is: it is to SAY it. paths.home() is the home this process
-- resolved once at startup (wa-host names it from $HOME or WASM_AGENT_HOME and rewrites HOME to it), so it is
-- also the home every writer in the caller would write - and it travels to the unit as --setenv=HOME=...,
-- beside the XDG directories that name the same home when the caller set them. A caller whose home cannot be
-- read does not start a unit that would guess: unknown is not the passwd home.
local function carried_environment()
  local home = slashes(tostring(paths.home() or ""))
  if home == "" or home == "." then return nil end
  local args = { "--setenv=" .. quote("HOME=" .. home) }
  for _, name in ipairs({ "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "WASM_AGENT_HOME" }) do
    local value = host.getenv(name)
    if value and value ~= "" then args[#args + 1] = "--setenv=" .. quote(name .. "=" .. slashes(value)) end
  end
  return table.concat(args, " ")
end
-- Exported for the row that pins the argv (scripts/test-update-release-updater.lua): the unit command is a
-- string, so the only honest test of it is the string.
M.carried_environment = carried_environment

local function bootstrap_launcher(dir)
  -- The launcher line from scripts/linux/bootstrap.sh's header: fetch main into the clone first, so the
  -- script that runs is today's, not the copy from the day the clone was made.
  return "d=" .. quote(dir) .. "; if [ -d \"$d/.git\" ]; then git -C \"$d\" fetch -q --depth 1 origin main && " ..
    "git -C \"$d\" reset -q --hard FETCH_HEAD; else git clone -q --depth 1 https://github.com/Magaav/wasm-agent.git \"$d\"; fi"
end

-- One command, one path: the check is `install.sh --check`, the install is `install.sh --update` (the
-- same code path as a first install), and both are the neighbour process - never the running node
-- replacing its own image.
-- WHAT AN UPDATER'S PLAN SAYS, OR THAT IT CANNOT BE READ.
--
-- This used to be two patterns inline: `plan:match("bootstrap: install ...: (%a+)")` and, when that answered
-- nothing, every `state == "current"` test was false and the code fell through to "install it". So a plan
-- nobody could read - a bootstrap that changed its wording, a truncated capture, a proxy's error page - was read
-- as "a newer bundle is available", and the updater ran. Unknown is not yes: the four states this updater knows
-- are named here, and anything else is a refusal that quotes what it got (round-3, run_release and
-- run_release_updater).
--
-- Returns state, target, refusal; refusal is nil for a plan we understood.
local function release_plan(plan, reread_command)
  local text = tostring(plan or "")
  local target = text:match("would install ([^%s)]+)")
  local state = text:match("bootstrap: install [^\r\n]-: (%a+)")
  local known = { current = true, update = true, adopt = true, fresh = true }
  if state and known[state] then return state, target, nil end
  return nil, target, {
    ok = false, status = "release_state_unknown", error = "release_state_unknown", observed = text,
    message = "the updater's own plan could not be read (expected 'bootstrap: install <dir>: current|update|adopt|fresh'), " ..
      "so whether this node is behind is unknown - and an unknown does not run an installer. Nothing was installed, " ..
      "and the running pair is untouched.",
    next = "read what the updater says before asking again: " .. tostring(reread_command),
  }
end
-- Exported for a caller (and a test) that wants to read a plan without an install.
M.release_plan = release_plan

function M.run_release_updater(options, facts, record, updater)
  local base = { install = facts.install, installed_commit = facts.installed_commit, installed_release = record.release,
                 channel = "release-bundle", updater = "installed" }
  local function with(fields) for k, v in pairs(base) do if fields[k] == nil then fields[k] = v end end; if fields.raw == nil then fields.raw = plan end; return fields end
  local cmd = "sh " .. quote(updater)
  local plan, checked
  if type(options.plan_raw) == "string" and trim(options.plan_raw) ~= "" then
    plan = trim(options.plan_raw)   -- the probe answered; do not ask the same question twice
    checked = { code = 0, stdout = plan }
  else
    checked = shell(cmd .. " --check --prefix " .. quote(facts.install) .. " 2>&1")
    plan = trim(checked and checked.stdout or "")
  end
  if not checked or checked.code ~= 0 then
    return with({ ok = false, status = "release_check_failed", error = "release_check_failed", observed = plan,
      message = "the installed updater could not verify the published bundle, so nothing was installed." })
  end
  local state, target, unknown = release_plan(plan, "sh " .. quote(updater) .. " --check --prefix " .. quote(facts.install))
  base.target_release = target
  if unknown then return with(unknown) end
  if state == "current" then
    return with({ ok = true, status = "current", observed = plan,
      message = "this node already runs the newest published bundle" .. (target and (" (" .. target .. ")") or "") .. "; nothing to do." })
  end
  if options.check then
    return with({ ok = true, status = "behind", observed = plan,
      message = "a newer published bundle is available" .. (target and (": " .. target) or "") .. "; `wa update` installs it." })
  end
  local has_systemd_run = shell("command -v systemd-run >/dev/null 2>&1")
  if not has_systemd_run or has_systemd_run.code ~= 0 then
    return with({ ok = false, status = "release_update_unsupervised", error = "release_update_unsupervised",
      message = "systemd-run is not available, so the update cannot run outside this node.",
      next = "run it from a shell: " .. cmd .. " --update --prefix " .. facts.install })
  end
  local unit = "wa-release-update-" .. tostring(math.floor(host.now()))
  local log = slashes(paths.config()) .. "/release-update.log"
  -- THE UNIT HOME IS THE CALLER HOME, NOT THE MANAGER ONE (01/12: a scratch install wrote the real home).
  local carried = carried_environment()
  if not carried then
    return with({ ok = false, status = "home_unknown", error = "home_unknown",
      message = "this process could not resolve the home it belongs to, so the update was not started: a unit started without it would install into the passwd home instead of the caller home. Nothing was changed.",
      next = "run the installer from a shell, where HOME is the one you are in" })
  end
  local bus = "export XDG_RUNTIME_DIR=\"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}\"; "
  local started = shell(bus .. "systemd-run --user --collect --quiet " .. carried .. " --unit " .. quote(unit) ..
    " --property=StandardOutput=append:" .. quote(log) .. " --property=StandardError=append:" .. quote(log) ..
    " " .. cmd .. " --update --prefix " .. quote(facts.install) .. " 2>&1")
  if not started or started.code ~= 0 then
    return with({ ok = false, status = "release_update_not_started", error = "release_update_not_started",
      observed = trim(started and started.stdout or "no result"), message = "the update unit could not be started; nothing was changed." })
  end
  return with({ ok = true, queued = true, status = "queue", unit = unit, log = log, observed = plan,
    message = "queued: installing " .. tostring(target or "the newest bundle") .. " in the transient unit " .. unit ..
      ". It stops this node, installs, verifies and restarts it. This is not done yet.",
    next = "follow it with `journalctl --user -u " .. unit .. "` or " .. log .. "; installed.txt names the release once it is done." })
end

function M.run_release(options, facts, record)
  local installed = M.installed_updater(facts.install)
  if installed then return M.run_release_updater(options, facts, record, installed) end
  local home = slashes(paths.home())
  local dir = home .. "/" .. M.BOOTSTRAP_DIR_NAME
  local base = { install = facts.install, installed_commit = facts.installed_commit, installed_release = record.release,
                 channel = "release-bundle", updater = "bootstrap-clone" }
  local function with(fields) for k, v in pairs(base) do if fields[k] == nil then fields[k] = v end end; return fields end
  if platform.os() ~= "linux" then
    return with({ ok = false, status = "release_update_unsupported", error = "release_update_unsupported",
      message = "this release install is not on Linux; only the Linux bootstrap channel can update itself here." })
  end
  local prepared = shell(bootstrap_launcher(dir) .. " 2>&1")
  if not prepared or prepared.code ~= 0 then
    return with({ ok = false, status = "bootstrap_fetch_failed", error = "bootstrap_fetch_failed",
      observed = trim(prepared and prepared.stdout or "no result"),
      message = "the bootstrap clone could not be refreshed from GitHub, so nothing was changed.",
      next = "check this node's network/DNS to github.com, then ask again" })
  end
  local script = dir .. "/scripts/linux/bootstrap.sh"
  local checked = shell("bash " .. quote(script) .. " --check --prefix " .. quote(facts.install) .. " 2>&1")
  local plan = trim(checked and checked.stdout or "")
  if not checked or checked.code ~= 0 then
    return with({ ok = false, status = "release_check_failed", error = "release_check_failed", observed = plan,
      message = "the published bundle did not verify for this node, so nothing was installed." })
  end
  local state, target, unknown = release_plan(plan, "bash " .. quote(script) .. " --check --prefix " .. quote(facts.install))
  base.target_release = target
  if unknown then return with(unknown) end
  if state == "current" then
    return with({ ok = true, status = "current", observed = plan,
      message = "this node already runs the newest published bundle" .. (target and (" (" .. target .. ")") or "") .. "; nothing to do." })
  end
  if options.check then
    return with({ ok = true, status = "behind", observed = plan,
      message = "a newer published bundle is available" .. (target and (": " .. target) or "") .. "; `wa update` installs it." })
  end
  local has_systemd_run = shell("command -v systemd-run >/dev/null 2>&1")
  if not has_systemd_run or has_systemd_run.code ~= 0 then
    return with({ ok = false, status = "release_update_unsupervised", error = "release_update_unsupervised",
      message = "systemd-run is not available, so the update cannot run outside this node.",
      next = "run it from a shell: bash " .. script })
  end
  local unit = "wa-release-update-" .. tostring(math.floor(host.now()))
  local log = slashes(paths.config()) .. "/release-update.log"
  -- A node started by its sentinel service has no XDG_RUNTIME_DIR, and without it `systemd-run --user`
  -- cannot reach the user manager ("Failed to connect to bus", 04/11 on openclaw). The user's runtime
  -- directory is fixed, so name it when the environment does not.
  -- THE UNIT HOME IS THE CALLER HOME, NOT THE MANAGER ONE (01/12: a scratch install wrote the real home).
  local carried = carried_environment()
  if not carried then
    return with({ ok = false, status = "home_unknown", error = "home_unknown",
      message = "this process could not resolve the home it belongs to, so the update was not started: a unit started without it would install into the passwd home instead of the caller home. Nothing was changed.",
      next = "run the installer from a shell, where HOME is the one you are in" })
  end
  local bus = "export XDG_RUNTIME_DIR=\"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}\"; "
  local started = shell(bus .. "systemd-run --user --collect --quiet " .. carried .. " --unit " .. quote(unit) ..
    " --property=StandardOutput=append:" .. quote(log) .. " --property=StandardError=append:" .. quote(log) ..
    " bash " .. quote(script) .. " --prefix " .. quote(facts.install) .. " 2>&1")
  if not started or started.code ~= 0 then
    return with({ ok = false, status = "release_update_not_started", error = "release_update_not_started",
      observed = trim(started and started.stdout or "no result"), message = "the update unit could not be started; nothing was changed." })
  end
  return with({ ok = true, queued = true, status = "queue", unit = unit, log = log, observed = plan,
    message = "queued: installing " .. tostring(target or "the newest bundle") .. " in the transient unit " .. unit ..
      ". It stops this node, installs, verifies and restarts it. This is not done yet.",
    next = "follow it with `journalctl --user -u " .. unit .. "` or " .. log .. "; installed.txt names the release once it is done." })
end

-- `wa update --check`: is THIS node behind what an update would install? A tree install compares its
-- installed commit with origin/main (a fetch, no merge); a release install asks the bootstrap's verified
-- check. Read-only either way. The release feed alone could not answer for a tree install - it records a
-- commit, not a tag - so it said "cannot tell" on every tree node.
-- THE BOUND THE COMPONENTS QUESTION RUNS TO (Fable, 24/11): 10 seconds, the same bound the release-list
-- refresh uses (M.REFRESH_SECONDS in lua/core/update_banner.lua) - a check is a question a person is
-- waiting on, so a channel that accepts a connection and then says nothing answers UNKNOWN inside this
-- bound instead of holding the command open. scripts/check-release-complete.sh --components states the
-- same 10 seconds on its own curl calls; `timeout` below keeps the bound even if that is bypassed.
local CHECK_COMPONENTS_SECONDS = 10

-- CAN THIS COMMIT BE INSTALLED BY DOWNLOAD? - the question `wa update --check` did not ask (24/11).
--
-- MEASURED on work at 20:56Z: `wa update` downloaded and verified node-9a0c589adfa0, found no components bundle
-- for its lock (components-df6f97708c72: HTTP 404), spent two minutes fetching a toolchain for the fallback
-- build, and died inside cargo - 117 s for an answer available in the first second. A check that is behind
-- is not the same answer as "and the node can install it", so this asks the second question too, through
-- scripts/check-release-complete.sh --components (one request, and the two facts a person needs kept apart:
-- is the bundle published, and can THIS node build one instead).
--
-- A tree old enough not to carry that script, or a question that cannot be answered, is UNKNOWN - never
-- "fine": an unanswerable question is not a yes (the rule four bugs of 23-24/11 were found by).
local function publishability(tree, commit)
  if type(tree) ~= "string" or tree == "" or type(commit) ~= "string" or commit == "" then return nil end
  local script = slashes(tree) .. "/scripts/check-release-complete.sh"
  local present = shell("test -f " .. quote(script) .. " && echo yes")
  if not present or (present.code or 1) ~= 0 then return nil end
  -- BOUNDED, and by TWO guards: the script's own curl bound (10 s per request, --components) and this
  -- `timeout`, which holds even if the script is an older one that has no bound of its own. `timeout`
  -- is not everywhere; without it the script's own bound still applies and the answer says which ran.
  local guard = ""
  local have = shell("command -v timeout >/dev/null 2>&1 && echo yes")

  if have and (have.code or 1) == 0 then guard = "timeout " .. tostring(CHECK_COMPONENTS_SECONDS + 5) .. " " end
  local run = shell(guard .. "bash " .. quote(script) .. " " .. quote(commit) .. " --components 2>&1")
  local text = trim(run and run.stdout or "")
  if text == "" then return nil end
  local fields = {}
  for key, value in text:gmatch("([%w_]+)=([^%s]+)") do fields[key] = value end
  local note = text:match('note="(.-)"')
  if not fields.components then return nil end
  return { state = fields.components, tag = fields.tag, buildable = fields.buildable, note = note }
end

-- THE CHANNEL IS DECIDED PER UPDATE FROM WHAT IS PUBLISHED (decision, 27/11; law 17: one owner).
--
-- It used to be decided by the install RECORD - `M.release_install(record)`, i.e. `record.via == "linux-bootstrap"` - so
-- a node installed any other way could never take a published bundle, whatever was on the shelf. The bundle channel in
-- this file is the owner now: if a published release exists for this commit and target, the update DOWNLOADS it (the
-- updater verifies signature and sha256); `scripts/deploy.sh` is the source-build path, taken only when nothing is
-- published. A node with no installed updater cannot download at all, so it is never sent down this path by accident.
local function published_bundle(facts, record)
  if type(M.installed_updater) ~= "function" then return nil end
  if not M.installed_updater(facts.install) then return nil end
  local probe = M.run_release({ check = true }, facts, record)
  if type(probe) ~= "table" then return nil end
  local state = tostring(probe.state or "")
  -- release_plan PRINTS `bootstrap: install <dir>: current|update|adopt|fresh`, and nothing else: the first version of
  -- this comparison tested "behind"/"installable"/"available", so every real plan answered nil and the law-17 decision
  -- was inert in production. `current` means there is nothing to install.
  if state == "update" or state == "adopt" or state == "fresh" then return probe end
  return nil
end

function M.check(options)
  options = options or {}
  local facts = M.facts(options)
  local record = installed_record(facts.install)
  -- The same owner for the question `--check` asks: report the bundle whenever one is published for this commit.
  -- NOT PROBED HERE (measured 27/11: 2305 ms against a 1000 ms budget, because the probe runs the
  -- installed updater as a subprocess). The published bundle decides at INSTALL time, in M.run.
  if not facts.tree and M.release_install(record) then
    return M.run_release({ check = true }, facts, record)
  end
  if not facts.tree then
    -- WHAT THIS NODE ACTUALLY HAS, IN ITS OWN WORDS (21/11, hand fix 4). "no tree or release record to
    -- compare with" was true and useless: the node HAD an installed.txt - a hand rollback, written by
    -- nobody the release path recognises - and the answer named neither it nor the one command that moves
    -- such a node. So the refusal quotes the record it found (its commit, its release, HOW it was
    -- installed, and when it was written) and offers the release path by name.
    local fields = {}
    for _, key in ipairs({ "commit", "release", "via", "binary_release", "binary_source_commit", "installed_at", "binary_release_tag" }) do
      local value = trim(tostring(record[key] or ""))
      if value ~= "" then fields[#fields + 1] = key .. "=" .. value end
    end
    local wrote = ""
    local stat = shell("stat -c %y " .. quote(slashes(facts.install) .. "/installed.txt") .. " 2>/dev/null")
    if stat and (stat.code or 1) == 0 then
      local stamp = trim(stat.stdout)
      if stamp ~= "" then wrote = "; the file was last written " .. stamp end
    end
    local present = #fields > 0
      and ("installed.txt says " .. table.concat(fields, ", ") .. wrote)
      or ("installed.txt names no commit, no release and no install route" .. wrote)
    return {
      ok = false, status = "no_runtime_tree", error = "no_runtime_tree",
      install = facts.install,
      observed = present,
      message = "this node has no tree to compare with origin/main, and its install record is not one the release updater recognises (via=linux-bootstrap would be). " .. present .. ".",
      next = "move it with the release path, which needs no tree: `wa update --release <commit>` on this node or `wa update <this-node> --release` from a master. That fetches the published release, verifies its signature against this node's keys and installs it as a neighbour process.",
    }
  end
  local fetched, stopped = M.fetch_origin(facts.tree)
  if stopped then
    return { ok = false, status = "source_fetch_failed", error = "source_fetch_failed", timed_out = true, observed = stopped,
      message = stopped .. "; it is unknown whether this node is behind." }
  end
  if not fetched or fetched.code ~= 0 then
    return { ok = false, status = "source_fetch_failed", error = "source_fetch_failed", observed = trim(fetched and fetched.stdout or ""),
      message = "origin could not be fetched, so it is unknown whether this node is behind." }
  end
  local main = trim(git(facts.tree, "rev-parse --short=12 origin/main") or "")
  local installed = trim(facts.installed_commit or "")
  if installed == "" then
    return { ok = true, status = "unknown", tree = facts.tree, target = main,
      message = "installed.txt names no commit; origin/main is " .. main .. "." }
  end
  local behind = tonumber(trim(git(facts.tree, "rev-list --count " .. quote(installed) .. "..origin/main") or ""))
  if not behind then
    return { ok = true, status = "unknown", tree = facts.tree, installed = installed, target = main,
      message = "installed " .. installed .. " is not in this tree's history, so it cannot be compared with origin/main " .. main .. "." }
  end
  if behind == 0 then
    return { ok = true, status = "current", tree = facts.tree, installed = installed, target = main,
      message = "installed " .. installed .. " is origin/main; nothing to update." }
  end
  -- BEHIND IS NOT INSTALLABLE (24/11). The full id, because the components question is asked about a COMMIT
  -- (its components.lock is what names the bundle), and answered before the node pays for anything.
  local full_main = trim(git(facts.tree, "rev-parse origin/main") or "")
  if full_main == "" then full_main = trim(git(facts.tree, "rev-parse " .. quote(main)) or "") end
  local pub = publishability(facts.tree, full_main)
  local answer = { ok = true, status = "behind", tree = facts.tree, installed = installed, target = main, behind = behind,
    message = "installed " .. installed .. " is " .. behind .. " commit(s) behind origin/main " .. main .. "; `wa update` installs it." }
  if pub then
    answer.components_release = pub.tag
    answer.components_state = pub.state
    answer.can_build_components = pub.buildable
    if pub.state == "published" then
      answer.installable_by_download = true
    elseif pub.state == "missing" and pub.buildable == "yes" then
      -- It can be installed, but by a BUILD: a different cost, and the operator should know which one.
      answer.installable_by_download = "by_a_build"
    elseif pub.state == "missing" then
      answer.installable_by_download = false
    else
      answer.installable_by_download = "unknown"
    end
    if pub.note and pub.note ~= "" then answer.message = answer.message .. " " .. pub.note .. "." end
  else
    -- No script beside this tree, or it could not be run: say unknown instead of implying the update is fine.
    answer.installable_by_download = "unknown"
    answer.message = answer.message .. " Whether this node can install it by download is unknown: this tree has no scripts/check-release-complete.sh to ask, or it could not be run."
  end
  return answer
end

-- THE PHASE LINES (factory-boring item 18, 13/12). `wa update --detach` printed nothing for a 14-19 min pre-update
-- backup; wrapped in `timeout` it died and had queued nothing, and nothing said which phase it was in. Every phase
-- of the slow path says one line through `options.progress(line)` as it starts: the backup, one line per store
-- ("backup: store N of M (<file>)"), the ask, and "queued request <id>". No callback, no lines (a window, a peer).
function M.backup_module() return dofile("lua/core/backup.lua") end

-- <request path> -> its id: the file name without `.json`, the key of done/<id>.json and failed/<id>.json.
function M.request_id(path)
  return (tostring(path or ""):gsub("^.*[/\\]", ""):gsub("%.json$", ""))
end

function M.run(options)
  options = options or {}
  local function say(line)
    if type(options.progress) == "function" then pcall(options.progress, line) end
  end
  -- A CHILD SHELL DOES NOT INSTALL. A worker session merges and reports; only a coordinator request
  -- installs (measured 24/11: a child that ran `wa update` replaced the node).
  --
  -- ...AND THE ONE CONTINUATION OF AN INSTALL IS NOT A CHILD (mission release-node-updates, D7, 25/11).
  -- lua/core/remote_update.lua answers a master's update request by ACCEPTING it and running the rest in a
  -- detached child (`wa update --accept <id>`, M.spawn_accepted): the host stamps every detached operation
  -- with the marker of the process that started it, so on a node whose own process carries `child` (a node
  -- started from an agent's shell - exactly the dry run's peer) the child was refused HERE, one line before
  -- the work, with `update_coordinator_only`. The fleet step then failed on BOTH kinds of node: a release
  -- node with no_runtime_tree (D1), a tree node with this.
  --
  -- The accepted child is not a worker starting an install: it is the tail of a request that
  -- lua/core/remote_update.lua admitted only after the caller's signature checked out against this node's
  -- roster/binding, that it wrote down with the target commit in its own record, and that it hands out
  -- ONCE (M.run_accepted claims the id with mkdir before this line runs). run_accepted is the one caller
  -- that passes `signed_request`; the CLI has no flag that sets it, and M.request_command below still
  -- clears the marker for the sentinel request itself (the reviewed escape, update.lua around :934). So
  -- the marker keeps meaning what it says for every other shell, hook and tool a child may run.
  if host.getenv('WASM_AGENT_PROVENANCE')=='child' and options.signed_request ~= true then
    return {ok=false,error='update_coordinator_only',status='refused',message='Workers merge/report; only coordinator requests installation.'}
  end
  local facts = M.facts(options)
  -- A release check is a question, not a deploy. `/update` with `check` never writes a request, never
  -- synchronizes the tree and never takes a backup: it is the one path a window calls on load, and a
  -- read-only question that can queue an install is not read-only.
  if options.check then
    return {
      ok = true,
      status = "release_check",
      release = release.check({
        installed = release.installed(installed_record(facts.install)),
        fresh = options.fresh == true,
        -- A test (and a future caller with its own feed) can point the check at a fixture or take it
        -- offline without owning the process environment.
        fixture = options.feed_fixture,
        url = options.feed_url,
        offline = options.offline,
        cache_path = options.cache_path,
      }),
      installed_commit = facts.installed_commit,
    }
  end
  -- Asked before the tree is synchronized: a request no watcher can perform is refused without moving
  -- the runtime worktree for it, and without writing anything.
  -- Law 17: what is PUBLISHED decides, for every node - not how it was installed. A tree node with a bundle on the
  -- shelf downloads it; deploy.sh is the source-build path below.
  do
    local record = installed_record(facts.install)
    local probe = published_bundle(facts, record)
    if probe then
      -- ONE ROUND, NOT TWO: the probe already asked; its plan goes to the install.
      local merged = {}
      for k, v in pairs(options) do merged[k] = v end
      merged.plan_raw = probe.raw
      return M.run_release(merged, facts, record)
    end
    if not facts.tree and M.release_install(record) then return M.run_release(options, facts, record) end
  end
  local blocked = M.preconditions(facts)
  if blocked then return decorate(blocked, facts) end
  -- ORIGIN IS ASKED ONCE PER UPDATE (Fable 03/12). The caller's fast path (`options.quick`, M.up_to_date) already
  -- asked origin, bounded at 5 s; when that got no answer, the source sync below would ask again with an UNBOUNDED
  -- `git fetch` - MEASURED on a scratch node with a hanging transport: 5 s for the ask, then 6 s more before the
  -- fetch gave up (11.4 s for `wa update`, the same for /update). An origin that did not answer a moment ago is the
  -- answer: nothing is fetched, backed up or queued, and the line says so (scripts/test-update-first-line.sh).
  local quick = type(options.quick) == "table" and options.quick or nil
  if quick and quick.asked_origin == true and facts.tree and not options.skip_source_sync then
    return {
      ok = false, status = "origin_unreachable", error = "origin_unreachable", tree = facts.tree,
      observed = tostring(quick.reason or "origin did not answer"),
      message = "origin did not answer when it was asked (one ask, bounded at 5 s), so nothing was fetched, backed up or queued.",
      next = "ask again when the network answers: `wa update`",
      installed_commit = facts.installed_commit,
    }
  end
  if facts.tree and (facts.dirty or 0) == 0 and not options.skip_source_sync then
    local synced = M.sync_source(facts.tree, M.tracked_branch(facts.tree))
    if not synced.ok and synced.timed_out then
      return {
        ok = false, status = "source_sync_failed", error = synced.error, timed_out = true, tree = facts.tree,
        observed = synced.observed, message = synced.observed .. ".",
        next = "ask again when origin answers: `wa update`", installed_commit = facts.installed_commit,
      }
    end
    if not synced.ok then
      local reason = synced.error == "runtime_branch_not_integrated"
        and "integrate this worktree's commits into main, then ask again"
        or synced.error == "runtime_branch_mismatch" and synced.expected
        and ("git switch " .. synced.expected .. " in " .. facts.tree .. " (or point the node at a tree on " .. synced.expected .. "), then ask again")
        or "repair the runtime worktree or its origin/main connection, then ask again"
      return {
        ok=false, status="source_sync_failed", error=synced.error,
        tree=facts.tree, observed=synced.observed,
        message="the runtime source could not be synchronized safely, so no deploy was queued.",
        next=reason, installed_commit=facts.installed_commit, candidate=facts.candidate,
        installed_sha256=facts.installed_sha256, installed_at=facts.installed_at,
      }
    end
    facts = M.facts(options)
  end
  -- An exact request must name HEAD before any hook or backup side effects.
  local expected = tostring(options.expected_commit or '')
  local function source_moved(head, target)
    return {
      ok = false, status = "source_moved", error = "source_moved", tree = facts.tree,
      observed = "the tree is at " .. (head ~= "" and head:sub(1, 12) or "an unknown commit") .. " and the request names " ..
        target:sub(1, 12) .. "; nothing was queued.",
      message = "the runtime source moved before the deploy request was written, so nothing was queued.",
      next = "ask again: the install must name the commit the gate will build",
      installed_commit = facts.installed_commit, candidate = facts.candidate,
    }
  end
  local exact_head
  if expected ~= '' then
    exact_head = trim(git(facts.tree or '', 'rev-parse HEAD') or '')
    if exact_head == '' or exact_head:sub(1, #expected) ~= expected then
      return source_moved(exact_head, expected)
    end
  end
  local verdict = decorate(M.verdict(facts, options), facts)
  if verdict.status ~= "queue" then
    return verdict
  end

  -- Local facts carry Git's abbreviated HEAD. Pin the matching full HEAD before
  -- the hook, without changing its payload or requiring a commit on paths with no Git facts.
  local approved_head = exact_head
  local observed_commit = facts.tree_commit
  if not approved_head and observed_commit and observed_commit ~= '' then
    approved_head = trim(git(facts.tree, 'rev-parse HEAD') or '')
    if approved_head:sub(1, #observed_commit) ~= observed_commit then
      return source_moved(approved_head, observed_commit)
    end
  end

  local reason = trim(options.reason or "")
  if reason == "" then
    reason = reason_for(facts)
  else
    reason = "/update: " .. reason
  end
  local session_id = trim(options.session_id)
  local command = M.request_command(facts, reason, {
    session_id = session_id,
    prompt = M.CONTINUATION_PROMPT,
  }, options.force == true)
  -- WHOSE REQUEST THIS IS. `wa-sentinel request` refuses to act for a child task
  -- (`sentinel_coordinator_only`), and the node's host stamps `WASM_AGENT_PROVENANCE=child` on every
  -- shell it runs on behalf of an inbound peer call. For most paths that is exactly right: a peer's
  -- shell is a child, and a child may not replace the supervisor. A remote update is not that: it was
  -- admitted as a *signed master request* by the binding/roster before this line ran
  -- (`lua/core/remote_update.lua`, master-only, audited), and the sentinel's own door is the only
  -- thing that can perform it. So the marker is cleared for THIS ONE COMMAND, never for the node's
  -- environment, and only when the caller passed `signed_request` - which only the `update`
  -- capability does. Every local agent subprocess, every hook and every other shell keeps the marker:
  -- `remote_update.lua` is reachable only through that capability, and the refusal for a child shell
  -- is unchanged.
  if options.signed_request then command = "WASM_AGENT_PROVENANCE= " .. command end
  -- Run the veto once, before the costly backup. Sentinel still owns final atomic admission.
  local pre_deploy = hooks.fire('PreDeploy', { commit = exact_head or facts.tree_commit, reason = reason,
    installed_commit = facts.installed_commit, sentinel = facts.sentinel },
    { session_id = session_id, cwd = facts.tree })
  if pre_deploy.blocked then
    verdict.ok, verdict.queued, verdict.status = false, nil, "hook_refused"
    verdict.error = "deploy_refused_by_hook"
    verdict.observed = tostring(pre_deploy.blocked_by) .. ': ' .. tostring(pre_deploy.reason)
    verdict.message = "a configured hook refused the deploy request, so nothing was backed up or queued."
    verdict.next = "change the hook, or deploy by hand: " .. command
    return verdict
  end

  -- The new binary migrates the schema when it starts, and an older one refuses a migrated database:
  -- take a checked snapshot of every store first, or do not deploy. (MEMORY.md used to ask the
  -- operator to remember this.)
  if not options.skip_backup then
    say("backup: taking the pre-update backup of this node's stores")
    local backed, snapshot = pcall(function()
      return M.backup_module().run("pre-update", { progress = function(index, total, source)
        say(string.format("backup: store %d of %d (%s)", index, total, (tostring(source):gsub("^.*[/\\]", ""))))
      end })
    end)
    if not backed then
      verdict.ok, verdict.queued, verdict.status = false, nil, "backup_failed"
      verdict.error = "backup_failed"
      verdict.observed = tostring(snapshot)
      verdict.message = "the pre-update backup failed (" .. tostring(snapshot) .. "), so nothing was queued."
      verdict.next = "free disk space or repair the store named above, then ask again; nothing was deployed"
      return verdict
    end
    verdict.backup = snapshot.dir
    say("backup: done, " .. #(snapshot.stores or {}) .. " store(s) in " .. tostring(snapshot.dir))
    -- A store the backup stepped over is named in the verdict, never hidden and never a refusal: the
    -- code graph is derived (rebuilt from the tree), so a graph store that could not be copied - because
    -- an index held its lock, or because it is damaged - must not block a deploy (`lua/core/backup.lua`).
    if type(snapshot.skipped) == "table" and #snapshot.skipped > 0 then
      verdict.backup_skipped = {}
      for _, skip in ipairs(snapshot.skipped) do
        verdict.backup_skipped[#verdict.backup_skipped + 1] = { source = skip.source, reason = skip.reason }
      end
      verdict.backup_skipped_message = "the pre-update backup stepped over " .. #snapshot.skipped
        .. " derived store(s); each is named with its reason, and nothing that cannot be rebuilt was skipped."
    end
  end

  -- The box as it was before the call: a request file that appears during it is this call's request,
  -- whether or not the sentinel says so on stdout (measured on `work`, 11/11: exit 0, no line, and the
  -- refusal that followed could not say why).
  local box_before = M.request_box(facts)
  say("asking the sentinel to queue the deploy")
  if approved_head then
    local head = trim(git(facts.tree or '', 'rev-parse HEAD') or '')
    if head ~= approved_head then
      local refused = source_moved(head, approved_head)
      refused.backup = verdict.backup
      refused.backup_skipped = verdict.backup_skipped
      refused.backup_skipped_message = verdict.backup_skipped_message
      return refused
    end
  end
  local result = shell(command)
  if not result then
    verdict.ok, verdict.queued, verdict.status = false, nil, "sentinel_unreachable"
    verdict.error = "sentinel_unreachable"
    verdict.observed = "calling " .. facts.sentinel .. " produced no answer"
    verdict.message = "the sentinel did not answer, so nothing was queued."
    verdict.next = "run it by hand outside the node: " .. command
    return verdict
  end
  if (result.code or 0) ~= 0 then
    local detail = trim(result.stderr or "") ~= "" and trim(result.stderr) or trim(result.stdout or "")
    verdict.ok, verdict.queued, verdict.status = false, nil, "sentinel_refused"
    verdict.error = "sentinel_refused"
    verdict.observed = "the sentinel exited " .. tostring(result.code) .. ": " .. detail
    verdict.message = "the sentinel refused the request, so nothing was queued."
    verdict.next = "read its log (" .. (facts.sentinel_dir or (slashes(paths.config()) .. "/sentinel")) ..
                   "/sentinel.log); a refusal is logged there with its reason"
    return verdict
  end
  local output = tostring(result.stdout or "")
  local existing = output:match("existing deploy request:%s*([^\r\n]+)")
  if existing then
    verdict.ok, verdict.queued, verdict.status, verdict.error = false, nil, "already_pending", "already_pending"
    verdict.pending = existing
    verdict.message = "a deploy was admitted concurrently, so this /update wrote nothing."
    verdict.observed = existing
    return verdict
  end
  verdict.request = output:match("requested[^:]*:%s*([^\r\n]+)")
  if verdict.request then
    verdict.request = trim(verdict.request)
    -- The line names a path, and that path is what a later `done/`/`failed/` record is keyed by. When the
    -- box cannot show it, say so rather than leave `queued` unqualified - but do not refuse: a sentinel
    -- running as another user may have written it beyond this process's reach.
    if not exists(verdict.request) then
      verdict.warning = "the sentinel named " .. verdict.request ..
        " but no such file is readable from here (it may still be queued; check the sentinel's own box)"
    end
  else
    -- No line. The durable question is not "what did it print" but "did a request appear", and this node
    -- can see the box itself. Exactly one new request during the call is this call's; two is ambiguous
    -- and is refused rather than guessed; none is the refusal below, which now carries the sentinel's own
    -- exit code, stdout and stderr instead of the word "unverifiable".
    local fresh = M.new_requests(box_before)
    if #fresh == 1 then
      local text = read(fresh[1])
      local ok, request = pcall(json.decode, tostring(text or ''))
      if ok and type(request) == 'table' and request.verb == 'deploy' then
        verdict.request = fresh[1]
        verdict.observed = 'the sentinel printed no request line; the request it wrote is ' .. fresh[1]
      else
        verdict.note = 'a request file appeared during the call but it does not name a deploy: ' .. fresh[1]
      end
    elseif #fresh > 1 then
      verdict.note = string.format('%d request files appeared during the call (%s); none is claimed as this one', #fresh, table.concat(fresh, ', '))
    end
  end
  if not verdict.request then
    verdict.ok, verdict.queued, verdict.status, verdict.error = false, nil, "sentinel_unverifiable", "sentinel_unverifiable"
    -- The words are the sentinel's, not this module's: whatever its reason, the record names what it said
    -- and where its box is, so the next question is answerable without a rerun.
    verdict.evidence = {
      code = result.code,
      stdout = bounded(output),
      stderr = bounded(result.stderr),
      sentinel_dir = box_before.root,
      requests_seen = (function() local seen = 0; for _ in pairs(M.request_box(facts).files) do seen = seen + 1 end; return seen end)(),
      requests_appeared = (function() local seen = 0; for _ in ipairs(M.new_requests(box_before)) do seen = seen + 1 end; return seen end)(),
    }
    verdict.observed = "the sentinel exited " .. tostring(result.code) .. " naming no request; stdout " ..
      (#trim(output) > 0 and ('said ' .. bounded(output)) or 'was empty') .. '; stderr ' ..
      (trim(tostring(result.stderr or '')) ~= '' and ('said ' .. bounded(result.stderr)) or 'was empty')
    verdict.message = "the sentinel named no durable request, so it is unknown whether anything was queued."
    verdict.next = "inspect " .. box_before.root .. "/requests and " .. box_before.root .. "/sentinel.log on this node, and `wa-sentinel status`; nothing this call wrote is visible to this node"
    return verdict
  end
  verdict.sentinel = trim(first_line(output))
  say("queued request " .. M.request_id(verdict.request))
  -- The stop file was checked before the request was written, so this is the race it cannot close: a
  -- stop that appeared in between. The request is on disk and will be performed by whoever starts the
  -- watcher next - say so rather than let it look like a deploy in flight.
  if facts.sentinel_stopped then
    verdict.warning = "the sentinel's stop file exists, so nothing will happen until it is started again (wa-sentinel start)"
  end
  local sentinel_dir = facts.sentinel_dir or (slashes(paths.config()) .. "/sentinel")
  verdict.next = "the sentinel performs it when this node is idle. The record lands in " ..
                 sentinel_dir .. "/done/ or failed/, and installed.txt records the commit it installed."
  verdict.reason = reason
  if session_id ~= "" then verdict.continuation_session = session_id end
  verdict.message = "queued: the sentinel will deploy " .. tostring(verdict.commit or "this tree") ..
                    " through the gate once this node is idle. This is not done yet."
  if session_id ~= "" then
    verdict.next = verdict.next .. " After it settles, the sentinel will wake this session to report the result and continue."
  end
  -- `PostDeploy`: the sentinel NAMED a durable request. Queued is not installed, and the hook is
  -- told so in the payload (`queued=true`, `installed=false`) - a hook that fires a notification off
  -- this event must not call it a deploy.
  local post_deploy = hooks.fire('PostDeploy', { request = verdict.request, commit = verdict.commit,
    queued = true, installed = false, stopped = facts.sentinel_stopped == true },
    { session_id = session_id, cwd = facts.tree })
  for _, text in ipairs(post_deploy.system_messages or {}) do
    verdict.notice = (verdict.notice and (verdict.notice .. ' ') or '') .. tostring(text)
  end
  return verdict
end

-- Source-bound coordinator closure path. Unlike legacy /update, never switches
-- branches or appends a legacy continuation prompt. The caller journals first.
function M.bound_command(facts,scope)
  assert(type(scope.sha)=='string' and #scope.sha==40 and not scope.sha:find('[^%x]'),'full_source_sha_required')
  assert(type(scope.owner)=='string' and scope.owner~='' and type(scope.session_id)=='string' and scope.session_id~='','bound_owner_parent_required')
  return table.concat({quote(facts.sentinel),'request','deploy','--if-no-pending',
    '--expected-sha',quote(scope.sha),'--owner',quote(scope.owner),'--session',quote(scope.session_id),
    '--reason',quote('accepted coordinator wave closure '..tostring(scope.obligation_id or '')..'; exact source '..scope.sha)},' ')
end
-- Pure mirror of the supported native release receipt shape; never clears it.
function M.reservation_released(prior,retirement)
  if type(prior)~='table' then return false end
  if prior.phase=='verified' then return true end
  if prior.phase~='aborted_preinstall' or type(retirement)~='table' or retirement.code~=0 then return false end
  local ok,value=pcall(json.decode,exec_stdout.full(retirement) or '')
  return ok and type(value)=='table' and value.released==true and value.id==prior.id and value.phase=='aborted_preinstall'
end
function M.request_bound(scope)
  if host.getenv('WASM_AGENT_PROVENANCE')=='child' then return {error='update_coordinator_only',held=true} end
  local facts=M.facts()
  local blocked=M.preconditions(facts)
  if blocked then blocked.held=true;return blocked end
  -- An old failed/admitted generation is protected even if request inventory is empty.
  local reservation=facts.sentinel_dir..'/protocol-effect.json'
  if exists(reservation) then
    local ok,prior=pcall(json.decode,read(reservation) or '')
    local retirement
    if ok and type(prior)=='table' and prior.phase=='aborted_preinstall' then
      -- Existing native verification-only release predicate; never edit/retire it here.
      retirement=shell(quote(facts.sentinel)..' protocol retirement-status')
    end
    if not ok or not M.reservation_released(prior,retirement) then
      return {held=true,error='installation_reservation_held',reservation=reservation}
    end
  end
  local function exact()
    if not facts.tree then return false end
    local recorded,selected=slashes(facts.tree),slashes(scope.root)
    if platform.os()=='windows' then recorded,selected=recorded:lower(),selected:lower() end
    if recorded~=selected then return false end
    local status=git(scope.root,'status --porcelain --untracked-files=all')
    local sha=git(scope.root,'rev-parse HEAD');local tree=git(scope.root,'rev-parse HEAD^{tree}')
    local remote=git(scope.root,'ls-remote origin refs/heads/main')
    return status~=nil and trim(status)=='' and trim(sha)==scope.sha and trim(tree)==scope.tree
      and trim(git(scope.root,'branch --show-current'))=='main'
      and trim(git(scope.root,'rev-parse origin/main'))==scope.sha and tostring(remote):match('^(%x+)')==scope.sha
  end
  if not exact() then return {held=true,error='wave_source_changed'} end
  local backed,snapshot=pcall(function() return dofile('lua/core/backup.lua').run('wave-autoflush') end)
  if not backed then return {held=true,error='backup_failed',detail=tostring(snapshot)} end
  if not exact() then return {held=true,error='wave_source_changed_after_backup',backup=snapshot.dir} end
  if scope.prequeue then
    local ok,ready=pcall(scope.prequeue)
    if not ok or not ready then return {held=true,error='wave_prequeue_changed',detail=tostring(ready)} end
  end
  if not exact() then return {held=true,error='wave_source_changed_after_prequeue'} end
  local command=M.bound_command(facts,scope)
  local result=shell(command)
  -- Preserve the complete structured operation receipt, including plaintext stdout.
  local receipt=M.bound_receipt(result,scope,facts)
  receipt.command=command;receipt.backup=snapshot.dir
  return receipt
end
-- Readback only. A successful CLI exit is never installation evidence.
function M.bound_receipt(result,scope,facts)
  local receipt={operation=result,held=true,installed=false}
  if not result or result.code~=0 or result.ok==false then receipt.error='wave_queue_unknown_or_refused';return receipt end
  local output=tostring(result.stdout or '')
  local parsing=output:gsub('^%s+','') -- parsing view only; operation/stdout remain byte-for-byte original
  local file=parsing:match('^requested deploy:%s*([^\r\n]+)')
  if not file then receipt.error='wave_queue_receipt_unverifiable';return receipt end
  local id=file:gsub('\\','/'):match('/([%w%-]+)%.json$')
  if not id then receipt.error='wave_request_id_invalid';return receipt end
  local raw=read(file) or read(facts.sentinel_dir..'/deploy-protocol/'..id..'/intent.json')
  local ok,intent=pcall(json.decode,raw or '')
  receipt.request=file;receipt.request_id=id;receipt.intent_raw=raw
  if not ok or type(intent)~='table' or intent.id~=id or intent.verb~='deploy' or intent.expected_sha~=scope.sha
      or intent.owner~=scope.owner or intent.session~=scope.session_id or (intent.prompt or '')~=''
      or intent.reason~=('accepted coordinator wave closure '..tostring(scope.obligation_id or '')..'; exact source '..scope.sha)
      or type(intent.queued_at)~='number' or intent.queued_at<=0 or intent.queued_at>host.now() then
    receipt.error='wave_immutable_request_mismatch';return receipt
  end
  receipt.intent_sha256=host.sha256(raw);receipt.queued=true;receipt.held=false
  receipt.status='queued; not installed; native request-bound verification remains external'
  return receipt
end

return M
