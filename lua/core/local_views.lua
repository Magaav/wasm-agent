-- The read-only `/` commands the *client* can answer while a run is in flight.
--
-- Why this exists. `wa chat` runs a turn synchronously: from the reader's Enter until the last token,
-- this interpreter is blocked inside the model call, and nothing on this side can draw. The host kept
-- reading the reader's typing anyway (`host.input_start`, rust/wa-capabilities/src/host.rs), so a
-- `/nodes` typed during a run was read, queued, and opened after the turn - which for a long turn is
-- "nothing happened". `/status` never had that problem: the spec the host needs was published before
-- the run (`host.status_snapshot`) and the reader thread draws it itself when `/status` is submitted.
--
-- This is that channel for views with more than one panel. A view publishes its whole stack of panel
-- specs through `host.local_view` at the moments this side *is* running - a turn's start, and a model
-- round boundary - and the client walks the stack: Enter opens a node's page, Esc or Back returns,
-- Esc at the list closes. The specs are the ones `lua/core/nodes_cli.lua` draws with `host.panel`
-- (`M.views`), so the two surfaces cannot drift: one builder, two renderers.
--
-- What a stale snapshot may say is the point of `captured_at`: the panel is drawn with its age
-- ("snapshot 2m ago") instead of pretending the roster was read a second ago. Nothing here waits.
--
-- Absent capability (`host.local_view` is not in this binary - an older build, or a test): `refresh`
-- publishes nothing, answers 0, and `/nodes` behaves exactly as it always has. This file can be
-- landed before the host side and changes nothing until it arrives.
local M = {}

-- How old a published snapshot may be before the next free moment rebuilds it. A node's roster moves
-- on the scale of minutes; a rebuild costs one panel's worth of formatting, or nothing when the
-- roster cache is still warm (`nodes.list({cached = true})`).
M.MAX_AGE = 60
-- The client's cap on one stack (rust/wa-cli-views/src/spec.rs, MAX_VIEWS).
M.MAX_PANELS = 64

