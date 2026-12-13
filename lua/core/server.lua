-- Server entry for `wa serve`: one agent per user behind the web UI.
-- WHICH PROCESS THIS IS (mission connector-token-via-vault, 3a): every `wa` process reads ~/.wasm-agent/env once,
-- when it starts, so a sentence about a variable this process lacks must name the process - the node or a chat.
rawset(_G, '__wa_process_role', 'node')
local binding=dofile('lua/core/binding.lua')
function wa_binding_tick() return dofile('lua/vendor/json.lua').encode(binding.tick()) end
-- The worker lane's entry (`rust/wa-rendezvous/src/binding_runtime.rs`): one relayed request in, the
-- answer it carries out. It is a separate global because `tick` never runs a request, and the two
-- lanes run on different threads.
function wa_binding_serve(raw) return dofile('lua/vendor/json.lua').encode(binding.serve(raw)) end
local json = dofile("lua/vendor/json.lua")
-- THE ONE WAY A LUA MODULE IS LOADED (law 18). `reload.require` reads WASM_AGENT_LUA_ROOT first and
-- falls back to the binary, which is what the rest of lua/core uses; this file uses it too instead of
-- keeping a second answer of its own.
local reload = dofile("lua/core/reload.lua")
local memory = dofile("lua/core/memory.lua")
local changeset = dofile("lua/core/changeset.lua")
local provider = dofile("lua/core/provider.lua")
local windowlib = dofile("lua/core/model_window.lua")
local agentlib = dofile("lua/core/agent.lua")
-- The files a peer command changed, for the caller that draws them (mission run-images-two-node,
-- item 5): the same module lua/core/tools.lua snapshots around a local command, so one change reads the
-- same whichever machine ran it.
local bash_changes = dofile("lua/core/bash_changes.lua")
-- WHERE A PEER'S CALL RUNS ON THIS NODE (mission remote-bash-runs-in-the-project): the one resolver for
-- the caller's project, its own mapping and this node's disk. lua/core/tools.lua sends the directory the
-- caller means; this side decides, because only this side can see its own filesystem.
local project_map = dofile("lua/core/project_map.lua")
-- The two capabilities that RUN a command somewhere, so they are the two a caller's project can choose a
-- directory for. A table, not a chain of comparisons in the dispatch below: scripts/test-node-dispatch-wiring.lua
-- reads that dispatch as source and finds a branch by the text of its own comparison.
local CWD_PROJECT_CAPABILITIES = { bash = true, operation = true }
local users = dofile("lua/core/users.lua")
local toolslib = dofile("lua/core/tools.lua")
local nodeslib = dofile("lua/core/nodes.lua")
local enrollment = dofile("lua/core/enrollment.lua")
local skillslib = dofile("lua/core/skills.lua")
-- Errors travel to a browser, a log and a test harness; mask secrets as they
-- leave the server rather than trusting every future call site.
local redact = dofile("lua/core/redact.lua")
local telemetry = dofile("lua/core/telemetry.lua")
local updater = dofile("lua/core/update.lua")
-- The update banner: the installed commit against the newest `node-<sha12>` release, cached for
-- fifteen minutes. `lua/core/update_banner.lua` owns the sentence (`M.LINE`) and the two words in it
-- that are bolded (`M.COMMANDS`); nothing here restates either.
local update_banner = dofile("lua/core/update_banner.lua")
local workspaces = dofile("lua/core/workspaces.lua")
-- A module is one directory under `modules/`, and this is the route that lists what is on disk and
-- serves a module's own files. Loading the file *is* registering the route: it defines `wa_modules`
-- itself, in the positional shape serve.rs calls a handler with. Without this line the dispatch entry
-- answers 500 and every Lua-level test stays green - which is exactly what happened.
local modules = dofile("lua/core/modules.lua")
-- Queue phase 2 for speech (docs/QUEUE.md "Phase 2"): the node's producer/worker role and the pump a
-- `stt_worker` node runs. Loading the file defines `wa_stt_tick`, which serve.rs calls from the
-- housekeeping loop; a node whose role is not configured pays two host calls per tick and nothing else.
local sttlib = dofile("lua/core/stt.lua")
function wa_stt_tick() sttlib.safe_tick() end

-- A change recorded for a file on ANOTHER NODE is verified and undone THERE (mission
-- remote-edit-first-class, item 2). `changeset` holds the two texts in this node's content-addressed
-- store and never writes a file itself; this is the seam through which it reaches one it does not own,
-- and `nodeslib` - handed over below - is the only route to a peer's filesystem. Nothing is loosened:
-- the peer answers as it does for any peer call - its own guards, its own workspace, its own refusal -
-- and this node's identity signs the call.
--
-- The transport itself lives in `lua/core/remote_files.lua`, where it moved when the CLI chat needed to
-- reach the same peer for its own /undo (mission remote-undo-works): one definition, two surfaces, and
-- the server's own nodes module is passed in so the call is signed by THIS process's identity.
local remote_files = dofile("lua/core/remote_files.lua")
remote_files.install(changeset, nodeslib)

memory.setup()
local agent

local function emit(event)
  host.stream(json.encode(event))
end

