-- `/update` IN A CHAT: what it prints, in update_screen's words, and the order it prints them in.
--
-- Moved out of lua/core/chat.lua (C2, Fable 03/12) so the row can drive it without a terminal: the chat calls
-- M.run with its own ui, and scripts/test-update-first-line.sh calls it with one that stamps every line.
--
-- THE FIRST LINE NEVER WAITS FOR THE NETWORK (Victor 27/11: "instantaneous"). The first version of this block asked
-- updater.from_to({}) for the whole line, which ran a 5 s-bounded `git ls-remote` BEFORE anything was said: up to 5 s
-- of nothing on a slow or dead network. Now the from half is said at once (updater.from_facts: installed.txt and
-- objects on disk), the fast path's ONE ls-remote follows, and the target is added when it is known - the same two
-- lines `wa update` prints, from the same owner (lua/core/update_screen.lua).
--
-- WHAT IS TRUE WHEN THIS RETURNS (C2 a, 03/12). It used to print `screen.updated(...)` for every answer that was not
-- a failure - "updated to 75077892 in 0:01" for a request the sentinel had only QUEUED, and for "already current"
-- too. The install replaces this very process, so the last line `wa update` prints cannot be printed here: the line
-- is the owner's, for what has happened - current, queued, or not updated.
local M = {}

function M.run(options)
  local o = options or {}
  local ui = o.ui
  local json = o.json or dofile("lua/vendor/json.lua")
  local redact = o.redact or dofile("lua/core/redact.lua")
  local screen = dofile("lua/core/update_screen.lua")
  local updater = o.updater or dofile("lua/core/update.lua")
  -- The editor draws build-status.json on its own ticker (operator 14/11): written BEFORE the check, it shows the
  -- loader at once; the deploy's own phases overwrite it, and a final state ends it. A row passes its own writer.
  local started = math.floor(host.now and host.now() or os.time())
  local status = o.status or function(state, phase)
    local banner = dofile("lua/core/update_banner.lua")
    local now = math.floor(host.now and host.now() or os.time())
    pcall(host.write_file, banner.build_path(), json.encode({ state = state, phase = phase, started_at = started, at = now }))
  end
  -- 1. the FIRST line: what this node runs. No network.
  local from = updater.from_facts({})
  ui.say(redact.text(screen.from_to({ from_version = from.from_version, from_commit = from.from_commit, to_note = screen.START })))
  status("updating", screen.START)
  -- 2. the target, once it is known: ONE ls-remote (the fast path's), never asked twice.
  local quick = updater.up_to_date({})
  local from_to = updater.from_to({ quick = quick, from = from })
  ui.say(redact.text(screen.from_to(from_to)))
  local report = updater.run({
    reason = "requested from the interactive chat",
    session_id = o.session_id,
    quick = quick,   -- origin is asked ONCE: run refuses rather than fetch from an origin that just did not answer
  })
  -- THE SIDECAR (C3): the moment this /update STARTED, keyed by the request it wrote, so the one result line counts
  -- from the person's command - and the session that asked, so its restarted chat says the line (update_result).
  if report.request then
    pcall(dofile("lua/core/update_result.lua").record, { request = report.request, started_at = started,
      session_id = o.session_id, from_commit = from.from_commit, from_version = from.from_version, surface = "/update" })
  end
  local failed = report.ok ~= true
  local verdict, state, phrase
  if failed then
    local why = tostring(report.message or report.error or "the update did not happen")
    verdict, state, phrase = screen.not_updated(why), "failed", screen.banner_failed(why)
  elseif report.status == "current" then
    verdict, state, phrase = screen.current(tostring(report.installed_commit or report.commit or from_to.from_commit or "")), "current", ""
  else
    -- After the request the tree IS at the target (sync_source fetched it), so the commit the request names is the
    -- truth, and its version is readable now even when it was not before the fetch.
    if report.commit and tostring(report.commit) ~= "" then
      from_to.to_commit = tostring(report.commit)
      from_to.to_version = updater.version_at(report.tree, from_to.to_commit) or from_to.to_version
    end
    verdict, state, phrase = screen.queued(from_to), "updating", screen.banner_queued(from_to)
  end
  -- the banner gets the short phrase (<= 40 chars, so its clock stays on the row); the sentence is said below
  status(state, phrase)
  ui.say(redact.text(verdict))
  if failed then
    -- A FAILED UPDATE BELONGS IN THE THREAD, not only in build-status.json: the person asked here.
    local detail = tostring(report.message or "")
    if detail ~= "" and not verdict:find(detail, 1, true) then ui.say(redact.text("  " .. detail)) end
  end
  if report.release and report.release.state == "behind" then
    ui.say(redact.text("release: " .. report.release.message))
  end
  if report.next then ui.say(redact.text("next: " .. report.next)) end
  return report
end

return M
