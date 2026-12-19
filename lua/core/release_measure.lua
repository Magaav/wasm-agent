-- GO -> PUBLISHED: ONE OWNER (Fable 02/12, amend 1 on the release-cuts diff).
--
-- "How long did this release take" is ONE number with ONE definition, and it is read by three places: the step
-- that writes it (`wa factory release`'s publish, and the install proof), `wa land status`, and the factory's release
-- lane. It had two implementations - lua/core/land.lua and lua/core/factory.lua - and they had already drifted:
-- the factory required `publish.state == "published"` while land treated a MISSING state as published, so a
-- journal written by an older tree was "published" for one reader and "not measured" for the other. Both now call
-- these two functions; nothing else may decide this (Victor's law: one owner).
--
-- GO is the moment the run was opened - the decision to cut, which starts the gate, the build and the signing.
-- PUBLISHED is the moment the publisher answered and node-<sha12> existed on GitHub. Both are recorded by the
-- publish step (an epoch, and the seconds between them), so a status line reads a fact of the run, not a claim
-- about it. A run opened again by `--resume` keeps its ORIGINAL go: the number is how long that cut took, pauses
-- included, which is what the operator waited.
--
-- A RUN THAT FOUND THE RELEASE ALREADY PUBLISHED did not publish it: the epoch it records is when it LOOKED, so
-- turning that into go -> published would measure a resume, not a cut. Only a publication is measured, and a run
-- that published nothing answers nil - absent is absent, never a zero.
local M = {}

-- <journal> -> the run's go (epoch seconds), or nil when it records none.
function M.go_at(journal)
  journal = type(journal) == "table" and journal or {}
  return tonumber(journal.created_at) or tonumber(journal.started_at)
end

-- <journal> -> seconds from go to published, or nil when this run did not publish (yet).
function M.go_to_published(journal)
  journal = type(journal) == "table" and journal or {}
  local publish = type(journal.publish) == "table" and journal.publish or {}
  local seconds = tonumber(publish.seconds_from_go)
  if seconds then return seconds end
  -- A journal from a tree that recorded only the epoch: the same guard as the writer (a publication, not a look).
  local go, at = M.go_at(journal), tonumber(publish.at)
  if go and at and at >= go and tostring(publish.state or "published") == "published" then return at - go end
  return nil
end

return M
