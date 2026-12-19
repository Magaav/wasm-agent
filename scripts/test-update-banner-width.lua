-- THE TUI STATUS LINE: ONE ROW, A SHORT PHRASE, AND THE CLOCK STAYS ON IT (Fable 03/12).
--
--   WASM_AGENT_LUA_ROOT=<repo> WA_SCRIPT=scripts/test-update-banner-width.lua wa --db <scratch>
--
-- lua/core/update_slash.lua writes build-status.json with `status(state, phrase)`. A whole sentence there ("queued:
-- v0.1.4 (..) installs when this node is idle. This is not done yet.") was clipped at 80 columns and took the clock -
-- the one moving part - with it. The phase is now a SHORT phrase from update_screen (screen.banner_queued /
-- banner_failed, <= screen.BANNER_MAX = 40 chars; "" when current) and the sentence goes to the chat only. The row:
--   1. drives update_slash.run with a stub updater (queued, failed, current) and reads what it hands the status
--      writer: the short phrase, never the chat sentence, <= 40 chars;
--   2. renders those phrases the way the chat does - update_banner.session_content -> cli_view's session_line - at 80
--      and 40 columns: ONE row that fits, clipped with an ellipsis, never wrapped;
--   3. at 80 columns the queued row ENDS with its clock (" · 9s").
-- (The native editor's twin clips the same row with clip_cells: rust/wa-term/src/terminal_editor.rs:495-499 and
-- :507-513 - Rust, not run here.)
local banner = dofile("lua/core/update_banner.lua")
local view_lib = dofile("lua/core/cli_view.lua")
local screen = dofile("lua/core/update_screen.lua")
local slash = dofile("lua/core/update_slash.lua")

local failed, checks = 0, 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print("FAIL " .. label) end
end

local NOW = 1000000
local long_reason = "the runtime source could not be synchronized safely because origin/main at /home/someone/wasm-agent/checkout " ..
  "names a commit this tree does not carry and the fetch was refused by the remote with a message longer than any terminal"

-- 1. what /update hands the banner, per answer
local function drive(report)
  local said, phases = {}, {}
  local updater = {
    from_facts = function() return { from_version = "0.1.3", from_commit = "81611d2af2f9" } end,
    up_to_date = function() return { origin = "75077892aa" } end,
    from_to = function() return { from_version = "0.1.3", from_commit = "81611d2af2f9", to_version = "0.1.4", to_commit = "75077892aa" } end,
    version_at = function() return "0.1.4" end,
    run = function() return report end,
  }
  slash.run({ ui = { say = function(t) said[#said + 1] = t end }, session_id = "", updater = updater,
    status = function(state, phase) phases[#phases + 1] = { state = state, phase = phase } end })
  return phases[#phases], said
end
local driven = {
  queued = { report = { ok = true, status = "queued", commit = "75077892aa", tree = "/nowhere" } },
  failed = { report = { ok = false, status = "source_sync_failed", message = long_reason } },
  current = { report = { ok = true, status = "current", installed_commit = "81611d2af2f9" } },
}
for _, name in ipairs({ "queued", "failed", "current" }) do
  local last, said = drive(driven[name].report)
  local phase = tostring(last and last.phase or "")
  driven[name].build = { state = last and last.state, phase = phase, at = NOW - 1, started_at = NOW - 9 }
  ok((utf8.len(phase) or #phase) <= screen.BANNER_MAX, name .. ": the banner phrase is <= " .. screen.BANNER_MAX .. " chars (" .. phase .. ")")
  local sentence = tostring(said[#said] or "")
  for _, line in ipairs(said) do if line:find("^queued:") or line:find("^not updated:") or line:find("^already") then sentence = line end end
  ok(sentence ~= "" and sentence ~= phase, name .. ": the chat says the sentence, the banner does not (" .. sentence .. ")")
  print(string.format("  %-7s phrase %2d chars | %s", name, utf8.len(phase) or #phase, phase))
end
ok(driven.queued.build.phase == "queued v0.1.4 (75077892); waits for idle", "queued: the phrase names the target: " .. driven.queued.build.phase)
ok(driven.current.build.phase == "", "current: no phrase (the banner says up to date)")

-- 2+3. the rows
local clock = " \194\183 9s"   -- update_banner's elapsed() for started_at = NOW - 9
for _, width in ipairs({ 80, 40 }) do
  for _, name in ipairs({ "failed", "queued", "current" }) do
    local build = driven[name].build
    local view = view_lib.new({ out = function() end, live = false, now = function() return NOW end, limit = width,
      session_status = function() return banner.session_content({ build = build, now = NOW }) end })
    local line = view:session_line()
    local label = name .. " at " .. width .. " columns"
    ok(type(line) == "string" and line ~= "", label .. ": the status line is drawn")
    line = tostring(line or "")
    ok(not line:find("\n", 1, true), label .. ": one row (no newline)")
    ok(view_lib.clip(line, width) == line, label .. ": fits the width (clip leaves it unchanged)")
    if name == "queued" and width == 80 then
      ok(line:find(clock, 1, true) ~= nil and line:sub(-#clock) == clock, label .. ": the clock is visible at the end of the row")
    end
    print(string.format("  %-7s %2d | %s", name, width, line))
  end
end
-- a phrase that is still too long for 40 columns IS cut with the ellipsis: the row really is the clipped one
local probe = view_lib.new({ out = function() end, live = false, now = function() return NOW end, limit = 40,
  session_status = function() return banner.session_content({ build = driven.failed.build, now = NOW }) end })
ok(tostring(probe:session_line()):find("\226\128\166", 1, true) ~= nil, "the failure is clipped with an ellipsis at 40 columns")
-- screen.banner itself cuts at BANNER_MAX
local cut = screen.banner(long_reason)
ok(utf8.len(cut) == screen.BANNER_MAX, "screen.banner cuts a long text to " .. screen.BANNER_MAX .. " chars (got " .. tostring(utf8.len(cut)) .. ")")

if failed > 0 then print("FAIL test-update-banner-width: " .. failed .. " of " .. checks .. " checks failed"); os.exit(1) end
print("update banner width ok: " .. checks .. " checks (short phrase <= " .. screen.BANNER_MAX .. ", clock on the 80-column row, clipped never wrapped)")
