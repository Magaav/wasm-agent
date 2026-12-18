-- Compare each direction independently: a round trip can hide matching codec bugs.
local memory = dofile("lua/core/memory.lua")
local json = dofile("lua/vendor/json.lua")
local probe = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

-- host.exec carries text, not arbitrary PNG bytes. Keep the system decoder as the
-- oracle; od -v preserves repeated lines. No shared files or guest filesystem writes.
local result = json.decode(host.exec("set -eo pipefail; printf '%s' '" .. probe .. "' | base64 -d | od -An -v -tx1"))
assert(result.code == 0, ("base64 reference failed (%s): %s"):format(result.code, result.error or result.stderr or ""))
assert(not result.output_truncated, "output_truncated_requires_bounded_command")
local hex = result.stdout:gsub("%s", "")
assert(#hex == 140 and not hex:find("%X"), "expected a 70-byte reference PNG")
local reference = hex:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end)

local function compare(label, actual, expected)
  for i = 1, math.max(#actual, #expected) do
    local got, want = actual:byte(i), expected:byte(i)
    if got ~= want then
      error(("%s at byte %d: got %s, expected %s"):format(label, i, got or "EOF", want or "EOF"))
    end
  end
end
compare("decode", memory.base64_decode(probe), reference)
compare("encode", memory.base64_encode(reference), probe)
print("base64-diff ok (2 checks)")
