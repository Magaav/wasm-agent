-- The reader's input, read by the host while this interpreter is somewhere else.
--
-- Why this is not `io.read("*l")`. `wa chat` reads a line, runs a turn, then reads the next one -
-- and a turn blocks this interpreter inside the model call for as long as it takes. Nothing reads
-- stdin during that time, so a reader typing their next message typed into a stream nobody was
-- looking at: the terminal echoed the characters, and the line was then either read by a REPL that
-- had already moved on, or was lost with the process. "You cannot write to me while I work" was
-- therefore true here, and it is not true of pi or codex, which is what a reader compared it to.
--
-- The fix is a reader of its own, in the host (`host.input_start` / `input_take` / `input_stop`),
-- for the life of the process. It cannot be here: Lua is blocked inside the run, so the side that
-- must keep reading is the one that is not blocked - the same structural reason the status line's
-- timer lives in the host (`docs/HOST.md`, "Drawing while Lua is blocked").
--
-- What this module is: one line at a time, plus the lines that arrived while the caller was busy.
-- `input_take` answers with everything buffered, so a reader who typed three lines during a run
-- gets all three here, in order, the moment the run ends - no polling and no keystroke lost.
--
-- A live framed terminal asks the host for its native editor: raw input, local key editing,
-- a three-row draft and an immediately cleared submission. Pipes and older binaries still
-- use canonical lines and the same queue contract. See docs/HOST.md for the limits.
--
-- The capability may be missing - an older binary, or a test - and `host.input_*` answers a JSON
-- *string* like every host capability that pushes a table, so both absences are handled here: a
-- caller that cannot be read for falls back to the blocking read this module replaced, and the CLI
-- behaves exactly as it did before.

local json = dofile("lua/vendor/json.lua")

local M = {}

-- The editor redraws on the reader thread. Canonical input must not be reprompted on
-- timeout, or that redraw would erase what the terminal has already echoed.
M.WAIT_MS = 1800000

-- A host function by name, or nil when this binary does not have it.
local function host_fn(name)
  if type(host) ~= "table" then return nil end
  local fn = host[name]
  if type(fn) ~= "function" then return nil end
  return fn
end

-- Every host capability that hands back a table hands back its JSON text, so nil (the capability
-- is absent) and an unreadable answer are the same answer here: not a table to work with.
local function decode(raw)
  if type(raw) ~= "string" then return nil end
  local ok, value = pcall(json.decode, raw)
  if not ok or type(value) ~= "table" then return nil end
  return value
end

-- Is there a reader thread to be had? False on a binary older than this module.
function M.available()
  return host_fn("input_start") ~= nil and host_fn("input_take") ~= nil
end

-- Start the host reading stdin. Idempotent - the host has one reader per process - and false when
-- the capability is not there, which is a condition and not an error.
function M.start(deps, editor)
  deps = deps or {}
  local start = deps.start or host_fn("input_start")
  if not start then return false, false end
  local ok, raw = pcall(start, editor and 1 or 0)
  if not ok then return false, false end
  local answer = decode(raw)
  return answer ~= nil, answer and answer.editor == true or false
end

-- Stop the host reading stdin, on the way out. Not required for correctness (the thread dies with
-- the process) and not a join: see `host.input_stop`.
function M.stop(deps)
  deps = deps or {}
  local stop = deps.stop or host_fn("input_stop")
  if not stop then return false end
  return pcall(stop)
end