-- Rebuild the agent when the signed-in user, their role, or the target node
-- changes. The session is a resumable thread keyed by (user, node).
-- The role a *local* run actually gets.
--
-- On a guest node every local session is a guest, whatever the session's user says: the node
-- carries out a master's wish, it does not have a master's initiative of its own. Without this
-- the default user on a guest node is `master` (users.lua's fallback), so anyone who could
-- reach the port had a master agent with its tools - and, since those tools include a shell and
-- file writes, this machine. The peer path deliberately does not come through here: a signed
-- call from a verified master *is* a master's wish, which is the one way work originates on a
-- guest.
local function effective_role(user)
  if not nodeslib.is_master() then return "guest" end
  return user.role
end

-- The conversation a turn belongs to, when the client names one.
--
-- Without a name the node reuses the newest open session for (user, node) - so a
-- window can neither *start* a thread nor return to one: every turn from every
-- window lands in whatever was written to last, and that one thread grows without
-- end. The name is the client's only way to say "this one", and it is checked here
-- because this is the only place that knows who is asking. A thread belongs to its
-- author: a caller who is not a master must not address someone else's thread, and
-- must be refused rather than quietly served it.
local function agent_for(session, node, thread)
  local user = users.current(session)
  local role = effective_role(user)
  node = node or ""
  local want = thread or ""
  if want ~= "" then
    local existing = memory.session(want)
    if existing and existing.objective == "subagent" then return nil, "use_subagent_message" end
    if existing and existing.user_id ~= user.id and not users.is_master(role) then
      return nil, "forbidden_thread"
    end
  end
  -- The *requested* name is part of the cache key, not the resolved session id: an
  -- unnamed turn resolves to a real session, and comparing that against "" would
  -- rebuild the agent on every turn.
  if not agent or agent.user ~= user.id or agent.role ~= role or agent.node ~= node
     or agent.thread ~= want then
    if agent then agent:close() end
    agent = agentlib.new(want ~= "" and want or nil, emit, role, user.id, node,
                         { start_if_missing = want ~= "" })
    agent.thread = want
  end
  return agent
end

-- Exported so a test can ask which thread a turn would land in without a model:
-- building the agent touches the ledger and never the provider. It is a global like
-- every other handler in this file, and reachable only by name - the HTTP routes are
-- matched in Rust, so nothing on the wire can reach it.
wa_agent_for = agent_for

-- Is this selector a remote peer?
local function remote_target(node)
  if not node or node == "" or node == "local" then return nil end
  local target = nodeslib.find(node)
  if target and not target.local_node then return target end
  return nil
end

-- A /chat body may be plain text (the historical shape, still used by the CLI,
-- the ledger and peer relays) or a JSON object {"text":..., "images":[...]} when
-- the UI has pictures to send. The distinction is made here rather than in the
-- Rust HTTP layer so that the text path keeps working unchanged.
--
-- Returns text, images, or an error string when a named image cannot be stored.
local function parse_run_body(body)
  local raw = body or ""
  if raw:sub(1, 1) ~= "{" then return raw, {} end
  local ok, decoded = pcall(json.decode, raw)
  -- A body is structured when it carries something a plain string cannot: pictures,
  -- or the name of the conversation it belongs to. A body that is *only* text stays
  -- text even when it happens to parse as JSON, so a message someone typed as
  -- {"text":"hi"} still arrives verbatim rather than being silently reinterpreted.
  if not ok or type(decoded) ~= "table"
     or (decoded.images == nil and type(decoded.thread) ~= "string" and decoded.operator ~= true) then
    return raw, {}
  end
  local images = {}
  for _, entry in ipairs(decoded.images or {}) do
    local reference, problem = memory.store_image(entry)
    if not reference then return nil, nil, problem end
    images[#images + 1] = reference
  end
  local thread = decoded.thread
  if thread == "" then thread = nil end
  -- WHO IS BEHIND THIS TURN (22/11, the deploy wait). `operator = true` says a person is at the keyboard - the
  -- window the reader has open - and nothing else says it: a script, a peer's relay or a cron posting to /chat
  -- leaves the field out. It is a SCHEDULING hint and not an identity: what a caller may do is decided from the
  -- credential (see `resolve_admission` and the session isolation rules), and a caller that lied about it could
  -- only make its own turn wait less - never read, write or deploy anything it could not already.
  return tostring(decoded.text or ""), images, nil, thread, decoded.resume_seq, decoded.operator == true
end

-- Exported for the same reason as `wa_agent_for`: what a body *means* is the one thing
-- a caller cannot see, and getting it wrong shows the model a different message than
-- the one that was typed. Text stays text; only pictures and a thread name make a body
-- structured.
wa_parse_run_body = parse_run_body

-- An automatic continuation is conditional on the exact ledger tail the window saw.
-- Runs for one conversation are serialized, so a second window or a reloaded page
-- reaches this check only after the first continuation has changed that tail.
local function resume_guard(session_id, expected_seq)
  if expected_seq == nil then return true end
  if type(expected_seq) ~= "number" or expected_seq < 0 or expected_seq % 1 ~= 0 then
    return false, "invalid_resume_seq"
  end
  local state = memory.session_state(session_id)
  if not state or state.seq ~= expected_seq or state.state ~= "unfinished"
     or state.role ~= "tool" or #state.pending > 0 then
    return false, "resume_tail_changed"
  end
  return true
end
wa_resume_guard = resume_guard

-- The authoritative pre-admission resolution for a run.
--
-- Admission happens in Rust, but *who* is asking and *which conversation* the run writes are decisions
-- only Lua can make: the credential is a DB-backed token, and a named thread belongs to its author.
-- Resolving here, before any worker is reserved, means the scheduler owns the real conversation (not the
-- credential, and not an empty key), a foreign thread is refused before a slot is taken, and an invalid
-- nonempty credential never reaches a run as the default user.
--
-- Returns JSON:
--   {"ok":true,"user":{...},"role":...,"conversation":<id>,"remote":<bool>}
--   {"error":"invalid_session"|"unknown_user"|"forbidden_thread"}
--
-- The body `thread` is untrusted, but it is only a scheduling key here: authority is still decided by
-- `agent_for` at run time, and this resolver refuses a thread the caller does not own before that.
function wa_admission(session, node, body)
  local user, problem = users.resolve(session)
  if not user then return json.encode({ error = problem or "invalid_session" }) end
  local role = effective_role(user)
  node = node or ""
  local thread = ""
  local raw = body or ""
  if raw:sub(1, 1) == "{" then
    local ok, decoded = pcall(json.decode, raw)
    if ok and type(decoded) == "table" and type(decoded.thread) == "string" then thread = decoded.thread end
  end
  -- A peer target runs on the peer; the local node owns no local conversation for it and creating a
  -- local session would be a phantom. The thread the caller named still travels so the peer can order it.
  if remote_target(node) then
    return json.encode({ ok = true, user = users.public(user), role = role, conversation = thread, remote = true })
  end
  if thread ~= "" then
    local existing = memory.session(thread)
    if existing and existing.objective == "subagent" then return json.encode({error="use_subagent_message"}) end
    if existing and existing.user_id ~= user.id and not users.is_master(role) then
      return json.encode({ error = "forbidden_thread" })
    end
    return json.encode({ ok = true, user = users.public(user), role = role, conversation = thread, remote = false })
  end
  -- No thread: the run resumes the newest open conversation for (user, node), exactly as `agent_for`
  -- will. Returning the real id is what lets the scheduler enforce affinity; without it the key would be
  -- empty and two unnamed runs could write one transcript.
  -- ADMISSION IS A RUN-SHAPED QUESTION (item 6, round 2). Every request here is one run, and inside one
  -- `wa serve` they all share one pid: the lease is minted per admission so a conversation another run is
  -- already serving is answered as busy - a new thread - instead of being handed to this one as well.
  local chosen, thread_note = memory.ensure_session(user.id, node, "chat", { lease = "admission:" .. host.uuid() })
  -- A run with no thread id never resumes a conversation a live process is serving: it starts its own and
  -- says which one was busy (session isolation, finding 6).
  return json.encode({ ok = true, user = users.public(user), role = role, conversation = chosen, remote = false,
    thread_note = thread_note })
end

-- THE ADMISSION GATE FOR A DEPLOY THAT IS WAITING (23/11): asked BEFORE the scheduler admits a run.
--
-- MEASURED (`~/.wasm-agent/sentinel/sentinel.log`, 23/11 02:20Z-02:31Z): the deploy for e9a42d20 was held for
-- twenty-five minutes behind `10 turn(s) admitted and not started`. The refusal that existed
-- (lua/core/agent.lua's run-time gate, lua/core/chat.lua's scripted one) is made INSIDE a turn or before a
-- client posts one - and a turn that is admitted and waiting has not reached either. So each automatic turn
-- that arrived while the deploy waited was admitted, ordered behind a running one, and counted in `/health`'s
-- `queue`, which is exactly the state the sentinel cannot pass over (it names no session it can check a pause
-- for) and must not pass over. The node never went idle, so the deploy never started.
--
-- This is the same judgment, asked at the door: while a build is WAITING for this node or being installed, a
-- run is refused by name before the scheduler claims it - so nothing is queued, the node reaches idle in one
-- step, and the caller gets an answer in the same round trip instead of waiting in a queue it cannot see.
--
-- Two exemptions, and only two, both of them the existing rule:
--   * a PERSON'S turn: the body says `operator: true` (the window sends it; rust/wa-capabilities reads this
--     function's answer and does not even ask for one), the same exemption lua/core/agent.lua carries;
--   * a client that is not asking for a run at all - this function is only called for run routes.
-- A peer's relayed turn, a wake, a child's completion and a scripted CLI run are all refused: none of them has
-- a person waiting on it, and every one of them keeps the node from going idle.
--
-- The answer is a value, never an error, because the CALLER decides what to do with it: `waiting` is the whole
-- verdict, `refusal` is the one sentence every other refusal path already says (lua/core/deploy_wait.lua), and
-- `gate = "unavailable"` is the honest third answer - the reader could not be loaded, and the run's own gate
-- will judge it at the top of the turn, which is where it was judged before this function existed.
function wa_deploy_admission(body)
  local loaded, pause = pcall(dofile, "lua/core/deploy_pause.lua")
  if not loaded or type(pause) ~= "table" or type(pause.refuse) ~= "function" then
    return json.encode({ waiting = false, gate = "unavailable", detail = tostring(pause) })
  end
  local operator = false
  if type(body) == "string" and body:sub(1, 1) == "{" then
    local ok, decoded = pcall(json.decode, body)
    if ok and type(decoded) == "table" and decoded.operator == true then operator = true end
  end
  if operator then return json.encode({ waiting = false, operator = true }) end
  local refused, wait = pause.refuse(host.now())
  if not refused then return json.encode({ waiting = false }) end
  -- Two sentences: the full one (commit, request id, lane) for a caller whose credential has been checked, and
  -- one that names nothing (lua/core/deploy_wait.lua `refusal_redacted`) for one that has not. The caller decides
  -- which it may answer with; this function never has to guess who it is talking to.
  local redacted = refused
  local loaded_wait, wait_module = pcall(dofile, "lua/core/deploy_wait.lua")
  if loaded_wait and type(wait_module) == "table" and type(wait_module.refusal_redacted) == "function" then
    local ok_redacted, text = pcall(wait_module.refusal_redacted)
    if ok_redacted and type(text) == "string" and text ~= "" then redacted = text end
  end
  return json.encode({
    waiting = true,
    code = "deploy_waiting",
    refusal = refused,
    redacted = redacted,
    to = wait and wait.to or nil,
    id = wait and wait.id or nil,
    since = wait and wait.since or nil,
    source = wait and wait.source or nil,
  })
end

-- Identity only, for a control route that is owner-scoped but must not be admitted as a run and must
-- not create a conversation. Used by `POST /runs` (status/cancel). Invalid credentials are an error,
-- never the default user.
function wa_identity(session)
  local user, problem = users.resolve(session)
  if not user then return json.encode({ error = problem or "invalid_session" }) end
  return json.encode({ ok = true, user = users.public(user), role = effective_role(user) })
end

-- ---- human controls in the served conversation (1/11) ---------------------------------------------
-- `/bind` and its siblings are human-only local controls, never model prompts. The terminal REPL had them
-- (chat.lua); the served `/chat` path did not, so a `/bind` typed into the node's own UI became an agent
-- prompt - and the only runtime that owns this node's transport had no way to bind at all. Same front
-- door (binding_cli), same words (BIND / PERMANENT / ACCEPT / ACCEPT-PERMANENT / PROMOTE / DEMOTE / REVOKE).
local control_pending = {}
local CONTROL_TTL = 600
-- One pending confirmation per session. Pruning used to happen only when *that* session came back, so
-- a session that asked once and never returned left its entry here for the life of the interpreter:
-- a cache that only grew. Every insert now sweeps the expired entries and, as the last resort for a
-- burst of sessions inside one TTL, the oldest one. Both are counted nowhere but here, which is why
-- the size is readable (`wa_control_pending_count`).
local CONTROL_MAX = 64
local CONTROL_WORD = { BIND = true, PERMANENT = true, ACCEPT = true, ["ACCEPT-PERMANENT"] = true,
  PROMOTE = true, DEMOTE = true, REVOKE = true }
local CONTROL_FOR = { binding_consent_required = "BIND", binding_permanent_consent_required = "PERMANENT",
  binding_accept_confirmation_required = "ACCEPT",
  binding_accept_permanent_confirmation_required = "ACCEPT-PERMANENT",
  binding_revoke_confirmation_required = "REVOKE" }
-- Drop the sessions whose pending confirmation outlived the TTL, then the oldest one if the table is
-- still over its cap. `keep` is the session being inserted: its entry is never the one swept.
local function control_sweep(keep, now)
  local live, oldest_key, oldest_at = 0, nil, nil
  for key, value in pairs(control_pending) do
    if key ~= keep and now - (value.at or 0) > CONTROL_TTL then
      control_pending[key] = nil
    else
      live = live + 1
      if key ~= keep and (not oldest_at or (value.at or 0) < oldest_at) then
        oldest_key, oldest_at = key, value.at or 0
      end
    end
  end
  if live > CONTROL_MAX and oldest_key ~= nil then
    control_pending[oldest_key] = nil
    live = live - 1
  end
  return live
end
-- How many sessions are waiting to say the word. Bounded by `control_sweep`, and exposed so the bound
-- is observable rather than assumed (scripts/test-control-pending-bound.lua).
function wa_control_pending_count()
  local count = 0
  for _ in pairs(control_pending) do count = count + 1 end
  return count
end
local function run_control(command, arg, session, word)
  local lines = {}
  local asked = word and function() return word end or function() return "" end
  local result = dofile("lua/core/binding_cli.lua").run(command, arg, asked,
    function(line) lines[#lines + 1] = line end)
  local code = type(result) == "table" and result.error or nil
  local need = code and (CONTROL_FOR[code] or (code == "binding_role_confirmation_required"
    and (command == "promote" and "PROMOTE" or "DEMOTE")))
  if need then
    local entry = { command = command, arg = arg, word = need, at = host.now() }
    control_pending[session] = entry
    control_sweep(session, entry.at)
  end
  return table.concat(lines, "\n")
end
-- /mastermind: the OPERATOR's mark on ONE conversation (session isolation, item 7 round 2).
--
-- The node scope belongs to the operator's surfaces, and an agent conversation is not one - unless the
-- operator says so. This is that word: a human typing /mastermind in the node's own UI, which a model turn
-- cannot type (a served control is answered before the prompt reaches the agent, see wa_reply), and which
-- is journalled with who set it. It is the only way a conversation gets the scope by being a model's.
function wa_mastermind_control(argument, session, thread)
  local user, problem = users.resolve(session)
  if not user then return "mastermind: " .. tostring(problem or "invalid_session") end
  if not users.is_master(user.role) then return "mastermind: only the operator may mark a conversation" end
  local target = tostring(thread or "")
  if target == "" then
    return "mastermind: name the conversation: send this from the conversation you mean (its thread), not from a nameless run"
  end
  if not memory.session(target) then return "mastermind: no such conversation " .. target end
  local on = tostring(argument or ""):gsub("%s+$", "") ~= "off"
  local value = memory.set_session_mastermind(target, on, user.id)
  if value == nil then return "mastermind: the mark was not recorded" end
  return "mastermind: conversation " .. target ..
    (value and " may hold the node scope (audited)" or " may not hold the node scope (audited)")
end

-- Returns the control's own text for a message that is one, and nil for ordinary conversation.
function wa_served_control(text, session, thread)
  session = session or "default"
  local line = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if line == "" then return nil end
  local pending = control_pending[session]
  if pending and host.now() - pending.at > CONTROL_TTL then pending = nil; control_pending[session] = nil end
  local word = line:upper()
  if pending and CONTROL_WORD[word] then
    control_pending[session] = nil
    return run_control(pending.command, pending.arg, session, word)
  end
  if line:sub(1, 1) ~= "/" then return nil end
  local first, rest = line:match("^/([%a_]+)%s*(.*)$")
  if not first then return nil end
  first = first:lower()
  if first == "bind" then return run_control("bind", rest, session, nil) end
  if first == "unbind" then return run_control("unbind", "", session, nil) end
  if first == "accept" then return run_control("accept", rest, session, nil) end
  if first == "promote" then return run_control("promote", rest, session, nil) end
  if first == "demote" then return run_control("demote", rest, session, nil) end
  if first == "revoke" then return run_control("revoke", rest, session, nil) end
  if first == "nodes" and rest:match("^pending") then return run_control("nodes", "pending", session, nil) end
  if first == "mastermind" then return wa_mastermind_control(rest, session, thread) end
  return nil
end

-- THE NODE'S ORCHESTRATION DEFAULT REACHES A SERVED TURN TOO (Phase 6, orchestration = permission only).
-- `wa chat` and `/new` write the node's default into the session they create (lua/core/chat.lua,
-- lua/core/commands.lua -> orchestration_mode.apply_default); the served `/chat` door had no such step, so a
-- conversation opened in the UI on a node whose default is ON started OFF. That was invisible while the mode
-- only gated routes; since Phase 6 the mode IS the permission to start a child, so the operator's own window
-- could not start one at all. `apply_default` fills a session with NO setting and never flips one that has it,
-- so an operator's explicit choice - on or off - is kept, and a role whose scripts cannot reach `subagent`
-- (a guest) is left off exactly as the other front doors leave it.
local function apply_orchestration_default(bot, session)
  if not bot or type(bot.session_id) ~= 'string' or bot.session_id == '' then return end
  local user = users.current(session)
  local role = effective_role(user)
  pcall(function()
    dofile('lua/core/orchestration_mode.lua').apply_default(bot.session_id,
      { role = role, user_id = user and user.id or nil })
  end)
end

function wa_reply(text, session, node)
  local prompt, images, problem, thread, resume_seq, operator = parse_run_body(text)
  if problem then return json.encode({ error = redact.text(problem) }) end
  local control = wa_served_control(prompt, session, thread)
  if control then return json.encode({ reply = control, local_control = true }) end
  if remote_target(node) then
    if resume_seq ~= nil then return json.encode({ error = "resume_requires_local_node" }) end
    local result = nodeslib.remote_call(node, "chat", { text = prompt or "" })
    if result and result.error then
      -- A deploy that is waiting on the peer is a named, retryable answer, not the peer being unreachable
      -- (lua/core/nodes.lua `chat_answer`): the caller's model is told to ask again, and when.
      return json.encode({ error = redact.text(tostring(result.error)), not_started = result.not_started or nil,
        retryable = result.retryable or nil, retry_after_seconds = result.retry_after_seconds or nil,
        node = result.node or nil, detail = result.message and redact.text(tostring(result.message)) or nil })
    end
    return json.encode({ reply = result and result.reply or "" })
  end
  local bot, refusal = agent_for(session, node, thread)
  if not bot then return json.encode({ error = refusal }) end
  apply_orchestration_default(bot, session)
  -- A PERSON'S TURN IS NOT REFUSED FOR A WAITING DEPLOY (22/11, `deploy_waiting`): the client said so in its
  -- body (`operator = true`, the window sends it), so this run is exempt from the admission gate and is not
  -- paused by a request that is only waiting (lua/core/agent.lua, lua/core/deploy_pause.lua). Set on the agent
  -- before EVERY run, because this agent is cached per thread: an automatic turn that follows a person's must
  -- not inherit the exemption.
  bot.operator_present = operator == true or nil
  local allowed, reason = resume_guard(bot.session_id, resume_seq)
  if not allowed then return json.encode({ error = reason }) end
  local ok, reply = pcall(bot.run, bot, prompt or "", images)
  if not ok then return json.encode({ error = redact.text(tostring(reply)) }) end
  return json.encode({ reply = reply })
end

-- Streaming turn: events are pushed to the SSE client as the agent runs.
-- When a peer is selected, its stream is relayed here unchanged.
function wa_reply_stream(text, session, node)
  local prompt, images, problem, thread, resume_seq, operator = parse_run_body(text)
  if problem then
    emit({ type = "error", error = redact.text(problem) })
    return ""
  end
  local control = wa_served_control(prompt, session, thread)
  if control then emit({ type = "reply", text = control }); return "" end
  if remote_target(node) then
    if resume_seq ~= nil then
      emit({ type = "error", error = "resume_requires_local_node" })
      return ""
    end
    local result = nodeslib.remote_chat(node, prompt or "")
    if result and result.error then
      emit({ type = "error", error = redact.text(tostring(result.error)), not_started = result.not_started or nil,
        retryable = result.retryable or nil, retry_after_seconds = result.retry_after_seconds or nil,
        node = result.node or nil, detail = result.message and redact.text(tostring(result.message)) or nil })
    end
    return ""
  end
  local bot, refusal = agent_for(session, node, thread)
  if not bot then
    emit({ type = "error", error = refusal })
    return ""
  end
  apply_orchestration_default(bot, session)
  -- The same per-run marker as `wa_reply`: a person's own turn is exempt, an automatic one is not.
  bot.operator_present = operator == true or nil
  local allowed, reason = resume_guard(bot.session_id, resume_seq)
  if not allowed then
    emit({ type = "error", error = reason })
    return ""
  end
  local ok, reply = pcall(bot.run, bot, prompt or "", images)
  if not ok then emit({ type = "error", error = redact.text(tostring(reply)) }) end
  return ""
end

-- ---- accounts ------------------------------------------------------------
local function tool_names(role)
  local names = {}
  for _, schema in ipairs(toolslib.all(role)) do names[#names + 1] = schema["function"].name end
  return names
end

-- WHOSE TELEMETRY THIS IS, decided from the CREDENTIAL (session isolation, item 6 round 4).
--
-- /health used to take the conversation from `?session_id=`, so any caller could ask for any session's
-- operations and be answered: the query string is not an identity. It now takes the credential the request
-- already carries (x-wa-session) and answers with a DECISION:
--
--   * a requested session is shown only when the credential may see it (its owner, or a master);
--   * with no session named, an authenticated caller gets its OWN view (the work started under its own
--     owner that named no conversation), never the node's;
--   * with no credential at all the answer is the node supervisor's own view, which is the sentinel's
--     route (it polls /health and asks "is anything overdue?" node-wide);
--   * a credential that does not resolve is nobody, and nobody is refused by name - unknown is not yes.
function wa_health_scope(credential, requested)
  local users_lib = dofile('lua/core/users.lua')
  credential, requested = tostring(credential or ''), tostring(requested or '')
  local user = credential ~= '' and users_lib.resolve(credential) or nil
  if credential ~= '' and not user then
    return json.encode({ node_wide = false, owner = '', refused = 'health_credential_unresolved',
      note = 'this credential does not resolve, so /health cannot say whose work this is; log in again' })
  end
  if requested ~= '' then
    local record = memory.session_owner(requested)
    if not record then
      return json.encode({ node_wide = false, owner = '', refused = 'health_unknown_session', session = requested,
        note = 'no conversation on this node has that id, so there is no work of its to report' })
    end
    if not user or (record.user_id ~= user.id and not users_lib.is_master(user.role)) then
      return json.encode({ node_wide = false, owner = '', refused = 'health_session_forbidden', session = requested,
        note = 'that conversation is not yours to read; ask with a credential that owns it' })
    end
    return json.encode({ session = requested, node_wide = false, owner = '' })
  end
  if not user then return json.encode({ session = '', node_wide = true, owner = '' }) end
  return json.encode({ session = '', node_wide = false, owner = tostring(user.id or '') })
end

function wa_me(session)
  local user = users.current(session)
  -- What this caller may actually do here, which on a guest node is the guest tier even though
  -- the session resolves to the master user.
  local role = effective_role(user)
  return json.encode({
    user = users.public(user),
    role = role,
    tools = tool_names(role),
  })
end

function wa_login(id, session)
  local new_session, user = users.login(id or "")
  if not new_session then return json.encode({ error = "unknown_user" }) end
  return json.encode({ session = new_session, user = users.public(user) })
end

function wa_logout(session)
  users.logout(session or "")
  local user = users.current(nil)
  return json.encode({ ok = true, user = users.public(user) })
end

-- ---- UI shell + spells (master only) -------------------------------------
local function require_master(session)
  local user = users.current(session)
  -- The effective role, not the session's: on a guest node this is `guest`, so these routes
  -- refuse instead of handing a shell to whoever asked.
  if not users.is_master(effective_role(user)) then return nil, user end
  return user
end

function wa_provider_management(body, node, session)
  local user=require_master(session)
  if not user then return json.encode({error='forbidden'}) end
  if node and node~='' and node~='local' then
    local target=nodeslib.find(node)
    if not target or not target.local_node then return json.encode({error='provider_management_local_only',message='Open the selected node operator UI directly; credentials are never relayed.'}) end
  end
  local ok,args=pcall(json.decode,body or '{}')
  if not ok or type(args)~='table' then return json.encode({error='invalid_provider_management_request'}) end
  -- Deliberately reject secret-bearing/generic arguments, including child targeting.
  for key in pairs(args) do if key~='action' and key~='operation' then return json.encode({error='invalid_provider_management_field'}) end end
  local manager=dofile('lua/core/provider_management.lua')
  if not args.action or args.action=='state' then return json.encode(manager.state('ui-operator:'..tostring(user.id))) end
  return json.encode({error='unknown_provider_management_action'})
end

-- `/mcp` (lua/core/mcp_command.lua) is the same inventory for both surfaces: the list the window draws and
-- the one `wa chat` prints. `overview` is the command's view - this node's registry *and* the connectors
-- federated from peers, each with its state and tool count; `inspect` opens one to the exact names and
-- schemas the model is offered; `toggle` changes one through the path that owns it (mcp.control here, the
-- peer's own registry through the fabric there). The registry actions below (put/probe/enable/disable) are
-- unchanged, and `list` keeps every field it had - `servers`, `adapters`, `templates` - and gains
-- `connectors`, so the existing panel and the command read one answer.
function wa_mcp(body, session)
  local user=require_master(session);if not user then return json.encode({error='forbidden'}) end
  local ok,args=pcall(json.decode,body or '{}');if not ok or type(args)~='table' then return json.encode({error='invalid_mcp_request'}) end
  -- THIS PAGE CARRIES NO PERSON MARK, for any session (Fable's read of C3, 03/12). A session here proves no person:
  -- an empty X-WA-Session resolves to the local default master (users.lua M.resolve) for any local process, and
  -- POST /login mints a master session from a bare user id. So the ctx has no mark (mcp.is_person), a read grant is
  -- refused, and its rows are recorded as the lowest creator. A page grant comes back with the empty-session work.
  local ctx={role=effective_role(user),session_id='mcp-control:'..tostring(user.id),user_id=user.id}
  local action=tostring(args.action or 'list')
  if action=='overview' or action=='inspect' or action=='toggle' then
    local command=dofile('lua/core/mcp_command.lua')
    -- Cache only: a window's request has its own timeout and must not wait on the federation budget. The
    -- command in `wa chat` refreshes on its ten-minute rule, and the age is printed there.
    local opts={cache_only=true,expected_revision=tonumber(args.expected_revision)}
    local done,result=pcall(function()
      if action=='overview' then return command.list(ctx,opts) end
      if action=='inspect' then return command.inspect(ctx,args.connector,opts) end
      if args.enable==nil then return {ok=false,error='mcp_toggle_needs_enable'} end
      return command.toggle(ctx,args.connector,args.enable==true,opts)
    end)
    if not done then return json.encode({ok=false,error=tostring(result)}) end
    return json.encode(result)
  end
  local done,result=pcall(dofile('lua/core/mcp.lua').control,args,ctx)
  if not done then return json.encode({ok=false,error=tostring(result)}) end
  -- What the page reads when it asks for read: that it cannot, and the two doors that can - not a bare refusal code.
  if type(result)=='table' and result.error=='mcp_read_needs_user_door' then
    result.note='this page cannot grant read on this node; the chat (/mcp add --read) and the terminal (wa mcp add --read) can. '..tostring(result.note or '')
  end
  if action=='list' then
    local composed,overview=pcall(dofile('lua/core/mcp_command.lua').list,ctx,{cache_only=true})
    if composed and type(overview)=='table' and overview.ok~=false then
      result.connectors=overview.connectors
      result.counts=overview.counts
      result.read_only=overview.read_only
      result.command_note=overview.note
    end
  end
  return json.encode(result)
end

function wa_whatsapp_posting(body, session)
  local user=require_master(session)
  if not user then return json.encode({error='forbidden'}) end
  local ok,args=pcall(json.decode,body or '{}')
  if not ok or type(args)~='table' then return json.encode({error='invalid_posting_request'}) end
  local action=args.action or 'status'
  if action~='status' and action~='set' then return json.encode({error='invalid_posting_action'}) end
  -- The switch is the `wa-whatsapp` COMPONENT's own configuration (lua/core/whatsapp_posting.lua):
  -- it reads the definition this node stores, writes it through the services registry, restarts the
  -- component and answers with the health line the component prints. The Go connector this handler
  -- used to POST to was removed on 11/11 (`67c78621`), and no URL is called from here any more: a
  -- request that still carries that API's fields is refused BY NAME (`whatsapp_posting_connector_removed`).
  return json.encode(dofile('lua/core/whatsapp_posting.lua').answer(args,
    {role=effective_role(user),user_id=user.id,session_id=tostring(session or '')}))
end

-- Idle-only maintenance never rewrites history while the session it targets still has work.
-- `onStale` (scripts/on-stale.sh) is the idle path: it posts /compact with `idle:true` after a main
-- run settles. With always-available a session is idle while its own work still runs - a code-mode
-- handle nobody waits for, a self-wake about to dispatch, a child run - and compacting then breaks the
-- provider prefix cache and drops the detail the work is about to be read against (Victor, 21/11).
-- So the idle request is refused BY NAME while any of them is pending; an explicit operator /compact
-- carries no `idle` and is unchanged, as is every other refusal on this route.
--
-- Nothing is remembered here: the answer is a read of the three stores, re-evaluated on every idle
-- request, so the first idle request after the work settles compacts. A state that cannot be read is
-- NOT treated as clear (unknown is not yes): it is reported beside the pending work and refuses too.
local IDLE_PENDING_CHILD_STATES = { queued = true, running = true, cancelling = true }

local function idle_pending_work(record, user)
  local pending, unknown = {}, {}
  local handles, unreadable = dofile('lua/core/codemode_pending.lua').session_open(record.id)
  if handles > 0 then pending[#pending+1] = tostring(handles)..' code-mode handle(s)' end
  if unreadable > 0 then
    unknown[#unknown+1] = tostring(unreadable)..' code-mode handle index file(s) could not be read'
  end
  local wakes_ok, wakes = pcall(function() return dofile('lua/core/selfloop.lua').summary(record.id) end)
  if wakes_ok and type(wakes) == 'table' and tonumber(wakes.total) then
    if tonumber(wakes.total) > 0 then pending[#pending+1] = tostring(wakes.total)..' self-wake(s)' end
  else
    unknown[#unknown+1] = "this session's self-wake schedule could not be read"
  end
  local children_ok, children = pcall(function()
    return dofile('lua/core/agent_control.lua').children_of(record.id,
      { user_id = user.id, session_id = record.id })
  end)
  if children_ok and type(children) == 'table' then
    local live = 0
    for _, child in ipairs(children) do
      if IDLE_PENDING_CHILD_STATES[tostring(child.state or '')] then live = live + 1 end
    end
    if live > 0 then pending[#pending+1] = tostring(live)..' child run(s)' end
  else
    unknown[#unknown+1] = "this session's child runs could not be read"
  end
  if #pending == 0 and #unknown == 0 then return nil end
  return { pending = pending, unknown = unknown }
end

-- The idle maintenance threshold (docs/CONTEXT-COMPACTION.md, "Idle maintenance (40%)"): the
-- number scripts/on-stale.sh posts. Both idle entries below read it from here, so the settle retry
-- cannot grow a second threshold.
local IDLE_COMPACT_PERCENT = 40

local compacting=false

-- The refusal the idle path gives while the session it targets still has work, in one shape for both
-- idle entries (the /compact request and the settle retry): the reason by name, what is pending, and
-- what could not be read. Nothing is summarized and nothing is remembered.
local function idle_refusal(record, queued)
  local said = {}
  for _, item in ipairs(queued.pending) do said[#said+1] = item end
  for _, item in ipairs(queued.unknown) do said[#said+1] = item..', which is unknown and not clear' end
  return {ok=false,error='work_pending',session_id=record.id,
    pending=queued.pending,unknown=queued.unknown,
    note='idle compaction is not performed while this session has work pending or a pending state it cannot see: '
      ..table.concat(said,', ')..'. Nothing was summarized; the idle compaction is tried again when that work settles.'}
end

-- One measurement, and past the threshold one compaction, of `record`. Shared by the operator's
-- /compact and by the idle entries so the two cannot measure the same session differently.
local function compact_record(record, user, min)
  compacting=true
  local a=agentlib.new(record.id,nil,users.normalize(user.role),user.id,'')
  a.run_id='compact:'..host.uuid()
  local done,result=pcall(function()
    local messages=a:build_context()
    local limits=provider.budget(a.model)
    local limit=limits.context or 0
    if limit<=0 then return {ok=false,error='context_window_unknown'} end
    local before=a:context_tokens(messages)
    local percent=before/limit*100
    if percent<min then return {ok=true,compacted=false,percent=percent,before=before,capacity=limit} end
    local trigger=math.floor(limit*min/100)
    local compacted=a:compact_now(messages,{limit=limit,reserve=limits.reserve,keep=limits.keep,before=before,
      estimate_source=a.context_measurement_reason or 'estimate',measurement_reason=a.context_measurement_reason,
      budget=trigger,trigger=trigger,force=false})
    return {ok=true,compacted=compacted==true,percent=percent,before=before,capacity=limit,trigger=trigger}
  end)
  pcall(a.close,a)
  compacting=false
  if not done then return {ok=false,error='compact_failed',detail=tostring(result)} end
  return result
end

function wa_compact(body, session)
  local user=require_master(session)
  if not user then return json.encode({error='forbidden'}) end
  -- Idle admission is node-wide and owned by the Rust listener (compact_begin), which checks
  -- queued/running runs before calling this handler and again takes the same gate a run
  -- admission does. This function's cached `agent` is only the object this node-thread built;
  -- its run_id is the identity of the last run and stays set after that run settles. Treating
  -- it as liveness refused every /compact after the first chat (the onStale node_busy report).
  -- Do not re-add a local busy check here: the scheduler is the authority.
  if compacting then return json.encode({ok=false,error='compaction_in_progress'}) end
  local ok,args=pcall(json.decode,body or '{}')
  if not ok or type(args)~='table' then return json.encode({error='invalid_compact_request'}) end
  local min=tonumber(args.min_percent) or IDLE_COMPACT_PERCENT
  if min<1 or min>95 then return json.encode({error='invalid_compact_percent'}) end
  local record
  if type(args.session_id)=='string' and args.session_id~='' then record=memory.session(args.session_id)
  else
    -- A session created without a node binding has node_id ''; latest_session(user, node_name)
    -- cannot find it, so the default /compact from onStale returned session_not_found. Find the
    -- newest main session on this node (bound or unbound), skipping subagent threads.
    local rows=memory.list_sessions(user.id,50)
    for _,row in ipairs(rows) do
      if row.objective~='subagent' and (row.node_id==nodeslib.node_name() or row.node_id=='' or row.node_id==nil) then
        record=row; break
      end
    end
  end
  if not record then return json.encode({error='session_not_found'}) end
  if record.objective=='subagent' then return json.encode({error='subagent_compaction_refused'}) end
  -- The idle path is refused while THIS session still has work (see idle_pending_work above).
  if args.idle == true then
    local queued = idle_pending_work(record, user)
    if queued then return json.encode(idle_refusal(record, queued)) end
  end
  return json.encode(compact_record(record, user, min))
end

-- The settle retry (compact-not-while-pending, 22/11). A code-mode handle that settles, a self-wake
-- that fires and a child run that comes back all reach the node as a background completion run, and
-- none of those is a `/chat` run: none of them emits `node.run_finished`, so the idle path had nothing
-- to try it again once the work was gone and Victor's rule ("never while work is pending") was only
-- half kept - the refusal was there, the retry was not. The node calls this after such a run settles,
-- under the same maintenance gate `/compact` takes (rust/wa-capabilities/src/serve.rs,
-- `settle_idle_compaction`), so the answer is the idle answer and not a second policy: refused by name
-- while the session still holds work, and measured only when nothing is left in flight. It is internal
-- maintenance, not a route: nothing outside this node can name it, and an explicit operator `/compact`
-- does not come through here.
function wa_idle_settled(body)
  local ok,args=pcall(json.decode,body or '{}')
  if not ok or type(args)~='table' or type(args.session_id)~='string' or args.session_id=='' then
    return json.encode({ok=false,error='invalid_settle_request'})
  end
  if compacting then return json.encode({ok=false,error='compaction_in_progress',session_id=args.session_id}) end
  local record=memory.session(args.session_id)
  if not record then return json.encode({ok=false,error='session_not_found',session_id=args.session_id}) end
  if record.objective=='subagent' or record.parent_session_id~=nil then
    return json.encode({ok=false,error='subagent_compaction_refused',session_id=record.id})
  end
  local user=users.find(record.user_id)
  if not user then
    return json.encode({ok=false,error='session_owner_unknown',session_id=record.id,
      note='the owner of this session is not in the user list, so nothing was summarized'})
  end
  -- A parked session is stopped on purpose (lua/core/session_park.lua): its own autonomous work is
  -- held, so maintenance does not rewrite its history either. Release it and the next settle compacts.
  local held_ok, held = pcall(function() return dofile('lua/core/selfloop.lua').hold(record.id) end)
  if not held_ok then
    return json.encode({ok=false,error='session_hold_unknown',session_id=record.id,
      note='whether this session is parked could not be read, so nothing was summarized: unknown is not clear'})
  end
  if type(held)=='table' and tostring(held.kind or '')=='park' then
    return json.encode({ok=false,error='session_parked',session_id=record.id,
      since=tonumber(held.since),reason=held.reason,
      note='the session is parked: its history is left as the operator stopped it, and the first settle after `wa session release` compacts it'})
  end
  local queued = idle_pending_work(record, user)
  if queued then return json.encode(idle_refusal(record, queued)) end
  local result=compact_record(record, user, IDLE_COMPACT_PERCENT)
  result.session_id=record.id
  return json.encode(result)
end

function wa_jobs(body, session)
  if not require_master(session) then return json.encode({error="forbidden"}) end
  local ok, args = pcall(json.decode, body or "{}")
  if not ok or type(args) ~= "table" then return json.encode({error="invalid_job_request"}) end
  local action = args.action or "list"
  -- The footer's mod segments (docs/MODS.md) are a separate action because they RUN the operator's
  -- own status-line commands: a read of the inventory must stay a read.
  if action=='hooks_status' then
    local engine=dofile('lua/core/hooks.lua')
    local ok,text=pcall(engine.statusline,{session_id=type(args.session_id)=='string' and args.session_id or '',
      model=type(args.model)=='string' and args.model or nil,
      context=tonumber(args.context),context_percent=tonumber(args.context_percent)})
    return json.encode({ok=ok==true and type(text)=='string',text=ok and type(text)=='string' and text or ''})
  end
  if action=='hooks' then
    -- The read-only event inventory (docs/HOOK-EVENTS.md) plus what the *hook engine* has configured
    -- and last did (docs/HOOKS.md). Both are reads: names, event names, timeouts and outcomes; never
    -- a payload, a prompt or a hook's full output.
    local inventory = dofile('lua/core/hook_events.lua').get()
    local engine = dofile('lua/core/hooks.lua')
    inventory.active = engine.list({})
    inventory.report = engine.report({})
    return json.encode(inventory)
  end
  -- `controls` is here because the Engine shows a job's declared numbers and has to be able to move
  -- them; the store owns what a control may be and what the edit costs. Nothing here executes a job.
  if action ~= "list" and action ~= "history" and action ~= "enable" and action ~= "disable" and action ~= "controls" then
    return json.encode({error="invalid_job_action"})
  end
  return host.jobs(action, json.encode(args))
end

function wa_operation(body, session, routing)
  local user = require_master(session)
  if not user then return json.encode({error="forbidden"}) end
  local ok, args = pcall(json.decode, body or "{}")
  if not ok or type(args) ~= "table" then return json.encode({error="invalid_operation_request"}) end
  -- Starting arbitrary work is a tool capability, not an engine read/control endpoint.
  if args.action == "start" then return json.encode({error="start_requires_tool"}) end
  if args.action == "await" then return json.encode({error="await_requires_tool; use bounded wait on the control route"}) end
  -- This route reads ONE session's operations - the conversation the caller names in `session_id` - and
  -- the node's only when it explicitly asks for the node scope, which is the operator's, is audited, and
  -- is what a fleet view uses (session isolation, findings 2 and 9). Without that it answered with every
  -- operation on the node, and the ids are guessable.
  -- THE SESSION COMES FROM THE AUTHENTICATED REQUEST, NEVER FROM THE BODY (item 7, round 2). The body
  -- used to name any session_id it liked, so this route was the way around the ownership check the tool
  -- side had just gained. routing is what the listener resolved for this request; a body that names its
  -- own session_id is ignored, not honoured.
  local session_id = type(routing) == "string" and routing or ""
  args.session_id = nil
  local grant, refusal = dofile('lua/core/session_scope.lua').grant(memory, args,
    { session_id = session_id, surface = "window" }, user.role, user.id, "operation")
  if refusal then return json.encode(refusal) end
  args.session = grant.session or ""
  args.node_scope = grant.node == true
  args.owner = user.id
  -- A vault entry reaches a child only from the kernel's own MCP launch, never through this route -
  -- and neither does the approval that accompanies it (docs/VAULT.md).
  args.vault_env = nil
  args.vault_approval = nil
  return host.operation(args.action or "list", json.encode(args))
end

function wa_shell(command, session)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  if not command or command == "" then return json.encode({ error = "command_required" }) end
  return json.encode(toolslib.dispatch(memory, "shell", { command = command }, user.role))
end

-- Every skill this node can see, and what is true of each: where it came from, whether its
-- description is in the model's context, and whether its body can actually be loaded on demand.
-- Reading it changes nothing - nothing here is in context, and no skill is loaded by looking.
function wa_skills(session)
  local user = users.current(session)
  return json.encode(skillslib.report(effective_role(user)))
end

function wa_spells(session)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  return json.encode(toolslib.dispatch(memory, "spell_list", {}, user.role))
end

function wa_spell_run(payload, session)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  -- Body is either a bare spell name or {"name":..., "params":{...}}.
  local name, params = payload, nil
  if type(payload) == "string" and payload:sub(1, 1) == "{" then
    local ok, decoded = pcall(json.decode, payload)
    if ok and type(decoded) == "table" then
      name, params = decoded.name, decoded.params
    end
  end
  return json.encode(toolslib.dispatch(memory, "spell_run", { name = name, params = params }, user.role))
end

-- Export a spell as a portable plan for the sentinel, which is the only process that can run a plan
-- about this node: the turn asking for the export dies with the node it changes.
function wa_spell_export(payload, session)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  local ok, request = pcall(json.decode, payload)
  if not ok or type(request) ~= "table" then return json.encode({ error = "bad_request" }) end
  return json.encode(toolslib.dispatch(memory, "spell_export", {
    name = request.name, params = request.params, binary = request.binary, path = request.path,
  }, user.role))
end

-- ---- update ---------------------------------------------------------------
-- `/update` in the composer: install the newest build of this node's own tree.
--
-- The node cannot replace itself - the stop is the last command a run executes - so this does not
-- install anything. It reports what it runs, what its tree holds, and writes one *request* for the
-- sentinel, which performs it when the node is idle. `lua/core/update.lua` holds the decision and
-- the wording; a refusal here is an answer, not a failure to answer.
function wa_update(payload, session)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  local request = {}
  local ok, decoded = pcall(json.decode, payload or "{}")
  if ok and type(decoded) == "table" then request = decoded end
  -- The account session authenticates the request; `thread` is the durable conversation to wake
  -- after replacement. The continuation prompt itself is fixed in update.lua, so a browser cannot
  -- turn the maintenance route into an arbitrary delayed prompt.
  local thread = type(request.thread) == "string" and request.thread or ""
  -- `check` is the read-only question the window asks on load: report the published release and this
  -- install's relation to it, without queueing, synchronizing or backing anything up. A browser may ask
  -- it; it cannot use it to install.
  local report = updater.run({
    reason = request.reason,
    session_id = thread,
    check = request.check == true,
    fresh = request.fresh == true,
  })
  if request.check == true and type(report) == "table" then
    -- The window's toast and badge, read from the cache only: the served node refreshes it on its
    -- housekeeping tick, so a page load never costs a request (and never blocks this interpreter on
    -- one). The tag-based `release` field above is kept unchanged for the command that reads it.
    local ok, banner = pcall(update_banner.status, {})
    if ok and type(banner) == "table" then
      report.banner = { state = banner.state, reason = banner.reason, line = banner.line,
        checked_at = banner.checked_at, latest = banner.latest and {
          tag = banner.latest.tag, sha12 = banner.latest.sha12, url = banner.latest.url,
          published_at = banner.latest.published_at } or nil,
        installed = banner.installed }
    end
  end
  return json.encode(report)
end

-- ---- vault keys ----------------------------------------------------------
-- `/vault` in the window: `{name, value}` -> `<name>.key` beside the node (lua/core/keys.lua). Master
-- only. The reply carries the name, the path and the stored names - never the value - and nothing of
-- the request is written to a transcript, the ledger or a log.
function wa_vault_key(payload, session)
  if not require_master(session) then return json.encode({ error = "forbidden" }) end
  local keys = dofile("lua/core/keys.lua")
  local ok, request = pcall(json.decode, payload or "")
  if not ok or type(request) ~= "table" then return json.encode({ error = "invalid_request" }) end
  if request.list == true then return json.encode({ ok = true, names = keys.names(), dir = keys.dir() }) end
  local result = keys.set(request.name, request.value)
  request.value = nil
  result.names = keys.names()
  return json.encode(result)
end

-- ---- nodes ---------------------------------------------------------------
function wa_nodes(session)
  local user = users.current(session)
  local role = users.normalize(user.role)
  local link = (host.client_status and json.decode(host.client_status())) or { connected = false }
  local list = nodeslib.list()
  -- The local client (the desktop running the window) sits next to the host.
  -- Its state is reported as three separate facts because it has three separate
  -- remedies: `online` is whether the window is polling, `bridge.health` is
  -- whether the bridge answers its own probe, `busy` is what it is doing now.
  -- Collapsing them cost one run: a wedged bridge read as "start wa ui", which
  -- was both wrong and a way to end up with two windows on one bridge.
  table.insert(list, math.min(2, #list + 1), {
    id = "client", node_id = "client", name = "client", kind = "client", role = role,
    online = link.connected and true or false,
    last_seen_secs = link.last_seen_secs,
    bridge = link.bridge,
    busy = link.busy,
    browser = (link.client or {}).chrome,
    local_node = true,
    capabilities = { "screenshot", "frame", "click", "move", "type", "key", "shell", "cdp" },
  })
  return json.encode({
    role = role,
    binding = role == "master" and "master:master" or "master:guest",
    node_id = (nodeslib.identity() or {}).node_id,
    nodes = list,
  })
end

-- Accept a signed capability call from a peer (see nodes.lua for the caller).
-- Signature-only check for one action. Split out so the chat receiver can probe the legacy action
-- without touching the rendezvous, the replay record, or the role checks.
local function signature_matches(public_key, action, from, ts, body, signature)
  local parts = { action, from, tostring(ts) }
  if type(body) == "string" then parts[#parts + 1] = host.sha256(body) end
  return host.verify(public_key or "", table.concat(parts, "|"), signature or "")
end

-- A peer must be a rendezvous-known master with a valid, fresh signature - unless this node's own
-- mesh mount attested the caller for exactly this call (`attested`, see `mesh_caller` below), which is
-- the second trust basis docs/MESH.md §9 item 2 asks for.
local function verify_peer(from, public_key, ts, signature, action, body, attested)
  if not from or from == "" then return nil, "bad_request" end
  local stamp = math.floor(tonumber(ts) or 0)
  -- The signed message includes the hash of the body, so a valid signature covers *what* was
  -- asked for and not only that something was. The signature itself arrives in the headers; the
  -- body is hashed exactly as received.
  if not signature_matches(public_key, action, from, stamp, body, signature) then return nil, "bad_signature" end
  if math.abs(host.now() - stamp) > 120 then return nil, "stale_request" end
  -- The attested basis is used only when it names the very caller and key the signature above just
  -- proved: the attestation is bound to that signature, so an attestation carried along with someone
  -- else's request is never a basis for theirs. With no usable attestation the old rule runs
  -- unchanged: fresh from the rendezvous, not from the local cache - a peer that has been removed
  -- there must stop being welcome here at once, and if the rendezvous cannot be reached the call is
  -- refused rather than allowed on the strength of a list nobody currently vouches for. This is the
  -- answer to "a guest can fake a master call": it would have to hold the master's private key *and*
  -- still be enrolled for that node id.
  local caller = attested
  if not (type(caller) == "table" and caller.node_id == from and caller.public_key == public_key) then
    caller = nil
  end
  if not caller then
    caller = nodeslib.verify_caller(from, public_key, { fresh = true })
    if not caller then return nil, "unknown_caller" end
    if users.normalize(caller.role) ~= "master" then return nil, "forbidden_role" end
  end
  -- Recorded only after every check has passed, so a forged request cannot burn the id of a
  -- real one. Two minutes is the freshness window; the record is kept a little longer than
  -- that so a request cannot be replayed at the edge of its own validity.
  local id = table.concat({ from, action, tostring(stamp), tostring(signature) }, "|")
  if nodeslib.seen_before(id) then return nil, "replayed_request" end
  return caller
end

-- `/node/chat` is signed under the `chat-v2` domain. The version is in the signed message, so a new
-- request cannot execute on an old receiver (which only knows `chat`): the old verifier reconstructs
-- `chat|...`, the signature is `chat-v2|...`, and it refuses `bad_signature`. The reverse is refused
-- here with `legacy_peer_protocol`. Both directions fail closed; nothing falls back to running the
-- body as text.
local function verify_peer_chat(from, public_key, ts, signature, body)
  if not from or from == "" then return nil, "bad_request" end
  local stamp = math.floor(tonumber(ts) or 0)
  if not signature_matches(public_key, "chat-v2", from, stamp, body, signature) then
    if signature_matches(public_key, "chat", from, stamp, body, signature) then
      return nil, "legacy_peer_protocol"
    end
    return nil, "bad_signature"
  end
  if math.abs(host.now() - stamp) > 120 then return nil, "stale_request" end
  local caller = nodeslib.verify_caller(from, public_key, { fresh = true })
  if not caller then return nil, "unknown_caller" end
  if users.normalize(caller.role) ~= "master" then return nil, "forbidden_role" end
  local id = table.concat({ from, "chat-v2", tostring(stamp), tostring(signature) }, "|")
  if nodeslib.seen_before(id) then return nil, "replayed_request" end
  return caller
end

-- The `/node/chat` body is an envelope that names the intended target node inside the signed bytes.
-- The signature already covers the body, so `to_node_id` is authenticated; checking it against this
-- node's own id is what stops a relay (or a network attacker) from redirecting a valid chat to
-- another node or endpoint. A legacy plain-text body cannot be bound this way, so it is refused
-- with a visible migration error rather than run unbound.
local function parse_chat_envelope(body)
  local raw = body or ""
  if raw:sub(1, 1) ~= "{" then return nil, "legacy_peer_protocol" end
  local ok, decoded = pcall(json.decode, raw)
  if not ok or type(decoded) ~= "table" then return nil, "legacy_peer_protocol" end
  local target = decoded.to_node_id
  if type(target) ~= "string" or target == "" then return nil, "peer_target_unbound" end
  local self_id = (nodeslib.identity() or {}).node_id or ""
  if target ~= self_id then return nil, "wrong_target" end
  return { text = tostring(decoded.text or "") }
end

-- Verify a peer's signature ONCE, at admission, and return the verified author so the run can use
-- it without verifying again. A second verification of the same signed request is refused as a
-- replay (`verify_peer` records the request id), so the run half must not re-check.
--
-- The target check runs here, before admission, so a redirected chat never creates a conversation,
-- never reaches a worker, and never reaches the model.
function wa_verify_peer(from, public_key, ts, signature, body)
  local caller, problem = verify_peer_chat(from, public_key, ts, signature, body or "")
  if not caller then return json.encode({ error = problem or "bad_signature" }) end
  local envelope, envelope_problem = parse_chat_envelope(body)
  if not envelope then return json.encode({ error = envelope_problem }) end
  return json.encode({ ok = true, node_id = caller.node_id, role = caller.role, name = caller.name or "" })
end

-- A turn requested by a peer runs as the caller, not as this node.
--
-- The master who asked is the author of the work; this node is only where it happens. A guest
-- node therefore files a master's call under the master's name - which is what proxying a
-- master's wish means - instead of inventing a user called "node" and taking the credit for
-- work it did not originate. `verify_peer` has already refused a caller whose node is not a
-- master, so this path cannot be used by one guest to command another.
local function node_agent(caller)
  local author = nodeslib.author_of(caller)
  if not author then return nil, "forbidden_role" end
  -- Deliberately not cached: `memory.ensure_session` reuses the open session for this
  -- (author, node) pair, so a fresh agent per call still lands in the same thread.
  return agentlib.new(nil, emit, "master", author, nodeslib.node_name())
end

-- Capabilities a peer may invoke, in addition to the normal tools. `caller` is the peer that
-- asked: its master is the author of whatever this does.

-- A relayed bash is ADOPTED, not killed (change/remote-pending, item 1).
--
-- The relay holds a queued call about SEND_WAIT (45 s, rust/wa-rendezvous/src/rendezvous.rs) and tells
-- this node to finish ANSWER_MARGIN_MS earlier; until now that bound was a kill. install_relay_context
-- (rust/wa-capabilities/src/serve.rs) turns the caller's deadline into this run's cancel flag, and the
-- foreground bash path cancels its own operation when that flag flips
-- (rust/wa-capabilities/src/operations.rs). The command died mid-run and the caller could not tell
-- whether it had.
--
-- Now a peer call that NAMED a budget (nodes.lua stamps it in the SIGNED body, never a header) is
-- started as a managed operation here - detached by construction, with its own slot and its own cancel
-- flag - and this node watches it for the budget minus a margin. Settled, it answers the command's own
-- result, exactly as the synchronous path would have. Still running, it answers
-- {state:"pending", op, node, tool, waited_s}: the operation keeps running here, the caller resumes it
-- with wait(op) (short relayed operation await slices, so no call holds the relay open) or stops it
-- with cancel(op). Nothing is re-run, and a command that appends a line appends it once.
local ADOPT_MARGIN_MS = 4000

local function adopt_session(caller)
  return "peer:" .. tostring(caller.node_id or "unknown")
end

-- The settled command's answer, read from the operation itself: the same fields the synchronous bash
-- answers (stdout, stderr, the byte counts, code/ok), so a call that fitted in the budget reads exactly
-- as it did before adoption existed.
-- THE SETTLED RECORD IS READ ONCE (23/11). The caller already holds the snapshot that said "settled" -
-- from `await` or from the last-word `status` - and this function used to ask for that same record a
-- SECOND time. Both are rust/wa-operation's `snapshot(id)`, field for field, so `settled_state` is the
-- same answer; a caller that has no snapshot in hand (none today, and a future one would be wrong rather
-- than silent) still pays for one status read. Measured on the remote row: 6 tools.dispatch calls per peer
-- bash call, ~35 ms each (the guards plus the schema catalogue), of which this was one.
local function adopted_result(id, author, caller, settled_state)
  local ctx = { user_id = author, node_id = nodeslib.node_name(), peer_call = true,
    session_id = adopt_session(caller) }
  local out = type(settled_state) == "table" and settled_state or nil
  if out == nil then
    local state = toolslib.dispatch(memory, "operation", { action = "status", id = id, wait_ms = 0 }, "master", ctx)
    out = type(state) == "table" and state or {}
  end
  -- A STREAM READ IN FULL HERE IS NOT "OMITTED". tools.lua's list/await pruning marks a body as omitted
  -- (and adds a hint telling the model to ask with output=true) when the caller did not request output -
  -- and the await answer this function may receive has been through it. Every stream is read in full just
  -- below, so those marks would be a FALSE hint on an answer that carries the text: measured 23/11, the
  -- peer's answer said output_omitted=true with stdout="ok" beside it. Cleared for the streams that were
  -- really read, and the call-wide marks cleared only when both were.
  dofile("lua/core/bash_result.lua").attach_streams(out, id, function(stream, offset, limit)
    return toolslib.dispatch(memory, "operation",
      { action = "read", id = id, stream = stream, offset = offset, limit = limit }, "master", ctx)
  end)
  out.operation_id = id
  out.adopted = true
  if out.code == nil then out.code = tonumber(out.process_exit_code) or tonumber(out.command_code) or -1 end
  if out.ok == nil then out.ok = out.code == 0 end
  return out
end

-- How many operations ONE peer may have ADOPTED AND STILL RUNNING on this node (review r1, MUST 2).
--
-- Everything a peer asks for is recorded under ONE peer session ("peer:<node_id>", wa_peer_dispatch), and
-- that session's share of the node's work is PER_SESSION_MAX = 6 of MAX_ACTIVE = 8 (rust/wa-operation).
-- Before this bound, six adopted commands held every workload slot of that share for up to their own
-- timeout each (300 s by default, up to 86400 s), so a seventh call from the peer was refused
-- operation_capacity_shared and the peer's OWN work queued behind work it had already been told was
-- pending. Two is small on purpose: it leaves the share for the peer's short calls and for the
-- await/cancel round trips this change needs, and the refusal below says which handle to collect.
local MAX_ADOPTED_OPEN = 2

-- The longest one ADOPTED command may run, whatever its caller asked for (review r1, MUST 2).
--
-- The caller's own timeout_seconds may be up to 86400 s, and a caller that walked away left that work
-- holding one of the peer session's six slots for a day. An adopted command therefore gets a bounded
-- ceiling (15 minutes), and the pending answer says so in timeout_seconds instead of the number the
-- caller asked for - a silently shortened bound is a misleading result, so it travels with the handle.
local MAX_ADOPTED_SECONDS = 900

-- How long past its ceiling an adopted command may still be running before the next adoption reaps it.
-- The grace is the supervisor's own settle time, not a second opinion about the bound.
local ADOPTED_GRACE_SECONDS = 60

-- Both numbers are readable from the environment, the same discipline M.full_wait_ms uses in
-- lua/core/codemode_pending.lua: a test holds the rule with one-second values instead of waiting fifteen
-- minutes, and production reads the constants above. A value that is not a positive whole number is
-- ignored, never guessed.
local function env_seconds(name, fallback)
  local raw = (host.getenv and host.getenv(name)) or nil
  local value = tonumber(raw)
  if value and value >= 1 then return math.floor(value) end
  return fallback
end
function wa_adopted_ceiling_seconds() return env_seconds("WASM_AGENT_REMOTE_ADOPTED_SECONDS", MAX_ADOPTED_SECONDS) end
function wa_adopted_grace_seconds() return env_seconds("WASM_AGENT_REMOTE_ADOPTED_GRACE_SECONDS", ADOPTED_GRACE_SECONDS) end

-- When each adopted operation started, per peer session (review r1, MUST 2).
--
-- The operation LIST cannot answer "how old is this": measured here, a row's elapsed_ms read 29 ms for a
-- command that had been running 1.2 s - it is the supervisor's last snapshot, not a clock. Reaping on it
-- would either never fire or fire on the wrong command. So this node records the start it observed, in
-- its own data dir, keyed by the peer session that owns the work:
--   <data>/remote-adopted/<peer session slug>.json  ->  { ops: { <op id>: <epoch seconds> } }
-- Only adopted ids appear here, so nothing else on the node can be reaped by this rule, and a file that
-- cannot be read or written is not permission to skip the bound: the caller is refused by name instead.
local function adopted_index_path(caller)
  local paths = dofile("lua/core/paths.lua")
  local session = adopt_session(caller):gsub("[^%w%._-]", "_")
  return paths.data() .. "/remote-adopted/" .. session .. ".json"
end

local function adopted_index_read(caller)
  local path = adopted_index_path(caller)
  local raw = host.read_file(path)
  if type(raw) ~= "string" or raw == "" then return {} , nil end
  local ok, decoded = pcall(json.decode, raw)
  if not ok or type(decoded) ~= "table" or type(decoded.ops) ~= "table" then
    return nil, "adopted_index_unreadable"
  end
  return decoded.ops, nil
end

-- The command each adopted id ran, kept beside its start (remote-waiting-costs-no-turns, item 4-C) so a refusal can name
-- it. An index written before this map existed has none: its commands read as "not recorded", never as a guess.
local function adopted_commands_read(caller)
  local raw = host.read_file(adopted_index_path(caller))
  if type(raw) ~= "string" or raw == "" then return {} end
  local ok, decoded = pcall(json.decode, raw)
  if ok and type(decoded) == "table" and type(decoded.commands) == "table" then return decoded.commands end
  return {}
end

local function adopted_index_write(caller, ops, commands)
  local path = adopted_index_path(caller)
  local written = host.write_file(path, json.encode({ ops = ops or {}, commands = commands or {} })) and true or false
  -- THE INDEX IS PRIVATE (remote-waiting-costs-no-turns, item 1). It persists each adopted command's first line, which can
  -- carry a secret. host.write_file keeps the prior mode or the default one: host.rs secret_file() (rust/wa-capabilities/
  -- src/host.rs:1410) marks only credentials.json, auth.json, env, vault.env and *.key private. So the mode is set here.
  if written then
    local quoted = (path:gsub("'", "'\\''"))
    pcall(host.exec, "chmod 600 '" .. quoted .. "'", "", 10)
  end
  return written
end

-- The operations this caller already has running on that node, counted where they really are: the peer's
-- own list, in the peer session that owns them (never a local guess about what the peer holds).
local function adopted_open(caller, author)
  local ctx = { user_id = author, node_id = nodeslib.node_name(), peer_call = true,
    session_id = adopt_session(caller) }
  local index, index_problem = adopted_index_read(caller)
  if index == nil then return nil, tostring(index_problem) end
  -- NOTHING ADOPTED, NOTHING TO REAP (23/11). The list below is only ever intersected with THIS peer
  -- session's own adopted ids, so with none recorded there is no id to reap, no slot to count and nothing
  -- to write back: the loop would answer (0, nil, {}) and the index would be rewritten empty. Answering
  -- that here is the same answer without paying a whole `operation list` dispatch - which is ~35 ms of
  -- guards and schema catalogue on every peer bash call (measured on the remote row). The old-work
  -- housekeeping this function exists for still runs, unchanged, the moment one id HAS been adopted.
  local commands = adopted_commands_read(caller)
  local running_now = {}
  if next(index) == nil then return 0, nil, {}, running_now end
  local page = toolslib.dispatch(memory, "operation", { action = "list", limit = 50 }, "master", ctx)
  local rows = type(page) == "table" and (page.operations or page.items) or nil
  if type(rows) ~= "table" then return nil, "list_unreadable" end
  local running = {}
  for _, row in ipairs(rows) do
    if type(row) == "table" and row.settled ~= true and tostring(row.state or "") ~= "cancelled" then
      running[tostring(row.operation_id or "")] = true
    end
  end
  local open, reaped, kept = 0, {}, {}
  local now = tonumber(host.now and host.now() or 0) or 0
  local ceiling = wa_adopted_ceiling_seconds() + wa_adopted_grace_seconds()
  -- THE COUNT IS THE ADOPTED SET, AND NOTHING ELSE (verification r2, MUST 1). It used to walk the peer's
  -- LIST of running operations, so a call's OWN freshly-started command was counted against it and the
  -- limit fired at one adoption instead of two (measured: one adopted command, count 2, and every later
  -- call refused). Only ids this node recorded HERE - because they outlived the hold - are counted, and
  -- only they can be reaped. Anything else running in the peer session is not this rule's business.
  for id, started in pairs(index) do
    if running[id] then
      if now - started > ceiling then
        -- The stop is OBSERVED, never assumed: the peer's cancel sets a flag and answers a snapshot that
        -- still says running (rust/wa-operation, "pub fn cancel" -> self.snapshot(id)). Bounded, and
        -- spaced with a doubling backoff, so this is a handful of calls and never a tight loop (MUST 2).
        toolslib.dispatch(memory, "operation", { action = "cancel", id = id }, "master", ctx)
        local stopped = false
        local pause = 200
        local deadline = (tonumber(host.monotonic_ms and host.monotonic_ms() or 0) or 0) + 2000
        repeat
          local state = toolslib.dispatch(memory, "operation", { action = "status", id = id, wait_ms = 0 }, "master", ctx)
          if type(state) == "table" then
            local name = tostring(state.state or "")
            if state.cancelled == true or name == "cancelled" or state.settled == true then stopped = true end
          end
          if not stopped then
            if host.sleep then host.sleep(pause) end
            pause = math.min(pause * 2, 800)
          end
        until stopped or (tonumber(host.monotonic_ms and host.monotonic_ms() or 0) or 0) >= deadline
        if stopped then
          reaped[#reaped + 1] = id
        else
          open = open + 1
          kept[id] = started
        end
      else
        open = open + 1
        kept[id] = started
      end
    end
  end
  local kept_commands = {}
  for id, started in pairs(kept) do
    kept_commands[id] = commands[id]
    running_now[#running_now + 1] = { op = id, started = started, command = commands[id] }
  end
  adopted_index_write(caller, kept, kept_commands)
  return open, nil, reaped, running_now
end

-- The list a caller that draws rows receives: path, line counts, and whether the file was created or
-- deleted. The same five names lua/core/tools.lua sends for a local command, and no text at all.
local function adopted_changes(watched, answer)
  if watched == nil or type(answer) ~= "table" or answer.error ~= nil then return nil end
  local files, refused = bash_changes.changed(watched)
  if (not files or #files == 0) and (not refused or #refused == 0) then return nil end
  local summary = {}
  for _, item in ipairs(files or {}) do
    local added, removed = changeset.line_delta(item.before_text or "", item.after_text or "")
    summary[#summary + 1] = { path = item.path, added = added, removed = removed,
      created = (item.before_text or "") == "", deleted = item.deleted == true }
  end
  for _, item in ipairs(refused or {}) do
    summary[#summary + 1] = { path = item.path, refused = tostring(item.why or "unreadable") }
  end
  answer.changes = summary
  return summary
end

-- THE LIMIT'S OWN WORDS (remote-waiting-costs-no-turns, item 4-C). The command ran for the hold and was then STOPPED,
-- so its effect is unknown: the refusal says so, names the adopted commands still running (op, command, age) and gives
-- the exact calls that wait for one or stop one. The output it printed before the stop travels too, bounded to its
-- last bytes: that is the evidence of what partly ran.
-- The first line of a command as it is kept or shown (remote-waiting-costs-no-turns, item 1): the redactor runs on the
-- whole first line BEFORE the cut, so a token is never half-kept, and the same function feeds the index and every emit.
local function persisted_command(text)
  local line = redact.text(tostring(text or ""):match("([^\n]*)") or "")
  if #line > 80 then line = line:sub(1, 80) .. "..." end
  return line
end

local REFUSAL_OUTPUT_BYTES = 1200
local function refusal_tail(text)
  if type(text) ~= "string" or #text <= REFUSAL_OUTPUT_BYTES then return text end
  return text:sub(-REFUSAL_OUTPUT_BYTES)
end
local function running_label(item, now)
  local command = type(item.command) == "string" and item.command ~= "" and persisted_command(item.command) or "command not recorded"
  local line = command:match("([^\n]*)") or command
  if #line > 80 then line = line:sub(1, 80) .. "..." end
  local age = math.max(0, math.floor(now - (tonumber(item.started) or now)))
  return tostring(item.op) .. " '" .. line .. "' (" .. tostring(age) .. " s)"
end
local function limit_note(why, running, ran_s)
  local now = tonumber(host.now and host.now() or 0) or 0
  table.sort(running, function(a, b) return (tonumber(a.started) or 0) < (tonumber(b.started) or 0) end)
  local labels, waits, cancels = {}, {}, {}
  for _, item in ipairs(running) do
    labels[#labels + 1] = running_label(item, now)
    waits[#waits + 1] = 'wait("' .. tostring(item.op) .. '")'
    cancels[#cancels + 1] = 'cancel("' .. tostring(item.op) .. '")'
  end
  local text = "this command ran " .. tostring(ran_s) .. " s on " .. nodeslib.node_name()
    .. " and was STOPPED at the long-command limit (" .. tostring(why.open) .. " of " .. tostring(why.limit)
    .. " running: " .. table.concat(labels, ", ") .. "); it may have had partial effects."
  if why.stopped == false then
    text = text .. " The stop was requested but not confirmed: check " .. tostring(why.operation_id) .. " by id first."
  end
  if #waits > 0 then
    text = text .. " Wait: " .. table.concat(waits, " or ") .. " / stop one: " .. table.concat(cancels, " or ")
  end
  return text .. ", then run it again."
end

local function adopt_bash(args, caller, author, request)
  local budget = math.max(1000, math.floor(tonumber(args.budget_ms) or 0))
  local command = type(args.command) == "string" and args.command or ""
  if command == "" then return { error = "command_required", effect = "none" } end
  -- THE FIELD'S RULE TRAVELS WITH THE FIELD (mission adoption-carries-every-field). Adoption is the one
  -- path that REWRITES a caller's field - timeout_seconds is clamped to this node's ceiling below - so a
  -- value the local call refuses has to be refused HERE, before the clamp turns it into a number the caller
  -- never asked for. Measured on bd37681f with budget_ms: `timeout_seconds = 0` ran under the 900 s ceiling
  -- where the same call without budget_ms answered invalid_timeout_seconds, and `stdin = 5` ran the command
  -- where it answered invalid_stdin. The rule itself is lua/core/tools.lua's field_refusal - the one `bash`
  -- and `operation start` ask too - so the adoption path cannot drift from them.
  local field_problem = toolslib.field_refusal(args)
  if field_problem then return field_problem end
  -- budget_ms is the caller's word about how long IT may wait, never a field of the operation tool:
  -- the command is started with what the caller asked for and nothing invented.
  -- The ceiling this node gives an adopted command, whatever the caller asked for, and the number the
  -- handle reports back: see MAX_ADOPTED_SECONDS.
  local asked_seconds = tonumber(args.timeout_seconds)
  local seconds = wa_adopted_ceiling_seconds()
  if asked_seconds and asked_seconds > 0 and asked_seconds < seconds then
    seconds = math.floor(asked_seconds)
  end
  -- REAPING RUNS BEFORE THE START (verification r2, MUST 2). Housekeeping about PREVIOUS adopted work
  -- must not depend on this call being adopted itself: a short command that fits the hold never reaches
  -- the pending boundary, and when the reap lived there a caller could leave overdue work running for as
  -- long as it only sent short commands. It reads and writes only this peer session's own record.
  local _, reap_problem, reaped = adopted_open(caller, author)
  if reap_problem ~= nil then
    return { error = "remote_adopted_unknown", effect = "none", detail = reap_problem,
      note = "this node could not read which of your adopted commands are still running there, so it did "
        .. "not start new work while it cannot account for the old; nothing was started" }
  end
  reaped = reaped or {}
  -- ADOPTION WRAPS THE CALL, IT DOES NOT RE-PICK ITS FIELDS (mission tool-args-honest-and-same-on-peers,
  -- item 3). This used to forward command, cwd and timeout_seconds only, so every other field of `bash` was
  -- dropped on the peer path while the same call ran with it here - the parity this mission exists to close.
  -- The set forwarded is now the operation start schema's own declared fields, so a field added to the tool
  -- later travels without anyone remembering to add it here; a field of `bash` that this node's start cannot
  -- carry is REFUSED BY NAME rather than run without it.
  local declared = toolslib.parameters("operation", "master")
  local properties = type(declared) == "table" and type(declared.properties) == "table" and declared.properties or {}
  local start = { action = "start", command = command, cwd = args.cwd, timeout_seconds = seconds,
    background = true }
  -- The directory's provenance, when this node resolved it itself (project_map / project_path, see
  -- wa_peer_dispatch) or an older caller stated its own name for it: lua/core/tools.lua launch_cwd reads it
  -- as the operation record's cwd_source, so the receipt says WHICH rule chose the directory.
  if type(args.cwd_source) == "string" and args.cwd_source ~= "" then start.cwd_source = args.cwd_source end
  for key, value in pairs(args) do
    -- cwd_project and cwd_source are the CALLER's word about where the call runs, read by wa_peer_dispatch
    -- below and never fields of the tool being run - cwd_source travels to start on its own line after the
    -- loop. Measured on 4b1b3d31a: without this, a peer bash carrying cwd_source was REFUSED as
    -- peer_bash_field_not_adoptable and ran nothing, which is how the old caller_session path died.
    if key ~= "budget_ms" and key ~= "command" and key ~= "cwd" and key ~= "timeout_seconds"
        and key ~= "cwd_source" and key ~= "cwd_project" then
      if properties[key] ~= nil then
        start[key] = value
      else
        -- AN UNKNOWN FIELD NAMES ITSELF, THE FIELDS THAT WOULD HAVE BEEN TAKEN, AND THE NEAREST ONE
        -- (refusals-that-help (k)). Measured: `tools.remote` bash with `time_seconds` was refused with 'a check
        -- on what the node applied did not hold: peer bash field not adoptable' and the fix 'read detail, then
        -- re-read the state' - naming neither the field nor the field the caller meant. The nearest name comes
        -- from the schema validator's own helper, so 'q' -> 'query' stays one rule (law 18).
        local list = {}
        for name in pairs(properties) do list[#list + 1] = tostring(name) end
        table.sort(list)
        -- FOUND THROUGH THE SHARED LOADER ONLY (law 18/19, post-landing read of cf870be7): this file used to
        -- `pcall(dofile, 'lua/core/json_contract.lua')`, a path relative to the process's cwd, and a node whose
        -- cwd is not the lua root lost `nearest` to the swallowed pcall. The answer is not a private loader
        -- here - a second answer to "how is a module loaded" - but the loader the rest of lua/core uses.
        local contract = reload.require('lua/core/json_contract.lua')
        local nearest = type(contract) == 'table' and type(contract.nearest_name) == 'function'
          and contract.nearest_name(tostring(key), properties) or nil
        -- ONE SENTENCE, IN ONE PLACE (post-landing read of q#92): the refusal used to say the same thing in
        -- `message`, `fix` and `note`, three times the bytes for one fact. The sentence lives in `fix`, which
        -- is the field a caller (and this tree's own refusal table) reads for what to do next.
        local sentence = 'unknown field ' .. tostring(key) .. '; accepted fields are '
          .. table.concat(list, ', ') .. (nearest and ('; nearest: ' .. tostring(nearest)) or '')
        return { error = 'peer_bash_field_not_adoptable', field = tostring(key), nearest = nearest,
          effect = 'none', carried = list, fix = sentence }
      end
    end
  end
  -- THE FILES THIS COMMAND CHANGES, ASKED FOR BY THE CALLER (mission run-images-two-node, item 5). A peer
  -- command is ADOPTED here - supervised as this node's own operation - so it never passes the bash branch
  -- of lua/core/tools.lua where a local command's change list is computed. A caller that draws rows
  -- (record_change, the same word a write or edit uses) asked for the list; the snapshot is taken around
  -- the operation exactly as lua/core/bash_changes.lua documents, and only the paths and their line counts
  -- travel back - never a file's text. A command that outlives this call's hold answers no list: the
  -- snapshot belongs to the window this call observed, and nothing is claimed about the rest.
  local watched = nil
  if type(request) == "table" and request.record_change == true then
    watched = bash_changes.before(args.cwd)
  end
  local started = wa_peer_dispatch("operation", start, caller, author)
  local id = type(started) == "table" and tostring(started.operation_id or "") or ""
  if id == "" then
    -- The start was refused (path guard, a bad timeout, capacity): answer it as it is. A refusal is
    -- never permission to run the command another way, and a handle that cannot settle is not invented.
    return started
  end
  local ctx = { user_id = author, node_id = nodeslib.node_name(), peer_call = true,
    session_id = adopt_session(caller) }
  -- AT LEAST ONE WAIT, ALWAYS (verification r2, MUST 1). With a small budget the old ceiling was 0, so
  -- the loop never ran and a command that had ALREADY FINISHED was reported pending - a short call turned
  -- into a handle for work that was over. The floor is one slice of at most a second, or the whole budget
  -- when it is smaller.
  local waited = 0
  local ceiling = math.max(0, budget - ADOPT_MARGIN_MS)
  local limit = math.max(math.min(1000, budget), ceiling)
  while waited < limit do
    local step = math.min(1000, limit - waited)
    local state = toolslib.dispatch(memory, "operation",
      { action = "await", id = id, wait_ms = step, tool = "operation" }, "master", ctx)
    waited = waited + step
    if type(state) ~= "table" then break end
    if state.settled == true or tostring(state.state or "") == "settled" then
      -- A command that fitted the budget answers its own result, and the reap this call performed (if any)
      -- still travels with it: the fact belongs to the CALL, not to the shape of its answer.
      -- A command that fitted the budget answers its own result, and the reap this call performed (if
      -- any) still travels with it: the fact belongs to the CALL, not to the shape of its answer.
      local settled_answer = adopted_result(id, author, caller, state)
      adopted_changes(watched, settled_answer)
      if #reaped > 0 then
        settled_answer.reaped = reaped
        settled_answer.reaped_note = "an earlier adopted command of yours outlived the ceiling this node "
          .. "gave it and was stopped on this call: " .. table.concat(reaped, ", ")
      end
      return settled_answer
    end
    if state.error ~= nil then break end
  end
  -- EVERY STATUS READ HERE IS A LOOK, NOT A WAIT (wait_ms = 0): since 4e9d31da0 (28/11) a status of a running
  -- operation waits on the owner's budget by default - right for a model's look, wrong for this loop, which
  -- paces itself and must hand back a handle at the caller's budget_ms (scripts/test-remote-call-bound.lua).
  -- THE LAST WORD IS A STATUS READ, never an assumption: a command that settled while this call looked
  -- (or before it asked) answers its own result, exactly as the synchronous path did. Only a command that
  -- is STILL RUNNING is adopted below.
  local final = toolslib.dispatch(memory, "operation", { action = "status", id = id, wait_ms = 0 }, "master", ctx)
  if type(final) == "table" and (final.settled == true or tostring(final.state or "") == "settled") then
    local final_answer = adopted_result(id, author, caller, final)
    adopted_changes(watched, final_answer)
    if #reaped > 0 then
      final_answer.reaped = reaped
      final_answer.reaped_note = "an earlier adopted command of yours outlived the ceiling this node gave "
        .. "it and was stopped on this call: " .. table.concat(reaped, ", ")
    end
    return final_answer
  end
  -- ADOPTION HAPPENS HERE, AND ONLY HERE (review r2, MUST 1): a command that answered its own result above
  -- never reaches this line, so a short call is never adopted, holds no adopted slot and can never be
  -- refused by the adopted limit. The limit and the record apply to the call that OUTLIVED the hold.
  local open, list_problem, _, running_now = adopted_open(caller, author)
  -- A REFUSAL MUST NOT LEAVE WORK RUNNING (verification r2, MUST 1). The command has already started by
  -- the time these two refusals can fire, so each of them STOPS what it refuses - otherwise a refused
  -- call silently kept a slot and made the next short command fail with the same refusal (measured: one
  -- adopted command, a second refused, and every later call refused with open=2).
  local function stop_started(why)
    -- OBSERVED, NEVER ASSUMED (review r3, small item): the peer's cancel is a REQUEST - it sets the flag
    -- and answers a snapshot that still says running - so answering stopped=true unobserved would be the
    -- same lie MUST 1 removed from the caller's cancel. Bounded: five calls with a doubling backoff.
    toolslib.dispatch(memory, "operation", { action = "cancel", id = id }, "master", ctx)
    local pause = 200
    local seen = "running"
    for _ = 1, 5 do
      local state = toolslib.dispatch(memory, "operation", { action = "status", id = id, wait_ms = 0 }, "master", ctx)
      if type(state) == "table" then
        seen = tostring(state.state or "running")
        if state.settled == true or seen == "cancelled" or state.cancelled == true then
          why.stopped = true
          why.state = seen
          return why
        end
      end
      if host.sleep then host.sleep(pause) end
      pause = math.min(pause * 2, 800)
    end
    -- It would not stop: say so, name what was seen, and let the caller act on the id.
    why.stopped = false
    why.cancel_requested = true
    why.state = seen
    why.note = tostring(why.note or "") .. " The stop was REQUESTED but not observed: the operation may "
      .. "still be running as " .. id .. " - check it, then cancel it by that id."
    return why
  end
  if open == nil then
    return stop_started({ error = "remote_adopted_unknown", effect = "none", detail = list_problem,
      operation_id = id,
      note = "the command outlived the hold but this node could not read which of your operations are "
        .. "running there, so it did not adopt the handle: the command was stopped (operation " .. id
        .. ") rather than left running unsupervised. Nothing is re-run by this answer." })
  end
  if open >= MAX_ADOPTED_OPEN then
    -- The command ran for the hold and is stopped here. Its effect is UNKNOWN, never "none": it ran.
    local why = stop_started({ error = "remote_adopted_limit", effect = "unknown", open = open,
      limit = MAX_ADOPTED_OPEN, operation_id = id, node = nodeslib.node_name() })
    local output = adopted_result(id, author, caller, nil)
    why.stdout = refusal_tail(output.stdout)
    why.stderr = refusal_tail(output.stderr)
    why.ran_s = math.floor(waited / 1000)
    -- ONE FIELD (remote-waiting-costs-no-turns, item 2): `fix` is the field the refusal contract renders (refusal.lua
    -- M.finalize keeps it, and the fix chain reads fields.fix before anything else). `note` was the same sentence again,
    -- beside the output, so it is dropped here, with the stop sentence stop_started may have left in it.
    why.note = nil
    why.fix = limit_note(why, running_now, why.ran_s)
    return why
  end
  local adoption_index = adopted_index_read(caller) or {}
  adoption_index[id] = tonumber(host.now and host.now() or 0) or 0
  local adoption_commands = adopted_commands_read(caller)
  adoption_commands[id] = persisted_command(command)
  adopted_index_write(caller, adoption_index, adoption_commands)
  local answer = { state = "pending", op = id, operation_id = id, node = nodeslib.node_name(), tool = "bash",
    waited_s = math.floor(waited / 1000), adopted = true, timeout_seconds = seconds,
    -- Inside a script this handle is resumed with wait(op); a model that called `remote` directly has no
    -- wait(), so the note names the call it CAN make (review r1, SHOULD "outside code mode"), with the
    -- real slice the operation tool accepts - never a parameter that does not exist.
    note = "the command outlived the relay hold and is still running on that node as operation "
      .. id .. ". In a script, wait(op) resumes it and cancel(op) stops it; outside code mode, call "
      .. 'tools.remote({node:"' .. nodeslib.node_name() .. '", capability:"operation", action:"wait", id:"'
      .. id .. '", wait_ms:' .. tostring(nodeslib.OPERATION_AWAIT_MAX_MS) .. "}) to read its state "
      .. "without holding the relay open, or "
      .. 'action:"cancel" with the same id to stop it. Nothing was re-run.' }
  if #reaped > 0 then
    answer.reaped = reaped
    answer.reaped_note = "an earlier adopted command of yours outlived the ceiling this node gave it and "
      .. "was stopped on this call: " .. table.concat(reaped, ", ")
  end
  return answer
end

-- `request` is the decoded signed body of a peer call, so the capability can see the two fields the
-- caller's own process stamped there (read_pages, record_change, M.remote_call) without any of them
-- reaching `args`, which is what the model wrote.
local function node_capability(capability, args, caller, request)
  args = args or {}
  local author = nodeslib.author_of(caller)
  if not author then return { error = "forbidden_role" } end
  if capability == "set_role" then
    if not enrollment.managed() then return { error = "not_managed" } end
    return enrollment.set_role(args.role)
  elseif capability == "stt" then
    -- Queue phase 2 on `stt.requests` (docs/QUEUE.md "Phase 2"): the worker node's call on the
    -- producer's queue. The handler is Rust (`rust/wa-kernel-runtime/src/stt_node.rs`); it re-checks
    -- the envelope's target, caller, timestamp and rid before it touches the queue, and answers with
    -- the library's own bodies and fixed refusals. The signature was checked above, over the body
    -- that carries this envelope, so a caller cannot claim to be a node it is not.
    if type(host.stt_call) ~= "function" then return { error = "stt_unavailable" } end
    local ran, raw = pcall(host.stt_call, json.encode(args), tostring(caller.node_id or ""))
    if not ran then return { error = "stt_call_failed", detail = tostring(raw) } end
    local decoded, answer = pcall(json.decode, raw or "")
    if not decoded or type(answer) ~= "table" then return { error = "stt_answer_unreadable" } end
    return answer
  elseif capability == "session_start" or capability == "session_watch" then
    -- Start a session here for a master on another node, and follow it read-only
    -- (lua/core/session_watch.lua, docs/SESSION-WATCH.md). The module decides the authority as well as
    -- the work: both actions refuse a caller whose role is not master, so this branch adds no
    -- reach of its own to the gate above it. `start` returns the session id before the run begins;
    -- `watch` is a projection over the ledger and is the reason this pair has two names.
    return dofile("lua/core/session_watch.lua").serve(
      capability == "session_start" and "start" or "watch", args, caller)
  elseif capability == "update" then
    -- A master asks this node to update itself (lua/core/remote_update.lua, docs/REMOTE-UPDATE.md).
    -- Measured 2026-11-10: no install could cross a node boundary, because every remote door was a
    -- shell and a relayed shell carries `WASM_AGENT_PROVENANCE=child`, which the sentinel refuses. This
    -- branch is not a shell: it runs in this node's own process (so the peer's installer sees the
    -- peer's own provenance), and the module refuses any caller the binding or the roster does not
    -- name as a master. It still installs nothing itself - it writes the request this node's own
    -- `/update` writes, and this node's Sentinel performs it under its existing rules.
    return dofile("lua/core/remote_update.lua").serve(args, caller)
  elseif capability == "services" then
    -- This node's service components, from a master that is not sitting at it (11/11). The verbs are
    -- the ones `wa services` runs locally (`lua/core/services_cli.lua` is only the printing), so a
    -- coordinator and an operator on the machine cannot disagree about what a verb means. The gate
    -- above already refused a caller `author_of` does not name as master; `services.control` refuses a
    -- guest, an admin without master and a child agent again, in its own words.
    return dofile("lua/core/services.lua").control(args,
      { role = "master", user_id = tostring(author), session_id = caller and caller.session_id })
  elseif capability == "federation" then
    -- Connector federation (lua/core/federation.lua): a master peer lists and runs this node's connector
    -- tools here, under this node's own guards. The dispatch is the same one the fallthrough below uses.
    return dofile("lua/core/federation.lua").serve(args, caller, function(name, tool_args)
      return toolslib.dispatch(memory, name, tool_args, users.normalize(caller.role),
        { user_id = author, node_id = nodeslib.node_name(), peer_call = true })
    end)
  elseif capability == "batch" then
    -- Up to eight reads in one signed round trip (29/10, tools.lua remote calls). Read-only here too,
    -- whatever the caller checked: each entry is the same node_capability call a single one would be.
    local calls = type(args.calls) == "table" and args.calls or {}
    if #calls < 1 or #calls > 8 then return { error = "remote_calls_1_to_8" } end
    for index, entry in ipairs(calls) do
      local name = type(entry) == "table" and entry.capability
      if type(name) ~= "string" or name == "batch" or name == "remote" then return { error = "remote_calls_entry_invalid", index = index } end
      local fenced = toolslib.remote_read_refusal(name, entry.args)
      if fenced then fenced.index = index; return fenced end
    end
    local results = {}
    for index, entry in ipairs(calls) do
      local ran, value = pcall(node_capability, entry.capability, type(entry.args) == "table" and entry.args or {}, caller)
      results[index] = ran and value or { error = tostring(value) }
    end
    return { batch = 1, results = results }
  elseif capability == "access" then
    -- Same-rank access handoff (see lua/core/access.lua). Definitions and approved tiers travel;
    -- credential values never do, and a guest is refused on both ends.
    return dofile("lua/core/access.lua").call(args, caller)
  elseif capability == "turns" then
    -- This node's `<turn>` notes, for a master's turn feed (`lua/core/turnfeed.lua`, docs/TURNS.md).
    -- The peer answers its OWN notes - parsed here, grouped nowhere and redacted before they leave - so
    -- a master receives the model's words about the harness with third-party text stripped, never a
    -- transcript. A read in every sense: the ledger is opened for SELECT and nothing is written.
    return dofile("lua/core/turnfeed.lua").serve(args)
  elseif capability == "fetch_chunk" then
    -- One branch per capability (scripts/test-node-dispatch-wiring.lua reads each name's own return).
    return dofile("lua/core/remote_transfer.lua").serve_fetch(args)
  elseif capability == "put_chunk" then
    -- ONE transfer between nodes (lua/core/remote_transfer.lua, mission files-move-between-nodes):
    -- one PIECE per signed call. `fetch_chunk` reads from this node and `put_chunk` writes to it, and
    -- each runs the guard of the tool it stands for - secret_guard's `read` and `write` names, the
    -- same check `tools.dispatch` runs for those tools - so a transfer can reach nothing a read or a
    -- write could not. The pieces are graded by the mesh as `read` and as `control` (MESH_VERBS), the
    -- size and piece ceilings are THIS node's policy, and the file only appears after this node
    -- recomputes its whole sha256 and renames it (host.rename_file refuses an existing target).
    return dofile("lua/core/remote_transfer.lua").serve_put(args)
  elseif capability == "capabilities" then
    -- What THIS node accepts for the role the verified caller holds (item 7 of the node-ops round):
    -- a peer reported capabilities = [] to every caller because the field was never filled. The work
    -- is wa_node_capabilities below, exposed so a test can drive it without a signed wire call.
    return wa_node_capabilities(users.normalize(caller.role))
  elseif capability == "status" then
    if args.serving_identity_only then
      local identity,problem=provider.serving_identity(args.model,args.provider)
      return {serving_identity=identity,error=problem}
    end
    if args.serving_identity then return {serving=provider.serving_status(args.serving_identity)} end
    if enrollment.managed() then
      local result=enrollment.status()
      result.serving=provider.serving(args.model)
      return result
    end
    local result=json.decode(wa_model("", ""))
    result.serving=provider.serving(args.model)
    return result
  elseif capability == "set_provider" then
    local ok, problem = provider.with_session(args.session_id, function() return provider.set_provider(args.id or "", args.revision) end)
    if not ok then return {error=problem} end
    return json.decode(wa_model("", ""))
  elseif capability == "set_model" then
    local ok, problem = provider.with_session(args.session_id, function() return provider.set_model(args.name or "", args.revision) end)
    if not ok then return {error=problem} end
    return json.decode(wa_model("", ""))
  elseif capability == "set_model_less" then
    -- A declared fact, not an inference from a missing key (docs/MODEL-LESS.md). Reachable from
    -- another node through `nodeslib.remote_call`, which is how a coordinator declares a node it
    -- cannot shell into - the node keeps its own decision, and no key is read, moved or printed.
    local result = provider.set_model_less(args.on, args.revision)
    if not result or not result.ok then return {error=(result and result.error) or "model_less_refused"} end
    return json.decode(wa_model("", ""))
  elseif capability == "chat" then
    local bot, agent_problem = node_agent(caller)
    if not bot then return { error = agent_problem } end
    local ok, reply = pcall(bot.run, bot, args.text or "")
    if not ok then return { error = tostring(reply) } end
    return { reply = reply }
  elseif capability == "subagent" then
    -- Peer ownership comes from the verified identity. A request cannot forge
    -- a local account, become another dispatcher, or change node policy.
    local allowed = { start=true, list=true, lookup_session=true, profiles=true, status=true, result=true,
      await=true, cancel=true, message=true, steer=true, steering_status=true, session=true, events=true, capacity=true,
      -- "did you admit a run for this key?" - what a coordinator needs before it may retry a
      -- delivery whose answer it never received.
      resolve=true }
    if not allowed[args.action or "list"] then return { error="forbidden_peer_action" } end
    return dofile("lua/core/subagent.lua").control(args, {
      user_id=author, role=users.normalize(caller.role), node_id=nodeslib.node_name(),
      session_id=tostring(args.parent_session_id or ""), remote=true,
      placement=args.placement,
    })
  end
  return wa_peer_dispatch(capability, args, caller, author, request)
end

-- A peer acts in ITS OWN peer-session scope (session isolation, finding 3).
--
-- This dispatch used to carry no session at all: so every operation, memory write and workspace a peer
-- asked for on this node was recorded with no session, and - once surfaces are owned by a session -
-- belonged to nobody in particular. The peer's scope is derived from the VERIFIED caller, never from the
-- request: a peer that names a session_id here cannot adopt another conversation on this node, which is
-- exactly the leak the finding measured. One thread per peer is by design and stays so.
--
-- It is a NAMED function so it can be tested at all (item 11, round 2): a peer call needs a signed
-- caller on the mesh, and nothing on this node fabricates one, so the branch nothing exercised was the
-- branch everything rests on. Called with a caller table (node_id, role) it is the same code a verified
-- peer reaches; `from` and the signature are checked by `wa_verify_peer` above it, never here.
function wa_peer_dispatch(capability, args, caller, author, request)
  args = args or {}
  caller = caller or {}
  local peer_session = "peer:" .. tostring(caller.node_id or "unknown")
  -- Node scope over the mesh is not ours to give: it is this node's policy's (a grant that names the peer),
  -- and no such grant surface exists yet - so a peer asking for one is refused by name rather than served,
  -- which is the honest answer while the grant does not exist.
  if type(args) == "table" and args.scope == "node" then
    return { error = "peer_node_scope_not_granted", effect = "none", caller = tostring(caller.node_id or ""),
      note = "a node-wide scope over the mesh needs this node's explicit grant to that peer; none is configured, so the request is refused rather than served" }
  end
  -- A peer that named a budget asked for its work to be ADOPTED rather than killed
  -- (change/remote-pending, item 1). The budget travels in the signed body, so it is the caller's own
  -- word and nothing on the path can raise it. Only bash needs it: operation start answers a receipt
  -- at once, and a batch is read-only on the wire. This sits in THIS function - the one seam both the
  -- relay's own dispatch (node_capability's fallthrough) and a test can reach - so what is checked is
  -- what runs.
  -- WHERE THIS CALL RUNS ON THIS NODE (mission remote-bash-runs-in-the-project, points 2 and 4).
  -- cwd_project is the directory the CALLER means, and it is a path on the caller's machine: it is not a
  -- directory HERE just because it is one there. An explicit cwd is the caller's own answer and is used as
  -- given; otherwise the one resolver decides against this node's own disk - this node's mapping of that
  -- project, the same path when it exists here, else this node's own default directory - with effective_cwd
  -- and cwd_source saying which answered, and cwd_note naming both fixes when neither did.
  -- It sits above the adoption branch because adoption forwards this call to operation start, and a caller's
  -- project field is not a field of that tool.
  local cwd_note
  if CWD_PROJECT_CAPABILITIES[capability] and type(args) == "table"
      and type(args.cwd_project) == "string" and args.cwd_project ~= "" then
    local wanted = args.cwd_project
    local copy = {}
    for key, value in pairs(args) do if key ~= "cwd_project" then copy[key] = value end end
    args = copy
    if args.cwd == nil or args.cwd == "" then
      local resolved = project_map.resolve(wanted) or {}
      if type(resolved.cwd) == "string" and resolved.cwd ~= "" then
        args.cwd, args.cwd_source = resolved.cwd, resolved.source
      else
        -- NOTHING IS INVENTED AND NOTHING IS SILENT: the call runs in this node's own directory, which is
        -- what a peer without the project has, and the answer says so and names the two ways to fix it. A
        -- refusal here would refuse every remote command sent from inside a project - including the ones
        -- that have nothing to do with a project - and point 2 of the brief asks for this node's default.
        cwd_note = { note = resolved.note or project_map.note(wanted), fix = project_map.fix(wanted) }
      end
    end
  end
  -- Every answer this function produces passes here, so the note cannot be lost on one shape (a settled
  -- command, an adopted handle, an operation receipt) and appear on another.
  local function answered(value)
    if cwd_note and type(value) == "table" and value.error == nil then
      -- The sentence names the directory itself, so no field echoes it: a key that only half the shapes
      -- carry (a command answer is slimmed, an operation receipt is not) would read as "unknown" on the
      -- other half, and unknown is not empty.
      value.cwd_note = cwd_note.note
      if value.fix == nil then value.fix = cwd_note.fix end
    end
    return value
  end
  if capability == "bash" and type(args) == "table" and tonumber(args.budget_ms) then
    return answered(adopt_bash(args, caller, author, request))
  end
  -- The caller's role, not a hard-coded one: `verify_peer` proved it is a master, and passing
  -- the proof through means a future caller that is not a master cannot inherit these tools by
  -- accident - it would have to be granted, not merely un-refused.
  return answered(toolslib.dispatch(memory, capability, args, users.normalize(caller.role), {
    user_id = author,
    node_id = nodeslib.node_name(),
    peer_call = true,
    session_id = peer_session,
    -- What the CALLER's own process stated about this session, read from the signed body (M.remote_call)
    -- and never from `args`: the page of a file that session was served on THIS node (`read_pages`),
    -- and whether it wants the before/after text back so the change can be recorded in its own session
    -- (`record_change`). Both are the caller's word about itself - the only place that word can come
    -- from, since a peer cannot say what someone else's session was shown.
    read_pages = type(request) == "table" and request.read_pages or nil,
    record_change = type(request) == "table" and request.record_change == true or nil,
  }))
end

-- A verified call's answer is signed by this node over the caller's request signature and the reply
-- bytes, so the relay (or anything on a plain-HTTP hop) cannot hand the caller a forged result - and a
-- forged result in a master's context is a prompt it would act on.
local function signed_reply(signature, ts, out)
  local _, reply_sig = nodeslib.sign_action("reply", math.floor(tonumber(ts) or 0), tostring(signature or "") .. "\n" .. out)
  return json.encode({ reply = out, reply_sig = reply_sig or "" })
end

-- The mesh's admission of a peer call (docs/MESH.md sections 2, 7 and 9 item 2).
--
-- A managed guest admits an inbound peer call by a list of capability *names* (`allowed`, in
-- `wa_node_call` below), because a name list is all it ever had. A call the mesh's own mount already
-- authorized is a different kind of call: a verified fleet roster and a verified roster+grant decision
-- exist for it, and the mesh grades that decision by one of three verbs (`read`, `control`, `call`) -
-- so it is admitted by the verb that was decided on, not by the legacy list.
--
-- The proof is an attestation signed with *this* node's key: `rust/wa-mesh`'s mount holds the same
-- identity and signs only after `authorize()` returned allow (`docs/MESH.md` section 8.1 names this
-- seam). That is what keeps the widening to a roster decision:
--   * a remote caller cannot mint one - it holds its own key, and `from` has to be *this* node;
--   * a local process cannot mint one without the node key, which is the identity every other peer
--     check already rests on;
--   * it is bound to one caller, one verb, one capability name and the caller's own request signature,
--     so it cannot be replayed onto a different request or a different capability;
--   * it is fresh for `ATTESTATION_SECONDS` (shorter than the 120 s a peer request may live, because
--     it is minted for one loopback hop and spent at once) and it is spent at most once.
-- Without one the legacy list is the whole rule, unchanged.
local MESH_VERBS = {
  read = { read = true, ls = true, grep = true, sessions = true, session = true,
    search_messages = true, recall = true, status = true, health = true, turns = true,
    -- A transfer's reading half is a read with a byte offset, and nothing else: it is graded where
    -- `read` is, so a read-only grant covers it and a control grant is not needed to take a file.
    fetch_chunk = true },
  control = { bash = true, write = true, edit = true, shell = true, chat = true, client = true,
    -- The writing half of a transfer is a write, graded with it.
    put_chunk = true,
    set_role = true, set_model = true, set_model_less = true, set_provider = true, subagent = true, spell_save = true,
    spell_run = true, access = true, services = true },
}

-- The verb the mesh grades a capability with. Anything unlisted is `call`, which the mesh's own rules
-- treat as needing the strongest grant, so a capability nobody classified is never admitted by a
-- weaker attestation (docs/MESH.md section 2, `Verb::from_capability`).
local function mesh_verb(capability)
  if MESH_VERBS.read[capability] then return "read" end
  if MESH_VERBS.control[capability] then return "control" end
  return "call"
end

-- How long an attestation may be spent. Shorter than the 120 s a peer request may live, because this
-- proof is minted for one loopback hop and used immediately; `rust/wa-mesh/src/attest.rs` names the
-- same bound (`TTL_SECONDS`) and `scripts/test-mesh-trust.lua` measures both ends of it.
local ATTESTATION_SECONDS = 60

-- The one-shot admission this node's own mount handed over immediately before this call
-- (`binding.lua`'s `wa_mesh_admit`, called by `serve.rs` and by `binding.lua`'s own relay runtime).
-- It is a global there on purpose (`dofile` re-executes a module in this tree), so it is read from the
-- same place; absent, old, or about another caller and no attested basis exists at all. The name is
-- `binding.lua`'s; if that ever changes this answers nothing and today's admission runs - the
-- fail-closed direction.
local MESH_ADMISSION = "_WA_MESH_ADMISSION"
local function mesh_pending()
  local admission = rawget(_G, MESH_ADMISSION)
  if type(admission) ~= "table" then return nil end
  local at = tonumber(admission.at) or 0
  if at == 0 or host.now() - at > 60 then return nil end
  return admission
end

-- Does `attestation` prove that this node's mesh mount admitted **this exact call**, and what may the
-- caller run as if it does? Answers the caller to execute it as, or nil and one word for the log.
--
-- The question is deliberately narrow, and every part of it is required (docs/MESH.md §9 item 2):
--   * the attestation is signed with *this* node's key over `mesh-allow|<this node>|<ts>|sha256(...)`
--     - the same shape every other peer signature uses - and the mount signs it only after the
--     roster's `authorize()` returned allow for this caller, this capability and this verb;
--   * it names this caller, the verb this capability is graded with, the capability and the caller's
--     own request signature, so it cannot be moved to another request, capability, verb or caller;
--   * it is fresh within `ATTESTATION_SECONDS` and spent at most once;
--   * the admission this node's own mount set for this call names the same caller, key and capability.
-- That last half is what says the loopback hop is executing *this* call; without it an attestation
-- would be a standing permission rather than a proof about one request.
--
-- When any of it fails, nothing widens: `verify_peer` falls back to `nodeslib.verify_caller` (the
-- operator pins, the enrollment, the rendezvous) and refuses `unknown_caller` exactly as before.
local function mesh_caller(attestation, from, public_key, capability, signature)
  if type(attestation) ~= "table" then return nil, "no_attestation" end
  if type(from) ~= "string" or from == "" then return nil, "attestation_caller_mismatch" end
  if attestation.caller ~= from then return nil, "attestation_caller_mismatch" end
  local verb = mesh_verb(capability)
  if attestation.capability ~= capability then return nil, "attestation_capability_mismatch" end
  if attestation.verb ~= verb then return nil, "attestation_verb_mismatch" end
  local stamp = math.floor(tonumber(attestation.ts) or 0)
  if stamp == 0 or math.abs(host.now() - stamp) > ATTESTATION_SECONDS then return nil, "attestation_stale" end
  local identity = nodeslib.identity() or {}
  if not identity.public_key or identity.public_key == "" then return nil, "no_identity" end
  local material = table.concat({ from, verb, capability, tostring(signature or "") }, "|")
  if not signature_matches(identity.public_key, "mesh-allow", identity.node_id, stamp, material, attestation.signature) then
    return nil, "attestation_bad_signature"
  end
  local admission = mesh_pending()
  if not admission then return nil, "no_mesh_admission" end
  if admission.node_id ~= from or admission.public_key ~= public_key then return nil, "attestation_admission_mismatch" end
  if admission.capability ~= nil and admission.capability ~= "" and admission.capability ~= capability then
    return nil, "attestation_capability_mismatch"
  end
  -- Single use, one attestation per request. It is already bound to the request signature; this is the
  -- second lock, in the same ledger every peer request is recorded in, so the *same* attestation
  -- cannot be presented twice even if the receiver's replay window has moved on.
  if nodeslib.seen_before("mesh-allow|" .. tostring(attestation.signature or "")) then
    return nil, "attestation_replayed"
  end
  return {
    node_id = from,
    public_key = public_key,
    -- The roster decided who may call and how far; `master` is the fleet's word for a caller an
    -- attested admission may run as, which is the same answer `binding.lua`'s `M.authorize` gives for
    -- the same decision (`MESH.md` §7). It is not a rendezvous role and grants nothing on its own.
    role = "master",
    name = (type(admission.name) == "string" and admission.name ~= "" and admission.name) or from,
    level = tonumber(admission.level),
    mesh = "roster",
    capability = capability,
    verb = verb,
  }
end

-- The capability names a managed node admits from a peer, and the only place that list exists.
--
-- It is a module-level table rather than a local inside `wa_node_call` for one measured reason: a name
-- in this list is a promise that the dispatch serves it, and on 2026-11-10 the `update` branch was
-- added without its `return` - the module's own tests passed and the capability was dead on the wire,
-- because nothing compared the list with the dispatch. `scripts/test-node-dispatch-wiring.lua` now
-- reads this table and the `node_capability` branches in one audit, so a name here without a branch
-- that returns (or a real tool behind the fallthrough) fails the fast path.
local MANAGED_CAPABILITIES = { status=true, set_role=true, read=true, write=true, edit=true,
  ls=true, grep=true, bash=true, shell=true, client=true,
  -- The one WhatsApp surface (#118, 11/11). The account lives on the one node that runs wa-whatsapp,
  -- and a master must be able to ask it from anywhere - that is what "one surface on every node" means:
  -- the master's own `mcp_whatsapp_*` tool asks this node, which is where the account is. All nine verbs
  -- are admitted, reads and effects alike (operator decision, 11/11: a master uses every tool from any
  -- node): the effect runs HERE, under this node's own `whatsapp.send` policy (rate limit, daily cap,
  -- audit), `send` is queued on this node's durable queue where this node's worker settles it, and the
  -- answer - or this node's refusal - travels back unchanged. Unclassified in MESH_VERBS on purpose:
  -- they are graded `call`, the strongest grant, which is the right price for sending a message.
  mcp_whatsapp_contacts=true, mcp_whatsapp_search=true, mcp_whatsapp_read=true,
  mcp_whatsapp_reactions=true, mcp_whatsapp_media=true, mcp_whatsapp_download=true,
  mcp_whatsapp_backfill=true, mcp_whatsapp_send=true, mcp_whatsapp_send_status=true,
  -- The operator's approval gate (docs/APPROVE.md): `/approve on|off|list|review|send|edit|reject` from
  -- any node is a call to THIS verb on the account node, because the gate lives where the send lands.
  -- It was never listed here, so every such call from another node was `capability_not_granted` -
  -- measured 17/11 from work: `/approve on` changed nothing, the CLI misread the refusal as success and
  -- said "approval is ON", and a send it was supposed to hold went out. Masters only, like every verb
  -- of this list (`node_capability` refuses a caller `author_of` does not name as master).
  mcp_whatsapp_approve=true,
  -- Connector federation (lua/core/federation.lua): a master uses every peer's connectors as its
  -- own, run where they live. The handler itself refuses any caller whose role is not master, so
  -- admitting the capability admits masters only - and each tool still runs under the peer's own
  -- guards, approvals and refusals.
  federation=true,
  -- Starting and following a session (lua/core/session_watch.lua, docs/SESSION-WATCH.md). A master
  -- starts a run on a peer and keeps its id; the follow half is read-only, and both handlers
  -- refuse a caller whose role is not master. Two names, not one, because the split is the
  -- authority: watching a session is a read and starting one is control, and a single name would
  -- be graded by one verb for both.
  session_start=true, session_watch=true,
  -- Updating this node from distance (lua/core/remote_update.lua). The handler refuses every
  -- caller `author_of` does not name as a master, so admitting the name admits masters only - a
  -- guest is refused twice (here and in the module). Unclassified in MESH_VERBS on purpose: a
  -- roster attestation grades it `call`, the strongest grant, which is the right price for
  -- installing a runtime rather than inheriting `control`'s price for a shell.
  update=true,
  -- `operation`, restored 2026-11-10. Measured cause of its loss: this list never named it (it
  -- was created whole in 6342ce8b, 2026-09-20, and `operation` has not been in it since); the
  -- call that worked on 2026-11-04 reached an *unbound* node, where `enrollment.managed()` was
  -- false and this list did not run at all. Binding the node switched the gate on and the call
  -- became `capability_not_granted`. The `operation` tool is master-only in dispatch
  -- (`lua/core/tools.lua`, `forbidden_for_role`), so admitting the name admits masters only.
  -- What this node accepts for the asking caller (item 7 of the node-ops round). A READ: it runs the
  -- same catalogue the node's own gate answers from, admits no call, and is the answer `tools.nodes`
  -- asks a peer for - without it every peer reported capabilities = [] whatever it could do.
  capabilities=true,
  operation=true,
  -- The two halves of ONE transfer between nodes (lua/core/remote_transfer.lua, mission
  -- files-move-between-nodes): `fetch_chunk` serves a bounded piece of a path this node holds and
  -- `put_chunk` receives one. `fetch_chunk` is graded `read` and `put_chunk` `control` in MESH_VERBS,
  -- and each runs the same guard the read/write tool runs, so admitting these names admits nothing a
  -- read or a write on this node does not already allow. Masters only, like every name above.
  fetch_chunk=true, put_chunk=true,
  -- The speech queue's worker path (docs/QUEUE.md "Phase 2"). An enrolled worker may take,
  -- heartbeat and settle a job; it cannot enqueue, requeue or read another job's audio.
  stt=true,
  -- The service components of this node, from a master that is not sitting at it (11/11): the same
  -- verbs `wa services` runs locally, for a coordinator that must stop a misbehaving component on a
  -- managed node without a turn there. Admitting the name admits masters only - `node_capability`
  -- refused a caller `author_of` does not name as master before the branch runs, and
  -- `services.control` refuses a guest/child again on its own. Graded `control` in MESH_VERBS because
  -- stopping a service is the same authority as a shell on this node, not a read.
  services=true,
  -- The turn feed (lua/core/turnfeed.lua, docs/TURNS.md): a master's `wa turns` collects every peer's
  -- own `<turn>` notes, so the queue is the fleet's rather than the stopping-point's. Read-only by
  -- construction - the handler opens the ledger for SELECT, redacts before answering and writes
  -- nothing here - which is why it is graded `read` in MESH_VERBS rather than `control`.
  turns=true }

-- What this node accepts, for one role, as data - the answer `nodes` asks a peer for and the peer's
-- own gate gives (item 7 of the node-ops round).
--
-- It is DERIVED, never a second list: the tool catalogue this node would show that role, plus the peer
-- surface `wa_node_call` dispatches. Two different questions, and a caller asking what it may do here
-- needs both. A guest is answered with what a guest would actually be admitted, so the answer cannot
-- promise more than the next call would get.
function wa_node_capabilities(role)
  role = role or "guest"
  local accepted, seen = {}, {}
  for _, item in ipairs(toolslib.catalog(role)) do
    local tool = type(item) == "table" and item["function"] and item["function"].name or item
    if type(tool) == "string" and tool ~= "remote" and tool ~= "capabilities" and not seen[tool] then
      seen[tool] = true
      accepted[#accepted + 1] = tool
    end
  end
  -- The peer surface is admitted by `author_of`, which refuses every caller that is not a master
  -- (nodeslib.author_of, above wa_node_call). Adding those names for a guest would answer with
  -- capabilities the very next call would refuse - the failure this item exists to end, in the other
  -- direction. So a guest is answered with its own catalogue and told why the rest is missing.
  local peer_surface = (role == "master" or role == "admin")
  if peer_surface then
    for name in pairs(MANAGED_CAPABILITIES) do
      if not seen[name] then seen[name] = true accepted[#accepted + 1] = name end
    end
  end
  table.sort(accepted)
  return { ok = true, node_id = (nodeslib.identity() or {}).node_id, node_name = nodeslib.node_name(),
    role = role, capabilities = accepted, peer_surface = peer_surface,
    basis = "this node's own gate, for the role the caller holds",
    note = "Accepted, not guaranteed: each call is admitted again when it arrives, against the binding, the roster and the policy in force then." }
end

-- The list as data, for the wiring guard: it asks this node's own gate what it admits instead of
-- keeping a copy that could drift. Sorted, so a failure names the same capability on every run.
function wa_managed_capabilities()
  local names = {}
  for name in pairs(MANAGED_CAPABILITIES) do names[#names + 1] = name end
  table.sort(names)
  return names
end

function wa_node_call(payload, from, public_key, ts, signature, mesh)
  local ok, request = pcall(json.decode, payload)
  if not ok or type(request) ~= "table" then return json.encode({ error = "bad_request" }) end
  local capability = request.capability or ""
  if capability == "" then return json.encode({ error = "bad_request" }) end
  if capability == "remote" then return json.encode({ error = "remote_cannot_recurse" }) end
  -- The roster's basis for this call. Resolved before the caller's own signature is verified only
  -- because the attestation binds that signature: `verify_peer` checks the signature first and refuses
  -- anything whose attestation does not name the caller that signature proved.
  local attested, mesh_problem = mesh_caller(mesh, from, public_key, capability, signature)
  local caller, problem = verify_peer(from, public_key, ts, signature, "call", payload, attested)
  if problem then return json.encode({ error = problem }) end
  -- The signed body names its target for every capability, so a relay that re-addresses a valid call
  -- (a master's `bash` meant for node A, delivered to node B) is refused here.
  if request.to_node_id ~= (nodeslib.identity() or {}).node_id then
    return json.encode({error="wrong_target"})
  end
  local function answer(value) return signed_reply(signature, ts, json.encode(value)) end
  if enrollment.managed() then
    if not enrollment.target(request) then return answer({ error = "wrong_target" }) end
    local allowed = MANAGED_CAPABILITIES
    -- Two admissions, one gate. A call the mesh's own mount authorized is admitted by the verb the
    -- roster and the grants decided on; every other call is admitted by the legacy list and nothing
    -- more. Neither one can be borrowed for the other: an absent or bad attestation falls through to
    -- the list, and an attested `read` verb does not admit a `control` capability.
    local verb = attested and attested.verb or nil
    if not verb and not allowed[capability] then
      if mesh_problem and mesh_problem ~= "no_attestation" then
        emit({ type = "log", message = "mesh admission refused: " .. mesh_problem })
      end
      return answer({ error = "capability_not_granted" })
    end
    if verb and not allowed[capability] then
      -- The one line that says the mesh widened the managed list, and for what.
      emit({ type = "log", message = "mesh admission: " .. capability .. " admitted by the " .. verb .. " verb" })
    end
    enrollment.audit(caller, capability, "started")
    local ran, result = pcall(node_capability, capability, request.args, caller, request)
    enrollment.audit(caller, capability, ran and not result.error and "completed" or "failed")
    if not ran then return answer({ error = tostring(result) }) end
    return answer(result)
  end
  return answer(node_capability(capability, request.args, caller, request))
end

-- Streaming turn requested by a peer (/node/chat): events go to that stream.
function wa_node_chat(from, public_key, ts, signature, body)
  if enrollment.managed() then
    emit({ type = "error", error = "managed_guest_uses_operator_model" })
    return ""
  end
  local caller, problem = verify_peer_chat(from, public_key, ts, signature, body or "")
  if problem then
    emit({ type = "error", error = problem })
    return ""
  end
  local envelope, envelope_problem = parse_chat_envelope(body)
  if not envelope then
    emit({ type = "error", error = envelope_problem })
    return ""
  end
  local bot, agent_problem = node_agent(caller)
  if not bot then
    emit({ type = "error", error = agent_problem })
    return ""
  end
  local ok, reply = pcall(bot.run, bot, envelope.text)
  if not ok then emit({ type = "error", error = tostring(reply) }) end
  return ""
end

-- The run half of a peer chat whose signature was verified at admission. It deliberately does not
-- re-verify: the signed request was already recorded as seen, and verifying again would be refused
-- as a replay. The caller is reconstructed from the verified fields, never from the raw body; the
-- target is re-checked from the signed envelope so the run cannot be handed a redirected body.
function wa_node_chat_verified(from, role, name, body)
  if enrollment.managed() then
    emit({ type = "error", error = "managed_guest_uses_operator_model" })
    return ""
  end
  local envelope, envelope_problem = parse_chat_envelope(body)
  if not envelope then
    emit({ type = "error", error = envelope_problem })
    return ""
  end
  local bot, agent_problem = node_agent({ node_id = from, role = role, name = name })
  if not bot then
    emit({ type = "error", error = agent_problem })
    return ""
  end
  local ok, reply = pcall(bot.run, bot, envelope.text)
  if not ok then emit({ type = "error", error = tostring(reply) }) end
  return ""
end

-- A control view names its desktop explicitly. Unknown names fail closed: a stale
-- remote selector must never turn a click into an action on the operator's desktop.
local function control_client(args, role, node)
  if node and node ~= "" and node ~= "local" and node ~= "client" then
    local target = nodeslib.find(node)
    if not target then return { error = "unknown_node:" .. tostring(node) } end
    if not target.local_node then return nodeslib.remote_call(node, "client", args) end
  end
  return toolslib.dispatch(memory, "client", args, role)
end

-- Generic client action from the UI (control view: click/type/key).
function wa_client(payload, session, node)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  local ok, args = pcall(json.decode, payload)
  if not ok or type(args) ~= "table" then return json.encode({ error = "bad_args" }) end
  return json.encode(control_client(args, user.role, node))
end

-- One downscaled screen frame from the client, for the control view.
function wa_frame(request, session, node)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  local args = { action = "frame", max_width = 800, full = false }
  if type(request) == "string" and request:sub(1, 1) == "{" then
    local ok, decoded = pcall(json.decode, request)
    if ok and type(decoded) == "table" then
      args.max_width = tonumber(decoded.max_width) or args.max_width
      args.full = decoded.full and true or false
    end
  else
    args.max_width = tonumber(request) or args.max_width
  end
  return json.encode(control_client(args, user.role, node))
end

-- Selected provider configuration and advertised tool schemas, NOT a model-call
-- envelope: there are no messages or per-call options here. Tiers are not included:
-- they duplicate every schema and `GET /tools` already serves the grouped view.
function wa_model_configuration_preview(session)
  local user = users.current(session)
  local role = users.normalize(user.role)
  local settings = provider.settings()
  local tools = toolslib.all(role)
  local names = {}
  for _, tool in ipairs(tools) do names[#names + 1] = tool["function"].name end
  return json.encode({
    role = role,
    request = {
      model = settings.model,
      provider = settings.provider,
      base_url = settings.base_url,
      tools = tools,
    },
    tool_count = #tools,
    tool_names = names,
  })
end

-- Legacy name for callers of GET /envelope; the shape remains unchanged.
function wa_envelope(session) return wa_model_configuration_preview(session) end

-- The current role's advertised tool surface, grouped by tier.
function wa_tools(session)
  local user = users.current(session)
  local role = users.normalize(user.role)
  return json.encode({
    role = role,
    tiers = toolslib.tiers(role),
    client_actions = {
      { name = "screenshot", args = {}, note = "save a full-res BMP on the client" },
      { name = "frame", args = { max_width = "integer" }, note = "downscaled view for the control panel" },
      { name = "move", args = { x = "integer", y = "integer" } },
      { name = "click", args = { x = "integer", y = "integer", button = "left|right" } },
      { name = "type", args = { text = "string" } },
      { name = "key", args = { key = "enter|tab|esc|up|down|left|right|..." } },
      { name = "shell", args = { command = "string", shell = "cmd|powershell", cwd = "string" } },
      { name = "cdp", args = { target = "list|open|close|activate|navigate|evaluate|launch", script = "string", id = "string", url = "string", port = "integer", profile = "string" } },
    },
  })
end

-- ---- sessions (for the engine view) -------------------------------------
-- The state of each thread travels with it: a session that was interrupted
-- mid-answer must be distinguishable from a settled one in the list, or the view
-- shows two identical rows for "answered" and "the process died here".
function wa_sessions(session)
  local user = users.current(session)
  return json.encode({ sessions = memory.list_sessions(user.id, 50, { states = true }) })
end

-- Sentinel ownership lookup: identical account/ownership boundary, no transcript or state reads.
function wa_session_owner(session_id, session)
  local user, problem = users.resolve(session)
  if not user then return json.encode({ error = problem }) end
  local record = memory.session_owner(session_id or "")
  if not record then return json.encode({ error = "unknown_session" }) end
  if record.user_id ~= user.id and not users.is_master(user.role) then
    return json.encode({ error = "forbidden" })
  end
  return json.encode({ session = { id = record.id, user_id = record.user_id } })
end

function wa_session(session_id, session)
  local user = users.current(session)
  local record = memory.session(session_id or "")
  if not record then return json.encode({ error = "unknown_session" }) end
  if record.user_id ~= user.id and not users.is_master(user.role) then
    return json.encode({ error = "forbidden" })
  end
  -- The agents THIS session spawned (docs/SUBAGENTS.md), read WITH the transcript and the wake fact rather
  -- than by a poller of its own: the window draws one line per child above its status bar, and a strip that
  -- kept its own clock could name a child that had already settled. memory.children_of is one bounded read of
  -- the children's session rows plus one index walk per child (lua/core/memory.lua).
  --
  -- An empty list is a session that spawned nothing, and the window draws no row at all for it. A read that
  -- FAILED is not that answer: it says so in `children_error`, in a key of its own, the way the `wakes`
  -- block keeps its failure inside itself - "none" and "unknown" are different answers, and the window must
  -- not be told the first when the node has the second.
  local children, children_error = {}, nil
  do
    local ok, listed = pcall(memory.children_of, session_id, { limit = 24 })
    if ok and type(listed) == "table" then children = listed
    else children_error = "children_unavailable" end
  end
  return json.encode({
    session = record,
    state = memory.session_state(session_id),
    messages = memory.session_messages(session_id, { limit = 500 }),
    steering = dofile('lua/core/steering.lua').view(session_id),
    -- The model's own wakes (docs/SELF-LOOP.md): the window shows the count and the next due in the
    -- composer footer. Owner is the session's own, so a master reading another thread still sees
    -- that thread's wakes and not their own.
    wakes = (function()
      local ok, listed = pcall(dofile('lua/core/selfloop.lua').list, {},
        { user_id = record.user_id, role = user.role, session_id = session_id })
      if not ok or type(listed) ~= 'table' or listed.error then
        return { pending = 0, event_pending = 0, wakes = {}, error = ok and listed.error or 'wakes_unavailable' }
      end
      return { pending = listed.pending, event_pending = listed.event_pending,
        next_at = listed.next_at, wakes = listed.wakes,
        -- An interrupted run holds the schedule (`docs/SELF-LOOP.md`): the window's wake line says
        -- `2 wakes paused` instead of a next time, and this is the fact it reads. The wakes themselves
        -- are unchanged - held, not cancelled - and a resume re-arms them.
        paused = listed.paused and true or false, paused_reason = listed.paused_reason,
        -- A park is the operator stopping the session (22/11), not an interrupt: the window must be able
        -- to say which hold it is looking at, because only one of them is lifted by coming back.
        parked = listed.parked and true or false }
    end)(),
    children = children,
    children_error = children_error,
    orchestration = record.objective~='subagent' and users.is_master(effective_role(user)) and
      dofile('lua/core/orchestration_mode.lua').read(session_id) or nil,
  })
end

-- The efficiency report for the window: the same deterministic, model-free view the
-- `/efficiency_report` command prints. The window has no Lua, so it asks here. The agent is
-- built only so the prefix artifact can be rebuilt from the transcript; no model call is made.
function wa_efficiency(session_id, session)
  local user = users.current(session)
  -- A named session that does not exist is refused; only an absent name falls back to the
  -- latest thread. `unknown or latest` would answer a typo with another session's report.
  local record
  if session_id and session_id ~= "" then
    record = memory.session(session_id)
  else
    record = memory.latest_session(user.id, "")
  end
  if not record then return json.encode({ error = "unknown_session" }) end
  if record.user_id ~= user.id and not users.is_master(user.role) then
    return json.encode({ error = "forbidden" })
  end
  local efficiency = dofile("lua/core/efficiency.lua")
  local agent = agentlib.new(record.id, nil, users.normalize(user.role), user.id, "")
  local ok, text = pcall(efficiency.report, { session_id = record.id, agent = agent, hours = 48 })
  if not ok then return json.encode({ error = "report_failed", detail = redact.text(tostring(text)) }) end
  return json.encode({ session_id = record.id, text = text })
end

-- The window's /keybindings: the same rows the CLI prints, laid out by the same module
-- (lua/core/keybindings.lua), which reads them from host.keybindings - the table the console
-- dispatches on (rust/wa-term/src/keymap.rs). The window has no Lua, so it asks here, and the two
-- surfaces cannot disagree about a key because neither of them knows one.
function wa_keybindings()
  local keys = dofile("lua/core/keybindings.lua")
  local rows, problem = keys.rows()
  if not rows then return json.encode({ error = "keybindings_unavailable", detail = tostring(problem) }) end
  return json.encode({ text = keys.text(rows), rows = rows })
end

-- A message's file changes: "can this still be undone?" and "do it".
--
-- The check and the action are the same route on purpose. Asking whether a patch can be
-- undone and then undoing it are two reads of the same facts, and splitting them into two
-- endpoints is how a UI ends up offering a button that the handler then refuses - the
-- reader clicks, nothing happens, and no one can say why. Here the answer and the effect
-- come from one code path, so what the toggle shows is what the handler will do.
--
-- `changeset.undo`/`redo` already refuse in words ("changed_since_turn:<path>"), and that
-- reason is passed through rather than translated: the reader needs to know *which file*
-- moved on, and inventing a friendlier sentence here would drop the only useful part.
function wa_diff(payload, session)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  local ok, request = pcall(json.decode, payload)
  if not ok or type(request) ~= "table" then return json.encode({ error = "bad_request" }) end
  local message = memory.message(request.message_id or "")
  if not message then return json.encode({ error = "unknown_turn" }) end
  if not message.changes then return json.encode({ error = "no_changes" }) end

  local entry = { files = {}, added = message.changes.added or 0, removed = message.changes.removed or 0 }
  for _, file in ipairs(message.changes.files or {}) do
    entry.files[#entry.files + 1] = {
      path = file.path, before = file.before, after = file.after,
      added = file.added or 0, removed = file.removed or 0,
      created = file.created == true, recorded = file.recorded ~= false,
      -- Where the file lives, so undo writes it there (changeset.set_file_host above) instead of over a
      -- local file of the same name, and the reason a change could not be recorded travels with it.
      node = file.node, reason = file.reason,
    }
  end
  -- Turns recorded before repeats were merged hold one entry per write, and the second one's `before` is
  -- text the message itself wrote. Undo uses `before`, so without this an old message's undo would restore an
  -- intermediate state and call it success. The ledger keeps its rows; the entry is merged as it is read.
  entry = changeset.normalize(entry)

  local action = request.action or "check"
  if action == "check" then
    -- The check is the undo's own guard, run without writing: it loads both texts and
    -- compares the file to what the message left, which is exactly what undo does first.
    local can, why = changeset.check(entry)
    return json.encode({ message_id = message.id, can_undo = can == true, reason = why or "" })
  end
  if action == "preview" then
    -- The changed lines of one file, for the hover balloon. Loading the text is the whole
    -- cost of this action, so it is asked for per file rather than for the whole message -
    -- a topic with seven files should not pull seven files' text to open one balloon.
    local wanted = request.path
    if not wanted or wanted == "" then return json.encode({ error = "path_required" }) end
    for _, file in ipairs(entry.files) do
      if file.path == wanted then
        local preview, why = changeset.preview_file(file)
        if not preview then
          return json.encode({ message_id = message.id, path = file.path, error = why or "no_preview" })
        end
        return json.encode({
          message_id = message.id, path = file.path,
          lines = preview.lines, truncated = preview.truncated,
          added = preview.added, removed = preview.removed,
        })
      end
    end
    return json.encode({ error = "unknown_path" })
  end
  if action == "undo" then
    local done, why = changeset.undo(entry)
    if not done then return json.encode({ message_id = message.id, ok = false, reason = why }) end
    return json.encode({ message_id = message.id, ok = true })
  end
  if action == "redo" then
    local done, why = changeset.redo(entry)
    if not done then return json.encode({ message_id = message.id, ok = false, reason = why }) end
    return json.encode({ message_id = message.id, ok = true })
  end
  if action == "patch" then
    -- What one changed file actually did, built from its two blobs. The transcript only carries
    -- addresses, so this is the request that turns an address back into something a reader can read -
    -- and it is asked for when a file is clicked, not when the message ends.
    local file, why = changeset.patch(entry, request.path or "")
    if not file then return json.encode({ error = why or "patch_failed" }) end
    file.message_id = message.id
    return json.encode(file)
  end
  return json.encode({ error = "unknown_action:" .. tostring(action) })
end

function wa_session_fork(payload, session)
  local user = users.current(session)
  local ok, request = pcall(json.decode, payload or "{}")
  if not ok or type(request) ~= "table" then return json.encode({error="bad_request"}) end
  local source_id = tostring(request.session_id or "")
  if source_id == "" or request.before_seq == nil then return json.encode({error="session_id_and_before_seq_required"}) end
  local id, why = memory.fork_session(source_id, request.before_seq, user.id)
  if not id then return json.encode({error=why or "fork_failed"}) end
  local workspace, allocation_error = workspaces.ensure(memory, id, source_id)
  if not workspace then
    -- The refusal keeps its own code (its sentence stays in `detail`): "which reason" is what a
    -- caller acts on, and `workspace_allocation_failed` said only that something went wrong.
    return json.encode({error=workspaces.refusal_code(allocation_error),detail=allocation_error,
      session_id=id,fork_parent_id=source_id,fork_parent_seq=tonumber(request.before_seq),
      workspace=memory.session_workspace(id)})
  end
  return json.encode({ok=true,session_id=id,fork_parent_id=source_id,
    fork_parent_seq=tonumber(request.before_seq),workspace=workspace})
end

function wa_session_mode(payload, session)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  local ok, request = pcall(json.decode, payload)
  if not ok or type(request) ~= "table" then return json.encode({ error = "bad_request" }) end
  local id = request.session_id
  if not id or id == "" then return json.encode({ error = "session_id_required" }) end
  return json.encode({ session_id = id, mode = memory.set_session_mode(id, request.mode) })
end

-- Point a session's tools at their own checkout. The same capability the `session_worktree` tool
-- exposes, reached without a model, so the engine - and a test - can set it directly. Master only:
-- it changes where a guest's tools point.
function wa_session_worktree(payload, session)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  local ok, request = pcall(json.decode, payload)
  if not ok or type(request) ~= "table" then return json.encode({ error = "bad_request" }) end
  local id = request.session_id
  if not id or id == "" then return json.encode({ error = "session_id_required" }) end
  local record = memory.session(id)
  if not record then return json.encode({error="unknown_session"}) end
  if record.user_id ~= user.id then return json.encode({error="forbidden"}) end
  local workspace = memory.session_workspace(id)
  if request.action=='release' then
    local released,why,detail=workspaces.release(memory,id,user.id)
    if not released then return json.encode({error=why,detail=detail,session_id=id}) end
    return json.encode({ok=true,session_id=id,workspace=released,branch_retained=true})
  end
  if request.action == "allocate" or request.action == "recover" then
    local source_id = record.fork_parent_id
    if not source_id or source_id == "" then source_id = record.parent_session_id end
    if not source_id or source_id == "" then source_id = id end
    local allocated, detail = workspaces.ensure(memory, id, source_id,{root_recovery=source_id==id})
    if not allocated then return json.encode({error=workspaces.refusal_code(detail),detail=detail,
      session_id=id,workspace=memory.session_workspace(id),recovery=workspaces.recovery_hint(memory,id)}) end
    return json.encode({ok=true,session_id=id,workspace=allocated})
  end
  -- No `path` is a read; a string sets it ("" clears it). Managed bindings are immutable through
  -- this legacy manual setter, so a caller cannot make required isolation silently fall back to cwd.
  if request.path == nil then return json.encode({ session_id = id, worktree = memory.session_worktree(id), workspace=workspace,
    recovery=workspaces.recovery_hint(memory,id) }) end
  if workspace and workspace.required then return json.encode({error="workspace_managed",state=workspace.state}) end
  local path = tostring(request.path)
  if path ~= "" then
    -- `host.list_dir` reports failure as `{error=...}`, not nil, so the JSON must be read.
    local list_ok, raw = pcall(host.list_dir, path)
    local listing = list_ok and json.decode(raw) or nil
    if type(listing) ~= "table" or listing.error then
      return json.encode({ error = "worktree_not_a_directory", path = path })
    end
  end
  return json.encode({ session_id = id, worktree = memory.set_session_worktree(id, path) })
end

function wa_session_fixture(session_id, session)
  local user = require_master(session)
  if not user then return json.encode({ error = "forbidden" }) end
  local fixture = memory.session_fixture(session_id or "")
  if not fixture then return json.encode({ error = "unknown_session" }) end
  return json.encode(fixture)
end

function wa_users()
  local list = {}
  for _, user in ipairs(users.list()) do list[#list + 1] = users.public(user) end
  return json.encode({ users = list })
end

-- ---- model + provider ----------------------------------------------------
-- ---- replication: diff sync between nodes --------------------------------
function wa_sync_head()
  return json.encode({
    node_id = (nodeslib.identity() or {}).node_id or "",
    head = memory.journal_head(),
  })
end

-- Accept a batch from a peer: idempotent, and never echo an entry's own origin.
function wa_sync_apply(payload, from, public_key, ts, signature)
  if enrollment.managed() then return json.encode({ error = "managed_sync_disabled" }) end
  -- `sync-v2` signs the body and the body names its target, so neither the relay nor anything on a
  -- plain-HTTP hop can swap the entries (planting turns or memories) or replay a batch at another node.
  -- An old `sync` sender fails `bad_signature` here: both sides must run the same protocol.
  local _, problem = verify_peer(from, public_key, ts, signature, "sync-v2", payload or "")
  if problem then return json.encode({ error = problem }) end
  local ok, request = pcall(json.decode, payload)
  if not ok or type(request) ~= "table" or type(request.entries) ~= "table" then
    return json.encode({ error = "bad_request" })
  end
  local self_id = (nodeslib.identity() or {}).node_id or ""
  if request.to_node_id ~= self_id then return json.encode({ error = "wrong_target" }) end
  -- One batch, one transaction: all of it lands or none of it does, and 200 entries cost one commit.
  local applied = memory.transaction(function()
    local count = 0
    for _, entry in ipairs(request.entries) do
      if entry.origin ~= self_id and memory.apply_entry(entry) then
        count = count + 1
      end
    end
    return count
  end)
  return signed_reply(signature,ts,json.encode({ ok = true, applied = applied, head = memory.journal_head() }))
end

-- Push everything after each peer's cursor. Called on a timer by the host.
-- IS A DEPLOY WAITING FOR OR INSTALLING ON THIS NODE? (23/11, G blocker; Fable's choice over an allow-list.)
--
-- The node's own housekeeping (`wa_sync_tick`, `wa_retention`) held installs for minutes because one label covers a
-- whole pass - measured in ~/.wasm-agent/sentinel/sentinel.log: six installs held 6-11 minutes each. The answer is
-- not to wave the label through after the bound (an allow-list that grows is how the next unnamed holder gets waved
-- through); it is that housekeeping does not START while a deploy waits, and a pass already running may finish.
--
-- One predicate, reusing the signal the pause itself uses (`deploy_pause.waiting`: the installer's marker, the
-- request box and the claimed lane), so a node that stops starting turns for an install also stops starting its own
-- background work. A caller that cannot read the signal gets "0" - the previous behaviour - and says so in its own
-- log line; a broken reader must not silence the node's sync for ever.
function wa_deploy_pending()
  local loaded, pause = pcall(dofile, "lua/core/deploy_pause.lua")
  if not loaded or type(pause) ~= "table" or type(pause.waiting) ~= "function" then
    return "0"
  end
  local ok, marker = pcall(pause.waiting, host.now())
  if not ok then return "0" end
  return marker and "1" or "0"
end

function wa_sync_tick()
  -- The update banner's cache, at most one request per fifteen minutes. This is the quiet
  -- housekeeping tick (node-thread 0, nobody waiting) - the same place the sync push already pays for
  -- a network round trip - and the tick is a no-op while the cache is fresh. A SCRIPT RUN means this
  -- interpreter was started to run one test script, not a node: it must not read or write the real
  -- node's state (every `scripts/test-*.lua` runs that way).
  --
  -- Asked of the PROCESS (host.script_run), never of the environment. `host.getenv("WA_SCRIPT")` used to
  -- be the question, and it answered for the wrong process twice over: the variable is gone from the
  -- environment now altogether (rust/wa-host/src/main.rs consumes it, so a child cannot inherit it),
  -- and a child that ran this tick was never a script run in the first place.
  local script_run = host.script_run ~= nil and host.script_run() or false
  if not script_run then pcall(update_banner.tick) end
  -- YIELD POINT (23/11): a pass that STARTED before the request arrived does the cheap phases above and then stops
  -- before the one that talks to a peer over the network. Nothing is lost - the next quiet window after the install
  -- does it - and the node stops being "busy with sync tick" for the length of a network call an install is waiting on.
  if wa_deploy_pending() == "1" then
    if not script_run then pcall(host.log, "sync tick: yielded to a waiting deploy; the next quiet window does the rest") end
    return "yielded: a deploy is waiting for or installing on this node"
  end
  -- The periodic backup (item 1 of the node-ops round): at most one snapshot per WA_BACKUP_INTERVAL_S,
  -- due-checked here because this is the one place a node already does recurring work with nobody
  -- waiting - and TAKEN in a supervised operation, not here (item 10 of the round).
  if not script_run then
    -- OFF THE TICK (item 10 of the node-ops round). This used to call backup.tick() HERE, inside the sync
    -- loop: a VACUUM INTO of a large ledger held the node's sync tick for its whole duration, and a
    -- failure could only be printed. The tick now asks backup.due() - one read of a memo file, no SQLite -
    -- and when a snapshot is due it starts `wa backup periodic` as a SUPERVISED OPERATION, so the work
    -- outlives this call, cannot block the loop, and its outcome is in the operation record instead of a
    -- log line nobody reads. A launch that cannot start is one printed line: a backup is a safety net,
    -- not a thing a live node stops for.
    local backup_mod = dofile("lua/core/backup.lua")
    local due, why_not = backup_mod.due()
    if due then
      local runtime = json.decode(host.runtime_info and host.runtime_info() or '') or {}
      local program = tostring(runtime.binary_path or '')
      if program == '' then
        host.log("backup: periodic snapshot due but this node cannot name its own binary (runtime_info)")
      else
        local argv = { "backup", "periodic" }
        local db = host.getenv("WASM_AGENT_DB")
        if db and db ~= '' then argv = { "--db", db, "backup", "periodic" } end
        local launched, receipt = pcall(host.operation, "start", json.encode({
          program = program, args = argv, timeout_seconds = 3600,
          kind = "command", owner = "backup-periodic", background = true }))
        local answer = launched and (json.decode(receipt) or {}) or {}
        if answer.operation_id then
          backup_mod.mark_started(answer.operation_id)
          host.log("backup: periodic snapshot started as operation " .. tostring(answer.operation_id))
        else
          host.log("backup: periodic snapshot could not start: " .. tostring(answer.error or receipt))
        end
      end
    end
  end
  if enrollment.managed() then return json.encode({error='managed_sync_disabled'}) end
  local configured = host.getenv("WASM_AGENT_SYNC_TO") or ""
  if configured == "" then return json.encode({ ok = true, peers = 0, pushed = 0 }) end
  local peers, pushed, failed, last_error = 0, 0, 0, nil
  for peer in configured:gmatch("[^,]+") do
    peer = peer:gsub("^%s+", ""):gsub("%s+$", "")
    if peer ~= "" then
      peers = peers + 1
      local cursor = memory.cursor(peer)
      local entries = memory.journal_since(cursor, 200)
      if #entries > 0 then
        -- A name/id routes through the fabric (direct, else relay); a URL is used directly.
        local target = nodeslib.find(peer)
        if not target and peer:match("^https?://") then
          -- A bare URL names no node, and the batch must: ask the peer which node it is.
          local okh, head = pcall(function()
            local response = json.decode(host.http("GET", peer:gsub("/+$", "") .. "/sync/head", "{}", ""))
            return response and tonumber(response.status) == 200 and json.decode(response.body) or nil
          end)
          local id = okh and type(head) == "table" and tostring(head.node_id or "") or ""
          if id ~= "" then
            local registered=nodeslib.find(id)
            if registered and registered.public_key then target={node_id=id,public_key=registered.public_key,name=peer,endpoints={peer}} end
          end
        end
        local body = target and json.encode({ entries = entries, to_node_id = target.node_id }) or nil
        local headers = target and nodeslib.signed_headers("sync-v2", body) or nil
        if headers then
          local response = nodeslib.request(target, "/sync/push", body, headers)
          local applied = false
          if response and tonumber(response.status) == 200 then
            -- A 200 carrying an error body is a REJECTION: do not advance the
            -- cursor, or the batch would be lost silently.
            local decoded,problem,refusal=nodeslib.verified_reply(target,headers,response.body)
            if decoded and decoded.ok==true and decoded.error==nil and type(decoded.applied)=='number' then
              applied = true
            else
              -- An unsigned refusal names its (allow-listed) reason; it never counts as an ack.
              last_error = (refusal and (problem .. ':' .. tostring(refusal.reason))) or problem or (decoded and decoded.error) or 'bad_response'
            end
          else
            last_error = response and (response.error or response.status) or "no_response"
          end
          if applied then
            memory.set_cursor(peer, entries[#entries].id)
            pushed = pushed + #entries
          else
            failed = failed + 1
          end
        else
          failed=failed+1;last_error='sync_target_identity_unavailable'
        end
      end
    end
  end
  return json.encode({ ok = failed == 0, peers = peers, pushed = pushed, failed = failed, error = last_error })
end

-- Quiet is not evidence that a transcript/telemetry row is no longer required
-- by a historical operation, claim or workspace. Automatic retirement is held.
function wa_retention()
  -- Activating deletion on upgrade could erase the still-held recovery backlog.
  -- Explicit opt-in only; originals remain available by default.
  local days = tonumber(host.getenv("WASM_AGENT_RETENTION_DAYS") or "") or 0
  if days <= 0 then return json.encode({ ok = true, skipped = "retention_disabled" }) end
  return json.encode({ ok = false, error = 'retention_evidence_admission_required', days = days,
    messages = 0, journal = 0, telemetry = 0 })
end

function wa_sync_status()
  return json.encode({
    node_id = (nodeslib.identity() or {}).node_id or "",
    head = memory.journal_head(),
    pushing_to = host.getenv("WASM_AGENT_SYNC_TO") or "",
    peers = memory.sync_peers(),
  })
end

local model_stats, model_stats_at
-- The selection shown is the NAMED conversation's own (a session owns its provider and model, Victor
-- 06/12); no conversation named is the node default a new session would start from.
function wa_model(node, session, chat_session)
  return provider.with_session(chat_session, function() return wa_model_payload(node, session, chat_session) end)
end
function wa_model_payload(node, session, chat_session)
  return provider.with_selection(function()
  if remote_target(node) then
    local result = nodeslib.remote_call(node, "status", {})
    if result and not result.error then return json.encode(result) end
    return json.encode({ error = (result and result.error) or "remote_error", node = node })
  end
  local settings = provider.settings()
  local user=users.current(session)
  -- The status is the NAMED conversation's and nobody else's (session isolation, finding 9). It used to
  -- fall back to the user's newest session, so a window that named no conversation was shown another
  -- session's telemetry - and every session here is the operator's own user, which is exactly why the
  -- fallback looked harmless. No session named: the answer says so.
  local record=chat_session and chat_session~="" and memory.session(chat_session) or nil
  local observation={available=false,scope=record and "unavailable on this node" or "no session"}
  if require_master(session) and record then observation=telemetry.snapshot(record.id) end
  local budget=provider.budget(settings.model)
  local providers = {}
  for _, item in ipairs(provider.providers()) do
    providers[#providers + 1] = {
      id = item.id,
      label = item.label,
      base_url = item.base_url,
      default_model = item.default_model,
      configured = item.base_url ~= "" and item.api_key ~= "",
      models = provider.list_models(item.id),
    }
  end
  local limits, limits_error = provider.limits()
  -- Storage inventory is not live usage. Exact counts sampled at most once per minute
  -- per reader; expose their age instead of rescanning every node table on status polls.
  if not model_stats or host.now()-(model_stats_at or 0)>=60 then
    model_stats=memory.stats();model_stats_at=host.now()
  end
  return json.encode({
    provider = settings.provider,
    settings_revision = provider.selection_revision(),
    model = settings.model,
    base_url = settings.base_url,
    configured = provider.configured(),
    -- A model-less node is a stated fact, not a missing key (docs/MODEL-LESS.md): `configured` can be
    -- true while `model_less` is, which is exactly the case this declaration exists for.
    model_less = provider.model_less(),
    providers = providers,
    usage = agentlib.usage(),
    observability=observation,
    reasoning=provider.reasoning(settings.model),
    model_error=settings.model_error or provider.unservable(settings.model),
    output_limit=tonumber(host.getenv("WASM_AGENT_LLM_MAX_OUTPUT")) or provider.capabilities(settings.model).max_output,
    compact_reserve=budget.reserve,
    compact_keep=budget.keep,
    compact_trigger=budget.trigger,
    limits = limits,
    limits_error = limits_error,
    -- The window for the model that is actually selected, from the same place compaction
    -- reads it. It used to read WASM_AGENT_LLM_CONTEXT directly, so the balloon and
    -- compaction could disagree - and the balloon showed a number no model had.
    context_limit = provider.budget(settings.model).context,
    context_source = provider.budget(settings.model).source,
    -- Who this node is, from the same place /nodes reads it. The window fetches this at
    -- startup, so the node control in the account balloon has a name before the engine's
    -- nodes topic has ever been opened.
    node_name = nodeslib.node_name(),
    -- A guest reports no worktree: it has none of its own. The role travels with the name so
    -- the window can say which kind of node it is talking to without asking twice.
    node_worktree = nodeslib.is_master() and nodeslib.worktree() or "",
    node_role = nodeslib.role(),
    -- Where the window came from, and whether the catalogue was reached at all. Without
    -- this, "why is my window wrong" needs a log; with it, the answer is one field.
    context_catalogue = windowlib.catalogue_status(),
    stats = model_stats,
    stats_sampled_at = model_stats_at,
    database = host.getenv("WASM_AGENT_DB") or "",
  })
  end)
end

local function selection_input(body)
  if type(body) == 'string' and body:sub(1,1) == '{' then
    local ok, parsed = pcall(json.decode, body)
    if not ok or type(parsed) ~= 'table' or type(parsed.value) ~= 'string'
        or type(parsed.revision) ~= 'number' then return nil, nil, 'invalid_settings_request' end
    return parsed.value, parsed.revision
  end
  return body or '', nil
end

-- Switch provider/model at runtime; returns the refreshed settings payload.
function wa_set_provider(id, node, session, chat_session)
  if not require_master(session) then return json.encode({error="forbidden"}) end
  local revision, input_error
  id, revision, input_error = selection_input(id)
  if input_error then return json.encode({error=input_error}) end
  if remote_target(node) then
    local result = nodeslib.remote_call(node, "set_provider", { id = id or "", revision=revision, session_id=chat_session })
    if result and not result.error then return json.encode(result) end
    return json.encode({ error = (result and result.error) or "remote_error" })
  end
  local ok, problem = provider.with_session(chat_session, function() return provider.set_provider(id or "", revision) end)
  if not ok then return json.encode({error=problem}) end
  if agent then agent.model = provider.with_session(chat_session, function() return provider.settings().model end) end
  return wa_model("", session, chat_session)
end

-- Rename this node. The name is announced on the event stream as well as returned, because
-- every open window shows it: a rename that only the caller can see is not a rename.
function wa_set_node_name(body, session)
  if not require_master(session) then return json.encode({ error = "forbidden" }) end
  local decoded = {}
  pcall(function() decoded = json.decode(body) end)
  local wanted = (type(decoded) == "table" and decoded.name) or body
  local name, problem = nodeslib.set_name(wanted)
  if not name then return json.encode({ error = problem }) end
  local identity = nodeslib.identity() or {}
  emit({ type = "node", node_id = identity.node_id or "", name = name,
         worktree = nodeslib.worktree() })
  return wa_nodes(session)
end

function wa_set_model(name, node, session, chat_session)
  if not require_master(session) then return json.encode({error="forbidden"}) end
  local revision, input_error
  name, revision, input_error = selection_input(name)
  if input_error then return json.encode({error=input_error}) end
  if remote_target(node) then
    local result = nodeslib.remote_call(node, "set_model", { name = name or "", revision=revision, session_id=chat_session })
    if result and not result.error then return json.encode(result) end
    return json.encode({ error = (result and result.error) or "remote_error" })
  end
  local ok, problem = provider.with_session(chat_session, function() return provider.set_model(name or "", revision) end)
  if not ok then return json.encode({error=problem}) end
  if agent then agent.model = provider.with_session(chat_session, function() return provider.settings().model end) end
  return wa_model("", session, chat_session)
end

function wa_set_reasoning(level,node,session,chat_session)
  if not require_master(session) then return json.encode({error="forbidden"}) end
  local revision, input_error
  level, revision, input_error = selection_input(level)
  if input_error then return json.encode({error=input_error}) end
  if remote_target(node) then return json.encode({error="reasoning_selection_requires_local_node"}) end
  local ok,problem=provider.with_session(chat_session, function() return provider.set_reasoning(level,revision) end)
  if not ok then return json.encode({error=problem}) end
  return wa_model("",session,chat_session)
end

-- Master-only, paginated diagnostic export. No prompts, API keys or tool arguments.
-- '*' selects this node's last 48 hours, including abandoned/failed sessions.
function wa_observability_events(id,cursor,since,session,node)
  if not require_master(session) then return json.encode({error="forbidden"}) end
  if remote_target(node) then return json.encode({error="export_requires_local_node"}) end
  if id~="*" and not memory.session(id or "") then return json.encode({error="unknown_session"}) end
  local result=telemetry.events(id,cursor,500,tonumber(since) or host.now()-172800)
  result.runtime=telemetry.runtime()
  result.node_name=nodeslib.node_name()
  return json.encode(result)
end

-- Long-lived WASI service components marked enabled start with the node (idempotent in the host).
--
-- **Not at load time.** This module is read before the listener binds, and autostarting there meant a
-- `wa serve` that then lost the bind had already opened every service: on openclaw (11/11) a systemd
-- unit and the sentinel each ran a serve, the loser could never bind 8799, and it still autostarted
-- wa-whatsapp, opened the device session and got the winner kicked off the phone (`conflict=replaced`,
-- `bot stopped`) on a 3-36 s cycle that reached 4251 starts. The port is the right of way, so the host
-- calls this **after** it owns it (`rust/wa-capabilities/src/serve.rs`, right after the bind); a process
-- that does not own the port starts no service and touches no component.
function wa_autostart_services()
  local ok, err = pcall(function() dofile('lua/core/services.lua').autostart() end)
  if not ok then return 'false: ' .. tostring(err) end
  return 'true'
end
