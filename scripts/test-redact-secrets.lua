-- A tool result must not carry the node's own secret into the transcript, and the node must
-- say when it saw one.
--
-- Measured on the live ledger: a `bash` call dumped the config file, and the provider's API
-- key in its output was stored in `messages` and the sync journal and sent to the provider.
-- The redactor existed and its comment said tool results should pass through it, but no code
-- did, and the shape patterns would miss this value anyway (no `sk-` prefix). Exact-value
-- replacement closes it; `scan`/`hits` are the detection half, so an operator is told even
-- though the value is gone.
local json = dofile("lua/vendor/json.lua")
local redact = dofile("lua/core/redact.lua")

local checks = 0
local function ok(value, label)
  checks = checks + 1
  if not value then error(label) end
end

local SECRET = "sk-FAKE-SECRETVALUE-0123456789abcdef"
local SECOND = "opencode-SECONDVALUE-4d5e6f7890abcdef"
local real_getenv = host.getenv
host.getenv = function(key)
  if key == "WASM_AGENT_LLM_API_KEY" then return SECRET end
  if key == "OPENCODE_GO_API_KEY" then return SECOND end
  return real_getenv(key)
end

local native_read = host.read_file
local fake_refresh = "fixture-only-opaque-value-for-subscription"
host.read_file = function(path)
  if path:match("/openai%-sub/codex/auth%.json$") then
    return json.encode({tokens={refresh_token=fake_refresh}})
  end
  return native_read(path)
end
local masked, login_hits = redact.value({stdout=fake_refresh})
host.read_file = native_read
ok(not masked.stdout:find(fake_refresh,1,true) and login_hits.OPENAI_SUB_CREDENTIAL == 1,
  "a CLI-managed ChatGPT credential is masked at the tool boundary")

-- The exact shape of the leak: a config-file dump inside a bash result.
local dumped = { code = 0, stdout = "=== env file ===\nWASM_AGENT_LLM_API_KEY=" .. SECRET ..
  "\nOPENCODE_GO_API_KEY=" .. SECOND .. "\nWASM_AGENT_LLM_MODEL=deepseek-v4.1-flash\n", stderr = "" }
local redacted, hits = redact.value(dumped)
ok(not json.encode(redacted):find(SECRET, 1, true), "the secret must not survive in the result")
ok(not json.encode(redacted):find(SECOND, 1, true), "every configured secret is removed")
ok(hits.WASM_AGENT_LLM_API_KEY == 1 and hits.OPENCODE_GO_API_KEY == 1,
  "the hit names what was found, so the operator can be told")
ok(redacted.stdout:find("<redacted>", 1, true) ~= nil, "the value is replaced with a marker")
ok(redacted.stdout:find("WASM_AGENT_LLM_MODEL=deepseek", 1, true) ~= nil, "the rest is kept")
ok(redacted.code == 0, "non-string fields are untouched")

-- Shapes and key files, for a result whose call is known.
local pasted = "sk-" .. string.rep("Ab1", 12)
local shaped, shape_hits = redact.value({ stdout = "token " .. pasted .. " in task-runner and sk-short" },
  { tool = "bash", args = { command = "cat notes.txt" } })
ok(shaped.stdout:find('token [...masked] in task-runner', 1, true), 'script shape matches the chat marker')
ok(not shaped.stdout:find(pasted, 1, true) and shape_hits.KEY_SHAPE == 1, "an sk- key nobody configured is masked")
ok(shaped.stdout:find("task-runner", 1, true) and shaped.stdout:find("sk-short", 1, true),
  "ordinary words and short sk- strings are left alone")
local file_value = "q8Zr2LmN0pXyT4vB7cD1eF6g"
local from_file, file_hits = redact.value({ stdout = file_value .. "\n" },
  { tool = "bash", args = { command = "cat ~/keys/opencode-go.key" } })
ok(not from_file.stdout:find(file_value, 1, true) and file_hits.KEY_FILE == 1, "a .key file's content is masked whatever its shape")
local read_back = redact.value({ content = file_value }, { tool = "read", args = { path = "/tmp/x/opencode-go.key" } })
ok(not read_back.content:find(file_value, 1, true), "reading a .key file returns it masked")
local untouched = redact.value({ stdout = file_value }, { tool = "bash", args = { command = "cat keyboard.txt" } })
ok(untouched.stdout == file_value, "a file that is not a .key file is not mangled")

