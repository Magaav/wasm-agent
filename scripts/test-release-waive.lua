-- `wa factory release --waive <check>=<evidence> --waive-reason <text>` (Fable 01/12, law 9): a gate check not run here is
-- recorded as WAIVED with its evidence path and sha256 - never passed, never kept - and a waiver with no evidence
-- is refused by name. Measured 01/12 17:31Z: cargo-codemode's filter matched 0 tests since 2f31fc6f0 (28/11).
--
--   WA_SCRIPT=scripts/test-release-waive.lua wa --db /tmp/wa-waive.db
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-release-waive.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end
local land = dofile("lua/core/land.lua")
local failed, n = 0, 0
local function ok(cond, what, detail)
  n = n + 1
  if cond then print("ok - " .. what) else failed = failed + 1; print("FAIL " .. what .. (detail and (": " .. tostring(detail)) or "")) end
end
ok(type(land.waive_check) == "function", "land.lua answers waive_check")
if type(land.waive_check) ~= "function" then print("release-waive: " .. n .. " checks, " .. failed .. " failed"); os.exit(1) end
local dir = land.exec("mktemp -d", "", 30).stdout:gsub("%s+$", "")
local evidence = dir .. "/proof.log"
land.exec("printf 'test result: ok. 13 passed\\n' > '" .. evidence .. "'; : > '" .. dir .. "/empty.log'", "", 30)
local g, a = land.waive_check({ waive = { "cargo-codemode=" .. evidence }, waive_reason = "stale filter" })
ok(not g and a.error == "waive_not_release", "a waiver outside a release is refused by name", a and a.error)
g, a = land.waive_check({ release = true, waive = { "cargo-codemode=" .. dir .. "/missing.log" }, waive_reason = "x" })
ok(not g and a.error == "waive_no_evidence", "a waiver whose evidence file does not exist is refused by name", a and a.error)
g, a = land.waive_check({ release = true, waive = { "cargo-codemode=" .. dir .. "/empty.log" }, waive_reason = "x" })
ok(not g and a.error == "waive_no_evidence", "a waiver whose evidence file is empty is refused by name", a and a.error)
g, a = land.waive_check({ release = true, waive = { "cargo-codemode=" .. evidence } })
ok(not g and a.error == "waive_no_reason", "a waiver with no reason is refused by name", a and a.error)
g, a = land.waive_check({ release = true, waive = { "cargo-codemode" }, waive_reason = "x" })
ok(not g and a.error == "waive_malformed", "a waiver that is not <check>=<file> is refused by name", a and a.error)
g, a = land.waive_check({ release = true, waive = { "cargo-codemode=" .. evidence }, waive_reason = "stale filter" })
local want = land.exec("sha256sum '" .. evidence .. "' | cut -d' ' -f1", "", 30).stdout:gsub("%s+$", "")
ok(g and a.by["cargo-codemode"] and a.by["cargo-codemode"].sha256 == want, "a waiver with evidence is accepted, with the evidence's sha256", a and (a.error or a.text))
ok(g and a.text:find("waived: stale filter; evidence " .. evidence, 1, true) ~= nil, "and its text names the reason and the evidence path", a and a.text)
g, a = land.waive_check({ release = true, waive = { "cargo-codemod=" .. evidence }, waive_reason = "typo" })
ok(not g and a.error == "waive_unknown_check" and a.observed:find("cargo-codemode", 1, true) ~= nil, "a name that is not a gate check is refused by name, with the list", a and a.observed)
g, a = land.waive_check({ release = true, waive = { "cargo-codemode=" .. evidence }, waive_reason = "x" }, { "fast", "prompt-docs" })
ok(not g and a.error == "waive_unknown_check", "the gate's own list decides: a check this run does not have is refused", a and a.error)
g, a = land.waive_check({ release = true, waive = { "fast=" .. evidence }, waive_reason = "x" })
ok(not g and a.error == "waive_not_allowed", "fast is never waived by hand: kept from health or run", a and a.error)
-- The gate RECORDS it: the row is WAIVED, not ok-and-run, not kept; the report says WAIVED.
local src = io.open("lua/core/land.lua"):read("a")
ok(src:find('"waive", "waive_reason" }', 1, true) ~= nil, "the waiver is a start key, so a resumed cut keeps it")
ok(src:find('if waived and waived.by[check.name] then', 1, true) ~= nil and src:find('waived = true', 1, true) ~= nil,
  "the gate records a waived check as waived = true with its evidence (never kept_from, never run)")
ok(src:find('row.waived and "WAIVED"', 1, true) ~= nil, "the report shows a waived check as WAIVED, not ok")
land.exec("rm -rf '" .. dir .. "'", "", 30)
print("release-waive: " .. n .. " checks, " .. failed .. " failed")
os.exit(failed == 0 and 0 or 1)
