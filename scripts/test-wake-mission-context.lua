-- A scheduled wake resumes the saved mission conversation, not the authority of
-- whoever armed the timer. Use the real wake, agent and dispatch; fake only the model.
local getenv = host.getenv
local fixture = {
  WASM_AGENT_CODEMODE = 'native', WASM_AGENT_LLM_API_KEY = 'test-only',
  WASM_AGENT_PROVIDER = 'opencode-go', WASM_AGENT_LLM_MODEL = 'deepseek-v4.1-flash',
  WASM_AGENT_PI_MODELS_STORE = 'missing-test-store',
}
host.getenv = function(key) return fixture[key] or getenv(key) end
host.http = function() error('unexpected HTTP in offline wake regression') end
host.http_stream = host.http

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua')
memory.setup()
local selfloop = dofile('lua/core/selfloop.lua')
local owner = 'guest'
local sid = memory.start_session('', 'mission', { user_id = owner })
local goal = 'Mission Cedar: reconcile the three archived manifests.'
local progress = 'Cedar checkpoint: two manifests match; the third remains.'
assert(memory.append_turn(sid, { role = 'user', content = goal }))
assert(memory.append_turn(sid, { role = 'assistant', content = progress }))

local wake = selfloop.schedule_once('cedar-checkpoint', owner, sid, 'checkpoint due',
  'Continue from the saved checkpoint.')
assert(wake.created, json.encode(wake))
assert(not selfloop.claim_due(sid, 'master'), 'another owner cannot claim the wake')
local claimed = assert(selfloop.claim_due(sid, owner), 'the owning session can claim the wake')
assert(claimed.id == wake.id)

local provider = dofile('lua/core/provider.lua')
local load = dofile
local calls, denied = 0, false
local usage = { prompt_tokens = 900, completion_tokens = 20, total_tokens = 920 }
provider.complete_with = function(_, messages)
  calls = calls + 1
  if calls == 1 then
    local history = {}
    for _, message in ipairs(messages) do
      if message.content == goal then history.goal = message.role end
      if message.content == progress then history.progress = message.role end
    end
    assert(history.goal == 'user' and history.progress == 'assistant', 'wake lost mission history')
    local prompt = tostring(messages[#messages].content)
    assert(prompt:find('[self-wake', 1, true) == 1 and
      prompt:find('Continue from the saved checkpoint.', 1, true), 'missing labelled wake input')
    -- Ask for a master-only tool even though the guest model should not see it.
    -- The command is harmless even if the gate regresses.
    return { content = '', finish_reason = 'tool_calls', usage = usage,
      tool_calls = {{ id = 'wake-forbidden-call', type = 'function',
        ['function'] = { name = 'bash', arguments = '{"command":"true"}' } }} }
  end
  for _, message in ipairs(messages) do
    if message.role == 'tool' and tostring(message.content):find('forbidden_for_role:guest', 1, true) then
      denied = true
    end
  end
  return { content = 'Checkpoint recovered.', tool_calls = {}, finish_reason = 'stop', usage = usage }
end
dofile = function(path)
  if path == 'lua/core/provider.lua' then return provider end
  return load(path)
end
local answer = selfloop.run_wake({ id = claimed.id, owner = owner, session_id = sid })
dofile = load
assert(answer.ok, json.encode(answer))
assert(calls == 2 and denied, 'the wake must use the guest dispatch gate')
print('wake mission context: saved history recovered; master-only call refused')