-- What has arrived and not been taken: the lines, and whether the input has ended.
--
-- `lines` is nil - not an empty table - when there is nothing to ask, so the caller can tell
-- "this binary cannot do it" from "nothing was typed yet". Both are ordinary outcomes.
function M.arrived(timeout_ms, deps)
  deps = deps or {}
  local take = deps.take or host_fn("input_take")
  if not take then return nil end
  local ok, raw = pcall(take, timeout_ms or 0)
  if not ok then return nil end
  local answer = decode(raw)
  if not answer then return nil end
  local lines, kinds, ats = {}, {}, {}
  if type(answer.lines) == "table" then
    for index, line in ipairs(answer.lines) do
      lines[#lines + 1] = tostring(line)
      -- A binary older than the Ctrl+Enter chord answers no "now" array, and every line it hands
      -- over was sent with plain Enter: the queued kind is the answer for a capability that cannot
      -- tell them apart, never a guess that a line asked to be delivered early.
      kinds[#kinds + 1] = type(answer.now) == "table" and answer.now[index] == true or false
      -- WHEN THE HOST SAW THE LINE, in seconds since the epoch, on the same clock as host.now().
      -- A binary older than the stamp answers none: nil says "this host cannot tell", which is what
      -- a caller must not mistake for "the reader typed it just now" (change/chat-start-guard, item 3).
      ats[#ats + 1] = type(answer.at) == "table" and tonumber(answer.at[index]) or nil
    end
  end
  -- THE KEY THAT STOPPED A RUN, when the host has one (change/esc-stops-now, item 3): the moment the
  -- reader pressed Esc (or Ctrl+C, or sent a line early), stamped by the host where it saw the key, and
  -- which key it was. nil on a host older than this field, which is "cannot say", never "just now".
  local interrupt = nil
  if tonumber(answer.interrupt_at) then
    interrupt = { at = tonumber(answer.interrupt_at), key = tostring(answer.interrupt_key or "") }
  end
  return lines, answer.eof and true or false, answer.running and true or false, kinds, ats, interrupt
end

local METHODS = {}

-- Tell the host which taken lines are still waiting here (`host.input_held`), so the editor keeps
-- listing them above the status line as queued until they are used. Absent capability: nothing.
function METHODS:held()
  local hold = self.deps.held or host_fn("input_held")
  if not hold or not self.supported then return end
  local count = #self.pending
  if count == 0 and (self.shown_held or 0) == 0 then return end
  self.shown_held = count
  -- A queued `/vault <name> <value>` is listed by name only (lua/core/keys.lua).
  local shown = {}
  for index, entry in ipairs(self.pending) do
    local line = entry.text
    shown[index] = line:match("^%s*/vault%s") and dofile("lua/core/keys.lua").masked(line:gsub("^%s+", ""))
      or dofile("lua/core/redact.lua").user(line)
  end
  pcall(hold, json.encode(shown))
end

-- One line, or nil at the end of input. Empty lines are lines: a reader who presses Enter sends
-- one, and the REPL has always treated that as "keep prompting" rather than as an exit.
--
-- `read_line` and `deps` are injectable, because the rule worth testing - lines typed during a run
-- are all handed over, in order, and a capability that is absent falls back instead of hanging -
-- is not a rule that needs a terminal to test.
function M.new(opts)
  opts = opts or {}
  local self = {
    pending = {},
    eof = false,
    supported = false,
    deps = opts.deps or {},
    read_line = opts.read_line or function() return io.read("*l") end,
  }
  -- `read = false`: the caller owns stdin. A scripted `wa chat --once` gets its prompt from the command
  -- line (or reads stdin itself, in order), and a host reader thread on a stream nobody closes is the
  -- leak that mode exists to remove - so there is no reader, and `poll` answers "the input has ended"
  -- rather than falling through to the blocking read below.
  if opts.read == false then
    self.reader_off = true
    return setmetatable(self, { __index = METHODS })
  end
  self.supported, self.editor = M.start(self.deps, opts.editor)
  return setmetatable(self, { __index = METHODS })
end

-- Wait for the next line. Returns `line` on a line, and `nil, true` when the input has ended.
-- A wait that produces nothing returns `nil, false`, which is not the end of anything.
function METHODS:poll(timeout_ms)
  if #self.pending > 0 then
    local entry = table.remove(self.pending, 1)
    self:held()
    -- The session this line was typed in, when another one's turn was running (turn-owns-its-session).
    if entry.for_session and type(self.before_line) == "function" then pcall(self.before_line, entry.for_session) end
    return entry.text, self.eof
  end
  if self.eof then return nil, true end
  -- No reader at all (the caller owns stdin, `M.new` `read = false`): the input has ended as far as this
  -- object is concerned, and returning that is what keeps a scripted run from waiting on a stream that
  -- is not going to close.
  if self.reader_off then return nil, true end
  if not self.supported then
    -- No reader thread: the blocking read this module replaced, so an older binary is exactly
    -- the CLI it was rather than a CLI that hangs waiting for a capability it does not have.
    local line = self.read_line()
    if line == nil then
      self.eof = true
      return nil, true
    end
    return line, false
  end
  local lines, eof, _, kinds, ats = M.arrived(timeout_ms or M.WAIT_MS, self.deps)
  if not lines then
    -- The capability stopped answering: fall back rather than spin on it.
    self.supported = false
    return self:poll(timeout_ms)
  end
  -- Everything the host handed over, kept in order. This is the whole of "a line typed while the
  -- agent was working is not lost": the run does not read, this does, and the run's end is when
  -- the caller comes back for it.
  for index, line in ipairs(lines) do
    self.pending[#self.pending + 1] = { text = line, now = kinds and kinds[index] == true or false,
      at = ats and ats[index] or nil }
  end
  if eof then self.eof = true end
  if #self.pending > 0 then
    local entry = table.remove(self.pending, 1)
    self:held()
    -- The third answer is WHEN THE HOST SAW THIS LINE (nil on a host that cannot say). It is not
    -- "now": a line that waited in the host's queue while this process was blocked carries the moment
    -- the reader pressed Enter, which is the only clock a turn's wait before its first record is
    -- visible on (change/chat-start-guard, item 3).
    return entry.text, self.eof, entry.at
  end
  return nil, self.eof
end

-- The interrupt the reader last raised, as (key, when the host saw it), or nil.
--
-- Asked with a ZERO wait, and the lines that answer carries are KEPT exactly as poll keeps them, so a
-- line typed in the same moment as the key cannot be lost by asking. The caller writes one ledger row
-- from it (lua/core/chat.lua): a stop's record then starts at the key, not at the run's end, which is
-- the number a reader feels and the number nothing used to record (change/esc-stops-now, item 3).
function METHODS:interrupt()
  if not self.supported or self.reader_off then return nil end
  local lines, eof, _, kinds, ats, interrupt = M.arrived(0, self.deps)
  if not lines then return nil end
  for index, line in ipairs(lines) do
    self.pending[#self.pending + 1] = { text = line, now = kinds and kinds[index] == true or false,
      at = ats and ats[index] or nil }
  end
  if eof then self.eof = true end
  if not interrupt then return nil end
  return interrupt.key, interrupt.at
end

-- Take complete, ordinary messages for the current run at a model-round boundary.
-- A slash command (or a `!` bash line) is REPL control, not model input: leave it and everything behind
-- it in the queue so ordering is preserved. Never block the model waiting for a key. A command whose
-- effect applies at the next request (`/reasoning`, `/model`) is taken by `chat.lua`'s own mid-turn door
-- (`take_switches`) instead, which is the one place that knows what may be applied while a turn runs.
local function steerable(entry)
  if entry.for_session then return false end
  local lead = entry.text:match('%S')
  return lead ~= '/' and lead ~= '!'
end

-- Peek only. The round boundary still owns removal and durable recording.
function METHODS:has_steering()
  for _, entry in ipairs(self.pending) do
    if not steerable(entry) then return false end
    if entry.text:find('%S') then return true end
  end
  return false
end

function METHODS:take_steering()
  if self.supported and not self.eof then
    local lines, eof, _, kinds, ats = M.arrived(0, self.deps)
    if lines then
      for index, line in ipairs(lines) do
        self.pending[#self.pending + 1] = { text = line, now = kinds and kinds[index] == true or false,
          at = ats and ats[index] or nil }
      end
      if eof then self.eof = true end
    else
      self.supported = false
    end
  end
  local steering = {}
  while #self.pending > 0 do
    if not steerable(self.pending[1]) then break end
    local text = self.pending[1].text:gsub("^%s+", ""):gsub("%s+$", "")
    table.remove(self.pending, 1)
    if text ~= "" then steering[#steering + 1] = text end
  end
  -- What stays (a slash command and what follows it) is still queued on screen.
  self:held()
  return steering
end

-- How many lines are waiting, without taking one. The REPL uses it to say so.
function METHODS:waiting()
  return #self.pending
end

-- The waiting lines the reader sent with Ctrl+Enter (send now), in order. A caller that wants to
-- say WHICH of the queued lines asked to be delivered early reads this instead of guessing from the
-- text: the kind is the reader's, not the content's. Empty on a binary without the chord.
function METHODS:now_lines()
  local out = {}
  for _, entry in ipairs(self.pending) do
    if entry.now then out[#out + 1] = entry.text end
  end
  return out
end

function METHODS:stop()
  M.stop(self.deps)
end

return M