-- The views by the command that opens them. Each builder returns
-- `{command, captured_at, views = {{title, lines, options}, ...}}` - `views[1]` the root, and
-- `options[i].page` (or the older `view`) the page an option opens (`back`/`pop` is the way back).
--
-- Every builder is the SAME builder its command uses between runs, in `lua/core/balloon.lua`'s page shape:
-- `/nodes` (nodes_cli.views), `/mcp` (mcp_command.views - the list, a connector, its tools), `/login`
-- (provider_management.login_views), `/help` (the command registry) and the two MENUS whose pick is
-- recorded for the next request, `/reasoning` (alias `/thinking`) and `/model` (`model_cli.page`,
-- below). One builder, two renderers; there is no second copy of a label that can drift while the run
-- is in flight.
-- THE MENUS THAT OPEN MID-RUN (mission menus-open-mid-run, Victor 30/11: "/reasoning gets queued
-- after triggered, it should get queued after we open the menu, pick a different reasoning then
-- select it"). A menu is not a read-only view: its pick CHANGES something. It opens mid-run anyway,
-- because looking is free - and the pick arrives as a `run` line (`/reasoning high`) that
-- `chat.lua`'s mid-turn door applies at the round boundary, for the NEXT request. The running turn
-- keeps the model and the level it was pinned to, so no request already sent changes.
--
-- ONE BUILDER, TWO RENDERERS: the page is `model_cli.page`'s, the same one the blocking walk draws
-- between runs (`M.run`). Built here with `cached` on - a snapshot may show what this process already
-- knows and may never hold a turn - so `/model` declines until its catalogue has been read once in
-- this session; `/reasoning` reads only the settings and always builds.
local function model_menu(name)
  local ok, menu = pcall(dofile, "lua/core/model_cli.lua")
  if not ok or type(menu) ~= "table" or type(menu.page) ~= "function" then return nil end
  local built, page = pcall(menu.page, name, { run = true, cached = true })
  if not built or type(page) ~= "table" then return nil end
  return { command = name, captured_at = host.now(), views = { page } }
end

local builders = {
  ["/model"] = function() return model_menu("/model") end,
  ["/reasoning"] = function() return model_menu("/reasoning") end,
  -- The alias is its own name to the client: `route` answers the line the reader typed.
  ["/thinking"] = function() return model_menu("/thinking") end,
  ["/nodes"] = function(opts) return dofile("lua/core/nodes_cli.lua").views(opts) end,
  ["/mcp"] = function(opts)
    local command = dofile("lua/core/mcp_command.lua")
    -- Mid-run the peer half comes from the federation cache and nothing waits on the network: a
    -- snapshot is allowed to be a minute old and to say so (`captured_at`), never to stall a turn.
    local ctx = opts.ctx or { user_id = "master", role = "master", session_id = opts.session_id }
    local view = command.list(ctx, { cache_only = true })
    if type(view) ~= "table" or view.ok == false then return nil end
    return command.views(view, { max_pages = M.MAX_PANELS })
  end,
  -- `/sessions` (Victor, 28/11): "open the session list while a turn is running ... and come back". It was
  -- the one read-only day-to-day panel still QUEUED behind the turn: the reader typed it, the host read
  -- the line, and nothing appeared until the last token. The page is the SAME `sessions_view.page` the
  -- blocking walk draws, so the mid-run list and the between-runs list cannot disagree.
  --
  -- WHAT THE CLIENT CANNOT DO, said here because the panel is where a reader would look for it: choosing a
  -- session SWITCHES this process's REPL, and that is an operation (it moves the agent, the ledger cursor
  -- and the transcript), which the reader thread cannot make while the turn holds the interpreter. So a
  -- row carries `run = "/session <id>"` (Victor 29/11, the mid-turn switch): the host queues that line, and
  -- the switch is made by itself the moment the turn ends - the turn's answer lands in the session that
  -- asked, and the page says so.
  ["/sessions"] = function(opts)
    -- DECLINES, never raises (the rule every builder here follows, said at `M.collect`): a snapshot taken
    -- for the reader must not become a refusal in the node's log, and `scripts/test-local-views.lua`
    -- counts refusals - a builder that threw where its store is absent would make that count wrong for a
    -- reason that has nothing to do with the panel. No store, no page: nothing published, nothing said.
    local loaded, view = pcall(dofile, "lua/core/sessions_view.lua")
    if not loaded or type(view) ~= "table" or type(view.page) ~= "function" then return nil end
    local built, page = pcall(view.page, { session_id = opts.session_id, user_id = opts.user_id or "master",
      limit = 200, back = opts.back })
    if not built or type(page) ~= "table" then return nil end
    for _, option in ipairs(page.options or {}) do
      if option.session and tostring(option.session) ~= tostring(opts.session_id) then
        option.run = "/session " .. tostring(option.session)
      end
    end
    page.keys_action = nil
    -- Said ON the page: the host draws its own key hint under a published page, so the page's hint is not
    -- where a reader would see it.
    local lines = { "Enter switches now - the running turn keeps going in its own session, and its answer stays there" }
    for _, line in ipairs(page.lines or {}) do lines[#lines + 1] = line end
    page.lines = lines
    page.hint = "Enter switches now (the turn keeps running in its session) \u{b7} Esc closes"
    return { command = "/sessions", captured_at = host.now(), views = { page } }
  end,
  -- The orchestration screen mid-run: the same pages `/orchestration` draws between runs.
  ["/orchestration"] = function(opts)
    local ctx = opts.ctx or { user_id = opts.user_id or "master", role = "master", session_id = opts.session_id }
    return { command = "/orchestration", captured_at = host.now(), views = dofile("lua/core/orchestration_cli.lua").views(ctx) }
  end,
  -- The options page mid-run: the same pages `/options` draws between runs (one builder, two renderers).
  -- Every row it offers queues a line (`/options dev on|off`), because a flip writes this node's default and
  -- appends to the transcript - an effect the turn boundary applies, never the reader thread.
  ["/options"] = function(opts)
    local ctx = opts.ctx or { user_id = opts.user_id or "master", role = "master", session_id = opts.session_id }
    return { command = "/options", captured_at = host.now(), views = dofile("lua/core/options_cli.lua").views(ctx) }
  end,
  ["/login"] = function(opts)
    -- manager.state can issue one synchronous /status per provider. Leave the
    -- previously published menu in place until the idle child refreshes it.
    if opts.cached then return nil end
    local manager = dofile("lua/core/provider_management.lua")
    local pages = manager.login_views(manager.state("local-operator"), {})
    return { command = "/login", captured_at = host.now(), views = pages }
  end,
  -- `/stats` and `/memories` are NOT here, and `/wakes`/`/hooks` are not either: their modules answer
  -- through a pinned component and print a note into the transcript when it is absent - a snapshot taken for
  -- a reader must never write into the chat it is drawing over. They keep their arm, and between runs they
  -- are balloons like everything else; during a run they answer when the turn ends, and the host says so on
  -- its queue row ("Queued - after the run: /stats").
  -- The keys, mid-run and in the window: the same rows, from the same table, laid out by the same
  -- module the REPL's arm uses (lua/core/keybindings.lua). Nothing is read from the terminal, so a
  -- snapshot taken while a turn is in flight is exactly as true as one taken at the prompt.
  ["/keybindings"] = function()
    local keys = dofile("lua/core/keybindings.lua")
    local rows = keys.rows()
    if not rows then return nil end
    return { command = "/keybindings", captured_at = host.now(), views = keys.view(rows) }
  end,
  ["/context"] = function(opts)
    local ctx = opts.ctx or { session_id = opts.session_id, user_id = opts.user_id or "master", role = "master" }
    return { command = "/context", captured_at = host.now(), views = dofile("lua/core/context_topics.lua").pages(ctx) }
  end,
  ["/help"] = function(opts)
    local balloon = dofile("lua/core/balloon.lua")
    local help = dofile("lua/core/commands.lua").help()
    local rows = {}
    for row in (help .. "\n"):gmatch("([^\n]*)\n") do rows[#rows + 1] = row end
    return { command = "/help", captured_at = host.now(), views = balloon.paged("Help", rows, { per = 14, nowrap = true }) }
  end,
}

-- When each view was last published (`host.now` seconds), so a refresh knows what is already there. In
-- the core's store rather than in a table here (docs/HOTRELOAD.md): a reload of this file mid-run used
-- to forget which views the reader already has, and the next model round republished them all over a
-- reader who was reading one.
local reload = dofile("lua/core/reload.lua")
local published = reload.state("local_views")
if type(published.at) ~= "table" then published.at = {} end
local published_at = published.at
-- Which views have already said, in the node's log, that they could not be handed to the client. In the
-- same store for the same reason: a reload of this file must not make the node log the same refusal
-- twice.
if type(published.reported) ~= "table" then published.reported = {} end
local reported = published.reported

-- Whether this binary has the channel at all. False is an ordinary condition, not an error.
function M.available()
  return type(host) == "table" and type(host.local_view) == "function"
end

-- Which commands this file publishes, in a stable order (the help lists them; a test reads them).
function M.names()
  local names = {}
  for name in pairs(builders) do names[#names + 1] = name end
  table.sort(names)
  return names
end

-- Hand one view's stack to the client. Only what the client draws is sent: the builder also carries
-- the raw node list for the printed fallback, and the roster's resources and endpoints have no
-- business crossing to the reader thread twice.
-- Hand a view stack that was ALREADY converted (the idle prefetch's child process, lua/core/idle_reads.lua)
-- to the client. The spec is the one balloon.spec produces - the exact shape balloon.publish sends - so
-- this is the same send M.publish makes once its conversion is done; the two differ only in WHICH process
-- built the pages. Published-and-reported bookkeeping is the caller's (M.refresh), as it is for M.publish.
function M.publish_spec(name, spec)
  if not M.available() then return false, "unavailable" end
  if type(spec) ~= "table" or type(spec.views) ~= "table" then return false, "spec_unreadable" end
  local balloon = dofile("lua/core/balloon.lua")
  local done, problem = balloon.publish_spec(name, spec)
  if done then published_at[name] = math.floor(tonumber(spec.captured_at) or host.now()) end
  return done, problem
end
function M.publish(name, set)
  if not M.available() then return false, "unavailable" end
  local spec = { command = set.command or name, captured_at = math.floor(tonumber(set.captured_at) or tonumber(host.now()) or 0), views = set.views or {} }
  -- The page links are converted in ONE place (`lua/core/balloon.lua`'s `publish`): a page is 1-based here
  -- and its published `view` is 0-based, and two conversions would be two chances to disagree.
  local balloon = dofile("lua/core/balloon.lua")
  local done, problem = balloon.publish(set.command or name, spec.views, spec.captured_at)
  if done then published_at[name] = spec.captured_at; return true end
  if problem == "unavailable" then return false, "unavailable" end
  return false, tostring(problem)
end

-- The keyboard can open the picker before the first idle prefetch or turn. Refresh both
-- spellings on a model/level change rather than waiting for the next age-based refresh.
function M.publish_reasoning()
  if not M.available() then return end
  for _, name in ipairs({ "/reasoning", "/thinking" }) do
    local set = model_menu(name)
    if set then M.publish(name, set) end
  end
end

-- A view that could not be published, said ONCE per view and ONLY where a bug is read.
--
-- The transcript belongs to the run, and a panel the reader did not ask for is not a failure of it:
-- `/nodes` printed `! the run view failed: local views: /nodes was not published: line_too_long
-- views[2].lines[3]: 3030 characters` in red, in the middle of the conversation, on every run (Victor,
-- 21/11). The fact is still recorded, in the `[lua] ...` channel the rest of the node logs to, once per
-- view rather than once per model round; nothing is written to the transcript, and the run continues
-- with whatever snapshot the client already has.
--
-- Returns whether this call wrote the line (a test asserts the once).
function M.report(name, problem)
  name = tostring(name or "?")
  if reported[name] then return false end
  reported[name] = true
  local text = string.format("local view %s was not published: %s", name, tostring(problem))
  if type(host) == "table" and type(host.log) == "function" then
    -- Redacted: the node's log carries no message text (AGENTS.md), and a Lua error can quote one.
    local ok, redact = pcall(dofile, "lua/core/redact.lua")
    pcall(host.log, ok and redact.text and redact.text(text) or text)
  end
  return true
end

-- What the chat's publish step is: hand the client the views it is missing, and report a refusal only to
-- the log. A panel needs the raw editor (the same condition `/status`'s snapshot has), so a console
-- without one publishes nothing. Returns how many views went out, and NOTHING for a caller to print -
-- that is the whole point (see `M.report`).
function M.publish_all(view, opts)
  if not (view and view.editor and view.stdout) then return 0 end
  return (M.refresh(opts))
end

-- Build - NEVER publish - the views that are missing or older than opts.max_age, in M.names() order.
--
-- Each entry is {name = "/nodes", set = <the builder's table>, problem = <why it could not be built>}: a
-- view that failed keeps its place in the order and names its reason, so the caller can apply exactly the
-- rules M.refresh applies (below) in exactly the order it used to apply them. ONE builder for the two
-- callers: this process (M.refresh) and the idle prefetch's child (lua/core/idle_reads.lua), which builds
-- the same panels somewhere else so a blocking read cannot hold the reader's Enter.
function M.collect(opts)
  opts = opts or {}
  local entries = {}
  if not M.available() then return entries end
  local now = host.now()
  local max_age = tonumber(opts.max_age) or M.MAX_AGE
  for _, name in ipairs(M.names()) do
    local at = published_at[name]
    if not at or (now - at) >= max_age then
      local built, set = pcall(builders[name], opts)
      if not built then
        entries[#entries + 1] = { name = name,
          problem = string.format("%s could not be built: %s", name, tostring(set)) }
      elseif type(set) ~= "table" then
        -- Nothing to show (no data yet, or a builder that declined): not a failure, and not worth a line on
        -- the reader's screen. It is tried again at the next boundary.
        M.forget(name)
        entries[#entries + 1] = { name = name }
      else
        entries[#entries + 1] = { name = name, set = set }
      end
    end
  end
  return entries
end

-- Rebuild and publish the views that are missing or older than opts.max_age.
--
-- Called where this side is not blocked: at a turn's start (opts.cached unset - every read comes from
-- what this process already has) and, since 22/11, by the idle prefetch's CHILD (lua/core/idle_reads.lua)
-- whose answer this process publishes on a later tick. Returns how many were published, and the first
-- problem, which the caller reports *once* rather than on every round: a snapshot that never lands is a
-- fact worth saying, not worth repeating.
function M.refresh(opts)
  opts = opts or {}
  if not M.available() then return 0, nil end
  local now = host.now()
  local count, problem = 0, nil
  for _, entry in ipairs(M.collect(opts)) do
    if entry.problem then
      -- One view that cannot be built must not cost the others their snapshot: /login on a node with no
      -- provider state used to stop /nodes publishing, and the reader lost a view that worked.
      problem = problem or entry.problem
      M.report(entry.name, entry.problem)
      -- Tried: wait max_age like a success. A failure retried at every round boundary paid the whole build
      -- each round (17/11, work: /mcp refused, rebuilt every round, ~2 s per round).
      published_at[entry.name] = now
    elseif entry.set == nil then
      -- Declined (M.collect already forgot it): nothing was published and nothing is reported.
    else
      local done, why = M.publish(entry.name, entry.set)
      if not done then
        problem = problem or string.format("%s was not published: %s", entry.name, tostring(why))
        M.report(entry.name, tostring(why))
        published_at[entry.name] = now
      else
        count = count + 1
      end
    end
  end
  return count, problem
end

-- Forget what has been published. For tests and for a view whose data must be re-read (a rebind).
function M.forget(name)
  if name then published_at[name] = nil; reported[name] = nil else
    for key in pairs(published_at) do published_at[key] = nil end
    for key in pairs(reported) do reported[key] = nil end
  end
end

return M
