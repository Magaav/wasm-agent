-- THE SUBSCRIPTION'S WINDOWS REACH /status (29/11, Victor's screenshot: "anthropic (in use) - limits: not reported by
-- this provider", and nothing under claude-cli). Fixtures are the MEASURED 29/11 shapes: the reply headers through the
-- vault, and one rate_limit_event line from `claude -p --output-format stream-json`.
local home = host.getenv('WASM_AGENT_HOME') or ''
assert(home ~= '' and not home:match('^/home/[^/]+/?$'), 'this row writes a limits reading; it needs a scratch WASM_AGENT_HOME')
local observed = dofile('lua/core/observed_limits.lua')
local status = dofile('lua/core/status.lua')
local cli = dofile('lua/core/claude_cli.lua')
local checks = 0
local function check(ok, label) assert(ok, label); checks = checks + 1 end

-- host.http_sse hands these over as limit_headers, the prefix anthropic-ratelimit-unified- removed (rust host.rs).
local headers = { ['5h-utilization'] = '0.01', ['5h-reset'] = '1796002200', ['5h-status'] = 'allowed',
  ['7d-utilization'] = '0.05', ['7d-reset'] = '1796511600', ['7d-status'] = 'allowed', status = 'allowed',
  ['representative-claim'] = 'five_hour' }
local usage = observed.from_headers(headers)
check(usage.rolling.percent == 1 and usage.rolling.resetsAt == 1796002200, '5h: 1% resetting at the header time')
check(usage.weekly.percent == 5 and usage.weekly.resetsAt == 1796511600, '7d: 5% resetting at the header time')
check(observed.from_headers({ status = 'allowed' }) == nil, 'no window headers is no reading, never zeros')

local before = { observed.read('anthropic', 1796000000) }
check(before[4] == 'failed' and tostring(before[2]):find('after its first reply', 1, true), 'nothing observed yet says how it will be read: ' .. tostring(before[2]))
observed.observe('anthropic', headers, 1796000000)
local got, problem, age, state = observed.read('anthropic', 1796000060)
check(state == 'ready' and problem == nil and age == 60 and got.weekly.percent == 5, 'the reading is kept with its age')

local block = status.limit_block(got, { title = 'anthropic', now = 1796000060 })
check(#block == 3 and block[2]:find('5h', 1, true) and block[2]:find('1%%') and block[3]:find('7d', 1, true) and block[3]:find('5%%'),
  'the panel draws both windows: ' .. table.concat(block, ' | '))

-- the official CLI: the measured line, through the parser and the consumer
local line = '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1796002200,"rateLimitType":"five_hour","overageStatus":"rejected","isUsingOverage":false,"unifiedWindows":{"five_hour":{"utilization":0.02,"resetsAt":1796002200,"status":"allowed"},"seven_day":{"utilization":0.07,"resetsAt":1796511600,"status":"allowed"}}},"uuid":"u","session_id":"s"}'
local ev = cli.event(line)
check(ev.kind == 'rate_limit' and type(ev.windows) == 'table', 'the CLI event keeps its windows')
cli.consume({ line })
local c = { observed.read('claude-cli') }
check(c[4] == 'ready' and c[1].rolling.percent == 2 and c[1].weekly.percent == 7, 'the CLI stream is the claude-cli reading')

-- the route table says where its windows come from, and the console marker is not used for them
local provider = dofile('lua/core/provider.lua')
local routes = {}
for _, item in ipairs(provider.providers()) do routes[item.id] = item end
check(routes['anthropic'].limits_from_replies == true and routes['anthropic'].reports_limits ~= false, 'anthropic reads its replies')
check(routes['claude-cli'].limits_from_replies == true, 'claude-cli reads its stream')
local l1, p1, _, s1 = provider.limits('anthropic')
check(s1 == 'ready' and l1.weekly and l1.weekly.percent == 5, 'provider.limits answers the observed reading for anthropic')

print('subscription limits ok (' .. checks .. ' checks)')
