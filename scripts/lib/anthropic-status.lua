-- /status after a stubbed two-round Claude-subscription turn (scripts/test-anthropic-subscription.py runs
-- it on the node the /login row signed in on, with the turn's session in ANTHROPIC_STATUS_SESSION).
-- Prints the page, so the caller can read it, and checks the two things it is for: the provider in use is
-- the one the page names, and the per-call cache numbers the provider reported reach the page.
local status = dofile("lua/core/status.lua")
local provider = dofile("lua/core/provider.lua")
local failed, checks = 0, 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print("FAIL " .. label) end
end
local session = host.getenv("ANTHROPIC_STATUS_SESSION")
ok(session and session ~= "", "the caller named the turn's session")
ok(provider.active().id == "anthropic", "the node's provider is the subscription")
local page = table.concat(status.session_lines(session, {}), "\n")
print(page)
ok(page:find("anthropic  (in use)", 1, true) ~= nil, "the page names anthropic in use")
ok(page:find("opencode-go  (in use)", 1, true) == nil, "and not opencode-go")
-- THE SUBSCRIPTION'S WINDOWS (29/11): this said "limits: not reported by this provider"; every reply carries
-- anthropic-ratelimit-unified-5h/7d-* (measured), the stub sends them, and the page draws both windows.
ok(page:find("limits: not reported", 1, true) == nil, "the subscription's limits are no longer called unreported")
ok(page:find("5h", 1, true) ~= nil and page:find("12%", 1, true) ~= nil, "the 5h window the reply reported (12%)")
ok(page:find("7d", 1, true) ~= nil and page:find("34%", 1, true) ~= nil, "the 7d window the reply reported (34%)")
-- The mid-run snapshot (the console draws it while a turn runs) names the provider too.
local snapshot = table.concat(status.session_lines(session, { cached = true, limits_marker = true }), "\n")
ok(snapshot:find("anthropic  (in use)", 1, true) ~= nil, "the mid-run snapshot names anthropic in use")
ok(page:find("Cache    read 777", 1, true) ~= nil and page:find("write 955", 1, true) ~= nil, "the session's cache read and write, in tokens")
ok(page:find("last call read 777 write 55", 1, true) ~= nil, "and the last call's own pair (round 2 read round 1 from the cache)")
print(string.format("anthropic /status: %d checks, %d failed", checks, failed))
os.exit(failed == 0 and 0 or 1)
