-- THE ONE READER OF A COMMAND'S WHOLE STDOUT (factory-boring item 25, law 17).
--
-- <result of host.exec, decoded> [what] -> ALL of stdout, or nil + why. The host's view of a stream is bounded
-- (~24 KiB, head and tail, docs/HOST.md): a document read through it is cut in the middle once it grows past
-- that. MEASURED 13/12, release run release-20261213T115209Z-0df954a8: releases/index-linux.json reached ~26 KB,
-- `git show` came back clipped, and the read-back answered "is not JSON" for a channel that WAS published. So a
-- clipped view is never handed out as the document: the full stream is read from `stdout_path`, and when that
-- cannot be read the answer says TRUNCATED. Every caller that parses an exec's stdout as a document reads it
-- through `full`; scripts/test-full-stdout-lint.lua refuses a `json.decode` of `.stdout` that does not.
local M = {}

local ELISION = "%[%d+ bytes elided by the host[^%]]*%]"

function M.full(result, what)
  what = tostring(what or "command stdout")
  if type(result) ~= "table" then return nil, what .. " has no result to read" end
  local view = tostring(result.stdout or "")
  local clipped = result.stdout_truncated == true or result.output_truncated == true or view:find(ELISION) ~= nil
  if not clipped then return view end
  local path = result.stdout_path
  if type(path) == "string" and path ~= "" and type(host) == "table" and type(host.read_file) == "function" then
    local ok, text = pcall(host.read_file, path)
    if ok and type(text) == "string" then return text end
  end
  return nil, what .. " is truncated: the host returned a bounded view of " .. tostring(#view) ..
    " bytes and its full copy (stdout_path " .. tostring(path or "absent") .. ") cannot be read"
end

return M