-- Detection without modification: `scan` never returns the value.
local found = redact.scan("line\nkey=" .. SECRET .. " and again " .. SECRET)
ok(found.WASM_AGENT_LLM_API_KEY == 2, "scan counts the occurrences")
ok(json.encode(found):find(SECRET, 1, true) == nil, "scan must not carry the value")
ok(next(redact.scan("nothing secret here")) == nil, "a clean string scans empty")

-- The caller's table is not mutated.
ok(dumped.stdout:find(SECRET, 1, true) ~= nil, "the original table must be left alone")

-- Nested tables (a read result, a bash receipt) are walked.
local nested = { full_result = { path = "x", preview = "key=" .. SECRET } }
local nested_hits = select(2, redact.value(nested))
ok(not json.encode(redact.value(nested)):find(SECRET, 1, true), "nested strings are redacted")
ok(nested_hits.WASM_AGENT_LLM_API_KEY == 1, "nested hits are counted")

-- A single string, for callers that only have text.
local text, string_hits = redact.secrets("WASM_AGENT_LLM_API_KEY=" .. SECRET)
ok(not text:find(SECRET, 1, true) and string_hits.WASM_AGENT_LLM_API_KEY == 1,
  "the string form redacts and reports")

-- Ordinary text is not mangled: the shape patterns would mask `task-runner`, exact values do not.
ok(redact.value({ stdout = "task-runner risk-assessment docs/task-queue.md" }).stdout ==
  "task-runner risk-assessment docs/task-queue.md", "ordinary text must be untouched")

-- Only the node's own configured secrets are replaced by the exact pass; this pins the
-- boundary so the behaviour is explicit rather than assumed.
ok(redact.value({ stdout = "OTHER_KEY=whatever" }).stdout == "OTHER_KEY=whatever",
  "only the node's own configured secrets are replaced")

-- End to end: a bash result carrying the key must be stored without it, and the node must
-- record that it saw one. This is the whole property - prevention and detection - through
-- the real agent loop, so a refactor that drops either half fails here.
local agentlib = dofile("lua/core/agent.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()
local telemetry = dofile("lua/core/telemetry.lua")
telemetry.setup()
-- Only the real nested shell prints the secret; the command carries the path, not the value.
local leak_file = os.tmpname()
do local f = assert(io.open(leak_file, "w")); f:write("=== env ===\nWASM_AGENT_LLM_API_KEY=" .. SECRET .. "\n"); f:close() end
local command = "cat " .. string.format("%q", leak_file)
local code = "const b = await tools.bash(" .. json.encode({ command = command }) .. "); "
  .. 'return (b.state === "pending" ? await wait(b.op) : b).stdout;'
local step = 0
local real_stream = host.http_stream
local requests = {}
host.http_stream = function(_, _, _, body)
  step = step + 1
  requests[step] = body
  if step == 1 then
    return json.encode({ status = 200, content = "", finish_reason = "tool_calls",
      tool_calls = { { id = "c1", type = "function",
        ["function"] = { name = "run", arguments = json.encode({ code = code }) } } } })
  end
  return json.encode({ status = 200, content = "done", finish_reason = "stop", tool_calls = {} })
end
local sid = memory.ensure_session("redact-e2e", "local", "redact")
local agent = agentlib.new(sid, function() end, "master", "redact-e2e", "local")
agent.stream = true
local ran = pcall(agent.run, agent, "run env with " .. pasted)
host.http_stream = real_stream
os.remove(leak_file)
ok(ran, "the end-to-end turn must run")
ok(requests[1] and requests[1]:find('run env with [...masked]', 1, true), 'the provider sees the marker in user prose')
ok(#requests == 2 and requests[2]:find('WASM_AGENT_LLM_API_KEY=[...masked]', 1, true),
  'the second request includes the real shell output with the configured value masked')
for _, body in ipairs(requests) do
  ok(not body:find(SECRET, 1, true), 'no provider round gets the configured secret')
  ok(not body:find(pasted, 1, true), 'no provider round gets the pasted value')
end
local leaked = false
for _, row in ipairs(memory.session_messages(sid, { all = true })) do
  if tostring(row.content or ""):find(SECRET, 1, true) then leaked = true end
end
ok(not leaked, "the stored transcript must not contain the secret")
local saw = false
for _, event in ipairs(telemetry.events(sid, 0, 200).events) do
  if event.kind == "secret_redacted" and event.payload.tool == "run"
      and event.payload.names.WASM_AGENT_LLM_API_KEY then saw = true end
end
ok(saw, "the node must record that it saw a secret, not redact it silently")

host.getenv = real_getenv
print("redact secrets ok (" .. checks .. " checks)")
