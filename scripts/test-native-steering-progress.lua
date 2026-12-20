-- Run the live (rather than disconnected) native decision fixture in the fast path too.
local getenv = host.getenv
host.getenv = function(key)
  if key == 'WA_DECISION_QUEUE_LIVE' then return '1' end
  if key == 'WA_DECISION_QUEUE_DEADLINE' then return '0' end
  return getenv(key)
end
dofile('scripts/test-native-decision-queue.lua')
