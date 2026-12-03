-- THE TUI STATUS LINE STAYS ONE ROW WHEN /update WRITES A WHOLE SENTENCE INTO ITS PHASE (Fable 03/12).
--
--   WASM_AGENT_LUA_ROOT=<repo> WA_SCRIPT=scripts/test-update-banner-width.lua wa --db <scratch>
--
-- lua/core/update_slash.lua writes build-status.json with `status(state, verdict)`: the phase is now the verdict
-- sentence the chat prints ("not updated: <reason>. Nothing was changed." / "queued: v0.1.4 (..) installs when this
-- node is idle. This is not done yet."), where it used to be a short phrase (<= 60 chars for a failure, "" when
-- current). The row renders that file the way the chat does - update_banner.session_content -> cli_view's
-- session_line - at 80 and at 40 columns, and asserts the line is ONE row that fits: clipped with an ellipsis, never
-- wrapped, never wider than the terminal. (The native editor's twin clips the same row with clip_cells:
-- rust/wa-term/src/terminal_editor.rs:495-499 and :507-513 - Rust, not run here.)
local banner = dofile("lua/core/update_banner.lua")
local view_lib = dofile("lua/core/cli_view.lua")
local screen = dofile("lua/core/update_screen.lua")

local failed, checks = 0, 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print("FAIL " .. label) end
end

local NOW = 1000000
local long_reason = "the runtime source could not be synchronized safely because origin/main at /home/someone/wasm-agent/checkout " ..
  "names a commit this tree does not carry and the fetch was refused by the remote with a message longer than any terminal"
local cases = {
  { name = "failed", build = { state = "failed", phase = screen.not_updated(long_reason), at = NOW - 1, started_at = NOW - 9 } },
  { name = "queued", build = { state = "updating", phase = screen.queued({ to_version = "0.1.4", to_commit = "75077892aa" }), at = NOW - 1, started_at = NOW - 9 } },
  { name = "current", build = { state = "current", phase = screen.current("81611d2af2f9"), at = NOW - 1, started_at = NOW - 9 } },
}
for _, width in ipairs({ 80, 40 }) do
  for _, case in ipairs(cases) do
    local view = view_lib.new({ out = function() end, live = false, now = function() return NOW end, limit = width,
      session_status = function() return banner.session_content({ build = case.build, now = NOW }) end })
    local line = view:session_line()
    local label = case.name .. " at " .. width .. " columns"
    ok(type(line) == "string" and line ~= "", label .. ": the status line is drawn")
    line = tostring(line or "")
    ok(not line:find("\n", 1, true), label .. ": one row (no newline)")
    ok(view_lib.clip(line, width) == line, label .. ": fits the width (clip leaves it unchanged)")
    print(string.format("  %-7s %2d | %s", case.name, width, line))
  end
end
-- the long sentence IS cut, with the ellipsis, so the row really is the clipped one and not a short phrase
local probe = view_lib.new({ out = function() end, live = false, now = function() return NOW end, limit = 40,
  session_status = function() return banner.session_content({ build = cases[1].build, now = NOW }) end })
ok(tostring(probe:session_line()):find("\226\128\166", 1, true) ~= nil, "the long failure is clipped with an ellipsis at 40 columns")

if failed > 0 then print("FAIL test-update-banner-width: " .. failed .. " of " .. checks .. " checks failed"); os.exit(1) end
print("update banner width ok: " .. checks .. " checks (80 and 40 columns, one row each, clipped never wrapped)")
