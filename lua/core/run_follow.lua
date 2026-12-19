-- A CONSOLE DRAWS THE TURNS ITS SESSION RUNS ELSEWHERE, WHILE THEY RUN (mission console-stream, end state 7).
--
-- Measured 08/12 (Victor's screenshot of the factory session): a turn the NODE ran for a session - a self-wake its
-- tick dispatched, a sentinel wake - reached an open console only after it had ended, through chat.lua's `catch_up`
-- reading the ledger ("added to this session elsewhere"), and the status line never started: the screen looked
-- stuck while the session was working.
--
-- The events of such a run are already written, in order, by the node that runs it: its run journal
-- (`<db>.run-journal.sqlite`, rust/wa-capabilities/src/serve/journal.rs), whose payloads are exactly what the run's
-- `on_event` emitted - the same events `view:event` draws for a turn this console runs itself. So following one
-- needs no new writer: `host.run_journal_runs` / `host.run_journal_events` read that file, read-only
-- (rust/wa-capabilities/src/run_journal_read.rs), and this module hands each event to the view.
--
-- Channel (b) of the mission's decision, measured 13/12 on a scratch home: one console question costs ~25 us, and
-- polling at 50 ms saw another process's write at p50 23 ms / p95 48 ms. So: RUNNING_MS while a followed run is
-- live, and the idle prompt's own slow tick (cli_restart.CHECK_SECONDS) otherwise.
--
-- No second copy and no lost row, by construction (second reader 13/12, findings 1, 2, 4):
--   * a run met for the first time is read from its last checkpoint AT OR BELOW WHAT THIS CONSOLE HAS DRAWN
--     (`opts.drawn`, the view's cursor; the journal answers `start_seq`) - rows before it are on the screen, rows
--     after it are drawn from the journal, whichever of the ledger append and the journal's checkpoint this
--     console happened to see first;
--   * a run already over when first met is never drawn here at all - the ledger tail has all of it;
--   * each event is drawn once (the cursor is the journal's own seq), and each `checkpoint` reaches `draw` with the
--     set of ledger seqs this run's checkpoints named so far: the view draws any OTHER row below the checkpoint
--     (another process wrote it meanwhile) before it moves its cursor (cli_view's `follow_checkpoint`);
--   * a run is followed only while the node that runs it is ALIVE by the journal's own stamp (`node`, see
--     run_journal_read.rs): a run left `running` by a node that died ends at once, as `unknown` - never as failed,
--     and never by a clock of this console, which a new console would restart and a quiet run would trip;
--   * a followed run that leaves the journal's list (its two-minute window) ends the same way, after what it wrote.
local json = dofile("lua/vendor/json.lua")
local M = {}

M.RUNNING_MS = 50
M.PAGE = 200
M.STALL_MS = 120000
-- At most this many pages per step: a run that wrote thousands of events while the console was busy is drawn over
-- a few steps, never in one blocking burst that freezes the input box.
M.PAGES_PER_STEP = 10

local function decode(raw)
  if type(raw) == "table" then return raw end
  local ok, value = pcall(json.decode, tostring(raw or ""))
  return ok and value or nil
end

local function host_reader()
  if not (host and type(host.run_journal_runs) == "function" and type(host.run_journal_events) == "function") then
    return nil
  end
  return {
    arm = host.run_journal_arm and function(session_id)
      return decode(host.run_journal_arm(session_id))
    end,
    runs = function(session_id) return decode(host.run_journal_runs(session_id)) end,
    events = function(session_id, run_id, after, limit, drawn)
      return decode(host.run_journal_events(session_id, run_id, after, limit, drawn))
    end,
  }
end

local Follower = {}
Follower.__index = Follower

-- `opts.reader` replaces the host's journal (a row hands its own); `opts.drawn()` answers the newest ledger seq the
-- view has drawn (its cursor).
function M.new(session_id, opts)
  opts = opts or {}
  return setmetatable({
    session_id = tostring(session_id or ""),
    reader = opts.reader or host_reader(),
    clock = opts.clock or (host and host.monotonic_ms),
    drawn = opts.drawn or function() return 0 end,
    following = {},   -- run_id -> { after = journal seq, mine = { [ledger seq] = true } }
    done = {},        -- run_id -> true: ended, or not this console's to draw when first met
  }, Follower)
end

local function live(state) return state == "running" or state == "queued" end

-- Draw what the run wrote after the follower's cursor; answers whether the journal is drained.
local function pull(self, id, follow, draw)
  for _ = 1, M.PAGES_PER_STEP do
    local first = follow.after == nil
    local got, page = pcall(self.reader.events, self.session_id, id, follow.after or 0, M.PAGE,
      first and (tonumber(self.drawn()) or 0) or nil)
    if got and type(page) == "table" and (page.error == "run_journal_stale_cursor"
        or page.error == "run_journal_not_this_session") then return nil end
    if not got or type(page) ~= "table" or page.error or type(page.events) ~= "table" then return false end
    if first then follow.after = tonumber(page.start_seq) or 0 end
    local events = page.events or {}
    for _, entry in ipairs(events) do
      local seq = tonumber(entry.seq) or 0
      if seq > follow.after then
        follow.after = seq
        local event = decode(entry.payload)
        if type(event) == "table" then
          if event.type == "checkpoint" and tonumber(event.seq) then follow.mine[tonumber(event.seq)] = true end
          if draw then pcall(draw, event, follow.mine, id) end
        end
      end
    end
    if #events < M.PAGE then return true end
  end
  return false
end

local function finish(self, id, state, hooks)
  self.following[id] = nil
  self.done[id] = true
  if hooks.ended then pcall(hooks.ended, id, state) end
end

-- Draw what is new. `hooks.started(run_id)` when a run starts being followed, `hooks.ended(run_id, state)` when it
-- ends (`unknown` when its node is gone or the journal stopped listing it); `draw(event, mine, run_id)` for each event. Answers
-- whether a followed run is still live - the caller polls at RUNNING_MS while it is.
local function report_stall(follow, id, now, hooks)
  if not follow.quiet_since or follow.stall_reported or not hooks.stalled then return end
  local elapsed = now - follow.quiet_since
  if elapsed >= M.STALL_MS then
    follow.stall_reported = true
    pcall(hooks.stalled, id, elapsed)
  end
end

function Follower:step(draw, hooks)
  hooks = hooks or {}
  if not self.reader or self.session_id == "" then return false end
  if self.reader.arm then
    local armed, signal = pcall(self.reader.arm, self.session_id)
    local wakes = armed and signal and signal.status == "wakes_changed"
    if wakes and hooks.wakes_changed then pcall(hooks.wakes_changed) end
    self.push = armed and signal and (wakes or signal.status == "snapshot" or signal.status == "changed" or signal.status == "idle")
    if self.push and signal.status == "idle" and not self.retry then
      for id, follow in pairs(self.following) do
        if self.clock then report_stall(follow, id, self.clock(), hooks) end
      end
      return next(self.following) ~= nil
    end
  end
  self.retry = false
  local ok, answer = pcall(self.reader.runs, self.session_id)
  if not ok or type(answer) ~= "table" or answer.error or type(answer.runs) ~= "table" then
    self.retry = true
    for _, follow in pairs(self.following) do follow.quiet_since = nil end
    return false
  end
  local node = answer.node
  local busy, listed = false, {}
  for _, run in ipairs(answer.runs or {}) do
    local id = tonumber(run.run_id)
    if id then listed[id] = true end
    if id and not self.done[id] then
      local follow = self.following[id]
      if not follow then
        if live(run.state) and node == "alive" then
          follow = { mine = {} }
          self.following[id] = follow
          if hooks.started then pcall(hooks.started, id) end
        elseif not live(run.state) or node == "gone" then
          -- Over before this console met it, or its node is gone: the ledger tail draws what reached the ledger.
          self.done[id] = true
        end
        -- A live run with no liveness fact (a node older than the journal's stamp) is not followed at all: the
        -- ledger tail draws it, as before this module.
      end
      if follow then
        local before = follow.after
        local drained = pull(self, id, follow, draw)
        if drained == false then self.retry = true end
        if drained == nil or (drained and node ~= "alive") then
          finish(self, id, "unknown", hooks)
        elseif drained and not live(run.state) then
          finish(self, id, run.state, hooks)
        else
          busy = true
          -- Advisory only: silence in a readable, drained journal is not proof of failure
          -- (a slow provider or tool can be quiet). Never time queued or unreadable work,
          -- end the follow, settle effects, or dispatch anything because of this signal.
          if node ~= "alive" or run.state ~= "running" or not drained or not self.clock then
            follow.quiet_since = nil
          else
            local now = self.clock()
            if before ~= follow.after then
              follow.quiet_since, follow.stall_reported = now, nil
            else
              follow.quiet_since = follow.quiet_since or now
            end
            report_stall(follow, id, now, hooks)
          end
        end
      end
    end
  end
  -- A followed run the journal no longer lists (it changed more than two minutes ago and is not live by its row):
  -- what it wrote is drawn, then it ends as unknown - never left in `following`, never met again as new.
  for id, follow in pairs(self.following) do
    if not listed[id] then
      if pull(self, id, follow, draw) == false then
        -- Even a disappearing run can have more than one step of durable tail.
        busy, self.retry = true, true
      else
        finish(self, id, "unknown", hooks)
      end
    end
  end
  return busy
end

return M
