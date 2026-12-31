-- The CLI restarting itself into the same session.
--
-- A node is replaced by its sentinel (`/update` queues a deploy; lua/core/update.lua), but the
-- interactive `wa` in a terminal is nobody's child: when a deploy installs a new binary, the open
-- chat keeps running the old one until the reader quits and types `wa --resume <id>`. This does that
-- for them. Between runs - never during one, and never over a draft, a panel, a queued line or a
-- mouse selection (`host.input_idle`) - the REPL asks whether there is a reason to restart:
--   * the binary this process was started from was replaced on disk (`host.binary_changed`);
--   * someone asked: `/restart`, a request file at `M.request_path()`, or this editor's own
--     session queued a refresh.
-- It then gives the terminal back and execs the binary at its own path as `wa chat --resume <id>`;
-- the new process draws the transcript again (chat.lua's replay) and says why it restarted.
--
-- A loop must stop: each restart carries `WA_CLI_RESTARTS=<count>:<first epoch>` to the next process,
-- and more than `M.MAX` restarts inside `M.WINDOW` seconds are refused with that said, so a request
-- that cannot be cleared or a build that looks new forever cannot exec the CLI forever.
local paths = dofile("lua/core/paths.lua")
local json = dofile("lua/vendor/json.lua")

local M = {}

M.MAX, M.WINDOW = 3, 300
-- How often, while idle at the prompt, the REPL looks (two stats, no process).
M.CHECK_SECONDS = 2

function M.request_path()
  return paths.home() .. "/.wasm-agent/cli-restart.request"
end

-- The loop guard, pure: `raw` is `WA_CLI_RESTARTS` as inherited. Returns ok, the value to pass on,
-- and a refusal sentence when not ok.
function M.budget(raw, now)
  local count, first = tostring(raw or ""):match("^(%d+):(%d+)$")
  count, first = tonumber(count) or 0, tonumber(first) or now
  if now - first > M.WINDOW then count, first = 0, now end
  if count >= M.MAX then
    return false, nil, string.format("not restarting: %d restarts in the last %ds (WA_CLI_RESTARTS) - "
      .. "something keeps asking; restart by hand with wa --resume", count, M.WINDOW)
  end
  return true, string.format("%d:%d", count + 1, math.floor(first)), nil
end

-- Only the attached editor supplies a slot. A request belongs to its turn's session even if the
-- reader switches away mid-turn. Repeated calls before the idle check need just one re-exec.
function M.queue_refresh(ctx)
  if not ctx.tui_refresh or ctx.subagent or not ctx.session_id or ctx.session_id == "" then
    return { error = "tui_not_attached", effect = "none",
      message = "Only a session running in its own interactive TUI can refresh it." }
  end
  if not host.cli_reexec or not host.input_idle then
    return { error = "tui_refresh_unsupported", effect = "none" }
  end
  local ok, _, refusal = M.budget(host.getenv("WA_CLI_RESTARTS"), host.now())
  if not ok then return { error = "tui_refresh_limit", effect = "none", message = refusal } end
  ctx.tui_refresh.session_id = ctx.session_id
  return { ok = true, queued = true, session_id = ctx.session_id,
    message = "TUI refresh queued for after this turn, when the editor is idle." }
end

-- Why the CLI should restart now, or nil. Reads the request file's text as the reason.
function M.reason(refresh, session_id)
  if refresh and refresh.session_id and refresh.session_id == session_id then
    return "TUI refresh requested by this session"
  end
  local ok, raw = pcall(host.binary_changed)
  if ok and type(raw) == "string" then
    local decoded, value = pcall(json.decode, raw)
    if decoded and type(value) == "table" and value.changed then
      return "a new wa build is installed (" .. tostring(value.reason or "binary changed") .. ")"
    end
  end
  local request = host.read_file(M.request_path())
  if type(request) == "string" then
    local text = request:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return "restart requested" .. (text ~= "" and (": " .. text:sub(1, 200)) or "")
  end
  return nil
end

-- What the CLI's session-status-content area says while this restart is pending: `updating…`, or nil.
--
-- ONE line directly above the session status bar (`lua/core/cli_view.lua`'s `session_content`, the same
-- row the update notice lives on). It is there for the wait the reader can see but not end: the binary
-- under this process was replaced (or a restart was asked for) and the CLI is waiting for the run in
-- flight to end before it re-execs. The window shows the same sentence while its node is away being
-- replaced (`ui/app.js`), so the two surfaces name the same gap in the same words.
--
-- `pending` is the reason `M.reason()` gave, or nil; `refused` is true after `M.restart` was declined
-- (the loop guard), because a CLI that cannot restart must not keep claiming it is updating.
M.UPDATING = "updating…"

function M.line(pending, refused)
  if pending == nil or refused then return nil end
  return { text = M.UPDATING, kind = "notice" }
end

-- Nothing the reader is doing would be lost by restarting now.
function M.idle()
  if not host.input_idle then return true end
  local ok, raw = pcall(host.input_idle)
  if not ok or type(raw) ~= "string" then return false end
  local decoded, value = pcall(json.decode, raw)
  return decoded and type(value) == "table" and value.idle == true
end

-- A restart is where a run can be cut. This CLI restarts only between runs, but the binary can be
-- replaced under a run in flight (a deploy does not ask the session first), and an interrupted
-- transcript must not be left without a name - measured 11/11: a deploy rewrote `wa`, the CLI
-- re-execed, and the turn that was running ended with an empty assistant row and no announcement.
--
-- Only an unfinished tail is recorded: a restart between two answered turns is not an interruption
-- and must not write one.
function M.note_interruption(session_id, reason)
  local memory = dofile("lua/core/memory.lua")
  local state = memory.session_state(session_id)
  if not state or state.state ~= "unfinished" then return nil end
  local run_failure = dofile("lua/core/run_failure.lua")
  local session = memory.session(session_id) or {}
  local ending = run_failure.handle(
    "run_interrupted: the process running this turn was replaced (" .. tostring(reason) .. ")",
    { session_id = session_id, user_id = session.user_id,
      last_user = state.question or "", ms = state.at and math.floor((host.now() - state.at) * 1000) or nil })
  return ending
end

-- Restart into `session_id`. `before()` gives the screen back (the view's own teardown); the host
-- restores the console itself. Only returns on refusal or failure: the sentence to print, and whether
-- the screen was already given back (an exec that failed after it: the REPL cannot continue).
function M.restart(session_id, reason, before)
  local ok, carried, refusal = M.budget(host.getenv("WA_CLI_RESTARTS"), host.now())
  if not ok then return refusal end
  local request = M.request_path()
  if type(host.read_file(request)) == "string" then
    host.exec("rm -f '" .. request:gsub("'", "'\\''") .. "'", "")
    if type(host.read_file(request)) == "string" then return "not restarting: could not remove " .. request end
  end
  if not host.cli_reexec then return "not restarting: this wa binary cannot re-exec itself" end
  -- Before the process is replaced: the session's interrupted run, if there is one, gets its named
  -- record and its announcement. Best effort - a failure to record is printed, never swallowed, and
  -- never stops a restart that is already due.
  local noted, note_error = pcall(M.note_interruption, session_id, reason)
  if not noted then print("  (the interrupted run could not be recorded: " .. tostring(note_error) .. ")") end
  if before then pcall(before) end
  local raw = host.cli_reexec(json.encode({ "chat", "--resume", session_id }),
    json.encode({ WA_CLI_RESTARTS = carried, WA_CLI_RESTARTED = reason or "restart" }))
  local decoded, value = pcall(json.decode, raw or "")
  local problem = tostring(decoded and type(value) == "table" and value.error or raw)
  return "restart failed: " .. problem, true
end

return M
