-- WHAT THE TURN COST, read back from the day book (run by scripts/test-anthropic-api-key.py against the same
-- --db the turn wrote). Prints the rows /stats would print, and fails by name when the money or the cache
-- tokens are not there.
local spend = dofile("lua/core/spend.lua")
local checks, failures = 0, 0
local function ok(value, label)
  checks = checks + 1
  if not value then failures = failures + 1; print("FAIL " .. label) end
end

local rows = host.sql_query("SELECT id FROM sessions ORDER BY updated_at DESC LIMIT 1", "[]")
if type(rows) == "string" then rows = dofile("lua/vendor/json.lua").decode(rows) end
local session = type(rows) == "table" and rows[1] and rows[1].id or ""
ok(session ~= "", "the turn wrote a session to this database")

local bucket = spend.today_spend("anthropic-api")
ok(type(bucket) == "table", "the day book has today's bucket for anthropic-api")
if type(bucket) == "table" then
  ok((tonumber(bucket.usd) or 0) > 0, "the day's dollars are more than nothing: " .. tostring(bucket.usd))
  ok(tonumber(bucket.cache_read) == 777, "round 2's cache read (777) is recorded: " .. tostring(bucket.cache_read))
  ok(tonumber(bucket.cache_write) == 900 + 55, "and both requests' cache writes (900 + 55): " .. tostring(bucket.cache_write))
  local prompt = (tonumber(bucket.input) or 0) + (tonumber(bucket.cache_read) or 0) + (tonumber(bucket.cache_write) or 0)
  ok(prompt >= 777 + 900 + 55, "the four counts add up to the prompts the two requests carried: " .. tostring(prompt))
  ok(tonumber(bucket.requests) == 2, "two requests, two records: " .. tostring(bucket.requests))
end

local report = table.concat(spend.report("anthropic-api", session), "\n")
ok(report:find("prompt ", 1, true) ~= nil, "the report prints the prompt total the tier was chosen from")
print(report)
if failures > 0 then os.exit(1) end
