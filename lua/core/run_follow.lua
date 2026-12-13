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
-- No second copy, by construction:
--   * a run met for the first time is read from its LAST CHECKPOINT on - what came before is in the ledger, and
--     the ledger tail (`catch_up`) draws it;
--   * a run already over when first met is never drawn here at all - the ledger tail has all of it;
--   * each event is drawn once (the cursor is the journal's own seq), and `checkpoint` events reach the view,
--     which marks those ledger rows drawn (cli_view's `mark_drawn`), so the tail that runs at the run's end draws
--     only what the journal did not carry.
local json = dofile("lua/vendor/json.lua")
local M = {}

M.RUNNING_MS = 50
M.PAGE = 200
-- At most this many pages per step: a run that wrote thousands of events while the console was busy is drawn over
-- a few steps, never in one blocking burst that freezes the input box.
M.PAGES_PER_STEP = 10
-- A followed run that wrote NOTHING for this long is let go: the journal keeps a run `running` until the node that ran
-- it restarts (serve/journal.rs marks it `unknown` then), so a node that died mid-run would otherwise hold this console
-- in follow mode - its ledger tail and its own wakes waiting - for as long as the node stays down. The run's end is
-- announced as `stale`, and the ledger tail draws whatever reached the ledger.
M.STALE_SECONDS = 600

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
    runs = function(session_id) return decode(host.run_journal_runs(session_id)) end,
    events = function(run_id, after, limit) return decode(host.run_journal_events(run_id, after, limit)) end,
  }
end

local Follower = {}
Follower.__index = Follower

-- `opts.reader` replaces the host's journal (a row hands its own); `opts.now` the clock.
function M.new(session_id, opts)
  opts = opts or {}
  return setmetatable({
    session_id = tostring(session_id or ""),
    reader = opts.reader or host_reader(),
    now = opts.now or function() return host.now() end,
    following = {},   -- run_id -> { after = seq }
    done = {},        -- run_id -> true: ended, or already over when first met
  }, Follower)
end

local function live(state) return state == "running" or state == "queued" end

-- Draw what is new. `hooks.started(run_id)` when a run starts being followed, `hooks.ended(run_id, state)` when it
-- ends; `draw(event)` for each event (the view's `event`). Answers whether a followed run is still live - the caller
-- polls at RUNNING_MS while it is.
function Follower:step(draw, hooks)
  hooks = hooks or {}
  if not self.reader or self.session_id == "" then return false end
  local ok, answer = pcall(self.reader.runs, self.session_id)
  if not ok or type(answer) ~= "table" or answer.error then return false end
  local busy = false
  for _, run in ipairs(answer.runs or {}) do
    local id = tonumber(run.run_id)
    if id and not self.done[id] then
      local follow = self.following[id]
      if not follow then
        if live(run.state) then
          follow = { heard = self.now() }
          self.following[id] = follow
          if hooks.started then pcall(hooks.started, id) end
        else
          self.done[id] = true -- over before this console met it: the ledger tail draws it
        end
      end
      if follow then
        local drained = false
        for _ = 1, M.PAGES_PER_STEP do
          local got, page = pcall(self.reader.events, id, follow.after or 0, M.PAGE)
          if not got or type(page) ~= "table" or page.error then break end
          -- First sight: start at the last checkpoint; the rows before it are the ledger's to draw.
          if follow.after == nil then
            follow.after = tonumber(page.checkpoint_seq) or 0
          else
            local events = page.events or {}
            for _, entry in ipairs(events) do
              local seq = tonumber(entry.seq) or 0
              if seq > follow.after then
                follow.after = seq
                follow.heard = self.now()
                local event = decode(entry.payload)
                if type(event) == "table" and draw then pcall(draw, event) end
              end
            end
            if #events < M.PAGE then drained = true; break end
          end
        end
        local quiet = self.now() - (follow.heard or self.now()) >= M.STALE_SECONDS
        if (drained and not live(run.state)) or quiet then
          self.following[id] = nil
          self.done[id] = true
          if hooks.ended then pcall(hooks.ended, id, quiet and live(run.state) and "stale" or run.state) end
        else
          busy = true
        end
      end
    end
  end
  return busy
end

return M
