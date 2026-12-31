-- OpenAI-compatible providers, over host.http / host.http_stream.
--
-- A *provider* is an endpoint (base URL + key). A *model* belongs to a provider.
-- Selection is persisted per provider under ~/.wasm-agent/.
local json = dofile("lua/vendor/json.lua")
-- Provider errors can quote the request back at us, key included; redact at the
-- point the message is built so it is masked before it is logged or stored.
local redact = dofile("lua/core/redact.lua")
-- Per-model context windows. The window belongs to the model, not to the process.
local windowlib = dofile("lua/core/model_window.lua")
local telemetry = dofile("lua/core/telemetry.lua")
local prefix_audit = dofile("lua/core/prefix_audit.lua")
local M = {}
local openai_sub = dofile("lua/core/openai_sub.lua")
local vault = dofile("lua/core/vault.lua")
local state = dofile("lua/core/state.lua")
-- The model gateway (`docs/MODEL-GATEWAY.md`). Loaded unconditionally because it is a few tables and two
-- reads of one small file; it *acts* only when `WA_MODEL_GATEWAY=1`, which is what keeps the native path
-- below byte-for-byte what it was (`scripts/test-model-gateway.lua` asserts it).
local gateway = dofile("lua/core/model_gateway.lua")
-- The spend ledger and the daily ceiling of a PAID route (mission anthropic-api-is-a-provider): a key is a
-- balance, so a turn on one is refused at the ceiling by name and every reply is priced from
-- config/model-prices.json. A route with no price there is not gated and behaves exactly as it did.
local spend = dofile("lua/core/spend.lua")
-- The adapter seam (docs/AGENT-SEAT.md, principles 2 and 3): every provider answer becomes one
-- normalized message (lua/core/adapters/normalize.lua) and the core reads only that. The splitting
-- that used to live below - the reasoning spellings, the think block inside content - is the
-- adapter layer's, so a provider quirk is fixed in its own adapter and never in the loop.
local adapters = dofile("lua/core/adapters/init.lua")
local normalize = dofile("lua/core/adapters/normalize.lua")

local function env(name) return host.getenv(name) end
local function trim(value) return (value or ""):gsub("^%s+", ""):gsub("%s+$", "") end

local function state_path(name)
  return state.path(name)
end

local function read_state(name)
  if not (host and host.read_file) then return nil end
  return state.read(name)
end

local function write_state(name, value)
  state.write(name, value)
end

-- Provider profiles. Add one here and it appears in the UI automatically - and
-- record its host in ATTRIBUTION below, or scripts/test.sh refuses the profile
-- rather than letting it reach the provider with the wrong headers.
--
-- A profile also declares the `transport` it speaks and, where one exists, the `pi_provider` key
-- whose ids it is. That pair is compared against the `api` of a model in pi's store, and it is
-- the only thing that decides servability here; nothing re-lists a catalogue. See M.serves.
--
-- With `WASM_AGENT_VAULT_URL` set (docs/VAULT.md), opencode-go is reached through wa-vault: the base
-- URL is the vault's fixed route and the key is a placeholder the vault replaces, so this process -
-- and the agent's shell, which runs as this process's user - never holds it. The vault wins over the
-- key and base-URL variables on purpose: a node that is vaulted and *also* has the key in its
-- environment has not kept the key from the agent, and the env key is simply not used.
function M.providers()
  local vaulted_go = vault.base("opencode-go")
  return {
    {
      id = "opencode-go",
      label = "OpenCode Go",
      base_url = vaulted_go or env("WASM_AGENT_LLM_BASE_URL") or env("WASM_AGENT_OPENAI_BASE_URL")
        or "https://opencode.ai/zen/go/v1",
      api_key = vaulted_go and vault.PLACEHOLDER or env("WASM_AGENT_LLM_API_KEY")
        or env("OPENCODE_GO_API_KEY") or env("OPENAI_API_KEY") or "",
      -- The service behind the vault route, for M.attribution_rule.
      upstream_host = vaulted_go and vault.ROUTES["opencode-go"].upstream_host or nil,
      default_model = "deepseek-v4.1-flash",
      -- This client posts /chat/completions to this route. The edge serves some of its ids
      -- over other apis - gpt-6-luna is `openai-responses`, minimax-m3 is
      -- `anthropic-messages` - and those are refused below rather than sent.
      transport = "openai-completions",
      -- The key pi's store publishes this route's ids under.
      pi_provider = "opencode-go",
    },
    openai_sub.profile(),
    -- A CLAUDE SUBSCRIPTION (Pro/Max), signed in with `/login` (OAuth, the flow pi uses) and reached
    -- ONLY through wa-vault: the vault holds the account tokens, renews them and sets the Bearer header,
    -- so this route carries the placeholder like opencode-go does. With no vault there is nowhere to keep
    -- the tokens, so the route is unconfigured (empty base URL) and `/login` says why.
    -- The request is wa's own - its system prompt and the one `run` tool - folded onto POST /v1/messages
    -- by lua/core/adapters/anthropic_messages.lua, which also owns everything a subscription request
    -- must carry.
    {
      id = "anthropic",
      label = "Anthropic (Claude subscription)",
      base_url = vault.base("anthropic") or "",
      api_key = vault.base("anthropic") and vault.PLACEHOLDER or "",
      upstream_host = vault.ROUTES["anthropic"].upstream_host,
      transport = "anthropic-messages",
      subscription = true,
      pi_provider = "anthropic",
      -- pi's current ids (github.com/earendil-works/pi @356d346e48a8,
      -- packages/ai/catalog/providers/anthropic.ts:18 MODELS_55, and :23 claude-fable-5-2).
      models = { "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2" },
      default_model = "claude-sonnet-5-5",
      -- THE WINDOWS COME WITH EVERY REPLY (29/11). This said no reading existed and set reports_limits = false;
      -- MEASURED through the vault the same day, every subscription reply carries anthropic-ratelimit-unified-5h-*
      -- and -7d-* (utilization and reset). The host hands them over (http_sse limit_headers), M.observe_limits
      -- keeps the last reading, and M.limits answers it - no extra request, so nothing to read before a reply.
      limits_from_replies = true,
    },
    -- AN ANTHROPIC API KEY (mission anthropic-api-is-a-provider). NOT the subscription above: there is no
    -- OAuth account here, no beta header, no Claude-Code system prefix and no claude-cli identity - the
    -- credential is a key in ONE header, x-api-key, and M.request_headers is the one place that decides it.
    -- Everything else about the route is the same protocol, because it is the same API.
    --
    -- The credential reaches the provider the way opencode-go's does (docs/VAULT.md, and the route table in
    -- lua/core/vault.lua): wa posts to wa-vault - the live python service on WASM_AGENT_VAULT_URL - with the
    -- placeholder, and that process, whose storage this one cannot mount, drops every inbound auth header,
    -- sets x-api-key and the API version and streams the answer back. With no vault the key is the node's own
    -- ANTHROPIC_API_KEY, the weaker posture opencode-go documents; wa never prints either.
    --
    -- The ids, windows and max output are Anthropic's own (platform.claude.com/docs/en/models/overview and
    -- /models/haiku-5-5/overview, read 02/12); the MONEY is config/model-prices.json, one dated file, which
    -- lua/core/spend.lua prices every request from. claude-haiku-5-5 is the default because it is the
    -- cheapest current model: $0.10/$0.50 per MTok, and $0.50/$2.50 over a 100,000-token prompt.
    {
      id = "anthropic-api",
      label = "Anthropic (API key)",
      base_url = vault.base("anthropic-api") or "https://api.anthropic.com",
      api_key = vault.base("anthropic-api") and vault.PLACEHOLDER or env("ANTHROPIC_API_KEY") or "",
      upstream_host = (vault.ROUTES["anthropic-api"] or {}).upstream_host or "api.anthropic.com",
      transport = "anthropic-messages",
      -- The ONE thing that makes a request's headers this route's: see M.request_headers.
      credential = "x-api-key",
      pi_provider = "anthropic",
      models = { "claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-5-5", "claude-fable-5-2" },
      default_model = "claude-haiku-5-5",
      -- The API carries no rate-limit windows on a reply (that is the subscription's header set): a paid
      -- route's limit is the balance, and lua/core/spend.lua is what reads it.
      limits_from_replies = false,
    },
    -- THE OFFICIAL CLAUDE CLI AS A ROUTE (mission claude-inside-wa, part B, route 1). It speaks no HTTP: wa spawns
    -- `claude -p --output-format stream-json --verbose` and maps its stream (lua/core/claude_cli.lua). The
    -- credential is the CLI's own, in the operator's home - this route never sees a token, holds none, and has
    -- nothing to print. `base_url` and `api_key` are deliberately absent: there is no endpoint to call and no key
    -- to send.
    {
      id = "claude-cli",
      label = "Anthropic (Claude subscription, via the official CLI)",
      transport = "claude-cli",
      models = { "claude-sonnet-4-5", "claude-opus-4-1", "claude-haiku-4-5" },
      key_less = true,
      base_url = "claude-cli:",
      default_model = "claude-sonnet-4-5",
      api_key = "cli-owned",
      -- Its stream's rate_limit_event carries both windows (lua/core/claude_cli.lua -> observed_limits).
      limits_from_replies = true,
    },
  }
end

function M.active()
  if M._pinned then return M._pinned.provider end
  local id = M.provider_override or read_state("provider") or env("WASM_AGENT_PROVIDER")
  local list = M.providers()
  for _, provider in ipairs(list) do
    if provider.id == id then return provider end
  end
  return list[1]
end

-- The model a route remembers, and whether it came from the environment.
--
-- `model.<provider>` and the in-memory override belong to the route they were chosen on, and
-- a session switches route without forgetting them, so a value left behind by the route you left is the
-- ordinary case rather than a broken file. `WASM_AGENT_LLM_MODEL` is separated out because it
-- is an operator pin, not a remembered selection: a pin that cannot run must stay a loud
-- pre-request refusal (M.unservable), never something quietly replaced.
local function remembered_model(provider)
  local remembered = (M.overrides and M.overrides[provider.id]) or read_state("model." .. provider.id)
  if remembered then return remembered, false end
  if provider.id == "opencode-go" then
    local pinned = env("WASM_AGENT_LLM_MODEL")
    if pinned then return pinned, true end
  end
  return nil, false
end

function M.settings()
  if M._pinned then return M._pinned.settings end
  local provider = M.active()
  local model, from_env = remembered_model(provider)
  -- A model the active route cannot serve is reported and not used. Presenting it would make
  -- every reader - the picker, the reasoning levels, the next request - describe the route the
  -- selection came from, which is how a route switch once still showed the previous
  -- route's model and reasoning. The route falls back to its own default, and `model_error` names the
  -- value that was refused so the operator can see and repair it.
  local model_error
  if model and not from_env and M.serves(model, provider) == false then
    model_error = M.unservable(model, provider)
    model = nil
  end
  model = model or provider.default_model
  return {
    provider = provider.id,
    label = provider.label,
    base_url = provider.base_url,
    api_key = provider.api_key,
    model = model,
    model_error = model_error,
    default_model = provider.default_model,
  }
end

function M.configured()
  local settings = M.settings()
  return settings.base_url ~= "" and settings.api_key ~= "" and settings.model ~= ""
end

-- A standalone client need not have wa-serve, and a running node need not have a provider.
function M.why_unconfigured(options)
  local less, source = M.model_less()
  if less then
    return "this node is declared model-less (" .. tostring(source) .. ", docs/MODEL-LESS.md), so no turn can run here"
  end
  local settings = M.settings()
  if settings.provider == openai_sub.id then return "OpenAI subscription requires /login with ChatGPT on this node" end
  if settings.model_error then
    return "the model " .. tostring(settings.model_error) .. " is not served by this route; pick one with /model"
  end
  -- The vault, ASKED rather than assumed. A vault URL in the environment is a route to a service that may
  -- not be up, and "the vault did not answer" is a claim about the world: measured on this machine (18/11)
  -- the URL was set AND the vault was listening, so a branch that fired on the variable alone would have
  -- named a cause that was not true. So the vault is asked its own status, and only a vault that really
  -- does not answer is named.
  -- WHICH ROUTE. The route the vault is asked about used to be the literal opencode-go, so a node
  -- vaulting anything else was told about a route it does not use. It is the route this process would
  -- actually reach the provider by - the configured provider id - and when none is known there is no
  -- route to ask about and this cause cannot be established, so it is not claimed.
  local vault_url = (options or {}).vault_url or env("WASM_AGENT_VAULT_URL")
  local route = (options or {}).provider_id or settings.provider
  if vault_url and vault_url ~= "" and route and route ~= "" then
    -- ASKED AT MOST ONCE PER PROCESS, and bounded when it is asked: the host's own http carries a
    -- connect and a response timeout, so this cannot wedge a welcome box the way a bare dial can, and
    -- the answer is memoised so a second call costs nothing. A vault that does not answer is still a
    -- claim about the world and is named as one; the sentence says which code it got.
    local state, problem = M.vault_status_cached(route)
    if not state then
      return "the vault at " .. tostring(vault_url) .. " did not answer ("
        .. tostring(type(problem) == "table" and problem.code or "unreachable")
        .. "), and the provider is reached through it; check wa-vault, or /login"
    end
  end
  return "no model provider is configured here; use /login to set one up"
end

-- The vault's status for a route, asked at most once per process and remembered either way.
--
-- why_unconfigured runs on the path to the welcome box, so a node whose vault is down must not dial it
-- on every line that asks why there is no model. The answer is a fact about a service, not about this
-- process, so it is kept for the life of the process and no longer: a vault that comes up is seen by
-- the next run, which is the behaviour a reader expects from restarting the chat.
function M.vault_status_cached(provider_id)
  M._vault_status = M._vault_status or {}
  local key = tostring(provider_id or "")
  local cached = M._vault_status[key]
  if cached then return cached.state, cached.problem end
  local state, problem = vault.status(key)
  M._vault_status[key] = { state = state, problem = problem }
  return state, problem
end

-- A **model-less node** (docs/MODEL-LESS.md): the operator has declared that this node has no model
-- at all. It still hosts the fabric, the services, the connectors and the work other nodes hand it;
-- what it must never do is start an agent turn it cannot serve.
--
-- Why a declaration and not just "unconfigured": a node whose provider answers 401 *is* configured -
-- base URL, key and model are all present - so `M.configured()` is true, the turn starts, the request
-- fails, and the turn ends with an empty reply. That reads exactly like a model with nothing to say.
-- Measured on openclaw, 4-11 Nov: three turns in seven days, all empty. A declaration is a fact the
-- operator states, not an inference from a missing key, so it can be said before the first failure.
--
-- Persisted so it survives a restart; the environment may also force it
-- (`WASM_AGENT_MODEL_LESS=1`) for a node that must not be talked out of it.
local MODEL_LESS_ENV = "WASM_AGENT_MODEL_LESS"

-- nil means "not declared"; only an explicit yes/no counts, so a typo is not silently a "no".
local function declared_flag(value)
  if value == nil then return nil end
  local v = tostring(value):lower():gsub("^%s+", ""):gsub("%s+$", "")
  if v == "1" or v == "true" or v == "yes" or v == "on" then return true end
  if v == "0" or v == "false" or v == "no" or v == "off" or v == "" then return false end
  return nil
end

-- Returns (model_less, source). `source` names where the declaration came from so a refusal can say
-- it; it is not authority, only provenance. The persisted declaration wins over the environment, so
-- an operator who clears the file is not overruled by an old unit file.
function M.model_less()
  local declared = declared_flag(read_state("model-less"))
  if declared ~= nil then return declared, "state" end
  local forced = declared_flag(env(MODEL_LESS_ENV))
  if forced ~= nil then return forced, "env" end
  return false, "default"
end

-- The refusal a model-less node gives instead of a turn. One shape, so the caller, the transcript
-- and `/health` cannot disagree about why nothing ran.
function M.model_less_refusal()
  local _, source = M.model_less()
  return {
    error = "node_model_less",
    reason = "this node is declared model-less (" .. tostring(source) .. ")",
    detail = "No agent turn can run here: this node hosts the fabric, the services and other nodes' "
      .. "work, but it has no model. Deliver the turn to the node that owns the session, or declare "
      .. "a model on this node.",
  }
end

-- Declare or clear the declaration. `revision` is the usual optimistic-concurrency value: a caller
-- that read a different selection must be refused rather than overwrite a newer decision.
function M.set_model_less(on, revision)
  local want
  if on == nil then
    want = false
  elseif type(on) == "boolean" then
    want = on
  else
    -- A string from a route, a JSON body or a unit file: the same words the environment accepts,
    -- and a typo is refused rather than read as "no". "0" is a clear, not a truthy string.
    want = declared_flag(on)
    if want == nil then return { ok = false, error = "model_less_requires_an_explicit_value" } end
  end
  local result = state.mutate(function()
    -- Clearing writes "0" rather than removing the key: "not declared" and "declared false" are
    -- different answers, and only the second one survives a restart with the same meaning.
    write_state("model-less", want and "1" or "0")
    return { ok = true, model_less = want }
  end, revision)
  return result
end

function M.set_provider(id, revision)
  local result = state.mutate(function()
  id = trim(id)
  for _, provider in ipairs(M.providers()) do
    if provider.id == id then
      write_state("provider", id)
      -- The selection cache is process memory, not part of the route: dropping it here is what
      -- makes a switch read the new route's own persisted value, and what lets a repair of the
      -- state file become visible to an interpreter that had cached the old one.
      M.provider_override = nil
      M.overrides = nil
      -- Nothing to invalidate (Victor 21/11): there is no transport to choose any more, so a route
      -- switch changes no prompt byte and no declared tool. The next thread is built from this row.
      return {ok=true}
    end
  end
  return {ok=false,error="unknown_provider"}
  end, revision)
  return result.ok, result.error
end

function M.set_model(name, revision)
  local result = state.mutate(function()
  name = trim(name)
  if name == "" then return {ok=false,error="empty_model"} end
  local provider = M.active()
  -- Reject a known protocol mismatch before persisting it. Unknown catalogue
  -- entries remain allowed, exactly as on the request path.
  local problem = M.unservable(name, provider)
  if problem then return {ok=false,error=problem} end
  write_state("model." .. provider.id, name)
  M.overrides = nil
  return {ok=true}
  end, revision)
  return result.ok, result.error
end

-- What a route can serve, decided by protocol.
--
-- The deciding fact is the PROTOCOL, not ownership. `gpt-6-luna` is catalogued for opencode-go
-- *and* openai-codex, and on the opencode-go route its `api` is `openai-responses` while this
-- client posts /chat/completions - which is precisely what the edge answered in 0.67s,
-- `Model does not support this protocol`. The first version of this check instead asked which
-- route "owns" an id, which is false on its face, and it read that ownership from a picker list
-- this file does not own, so it refused ids a route served. A catalogue re-listed here is the
-- defect; there is none below.
--
-- The catalogue is read where it actually lives: pi's local model store
-- (~/.pi/agent/models-store.json, the file M.capabilities already reads). Every entry
-- carries the `api` that id is served over. This client speaks exactly one transport per route:
-- the route's `transport` below.
--
-- A model the store does not mention is *unsaid*, not refused: the predicate answers nil and the
-- preflight lets it through. That floor matters as much as the refusal - an absent or silent
-- store must never block a run, which is how the hardcoded version shipped a regression. The one
-- thing this cannot see is a store stale in the other direction: if the edge starts serving an id
-- over a protocol it previously did not, pi's store is what has to be updated - which is the
-- point of reading it here instead of re-listing it.

-- pi's local model store, keyed by pi's own provider id. Read, never written. Kept briefly: the
-- picker asks the servability question once per offered id, and every answer reads this file, so
-- an uncached store would be tens of file reads per refresh. A missing or unreadable store is
-- never cached, so a transient failure cannot stick, and a refresh is picked up within the window.
local store_cache
local function pi_store()
  local file = env("WASM_AGENT_PI_MODELS_STORE")
    or (dofile("lua/core/paths.lua").home() .. "/.pi/agent/models-store.json")
  local now = (host and host.now and host.now()) or 0
  if store_cache and store_cache.file == file and (now - store_cache.at) < 5 then
    return store_cache.store
  end
  local text = host.read_file(file)
  if not text then return nil end
  local ok, store = pcall(json.decode, text)
  if not ok or type(store) ~= "table" then return nil end
  store_cache = { file = file, at = now, store = store }
  return store
end

-- Every `{provider, api}` the store publishes for `model`. Empty when the store is absent,
-- unreadable, or silent about the id - the three cases that must stay unknown rather than
-- become a refusal.
local function catalogue_protocols(model)
  local store = pi_store()
  if not store then return {} end
  local found = {}
  for key, profile in pairs(store) do
    for _, entry in pairs(type(profile) == "table" and profile.models or {}) do
      if type(entry) == "table" and entry.id == model and type(entry.api) == "string" then
        found[#found + 1] = { provider = tostring(key), api = entry.api }
      end
    end
  end
  return found
end

-- What this client actually sends over each transport, for the refusal to name.
local TRANSPORT_WIRE = {
  ["openai-completions"] = "POST /chat/completions",
}

-- Can `provider` (default: the active route) serve `model`? `true` = this route's own catalogue
-- publishes the id over the transport this route speaks; `false` = it is published (by this route
-- or another, over another protocol) and nothing publishes it over a protocol this client speaks
-- here; `nil` = not decided - the store is absent, silent, or the id is only another route's,
-- which is not a refusal. It never substitutes another model or another provider.
function M.serves(model, provider)
  provider = provider or M.active()
  model = trim(model or "")
  if model == "" then return nil end
  if provider.id == openai_sub.id then
    return openai_sub.catalogue().get(model) ~= nil
  end
  local protocols = catalogue_protocols(model)
  if #protocols == 0 then return nil end
  local own_published, reachable_elsewhere = false, false
  for _, entry in ipairs(protocols) do
    local own = provider.pi_provider ~= nil and entry.provider == provider.pi_provider
    if own then
      if entry.api == provider.transport then return true end
      own_published = true
    elseif entry.api == provider.transport then
      -- Another route serves the id over a protocol this one speaks, and this route's own
      -- catalogue says nothing. That is unknown here, not a claim in either direction.
      reachable_elsewhere = true
    end
  end
  if own_published or not reachable_elsewhere then return false end
  return nil
end

-- The refusal to raise for `model` on `provider`, or nil when the request may be prepared. The
-- text is stable - a fixed prefix, then `provider=<id>` and `model=<id>` - because it is what a
-- refused run or child reports, and a reader has to be able to match it. It states the real
-- reason: which protocol the id is served over, and which one this route speaks.
-- Serving observations live in SQLite, not selection files or prompts. This small
-- availability component is contained here so existing embedded hosts include it.
local function serving_sql(verb, statement, params)
  local value = host[verb](statement, json.encode(params or {}))
  if type(value)=='string' then value=json.decode(value) end
  if not value then error('provider_availability_store:the host answered nothing') end
  if value.error then
    -- A SERVING OBSERVATION THE LEDGER WILL NOT TAKE IS NOT A REFUSED REQUEST (change/start-instant,
    -- 22/11). This row records what a route did so a later turn can avoid it; a write refused because
    -- another process held the ledger says nothing about the route, and it used to end the turn before
    -- its first model call (measured: provider_availability_store, the run stopped without an answer).
    -- It is reported to the run's start window, which tells the reader once, and the observation is lost
    -- the way a dropped telemetry record is lost - named, not fatal.
    local problem = tostring(value.error)
    if dofile('lua/core/sqlite_busy.lua').observe(problem) then return {} end
    -- A TABLE THIS LEDGER COULD NOT CREATE IS THE SAME STATEMENT (change/start-instant, 22/11): the
    -- schema for these observations is created lazily on first use, and a deploy holding the write lock
    -- at that moment left every later read answering "no such table" - which used to refuse the REQUEST
    -- with provider_availability_store. Nothing is known about the route, which is exactly what an empty
    -- answer means here; the table is created on the next turn that can write.
    if problem:find('no such table', 1, true) or problem:find('unable to open', 1, true) then return {} end
    error('provider_availability_store:'..problem)
  end
  return value
end
local function serving_binding(provider)
  -- Profile is an operator-declared non-secret account label; keys never enter
  -- this binding. Rotation cannot evade a recorded block. Unlabelled accounts
  -- conservatively share the configured route's default profile.
  -- Account/profile is the authority, not an endpoint spelling. Equivalent
  -- hosts, default ports, path normalization and trailing slashes cannot reset
  -- account exhaustion. Changing endpoints is not verified account recovery.
  return host.sha256(json.encode({state.dir(), provider.id,
    env('WASM_AGENT_PROVIDER_ACCOUNT_PROFILE') or 'default'}))
end
local function serving_setup()
  serving_sql('sql_exec', 'CREATE TABLE IF NOT EXISTS provider_serving(binding TEXT PRIMARY KEY,state TEXT NOT NULL,reason TEXT NOT NULL,model TEXT NOT NULL)')
  local columns=serving_sql('sql_query','PRAGMA table_info(provider_serving)')
  for _,column in ipairs(columns) do if column.name=='generation' then return end end
  -- Additive migration keeps valid predecessor observations and their bindings.
  local ok,problem=pcall(serving_sql,'sql_exec','ALTER TABLE provider_serving ADD COLUMN generation INTEGER NOT NULL DEFAULT 0')
  if not ok then
    for _,column in ipairs(serving_sql('sql_query','PRAGMA table_info(provider_serving)')) do
      if column.name=='generation' then return end
    end
    error(problem)
  end
end
local function valid_serving(row)
  if type(row.generation)~='number' or row.generation<0 or row.generation%1~=0 or type(row.model)~='string' then return false end
  return (row.state=='blocked' and row.reason=='provider_monthly_quota' and row.model~='') or
    (row.state=='observed_serving' and row.reason=='authenticated_success' and row.model~='') or
    (row.state=='unknown' and (row.reason=='request_pending' or row.reason=='verified_recovery') and row.model=='')
end
function M.serving(model, provider)
  provider=provider or M.active()
  if not host.sql_query then return {state='unknown'} end
  serving_setup()
  local row=serving_sql('sql_query','SELECT state,reason,model,generation FROM provider_serving WHERE binding=?',{serving_binding(provider)})[1]
  if row and not valid_serving(row) then return {state='blocked',reason='provider_eligibility_corrupt'} end
  return row or {state='unknown'}
end
local function serving_request(provider, model)
  if not host.sql_query then return nil end
  serving_setup()
  local binding=serving_binding(provider)
  serving_sql('sql_exec',"INSERT OR IGNORE INTO provider_serving(binding,state,reason,model,generation) VALUES(?,'unknown','request_pending','',0)",{binding})
  local observed=M.serving(model,provider)
  if observed.state=='blocked' then error(observed.reason) end
  return {binding=binding,provider=provider.id,model=model,endpoint=provider.base_url:gsub('/+$',''),
    generation=observed.generation,state=observed.state,reason=observed.reason,observed_model=observed.model}
end
-- Only call at the real authenticated HTTP result seam; never with transcript
-- prose, tool output, catalogue responses or a stringified exception.
local function record_serving_http(provider, model, response, request)
  if not host.sql_query or provider.api_key=='' or response.error then return end
  if provider.id~='opencode-go' or tonumber(response.status)~=429 then return end
  local ok,payload=pcall(json.decode,response.body or '')
  local problem=ok and type(payload)=='table' and payload.error
  if type(problem)~='table' or problem.type~='GoUsageLimitError' or
      type(problem.metadata)~='table' or problem.metadata.limitName~='monthly' then return end
  serving_setup()
  serving_sql('sql_exec',"INSERT INTO provider_serving(binding,state,reason,model,generation) VALUES(?,'blocked','provider_monthly_quota',?,1) ON CONFLICT(binding) DO UPDATE SET state=excluded.state,reason=excluded.reason,model=excluded.model,generation=provider_serving.generation+1",
    {request.binding,model})
end
-- Internal operator recovery seam, not a model tool. The caller must verify
-- recovery independently and supply the exact binding returned by this function.
function M.serving_binding() return serving_binding(M.active()) end
-- Control-only identity discovery, separate from the eligibility observation.
function M.serving_identity(model, requested_provider)
  local active=M.active()
  if requested_provider and requested_provider~=active.id then return nil,'provider_route_unavailable' end
  local identity=json.decode(host.node_identity())
  local observation=M.serving(model,active)
  return {node_id=identity.node_id,model=model or M.settings().model,provider=active.id,
    account_profile=env('WASM_AGENT_PROVIDER_ACCOUNT_PROFILE') or 'default',
    binding=serving_binding(active),generation=observation.generation or 0}
end
function M.serving_status(requested)
  if type(requested)~='table' then return {state='unknown',reason='serving_identity_required'} end
  local current,problem=M.serving_identity(requested.model,requested.provider)
  if not current then return {state='unknown',reason=problem} end
  for _,key in ipairs({'node_id','model','provider','account_profile','binding','generation'}) do
    if current[key]~=requested[key] then return {state='unknown',reason='serving_identity_changed'} end
  end
  local value=M.serving(requested.model)
  if (value.generation or 0)~=current.generation then return {state='unknown',reason='serving_identity_changed'} end
  -- The row's model describes the last observation; quota is account-wide.
  value.observed_model=value.model
  for key,field in pairs(current) do value[key]=field end
  return value
end
function M.recover_serving(binding, evidence, operator_verified)
  if operator_verified~=true or binding~=M.serving_binding() or type(evidence)~='string' or evidence=='' then
    return {error='provider_recovery_not_verified'}
  end
  serving_setup()
  serving_sql('sql_exec',"INSERT INTO provider_serving(binding,state,reason,model,generation) VALUES(?,'unknown','verified_recovery','',1) ON CONFLICT(binding) DO UPDATE SET state='unknown',reason='verified_recovery',model='',generation=CASE WHEN typeof(provider_serving.generation)='integer' AND provider_serving.generation>=0 THEN provider_serving.generation+1 ELSE 1 END",{binding})
  return {ok=true,state='unknown'}
end
local function record_serving_success(provider, model, request, result)
  if not request or result.serving_response_model~=model or
      (result.finish_reason~='stop' and result.finish_reason~='tool_calls' and result.finish_reason~='function_call') then return end
  local active=M.active()
  if serving_binding(active)~=request.binding or active.id~=request.provider or
      active.base_url:gsub('/+$','')~=request.endpoint then return end
  -- A result owns only the snapshot preceding its request. A later block or
  -- recovery wins, including across processes and recovery/unknown ABA cycles.
  serving_sql('sql_exec',"UPDATE provider_serving SET state='observed_serving',reason='authenticated_success',model=?,generation=generation+1 WHERE binding=? AND generation=? AND state=? AND reason=? AND model=?",
    {model,request.binding,request.generation,request.state,request.reason,request.observed_model})
end
function M.unservable(model, provider)
  local availability=M.serving(model,provider)
  if availability.state=='blocked' then return availability.reason end
  provider = provider or M.active()
  model = trim(model or "")
  if model == "" or M.serves(model, provider) ~= false then return nil end
  local served_over, seen = {}, {}
  for _, entry in ipairs(catalogue_protocols(model)) do
    local where = (provider.pi_provider ~= nil and entry.provider == provider.pi_provider)
      and "this route" or ("route " .. entry.provider)
    local label = entry.api .. " (" .. where .. ")"
    if not seen[label] then seen[label] = true; served_over[#served_over + 1] = label end
  end
  -- Sorted, because the store is walked with `pairs` and a refusal a reader has to match must
  -- read the same way twice.
  table.sort(served_over)
  local transport = tostring(provider.transport)
  return "model_not_servable: provider=" .. provider.id .. " cannot serve model=" .. model ..
    "; the catalogue serves this id over " .. table.concat(served_over, ", ") ..
    " and this route speaks " .. transport .. " (" .. (TRANSPORT_WIRE[transport] or transport) .. ")" ..
    "; refused before the first provider request, nothing substituted"
end

-- Attribution: what a provider's edge is told about who is calling, and which
-- conversation this is. Matched on the *host* of the base URL rather than on the
-- profile's id, because WASM_AGENT_LLM_BASE_URL can point any profile at another
-- service, and the headers a service needs belong to the service and not to the
-- label we happened to give it.
--
-- `session` names the header that must carry the conversation id, and it is not
-- decoration. OpenCode Go documents it as a requirement - "Send a stable session
-- ID in x-opencode-session for each conversation so we can optimize routing and
-- prompt caching" - and lists clients that omit it under "Known Problematic
-- Clients". A constant satisfies "a header is present" while defeating the whole
-- point, which is what this file did: it sent the literal "wasm-agent" for every
-- conversation on the node, so every conversation shared one cache shard.
--
-- Every host a shipped profile can reach must appear here, including the ones
-- that need nothing beyond the credentials, because the entry *is* the decision.
-- M.attribution_gaps() reports the profiles that have none, and scripts/test.sh
-- asserts that list is empty - a new provider is refused until someone decides.
local ATTRIBUTION = {
  {
    host = "opencode.ai",
    session = "x-opencode-session",
    -- pi, a validated client, also sends x-opencode-client: pi. The docs do not
    -- ask for it and nothing here can show the edge reads it, so this does not
    -- invent it.
  },
  {
    -- OpenAI routes a conversation with the `prompt_cache_key` body field, which
    -- cache_params already sends per conversation, and has no session header.
    -- Declared so the absence is a decision a reader can see, not an oversight
    -- (an operator can still point WASM_AGENT_LLM_BASE_URL at it).
    host = "api.openai.com",
  },
  {
    -- Anthropic routes nothing by a session header; a conversation stays warm through the
    -- `cache_control` breakpoints the adapter places (lua/core/adapters/anthropic_messages.lua).
    host = "api.anthropic.com",
  },
}

-- The authority of a base URL, lowercased: "https://opencode.ai/zen/go/v1" gives
-- "opencode.ai". Not a URL parser - just enough to match a rule.
local function base_host(url)
  local authority = tostring(url or ""):match("^%a[%w+.-]*://([^/?#]*)")
  if not authority or authority == "" then return nil end
  authority = authority:gsub("^.*@", ""):gsub(":%d+$", "")
  if authority == "" then return nil end
  return authority:lower()
end

-- The declared rule for a provider's host, or nil when nobody has decided what
-- that host needs. A nil rule means credentials and the user agent, and never a
-- guessed session header: routing a conversation by the wrong id is worse than
-- not routing it at all, because it is invisible.
function M.attribution_rule(provider)
  -- A vaulted profile reaches its service through wa-vault, so the base URL names the vault; the
  -- service's headers are still the service's, and `upstream_host` says which service that is.
  local host = (provider and provider.upstream_host) or base_host(provider and provider.base_url)
  if not host then return nil end
  for _, rule in ipairs(ATTRIBUTION) do
    if rule.host == host then return rule end
  end
  return nil
end

-- Shipped providers whose host has no rule. scripts/test.sh asserts this is
-- empty; the names it prints are what the next person adds to ATTRIBUTION.
function M.attribution_gaps()
  local gaps = {}
  for _, provider in ipairs(M.providers()) do
    -- The claude-cli route spawns the official CLI and sends no HTTP request, so it has no headers to decide.
    if not provider.key_less and not M.attribution_rule(provider) then
      gaps[#gaps + 1] = tostring(provider.id) .. " -> " ..
        tostring(base_host(provider.base_url) or provider.base_url)
    end
  end
  return gaps
end

-- Headers for one request. `session_id` is the conversation this request belongs
-- to; a request that is not part of a conversation (the model catalogue, the
-- account's limits) passes nil and gets no session header. `cache = false` does
-- not suppress it: that flag keeps a one-off prompt out of the cache *key*, while
-- this header is what keeps the conversation on one shard at all. The applied
-- rule is returned too, so the request can record which routing it used.
local function headers_for(provider, session_id)
  local headers = {
    ["Content-Type"] = "application/json",
    ["Authorization"] = "Bearer " .. provider.api_key,
    ["Accept"] = "application/json",
    -- The provider edge rejects a default urllib/ureq-style agent string.
    ["User-Agent"] = "wasm-agent/0.1 provider-proxy",
  }
  if provider.credential_generation then headers["X-Wa-Vault-Generation"] = provider.credential_generation end
  local rule = M.attribution_rule(provider)
  if rule and rule.session and session_id and session_id ~= "" then
    headers[rule.session] = tostring(session_id)
  end
  return headers, rule
end

-- THE ONE PLACE THAT DECIDES WHICH HEADERS A REQUEST CARRIES (mission anthropic-api-is-a-provider).
--
-- Two credentials, two entirely different header sets, and mixing them is not a style problem: a
-- SUBSCRIPTION request carries OAuth betas, a claude-cli user agent and an x-app identity because the
-- account it spends is a Claude Code session; an API-KEY request carries the key and the protocol version
-- and MUST NOT carry any of that, because it is not that client and the account it spends is a balance.
-- So there is one function, it is the only caller of the adapter's header helpers, and a row asserts the
-- api-key set shares no header with the subscription's (scripts/test-anthropic-api-key.lua).
--
-- The credential is set here and nowhere else: x-api-key (raw, no scheme) for a key route - the shape the
-- model gateway's policy also declares (rust/wa-model-gateway/src/policy.rs, {"secret":
-- "ANTHROPIC_API_KEY", "header": "x-api-key", "scheme": "raw"}) - and Authorization: Bearer for every
-- other route. A vaulted route's placeholder goes where the real key would, and wa-vault replaces it on the
-- way out (vault/wa_vault.py drops both headers first).
function M.request_headers(provider, messages_api, opts)
  opts = opts or {}
  local headers, rule = headers_for(provider, opts.session_id)
  if provider.credential == "x-api-key" then
    headers["Authorization"] = nil
    headers["x-api-key"] = M.credential_value(provider)
  end
  if messages_api then
    if provider.subscription then
      messages_api.subscription_headers(headers, { managed_effort = opts.managed_effort })
    else
      -- Not a subscription: the protocol's own headers, and the subscription's removed if any path ever put
      -- one there. The adapter owns that list; this is the one call.
      messages_api.api_key_headers(headers)
    end
  end
  return headers, rule
end

-- THE KEY AS A HEADER MAY CARRY IT, and nothing else.
--
-- A key from a file, a shell variable or a paste ends in a newline nearly always, and a header value cannot
-- hold one: the live wa-vault strips both ends when it stores and when it reads (vault/wa_vault.py,
-- trim_key/read_key), and the Rust vault's own reader strips exactly one trailing newline
-- (rust/wa-vault/src/cli.rs, read_value). So ASCII whitespace at BOTH ends is not part of a key and is
-- removed here, once, at the one place a credential becomes a request.
--
-- Whitespace INSIDE is a different thing and is refused by name: a key with a space in the middle is the
-- wrong value, not a key that lost its newline, and sending it spends a request to be told 401. An EMPTY key
-- is refused the same way, before any bytes leave, with the one command that fixes it.
local function key_name(provider)
  return tostring(provider and provider.id or "provider"):gsub("[^%w]+", "_")
end

function M.credential_value(provider)
  local key = tostring(provider.api_key or "")
  key = key:gsub("^%s+", ""):gsub("%s+$", "")
  if key == "" then
    error(key_name(provider) .. "_key_refused: no key is set for this route, so nothing was sent. " ..
      M.anthropic_api_key_fix())
  end
  if key:find("%s") then
    error(key_name(provider) .. "_key_malformed: the key has whitespace inside it, which no provider key does; " ..
      "nothing was sent. Paste it whole, on one line. " .. M.anthropic_api_key_fix())
  end
  return key
end

-- EVERY HEADER WHOSE PRESENCE MAKES A REQUEST A SUBSCRIPTION ONE, by name, so a row can prove an api-key
-- request carries none of them. Read from the adapter, never spelled twice; a beta is listed under its own
-- name as well, because that is how it travels (inside anthropic-beta) and a reader has to be able to see it.
--
-- TWO HEADERS ARE DELIBERATELY NOT HERE. Accept and User-Agent are on EVERY request this client makes, and
-- what identifies the subscription in them is the VALUE it sets - a claude-cli agent string. A name-based rule
-- that called them subscription headers could never be satisfied by a correct api-key request, and a rule that
-- cannot be satisfied is a rule nobody reads. Those values are asserted on their own:
-- M.subscription_user_agent() and the adapter's SUBSCRIPTION_SYSTEM_PREFIX.
local PROTOCOL_COMMON = { ["Accept"] = true, ["User-Agent"] = true }
function M.subscription_header_names(messages_api)
  local names = { "anthropic-beta" }
  for name in pairs(messages_api and messages_api.SUBSCRIPTION_HEADERS or {}) do
    if not PROTOCOL_COMMON[name] then names[#names + 1] = name end
  end
  for _, beta in ipairs(messages_api and messages_api.SUBSCRIPTION_BETAS or {}) do names[#names + 1] = beta end
  return names
end

-- The client identity a subscription request claims in its User-Agent, for the row that proves an api-key
-- request does not claim to be that client.
function M.subscription_user_agent(messages_api)
  return messages_api and messages_api.SUBSCRIPTION_HEADERS and messages_api.SUBSCRIPTION_HEADERS["User-Agent"]
end

-- THE KEY, AND THE ONE DOOR THAT SETS IT. A refusal that says "invalid key" and stops is a dead end; this
-- names the door the route actually uses - /login in wa chat, which pastes it into wa-vault, where this node
-- can use it and cannot read it. The environment is named only for a node with no vault configured at all,
-- because that is the only node for which it is the fix.
function M.anthropic_api_key_fix()
  if vault.base("anthropic-api") then
    return "set it with /login in wa chat (Anthropic (API key)): the key goes to wa-vault, which keeps it, " ..
      "and this node never holds or prints it"
  end
  return "set ANTHROPIC_API_KEY in this node's environment, or set WASM_AGENT_VAULT_URL and paste it " ..
    "through /login in wa chat"
end

-- ANTHROPIC'S OWN ERROR VOCABULARY, in the words that say what to do (platform.claude.com/docs/en/api/errors,
-- read 02/12): 401 authentication_error is "an API key that's malformed, revoked, or expired"; 402 is
-- billing_error; 400 invalid_request_error is ALSO returned "when usage reaches an organization or workspace
-- spend limit", and 429 rate_limit_error when a usage tier's spend cap is reached.
--
-- Named, because the NAME is what acts: M.is_final never replays one of these, so a spent balance is one
-- request and not five, and the operator reads which of the two things to fix. Only the API-key route is
-- answered here - an OAuth route's 401 means its sign-in expired, and that is wa-vault's sentence to give
-- (vault/wa_vault.py), which this function therefore leaves alone.
M.ANTHROPIC_API_BALANCE_WORDS = { "credit balance", "billing_error", "spend limit", "spend cap",
  "insufficient quota", "payment" }

function M.anthropic_api_refusal(provider, status, body, retry_after_ms)
  if not provider or provider.credential ~= "x-api-key" then return nil end
  local code = tonumber(status)
  if not code then return nil end
  local text = tostring(body or ""):lower()
  local named = key_name(provider)
  if code == 401 or code == 403 then
    local where = ""
    if text:find("vault_credential_absent", 1, true) then
      where = " (wa-vault holds no key for this route)"
    elseif text:find("vault_credential_refused", 1, true) then
      where = " (wa-vault refused the key it holds)"
    end
    return named .. "_key_refused: the Anthropic API refused this key" .. where .. " (HTTP " .. tostring(code) ..
      ", authentication_error); nothing was retried. " .. M.anthropic_api_key_fix()
  end
  -- THE WORDS ONLY MEAN ANYTHING ON A STATUS THAT CAN CARRY THEM (docs/api/errors, read 02/12): 400 (a
  -- workspace spend limit), 402 (billing_error), 403 and 429 (a tier's spend cap). A 5xx whose body happens to
  -- say "payment" is an outage, not a verdict, and it must stay retryable.
  local balance = code == 402
  if not balance and (code == 400 or code == 403 or code == 429) then
    for _, word in ipairs(M.ANTHROPIC_API_BALANCE_WORDS) do
      if text:find(word, 1, true) then balance = true; break end
    end
  end
  if balance then
    -- 429 is the tier spend cap ONLY when the body says so: an ordinary rate limit answers 429 too, carries a
    -- retry-after and IS retried - this word test is what tells them apart, not the status.
    if code == 429 and retry_after_ms and not text:find("spend", 1, true) and not text:find("billing", 1, true) then
      return nil
    end
    return named .. "_balance_exhausted: the Anthropic API refused this request for billing (HTTP " ..
      tostring(code) .. "); nothing was retried - top the balance up or switch provider. " ..
      "Today's spend for this route is in /stats (lua/core/spend.lua)."
  end
  return nil
end

-- THE CATALOGUE THIS PROCESS ALREADY KNOWS, in the one table every instance of this module can see.
-- `dofile` hands each caller its own copy of this file, so a cache held in `M` was invisible to the
-- next module that asked - and the `/model` page a run in flight draws is built by another one
-- (`lua/core/local_views.lua` -> `lua/core/model_cli.lua`), so that page could never show a catalogue
-- this session had already read (mission menus-open-mid-run). `lua/core/reload.lua` is the module the
-- process keeps, which is why its store is where state that must outlive an instance lives
-- (docs/HOTRELOAD.md). Read as `reload.state("provider").catalogue[<provider id>] = {at, models}`.
local function catalogue()
  local ok, core = pcall(dofile, "lua/core/reload.lua")
  local store = ok and type(core) == "table" and type(core.state) == "function" and core.state("provider")
  if type(store) ~= "table" then
    M._cache = M._cache or {}
    return M._cache
  end
  if type(store.catalogue) ~= "table" then store.catalogue = {} end
  return store.catalogue
end

-- Model catalogue for a provider (defaults to the active one). Cached, then falls back to the
-- provider's default model so the dropdown is never empty.
-- `opts.cached` forbids the catalogue read (mission menus-open-mid-run): the `/model` page is
-- published for a reader whose run is in flight, and a snapshot may show what this process already
-- knows - never hold a turn while it asks. Absent, or false, and this is the call it always was.
function M.list_models(id, opts)
  opts = opts or {}
  local provider = nil
  if id then
    for _, candidate in ipairs(M.providers()) do
      if candidate.id == id then provider = candidate end
    end
  end
  provider = provider or M.active()
  local cache = catalogue()
  local now = (host and host.now and host.now()) or 0
  local entry = cache[provider.id]
  if entry and (now - entry.at) < 300 then return entry.models end
  -- A route that declares its ids lists them: the subscription has no catalogue door to ask.
  if (provider.transport == "anthropic-messages" or provider.id == openai_sub.id) and type(provider.models) == "table" then
    local models = {}
    for _, id in ipairs(provider.models) do
      if M.serves(id, provider) ~= false then models[#models + 1] = id end
    end
    return models
  end

  -- The catalogue is a network read: a caller that may not wait answers "not known here" instead
  -- (nil, not an empty list - "not read yet" and "this provider lists nothing" are different facts).
  if opts.local_store then
    local store = provider.pi_provider and pi_store()
    local profile = store and store[provider.pi_provider]
    local known = {provider.default_model}
    for _, entry in pairs(type(profile)=='table' and profile.models or {}) do
      if type(entry)=='table' and type(entry.id)=='string' and entry.api==provider.transport then
        known[#known+1] = entry.id
      end
    end
    table.sort(known)
    return known
  end
  if opts.cached then return nil end

  local models = {}
  if provider.api_key ~= "" then
    pcall(function()
      local url = provider.base_url:gsub("/+$", "") .. "/models"
      -- Listing models is not part of a conversation, so no session id is sent.
      local headers = headers_for(provider)
      local response = json.decode(host.http("GET", url, json.encode(headers), ""))
      if response and tonumber(response.status) == 200 then
        local ok, payload = pcall(json.decode, response.body)
        if ok and type(payload) == "table" and type(payload.data) == "table" then
          for _, item in ipairs(payload.data) do
            if type(item) == "table" and type(item.id) == "string"
                and M.serves(item.id, provider) ~= false then
              models[#models + 1] = item.id
            end
          end
        end
      end
    end)
  end
  if #models == 0 then models[1] = provider.default_model end

  cache[provider.id] = { at = now, models = models }
  return models
end

-- Rolling usage limits from the provider (`rolling` = 5h, `weekly` = 7d,
-- `monthly` = 30d), each `{status, percent, resetsAt}`. Cached briefly.
-- `provider_id` asks about one provider rather than the active one (`/status` lists them all).
-- The limits the provider publishes, read by the HOST on its own thread and never on this one.
--
-- It used to be a blocking `host.http` GET here, which is fine between runs and impossible mid-run:
-- the interpreter is inside the turn, so a `/status` opened mid-run had nothing to draw and told the
-- reader to come back between runs. The door (`host.limits_start` / `limits_poll`) answers at once
-- and does the GET on a thread of the host's own; this function only starts a read when one is due
-- and answers whatever the door has.
--
-- Returns the usage object (the three windows), a named failure, its AGE in seconds, and the door's
-- state ("ready", "loading", "failed", "none") - so a caller can draw a spinner, draw bars with
-- their age, or draw one line saying why, without ever waiting.
-- A route whose windows arrive on its replies (limits_from_replies): lua/core/observed_limits.lua keeps the last reading.
function M.observe_limits(provider_id, headers) return dofile("lua/core/observed_limits.lua").observe(provider_id, headers) end

function M.limits(provider_id)
  local provider = M.active()
  if provider_id and provider_id ~= provider.id then
    provider = nil
    for _, item in ipairs(M.providers()) do if item.id == provider_id then provider = item end end
    if not provider then return {}, "unknown provider", nil, "failed" end
  end
  if provider.id == openai_sub.id then
    if provider.api_key=="" then return {}, "sign in with /login", nil, "failed" end
    local ok,limits,_,scope=pcall(openai_sub.limits)
    if not ok or type(limits)~="table" or not next(limits) then
      return {}, "ChatGPT usage unavailable", nil, "failed"
    end
    return limits,nil,0,"ready",scope
  end
  if provider.limits_from_replies then return dofile("lua/core/observed_limits.lua").read(provider.id) end
  local configured = provider.api_key ~= ""
  if not configured then return {}, "provider not configured", nil, "failed" end
  if not (host and host.limits_start and host.limits_poll) then return {}, "this host has no limits door", nil, "failed" end
  local id = provider.id
  local held = {}
  local ok, text = pcall(host.limits_poll, id)
  if ok and type(text) == "string" then held = json.decode(text) or {} end
  -- Due: nothing at all, a failed read to retry, or a reading past the window the panel refreshes at.
  local age = tonumber(held.age_s)
  local due = held.state == "none" or held.state == "failed" or (held.state == "ready" and (age or 0) >= 30)
  if due and held.state ~= "loading" then
    -- The read starts now and answers later; THIS call still draws what the door already had -
    -- a failure stays a failure line while its retry is in flight, and old bars stay on screen
    -- with their age. Only a door that has nothing at all is reported as loading.
    -- The provider, and nothing else: the host resolves the URL itself (Fable, 26/11).
    pcall(host.limits_start, id)
    -- A DOOR THAT HAD NOTHING IS WAITED FOR, BRIEFLY (27/11, main-health on 702e4342): the first
    -- `/status` between runs drew "loading limits..." and nothing repainted it - the panel only redraws on
    -- a key, so the reader who asked once saw a spinner and the reading that arrived a moment later was
    -- never drawn. The read is a small GET on the host's own thread; waiting for its FIRST answer is
    -- bounded here (12 x 25 ms = 300 ms, well inside the panel's own budget) and only when the door had
    -- no reading at all. A failure or an old reading is still drawn as it is, never waited on.
    if held.state == nil or held.state == "none" then
      for _ = 1, 12 do
        if type(host.sleep) == "function" then pcall(host.sleep, 25) end
        local more, again = pcall(host.limits_poll, id)
        if more and type(again) == "string" then
          local next_held = json.decode(again)
          if type(next_held) == "table" and next_held.state ~= nil and next_held.state ~= "none" and next_held.state ~= "loading" then
            held = next_held
            break
          end
        end
      end
    end
  end
  local failure = held.error and redact.text(tostring(held.error)) or nil
  local state = held.state
  if state == nil or state == "none" then state = "loading" end
  return type(held.usage) == "table" and held.usage or {}, failure, tonumber(held.age_s), state
end

-- Prompt-cache routing. Providers cache the *prefix* of a request (system +
-- tools + history) and reuse it when the prefix is byte-identical. A routing key
-- pins a conversation to the same cache shard so it is not scattered.
local function clamp_cache_key(value)
  local text = tostring(value or ""):gsub("[^%w_-]", "")
  if text == "" then return nil end
  return text:sub(1, 64)
end

-- `auto` (default) sends the key only to providers known to honour it;
-- `on` forces it; `off` disables it. `opts.cache == false` marks a one-off
-- request (summarisation): it gets no conversation routing key. This does NOT
-- disable a provider's automatic prefix caching.
function M.cache_params(opts)
  opts = opts or {}
  if opts.cache == false then return {} end
  local mode = host.getenv("WASM_AGENT_PROMPT_CACHE_KEY") or "auto"
  if mode == "off" then return {} end
  local session_id = opts.session_id
  if not session_id or session_id == "" then return {} end
  local settings = M.settings()
  local is_openai = settings.base_url:find("api%.openai%.com") ~= nil
  if mode ~= "on" and not is_openai then return {} end
  local params = { prompt_cache_key = clamp_cache_key(host.sha256(session_id)) }
  local retention = host.getenv("WASM_AGENT_PROMPT_CACHE_RETENTION")
  if retention and retention ~= "" then params.prompt_cache_retention = retention end
  return params
end

-- Per-model rates in USD per million tokens, from WASM_AGENT_MODEL_RATES:
--   {"deepseek-v4.1-flash":{"input":0.28,"output":0.42,"cacheRead":0.028,"cacheWrite":0.28}}
-- No rates are invented here: unset means we report tokens and no cost.
-- Context budget for a model: the window, and how much of it to reserve for
-- the reply. Per model, because switching models must not silently keep the
-- previous window - that shows up as provider failures instead of compaction.
-- `M.limits` above is unrelated: those are the account's rate limits for the UI.
--
-- The window is looked up by model (lua/core/model_window.lua) rather than read from one
-- global, because the global cannot be right for more than one model: with a single
-- WASM_AGENT_LLM_CONTEXT=128000 the agent compacted a 1000000-token model at ~96000
-- tokens, ten times too early, and "compacted" is not an error so nothing said so.
-- WASM_AGENT_MODEL_LIMITS still overrides everything, and the old global is kept as the
-- last-resort fallback so no existing deployment changes behaviour by surprise.
-- Does this model take image input? The per-model fact lives in lua/core/model_window.lua (where the
-- other per-model facts are, with the same override chain); this is the name callers use.
function M.image_input(model)
  return windowlib.image_input(model)
end

function M.budget(model)
  local window = windowlib.for_model(model)
  if M.active().id==openai_sub.id then
    local entry=openai_sub.catalogue().window(model)
    if entry then window={context=entry.context_window,output=entry.max_output,source="openai-sub-catalogue"} end
  end
  local budget = {
    context = window.context,
    source = window.source,
    output = window.output,
  }
  local reserve = tonumber(host.getenv("WASM_AGENT_COMPACT_RESERVE"))
  local keep = tonumber(host.getenv("WASM_AGENT_COMPACT_KEEP"))
  if reserve and keep then
    budget.reserve, budget.keep = reserve, keep
  else
    local r, k = windowlib.policy(budget.context)
    budget.reserve = reserve or r
    budget.keep = keep or k
  end
  -- A per-model override may still narrow the window (a proxy, a cheaper tier).
  local raw = host.getenv("WASM_AGENT_MODEL_LIMITS")
  if raw and raw ~= "" and model and model ~= "" then
    local ok, parsed = pcall(json.decode, raw)
    local entry = ok and type(parsed) == "table" and parsed[model] or nil
    if type(entry) == "table" then
      if tonumber(entry.context) then
        budget.context = tonumber(entry.context)
        budget.source = "env-WASM_AGENT_MODEL_LIMITS"
        local r, k = windowlib.policy(budget.context)
        budget.reserve = tonumber(entry.reserve) or r
        budget.keep = tonumber(entry.keep) or k
      end
      budget.reserve = tonumber(entry.reserve) or budget.reserve
      budget.keep = tonumber(entry.keep) or budget.keep
    end
  end
  if budget.context>0 then
    budget.reserve=math.min(budget.reserve,math.max(1000,math.floor(budget.context/4)))
    budget.keep=math.min(budget.keep,math.max(1000,math.floor(budget.context/2)))
    local soft=tonumber(host.getenv('WASM_AGENT_CONTEXT_BUDGET'))
    budget.trigger=math.max(0,math.min(budget.context-budget.reserve,soft and soft>0 and soft or math.huge))
  end
  return budget
end
function M.rates(model)
  local raw = host.getenv("WASM_AGENT_MODEL_RATES")
  if not raw or raw == "" then return nil end
  local ok, table_ = pcall(json.decode, raw)
  if not ok or type(table_) ~= "table" then return nil end
  return table_[model or M.settings().model]
end

-- Follow Pi's per-model compatibility contract; an unknown model stays unknown.
-- Only public model metadata is read from Pi's local store, never credentials.
-- THE CLAUDE SUBSCRIPTION'S THINKING, per model, from pi (github.com/earendil-works/pi @356d346e48a8).
-- Kept here, not read from the operator's pi store: the store's level maps use JSON null for "not offered"
-- (`minimal: null`), which a decoded Lua table cannot tell from "not listed", and the levels pi offers
-- depend on that difference (packages/ai/src/models.ts:1318-1327, getSupportedThinkingLevels: a null
-- level is refused, xhigh/max only when mapped, the rest offered).
--   * Opus/Sonnet/Haiku 5.5: CLAUDE_55_THINKING_LEVELS (packages/ai/catalog/families/anthropic.ts, end of
--     file: minimal null, low..max mapped) -> low, medium, high, xhigh, max (pinned by
--     packages/ai/test/supports-xhigh.test.ts:26-57). `off` is not offered: Anthropic rejects
--     `thinking: {type: "disabled"}` on these models (families/anthropic.ts, cannotTurnThinkingOff).
--   * Fable 5.2: `thinkingLevelMap: { off: null }` (packages/ai/catalog/providers/anthropic.ts:34) plus
--     the family's xhigh/max (families/anthropic.ts, applyClaudeFamilyRules `fable-5`) -> minimal..max,
--     minimal sent as effort "low" (packages/ai/src/api/anthropic-messages.ts:1071-1088).
--   * All four take per-message effort (supportsClaudeMidConvoEffort, families/anthropic.ts), so pi sends
--     its managed-effort shape for them (anthropic-messages.ts:1430-1441); the adapter builds it.
--   * 128000 output tokens (packages/ai/catalog/providers/anthropic.ts:31; supports-xhigh.test.ts:31,47).
--   * The default level is pi's: DEFAULT_THINKING_LEVEL = "medium" (packages/coding-agent/src/core/defaults.ts:3).
local CLAUDE_55_LEVELS = { low = "low", medium = "medium", high = "high", xhigh = "xhigh", max = "max" }
-- THE EFFORT EACH MODEL ASKS AT BY DEFAULT, per its own page (platform.claude.com/docs/en/models/overview,
-- read 02/12: Fable high, Opus medium, Sonnet high, Haiku medium). Only the api-key route uses it: the
-- subscription route's default stays pi's "medium", which is what /reasoning showed before this change.
M.ANTHROPIC_API_DEFAULT_EFFORT = {
  ["claude-fable-5-2"] = "high", ["claude-opus-5-5"] = "medium",
  ["claude-sonnet-5-5"] = "high", ["claude-haiku-5-5"] = "medium",
}
M.ANTHROPIC_THINKING = {
  ["claude-opus-5-5"] = CLAUDE_55_LEVELS,
  ["claude-sonnet-5-5"] = CLAUDE_55_LEVELS,
  ["claude-haiku-5-5"] = CLAUDE_55_LEVELS,
  ["claude-fable-5-2"] = { minimal = "low", low = "low", medium = "medium", high = "high", xhigh = "xhigh", max = "max" },
}

function M.capabilities(model)
  local provider_id = M.active().id
  if provider_id == openai_sub.id then
    return {reasoning=true,compat={supportsReasoningEffort=true},levels=openai_sub.levels(model),
      default_level="low",source="openai-sub-catalogue"}
  end
  if provider_id == "anthropic" and M.ANTHROPIC_THINKING[model] then
    return {reasoning=true, compat={forceAdaptiveThinking=true, supportsMidConvoEffort=true},
      levels=M.ANTHROPIC_THINKING[model], default_level="medium", max_output=128000,
      source="pi-anthropic-catalog"}
  end
  -- AN ANTHROPIC API KEY (mission anthropic-api-is-a-provider): the same models and levels, and NOT the
  -- subscription's per-message effort. pi's effort markers exist so an OAuth session keeps its cached prefix
  -- across a /reasoning change; the API itself takes one top-level effort per request, which is what the
  -- api-key branch of the adapter sends. supportsMidConvoEffort=false is that statement, and it is what keeps
  -- the subscription's betas off this route. Max output 128K and the default effort per model are
  -- Anthropic's own (platform.claude.com/docs/en/models/*/overview, read 02/12).
  if provider_id == "anthropic-api" and M.ANTHROPIC_THINKING[model] then
    return {reasoning=true, compat={forceAdaptiveThinking=true, supportsMidConvoEffort=false},
      levels=M.ANTHROPIC_THINKING[model], default_level=M.ANTHROPIC_API_DEFAULT_EFFORT[model] or "medium",
      max_output=128000, source="anthropic-docs-2026-12-02"}
  end
  local store = pi_store()
  local profile = store and store[provider_id]
  if type(profile)=="table" then
    for _, entry in pairs(profile.models or {}) do
      if entry.id==model then
        return {reasoning=entry.reasoning==true, compat=entry.compat or {},
          levels=entry.thinkingLevelMap, max_output=entry.maxTokens,
          source="pi-model-store"}
      end
    end
  end
  if provider_id=="opencode-go" and windowlib.WINDOWS[model] then
    return {reasoning=true,compat={thinkingFormat="deepseek",maxTokensField="max_tokens",
      requiresReasoningContentOnAssistantMessages=true},
      levels={low="low",high="high",max="max"},max_output=windowlib.WINDOWS[model].output,
      source="pi-compatible-deepseek"}
  end
  return {reasoning=false,compat={},source="unknown"}
end

local function reasoning_key(model)
  return "reasoning." .. host.sha256(M.active().id .. ":" .. model)
end

function M.reasoning(model)
  model = model or M.settings().model
  if M._pinned and M._pinned.settings.model==model then return M._pinned.reasoning end
  local cap = M.capabilities(model)
  local levels = {}
  if cap.reasoning then
    if cap.levels then
      for _, name in ipairs({"off","minimal","low","medium","high","xhigh","max","ultra","persistent"}) do
        if type(cap.levels[name])=="string" then levels[#levels+1]=name end
      end
    elseif cap.compat.thinkingFormat=="deepseek" then levels={"low","high"}
    elseif cap.compat.supportsReasoningEffort==true then levels={"low","medium","high"} end
  end
  local selected = read_state(reasoning_key(model)) or env("WASM_AGENT_REASONING")
  local valid=false
  for _, level in ipairs(levels) do if level==selected then valid=true end end
  if not valid then
    selected="provider"
    local default = cap.default_level or "high"
    for _, level in ipairs(levels) do if level==default then selected=level end end
  end
  -- The store's flag is a claim about the provider, and a conservative one: this provider
  -- accepts an assistant message that carries no reasoning_content at all (measured: both
  -- shapes answered 200), so replaying every prior thought on every request is a choice,
  -- not a requirement. An operator can turn it off; the model still sees its own answers
  -- and its own tool calls.
  --
  -- The choice must stay all-or-nothing, and that is a cache rule, not a taste. A thought
  -- is sent in full during its own turn; a policy that later replaces it with an empty
  -- field changes a message that was already sent, so the provider's longest-common-prefix
  -- ends there and every message after it is recomputed at the full input rate. Measured
  -- with the provider's own prefix_audit: full replay and consistent omission are
  -- `append_only` across turns, while emptying a sent thought is `rewritten`. Input bills
  -- at ~50x the cache-read rate, and the recomputed suffix contains the dropped reasoning,
  -- so a partial replay costs far more than the cached read it saves. Do not add a
  -- "window", "keep the last N thoughts", or any other partial replay: it is a net loss
  -- and it breaks the prefix the cache depends on. The real lever is to produce less
  -- reasoning (`WASM_AGENT_REASONING`), which stays append-only.
  local replay = cap.compat.requiresReasoningContentOnAssistantMessages == true
  local override = env("WASM_AGENT_REASONING_REPLAY")
  if override == "0" or override == "false" then replay = false end
  if override == "1" or override == "true" then replay = true end
  return {supported=#levels>0,levels=levels,selected=selected,source=cap.source,
    configured=read_state(reasoning_key(model)) or env("WASM_AGENT_REASONING"),
    replay=replay}
end

function M.set_reasoning(level, revision)
  local result = state.mutate(function()
  local model=M.settings().model
  for _, allowed in ipairs(M.reasoning(model).levels) do
    if level==allowed then write_state(reasoning_key(model),level); return {ok=true} end
  end
  return {ok=false,error="unsupported_reasoning_level"}
  end, revision)
  return result.ok, result.error
end

-- Selection changes apply at the next user turn, not halfway through a tool
-- exchange on another worker. Credentials remain only in memory, never telemetry.
function M.pin(scope)
  -- THE SELECTION A RUN PINS IS ITS SESSION'S (Victor 06/12). `scope.session_id` names it; the session
  -- adopts the selection it would have read on its first run (its parent's for a child, else the node
  -- default) and from then on a `/provider` or `/model` in another session cannot move it. A child placed
  -- on its own route or model carries that in `scope.selection`, written to ITS row only.
  local session = type(scope)=='table' and scope.session_id or nil
  if session == '' then session = nil end
  if session then
    M._scope_before = { value = state.set_scope(session), session = session }
    -- Read-only here: a run must start while another process holds the ledger's write lock
    -- (scripts/test-start-instant.lua). The row is written when the run ends (M.unpin).
    state.adopt(session, { from = scope.parent_session_id, values = scope.selection })
  end
  state.with_snapshot(function()
  local profile,settings=M.active(),M.settings()
  if vault.base(profile.id) then
    local status = vault.status(profile.id)
    profile.credential_generation = status and status.providers[profile.id] and status.providers[profile.id].generation or 'unknown'
  end
  local reasoning=M.reasoning(settings.model)
  M._pinned={provider=profile,settings=settings,reasoning=reasoning}
  M._pinned.revision=state.revision()
  end)
end
function M.unpin()
  M._pinned=nil
  -- Restore the scope the pin replaced (a CLI process keeps its own session scoped between turns).
  if M._scope_before then
    state.persist(M._scope_before.session)
    state.set_scope(M._scope_before.value); M._scope_before=nil
  end
end

-- Read or change the selection AS a session, outside a run: the status of a named conversation, and
-- the `/provider` `/model` `/reasoning` a window sends for the conversation it is showing. No session
-- named is the node default, exactly as before.
function M.with_session(session, fn)
  if not session or session == '' then return fn() end
  local before = state.set_scope(session)
  local results = table.pack(pcall(fn))
  state.set_scope(before)
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- A process that IS one session (the `wa` CLI): scope it once, and adopt, so what its footer shows and
-- what `/model` changes are this session's from the first prompt.
function M.scope_session(session)
  if not session or session == '' then return state.set_scope(nil) end
  local before = state.set_scope(session)
  state.adopt(session)
  return before
end
function M.session_owns_selection(session) return state.owned(session) end

function M.selection_revision() return M._pinned and M._pinned.revision or state.revision() end
function M.with_selection(fn) return state.with_snapshot(fn) end

function M.request_options(model, messages, opts)
  opts=opts or {}
  local cap=M.capabilities(model)
  local reasoning=M.reasoning(model)
  local fields={}
  if reasoning.supported then
    local effort=(cap.levels or {})[reasoning.selected] or reasoning.selected
    if cap.compat.thinkingFormat=="deepseek" then
      fields.thinking={type="enabled"}
      if cap.compat.supportsReasoningEffort~=false then fields.reasoning_effort=effort end
    elseif cap.compat.supportsReasoningEffort==true then fields.reasoning_effort=effort end
  end
  local maximum=tonumber(opts.max_output or env("WASM_AGENT_LLM_MAX_OUTPUT")) or tonumber(cap.max_output)
  local budget=M.budget(model)
  if maximum and maximum>0 then
    local estimate=opts.context_tokens or telemetry.estimate_messages(messages)
    if budget.context>0 then maximum=math.min(maximum,math.max(1,budget.context-estimate-4096)) end
    if budget.output>0 then maximum=math.min(maximum,budget.output) end
    local field=env("WASM_AGENT_LLM_MAX_OUTPUT_FIELD") or cap.compat.maxTokensField or "max_tokens"
    if field~="max_tokens" and field~="max_completion_tokens" then error("invalid_output_cap_field") end
    fields[field]=math.floor(maximum)
  end
  return fields,{reasoning=reasoning,output_limit=maximum,compatibility_source=cap.source}
end

-- Spellings providers use for "the request was too large". A list rather than one regex
-- because there is no shared vocabulary; this is the half of the signal that is legible.
local OVERFLOW_TEXT = {
  "prompt is too long", "request_too_large", "input is too long for requested model",
  "exceeds the context window", "maximum context length", "input token count",
  "maximum prompt length", "reduce the length of the messages",
  "context length exceeded", "context_length_exceeded", "too many tokens",
  "token limit exceeded", "exceeds the maximum allowed input length",
  "exceeds the available context size", "context window exceeds limit",
  "exceeded model token limit", "prompt too long", "range of input length should be",
}

-- Does this provider error mean "the request was too large"?
--
-- The status is the reliable half; the body often is not. This deployment answers a
-- too-large request with a bare `{"model":"deepseek-v4.1-flash"}` and no words at all,
-- so a body-pattern list alone would never fire - and the thread would re-send the same
-- oversized request on every later turn, never answering. The fallback is size: a 400 or
-- 413 on a request that already fills most of the window is an overflow whatever it says.
-- `context_tokens` is the caller's own count and `limit` the window it believes it has;
-- the 3/4 threshold keeps a small malformed request from being mistaken for a large one.
function M.is_overflow_error(problem, context_tokens, limit)
  local text = tostring(problem or ""):lower()
  -- A throttling error that happens to mention tokens is not an overflow.
  if text:find("rate limit", 1, true) or text:find("too many requests", 1, true)
      or text:find("throttl", 1, true) then
    return false
  end
  for _, pattern in ipairs(OVERFLOW_TEXT) do
    if text:find(pattern, 1, true) then return true end
  end
  local status = text:match("provider_http_(%d+)")
  if (status == "400" or status == "413") and (limit or 0) > 0
      and (context_tokens or 0) >= limit * 0.75 then
    return true
  end
  return false
end

-- A request that never received response headers cannot have returned a tool call for this process
-- to execute. That makes it the one provider timeout safe enough for a bounded replay. It is still
-- possible the upstream completed and billed the inference before its edge lost the response, so the
-- retry count is explicit and operator-disableable rather than a general retry policy.
-- How long a provider call may take to produce its first response before this process calls it
-- stalled. The process-wide HTTP deadline (`WASM_AGENT_HTTP_RESPONSE_TIMEOUT`, 120s) is the node's
-- safety net for every endpoint; a model call gets its own, shorter one so a dead gateway surfaces
-- in minutes rather than after three long attempts (measured 10/11, session a073ee85: a 12-minute
-- stall, three `timeout: receive response` failures, and an empty assistant row). 0 disables the
-- per-call deadline and leaves the process-wide timeouts in charge.
--
-- 18/11 (session 100c54ab): a flat 90 s was the wrong shape. The provider reads the prompt before it
-- writes the first token, so the honest wait grows with the request: what is generous for a 4k-token
-- request is a FALSE stall on a 200k-token one, and the run then died of a deadline this process had
-- set too tight. The deadline is the base (90 s, or the operator's
-- WASM_AGENT_PROVIDER_FIRST_RESPONSE_SECONDS) plus one second for every extra TOKENS_PER_SECOND of
-- context past FREE_TOKENS, capped - so it scales with the request instead of being one number for
-- every request, and a request that is genuinely dead still surfaces in minutes.
M.FIRST_RESPONSE_BASE_SECONDS = 90
M.FIRST_RESPONSE_CEILING_SECONDS = 300
M.FIRST_RESPONSE_FREE_TOKENS = 32000
M.FIRST_RESPONSE_TOKENS_PER_SECOND = 4000
function M.first_response_seconds(context_tokens)
  local base = M.FIRST_RESPONSE_BASE_SECONDS
  local raw = host.getenv("WASM_AGENT_PROVIDER_FIRST_RESPONSE_SECONDS")
  local value = (raw ~= nil and raw ~= "") and tonumber(raw) or nil
  if value ~= nil then
    if value <= 0 then return 0 end
    base = math.max(10, math.floor(value))
  end
  local tokens = tonumber(context_tokens) or 0
  local extra = math.ceil(math.max(0, tokens - M.FIRST_RESPONSE_FREE_TOKENS) / M.FIRST_RESPONSE_TOKENS_PER_SECOND)
  return math.min(M.FIRST_RESPONSE_CEILING_SECONDS, base + extra)
end

-- The host marks a call that hit this deadline with `provider_stalled`; the marker survives the
-- `provider_error: ` prefix, so a reader can tell "the provider stalled" from "the provider refused".
function M.is_stalled(problem)
  return tostring(problem or ""):find("provider_stalled", 1, true) ~= nil
end

-- A STALL IS A PAUSE, NOT AN ENDING (mission turn-survives-a-provider-stall, item 1).
--
-- `is_transient` refuses a response timeout on purpose: the short replay inside this module already
-- fired, so what is left is the provider needing longer than its deadline. That refusal is why a stall
-- used to END the run - and, one self-wake later, the turn. The retry now happens INSIDE the same run
-- (agent.lua's transient loop takes this class), so the turn id, its step count, its clock and its
-- deltas continue, and the person reads one pause instead of a new prompt row.
--
-- The budget is stated here and nowhere else: the default is the original request plus one
-- pause-retry; 1 turns the pause off explicitly, and anything below 1 or above 4 is clamped rather than
-- trusted (a stall with "no retry" must be said on purpose).
M.STALLED_ATTEMPTS = 2

-- The clamp, as a pure function of a value: no environment read in product code, ever - a budget that can
-- be changed by whoever starts the process is not a budget anyone can reason about. A row hands this a
-- number directly, which is how the bounds are pinned.
function M.clamped_stalled_attempts(value)
  local n = tonumber(value)
  if n == nil then return M.STALLED_ATTEMPTS end
  n = math.floor(n)
  if n < 1 then return 1 end
  if n > 4 then return 4 end
  return n
end

function M.stalled_attempts()
  return M.STALLED_ATTEMPTS
end

-- The pause before the next attempt: 2 s, 4 s, 8 s ... capped at 30 s and jittered, so two nodes that
-- stall together do not re-ask together.
function M.stalled_backoff_ms(attempt)
  local step = math.max(0, (tonumber(attempt) or 1) - 1)
  local base = math.min(30000, 2000 * (2 ^ step))
  return math.floor(base * (0.75 + math.random() * 0.5))
end

-- The named event. Same shape as the update banner's bus fact (schema + version + ids + a bounded
-- excerpt), published to the durable bus so a hook or a wake can subscribe to it, and best effort:
-- an event that cannot be published must not replace the failure it reports.
M.STALLED_TOPIC = "wa.provider.stalled"
function M.announce_stalled(problem, opts)
  local fact = { schema = M.STALLED_TOPIC, schema_version = 1,
    session_id = opts and opts.session_id or nil, run_id = opts and opts.run_id or nil,
    deadline_seconds = M.first_response_seconds(opts and opts.context_tokens),
    detail = tostring(problem or ""):sub(1, 400), at = math.floor(host.now() * 1000) }
  if host.bus_publish then pcall(host.bus_publish, M.STALLED_TOPIC, json.encode(fact)) end
  local ok, answer = pcall(function()
    return dofile("lua/core/selfloop.lua").publish("provider.stalled", fact,
      { session_id = fact.session_id, user_id = opts and opts.user_id or nil })
  end)
  return ok and type(answer) == "table" and answer.ok == true
end

-- The one predicate the response-timeout replay and the failure message agree on: this request got no
-- response headers before its first-response deadline, so no tool call can have come back from it and
-- nothing was dispatched. Two shapes count as that fact:
--
--   * the transport's own words ("timeout: receive response" - ureq's TimeoutReason::RecvResponse);
--   * the host's marker ("provider_stalled", host.rs), whatever words the transport used: the marker is
--     added exactly when the per-call deadline expired, which is the case this replay exists for. A
--     gateway or an edge that words its silence differently used to slip past the old predicate and end
--     the turn with no replay at all - the measured "nothing was retried" (18/11).
--
-- A CONNECT timeout is neither: nothing was sent, so it belongs to the patient connection bucket below.
function M.is_response_timeout(problem)
  local text=tostring(problem or ""):lower()
  if text:find("timeout: connect",1,true) or text:find("connect: timeout",1,true) then return false end
  if text:find("provider_error: timeout: receive response", 1, true) then return true end
  return text:find("provider_stalled", 1, true) ~= nil
end

function M.response_timeout_retries()
  local raw = env("WASM_AGENT_PROVIDER_RESPONSE_RETRIES")
  if raw == nil or trim(raw) == "" then return 1 end
  local count = tonumber(raw)
  if not count then return 1 end
  return math.max(0, math.min(3, math.floor(count)))
end

-- The wait before the replay. It used to be zero: the second attempt left within milliseconds of the
-- first, hit the same dead gateway, and the run read as if nothing had been retried at all (18/11).
-- 2, 4, 8 s, jittered and capped, the same shape as the other provider waits here - a gateway that
-- stalled once is usually busy, and asking again immediately only spends the second deadline.
function M.response_timeout_backoff_ms(attempt)
  local seconds = math.min(8, 2 ^ math.max(1, tonumber(attempt) or 1))
  return math.floor(seconds * 1000 * (0.75 + math.random() * 0.5))
end

-- A failure the provider may not repeat if asked again a little later: rate limiting, an overloaded
-- or restarting upstream, a dropped connection, a stream cut before it finished. None of these returned
-- a tool call that ran, so replaying the same request is safe. A monthly-quota 429 is not retried here:
-- `record_serving_http` marks the route blocked and the next attempt is refused before it is sent.
local TRANSIENT_STATUS = { ["408"]=true, ["409"]=true, ["425"]=true, ["429"]=true, ["500"]=true,
  ["502"]=true, ["503"]=true, ["504"]=true, ["529"]=true }
local TRANSIENT_TEXT = { "connection reset", "connection refused", "broken pipe", "timed out", "timeout",
  "connection closed", "unexpected eof", "dns", "temporarily unavailable", "overloaded",
  -- A dropped LOCAL link is the one failure where waiting is obviously right: the request
  -- produced no answer and the network is expected to come back. "Peer disconnected" is what
  -- the native transport reports when the socket dies mid-read (measured: a Wi-Fi outage
  -- ended a run that should have waited for the link).
  "peer disconnected", "network is unreachable", "network unreachable",
  "temporary failure in name resolution", "connection aborted",
  -- The same host-side abort the patient connection bucket below carries. It belongs in BOTH lists
  -- on purpose: the agent replays only a failure that is also retryable, so a connection pattern
  -- present in one list alone silently disables the retry it was added for.
  "connection was aborted", "os error 10053" }

-- A BODY THAT WENT QUIET MID-ANSWER IS A PAUSE, NOT AN ENDING (mission body-timeout-never-ends-a-run, item 3;
-- Victor 01/12: "if provider hangs, it should keep on retrying until it gets back and we keep on moving
-- seamlessly"). The provider accepted the request and then stopped talking; no tool call can have come back
-- from it, so re-asking the same step is safe - and until 01/12 the run ended instead, because
-- `is_response_timeout` wants the literal "receive response" and the generic transient budget is opt-in.
--
-- Two shapes count, and they are the same fact: the transport's own words ("timeout: receive body", ureq's
-- TimeoutReason::RecvBody) and the host's marker, which also names the bound that fired, its size and who set
-- the request's total (host.rs, http_transport::StreamControl::explain). The marker is deliberately NOT
-- "provider_stalled": a lost response and a lost body are different budgets and different predicates.
function M.is_body_timeout(problem)
  local text = tostring(problem or ""):lower()
  if text:find("provider_body_stalled", 1, true) then return true end
  return text:find("timeout: receive body", 1, true) ~= nil
end

-- A REQUEST'S OWN DEADLINE that expired in the body is NOT the same failure: the time this run was given is
-- spent, so asking again spends the same budget twice. It keeps its own name, and the text says whose
-- deadline it was and how long it was (http_transport::StreamControl::explain).
function M.is_request_deadline(problem)
  local text = tostring(problem or ""):lower()
  return text:find("the request's own deadline of", 1, true) ~= nil
end

function M.is_transient(problem)
  local text = tostring(problem or ""):lower()
  -- Lost response headers have their own, deliberately smaller budget (`response_timeout_retries`).
  if M.is_response_timeout(text) then return false end
  -- A body that went quiet has its OWN budget and its own line (body_timeout_retries below); the generic
  -- transient bucket is opt-in and defaults to 0, which is exactly how this class ended a run unnoticed.
  if M.is_body_timeout(text) then return false end
  if M.is_request_deadline(text) then return false end
  -- Errors arrive with Lua's `file:line:` prefixes, so the markers are found, not anchored.
  local status = text:match("provider_http_(%d+)")
  if status then return TRANSIENT_STATUS[status] == true end
  if text:find("provider_error:", 1, true) then
    for _, pattern in ipairs(TRANSIENT_TEXT) do
      if text:find(pattern, 1, true) then return true end
    end
  end
  return false
end

-- The failures a replay cannot repair: the request itself, the credential, the model or the content
-- was refused. Allow-listed by status and by text, because the brief's rule is "unknown is not
-- final" - a failure this file does not recognise must be retried a bounded number of times and
-- then named, never treated as terminal on the strength of not matching anything.
local FINAL_STATUS = { ["400"]=true, ["401"]=true, ["403"]=true, ["404"]=true, ["405"]=true,
  ["413"]=true, ["415"]=true, ["422"]=true }
local FINAL_TEXT = { "invalid api key", "invalid_api_key", "incorrect api key", "unauthorized",
  "permission denied", "forbidden", "authentication failed", "unauthenticated",
  "model not found", "unknown model", "model_does_not_exist", "no such model",
  "does not support this protocol", "content policy", "content_policy", "safety system",
  "context_overflow", "invalid_request", "bad request",
  -- The paid route's two named refusals (M.anthropic_api_refusal): a key the API will not take and a balance
  -- that is spent are verdicts, not queues, and replaying one spends a night of retries on the same wall.
  "anthropic_api_key_refused", "anthropic_api_balance_exhausted",
  -- The spend guard's two names (lua/core/spend.lua): the day is spent, and a turn that started under the
  -- ceiling was stopped at its next round. Neither is a queue, and replaying one only spends more.
  "_daily_ceiling", "spend_ceiling_hard_stop" }

function M.is_final(problem)
  local text = tostring(problem or ""):lower()
  -- The STATUS the server chose is the strongest signal there is, so it is read before any word in
  -- the body: a 401 whose body happens to mention "connection refused" is still an auth refusal, and
  -- retrying it would wait forever for a verdict that already arrived.
  local status = text:match("provider_http_(%d+)")
  if status and FINAL_STATUS[status] then return true end
  -- A dead link is never final: the provider has not judged anything yet.
  if M.is_link_down(text) then return false end
  for _, pattern in ipairs(FINAL_TEXT) do
    if text:find(pattern, 1, true) then return true end
  end
  return false
end

-- A STOP IS NOT A FAILURE (change/esc-stops-now, item 4). The provider call reports the reader's own
-- interrupt as an error like any other, and the retry classifier below treats an unrecognised
-- provider_error as worth five replays: measured 23/11, a cancelled call wrote a provider_retry
-- "attempt 1 ... reason run_cancelled, wait_ms 1151" before the run could end, which is a stop taking
-- longer than the answer it stopped. The two codes a cancellation path raises are named here, so every
-- caller asks one question and no caller replays a stop.
local CANCELLATION_CODES = { "run_cancelled", "subagent_cancelled" }

function M.is_cancellation(problem)
  local text = tostring(problem or "")
  for _, code in ipairs(CANCELLATION_CODES) do
    if text:find(code, 1, true) then return true end
  end
  return false
end

-- A provider failure that matches NO known class. It still says "provider", so it is not an internal
-- guard or a cancellation; the agent retries it a bounded number of times (M.unknown_retries) and
-- then fails by name, instead of dying on the first attempt as an unnamed provider_error.
function M.is_unknown_failure(problem)
  local text = tostring(problem or ""):lower()
  if text == "" then return false end
  if not (text:find("provider_error:", 1, true) or text:find("provider_http_", 1, true)) then return false end
  if M.is_final(text) or M.is_link_down(text) or M.is_connection_lost(text) then return false end
  if M.is_rate_limited(text) or M.is_response_timeout(text) or M.is_body_timeout(text)
      or M.is_request_deadline(text) or M.is_transient(text) then return false end
  return true
end

-- HOW LONG A QUIET BODY IS WAITED FOR (mission body-timeout-never-ends-a-run, item 3). Unbounded by default,
-- like a lost link: the wait itself is the recovery, and only Esc or a class that is final ends the run. An
-- operator who wants a bound names it, and WASM_AGENT_PROVIDER_RETRIES=0 is the off-switch every other
-- provider budget already honours.
function M.body_timeout_retries()
  local off = env("WASM_AGENT_PROVIDER_RETRIES")
  if off ~= nil and trim(off) == "0" then return 0 end
  local raw = env("WASM_AGENT_PROVIDER_BODY_RETRIES")
  if raw == nil or trim(raw) == "" then return math.huge end
  local count = tonumber(raw)
  if not count then return math.huge end
  return math.max(0, math.min(100, math.floor(count)))
end

-- 1, 2, 4, 8, 16, 30 s, jittered and capped at 30 s: the operator's own rule (01/12), so a provider that
-- comes back is asked again before a minute has passed rather than after an exponential climb.
-- THE CAP IS ON THE WAIT, AFTER THE JITTER (01/12): capping the base and then jittering it +-25% let the wait reach
-- 37.5 s, half the time at the cap - measured as health's "turned red" on test-provider-body-stall-retry.lua, on
-- 0afded70 and on its parent alike.
function M.body_timeout_backoff_ms(attempt)
  local seconds = math.min(30, 2 ^ math.max(0, (tonumber(attempt) or 1) - 1))
  return math.min(30000, math.floor(seconds * 1000 * (0.75 + math.random() * 0.5)))
end

-- Bounded on purpose: an unclassified failure may already have been billed upstream, and retrying it
-- forever would turn a bug into a loop. Five, then the run says so by name.
function M.unknown_retries()
  local off = env("WASM_AGENT_PROVIDER_RETRIES")
  if off ~= nil and trim(off) == "0" then return 0 end
  local raw = env("WASM_AGENT_PROVIDER_UNKNOWN_RETRIES")
  if raw == nil or trim(raw) == "" then return 5 end
  local count = tonumber(raw)
  if not count then return 5 end
  return math.max(0, math.min(5, math.floor(count)))
end

-- 1, 2, 4, 8, 16 s, jittered: the same shape as a lost link, without its patience.
function M.unknown_backoff_ms(attempt)
  local seconds = math.min(30, 2 ^ (math.max(1, tonumber(attempt) or 1) - 1))
  return math.min(30000, math.floor(seconds * 1000 * (0.75 + math.random() * 0.5)))
end

-- How many times a transient failure is retried, with exponential backoff (2, 4, 8, 16 s, jittered).
function M.transient_retries()
  local count = tonumber(env("WASM_AGENT_PROVIDER_RETRIES") or "")
  -- Opt-in: a lost inference response may already be billed upstream, and a
  -- transport exception does not prove it emitted no visible stream.
  if not count then return 0 end
  return math.max(0, math.min(8, math.floor(count)))
end

-- A provider that *answered* with 429/5xx did not serve the request, so replaying it later cannot
-- duplicate a tool call and cannot be billed as a second inference. That is categorically different
-- from a missing or ambiguous response (the opt-in bucket above), and it is the ordinary shape of a
-- busy upstream: the run should wait, not die. pi's agent retry uses the same split - rate limits and
-- server errors retry by default, while a terminal quota/billing refusal does not.
local RATE_LIMIT_TERMINAL = { "gousagelimiterror", "freeusagelimiterror", "monthly usage limit",
  "available balance", "insufficient_quota", "out of budget", "quota exceeded", "billing" }

function M.is_rate_limited(problem)
  local text = tostring(problem or ""):lower()
  local status = text:match("provider_http_(%d+)")
  if not status or not TRANSIENT_STATUS[status] then return false end
  -- A 5xx that names a dead link is not an answer about the provider's health: the request never
  -- reached it, so the short refusal budget would give up while the link is still down. Only 5xx is
  -- downgraded - a 429 means the provider itself answered, and a word in that body must not turn a
  -- deliberate "slow down" into an unbounded wait for a link that is fine.
  if status:sub(1, 1) == "5" and M.is_link_down(text) then return false end
  for _, pattern in ipairs(RATE_LIMIT_TERMINAL) do
    if text:find(pattern, 1, true) then return false end
  end
  return true
end

-- UNBOUNDED by default. The brief (item 1) is explicit: a transient error never ends a run, and the
-- operator stops it - "no total cap while it stays transient". Rate limits and 5xx are the ordinary
-- shape of a busy upstream, and a 3-try cap (2, 4, 8 s) ended runs that a 30-second wait would have
-- finished. An operator who wants a bound sets WASM_AGENT_PROVIDER_RATE_LIMIT_RETRIES (or the general
-- WASM_AGENT_PROVIDER_RETRIES off-switch) by name - which is also what every bounded test does.
--
-- The bounded case is the IDENTICAL repeat: a 500 that answers the same bytes every time is not a busy
-- upstream, it is a request or a deployment that will never succeed, and waiting forever would be a hot
-- loop. `M.identical_repeat_ceiling` bounds THAT, by name, without capping the class.
function M.rate_limit_retries()
  local raw = env("WASM_AGENT_PROVIDER_RATE_LIMIT_RETRIES")
  if raw == nil or trim(raw) == "" then raw = env("WASM_AGENT_PROVIDER_RETRIES") end
  if raw == nil or trim(raw) == "" then return math.huge end
  local count = tonumber(raw)
  if not count then return math.huge end
  return math.max(0, math.min(8, math.floor(count)))
end

-- Whether an UNCHANGED repetition of THIS failure is a wall rather than a queue.
--
-- Only two shapes qualify, and the distinction is what keeps the run's own promise ("no limit while it
-- stays transient") true:
--
--   * a provider_http_500 that keeps answering the same bytes - a request or deployment that will never
--     succeed, where waiting is a hot loop;
--   * a failure that matched NO class at all, where repeating it proves nothing.
--
-- A LOST LINK is deliberately excluded even though its text is identical every time: "connection
-- refused" repeated for two minutes is exactly what an outage looks like, and bounding it would kill
-- the run during the outage this whole change exists to survive. The busy statuses (503/504/408/425/
-- 429/529) are excluded for the same reason: the provider is telling us to wait, and a fixed body does
-- not turn that into a wall.
function M.repeats_are_a_wall(problem)
  local text = tostring(problem or ""):lower()
  if M.is_link_down(text) then return false end
  -- A quiet body is the same text every time it happens, and it is a PAUSE: bounding it by repetition would
  -- end the run on the second identical stall, which is the behaviour this class exists to remove.
  if M.is_body_timeout(text) or M.is_request_deadline(text) then return false end
  local status = text:match("provider_http_(%d+)")
  if status then return status == "500" end
  -- No status at all: the unknown bucket, which is already bounded by its own count.
  return not M.is_transient(text) and not M.is_connection_lost(text)
end

-- How many times the SAME failure text may repeat before the run stops calling it transient. A 500
-- that returns byte-identical answers is a wall, not a queue, and the run says so by NAME instead of
-- waiting for a change that is not coming. It is a ceiling on repetition, not a total cap on the
-- class: a link that fails and returns, or a 503 whose body changes, keeps waiting.
function M.identical_repeat_ceiling()
  local raw = tonumber(env("WASM_AGENT_PROVIDER_IDENTICAL_REPEATS") or "")
  if not raw then return 10 end
  return math.max(2, math.min(100, math.floor(raw)))
end

-- 1 s, 2 s, 4 s, ... capped at 30 s - the same shape the brief asks for (1 s doubling to a 30 s cap,
-- jittered), so every transient class waits the same way.
function M.rate_limit_delay_ms()
  local ms = tonumber(env("WASM_AGENT_PROVIDER_RATE_LIMIT_DELAY_MS") or "")
  if not ms then return 1000 end
  return math.max(0, math.min(60000, math.floor(ms)))
end

function M.rate_limit_max_delay_ms()
  local ms = tonumber(env("WASM_AGENT_PROVIDER_RATE_LIMIT_MAX_DELAY_MS") or "")
  if not ms then return 30000 end
  return math.max(0, math.min(600000, math.floor(ms)))
end

-- The provider's own instruction, carried on the error as `[retry_after_ms=N]` by the HTTP error
-- builder below. Honouring it is both politer and faster than guessing: a 429 that names a wait is
-- telling us the earliest time it can serve us again.
function M.retry_after_ms(problem)
  local ms = tostring(problem or ""):match("retry_after_ms=(%d+)")
  return ms and tonumber(ms) or nil
end

-- THE HORIZON OF A RATE-LIMIT WAIT (28/11, P0 starvation). MEASURED on the laptop: a session pinned to opencode-go
-- got 429 with retry_after_ms ~106,000,000 (29 h) and retried every 30 s for 9,768 s on a SHARED node thread,
-- holding it 81x past the 120 s bound while 31 other sessions queued behind it for 2.5 h. A wait the provider
-- itself says is longer than a turn can honestly hold is not a transient wait: the turn ends and says when the
-- provider serves again. The horizon is a product constant, not an environment knob (no override in product code).
M.RATE_LIMIT_HORIZON_MS = 120000
function M.exceeds_rate_limit_horizon(retry_after_ms)
  return type(retry_after_ms) == 'number' and retry_after_ms > M.RATE_LIMIT_HORIZON_MS
end
-- The one line a user reads when a turn ends on a provider limit: the wait in hours or minutes, never raw ms.
function M.rate_limit_horizon_message(retry_after_ms)
  local secs = math.floor(retry_after_ms / 1000)
  local span = secs >= 3600 and string.format('%.1f h', secs / 3600) or string.format('%d min', math.max(1, math.floor(secs / 60)))
  return 'provider limit reached, resets in ' .. span .. '; this turn ended instead of holding the node. Retry later or switch provider.'
end

function M.rate_limit_backoff_ms(attempt, retry_after_ms)
  local ceiling = M.rate_limit_max_delay_ms()
  if retry_after_ms then return math.min(ceiling, retry_after_ms) end
  local delay = math.min(ceiling, M.rate_limit_delay_ms() * 2 ^ math.max(0, (tonumber(attempt) or 1) - 1))
  return math.floor(delay * (0.75 + math.random() * 0.5))
end

-- Connectivity failures - our link, not the provider's health - are retried BY DEFAULT and
-- for a much longer, visible budget than the opt-in inference retries: a Wi-Fi drop says
-- nothing about the request, and dying with the network is the wrong behaviour. The billing
-- caveat is unchanged in kind (a request may already have been served upstream), so the
-- budget stays finite and reported, never an unbounded hang.
local CONNECTION_TEXT = { "peer disconnected", "connection reset", "connection refused",
  "connection closed", "broken pipe", "network is unreachable", "network unreachable",
  "temporary failure in name resolution",
  -- A host-side abort of a socket the OS considered ESTABLISHED is a lost local link, not an
  -- answer from the provider: no response was produced and no tool call could have been returned.
  -- Windows reports it as WSAECONNABORTED, and the observed turn died mid-outage with
  -- `provider_error: io: An established connection was aborted by the software in your host
  -- machine. (os error 10053).` - it matched none of the three buckets ("connection aborted" is
  -- not a substring of "connection was aborted"), so the run ended instead of waiting for the
  -- link. Both spellings are listed because transports elide the "was"; the numeric errno is
  -- listed so a transport that drops the wording still classifies.
  "connection was aborted", "connection aborted", "os error 10053",
  -- A CONNECT-phase timeout is the safest failure there is: the request never reached a provider that
  -- could have answered it or billed it. It matched NONE of the three buckets - `is_response_timeout`
  -- wants the literal "receive response", this list did not carry `timeout` at all, and the generic
  -- transient budget is opt-in and therefore 0 by default - so an edge that answered nothing killed
  -- the whole run (observed: `provider_error: timeout: connect` ended a turn before its first token).
  -- A RECEIVE timeout deliberately stays out of this list: that request WAS sent, so it keeps its own
  -- smaller, explicit pre-response budget above.
  "timeout: connect", "connect: timeout" }

-- A REFUSAL whose body names a dead link, not a provider answer: the local vault could not reach the
-- provider's upstream. Measured 19/11 12:17 UTC with the home internet down - the vault answered
--   provider_http_502: {"error":{"code":"vault_upstream_unreachable","message":"wa-vault could not
--   reach the opencode-go upstream (gaierror)"}}
-- (reproduced here against the real vault/wa_vault.py with a closed port and with an unresolvable
-- host: 502 in 0.00 s, both bodies). 502 is a transient STATUS, so is_rate_limited claimed it: three
-- short tries 2/4/8 s and then run_failed: provider_http_502 vault_upstream_unreachable (gaierror).
-- The status is a lie about who failed: the provider never saw the request, so nothing was served, no
-- inference was billed and no tool call can have run. That makes it a lost LINK with the patient
-- policy, not an HTTP refusal with the short one.
--
-- Allow-listed evidence, matched as substrings against the reported text. A TLS HANDSHAKE failure is
-- a link event (the peer never spoke); a certificate-VERIFY failure is deliberately absent - that is
-- a trust or configuration refusal, and waiting cannot repair it.
local LINK_EVIDENCE = { "vault_upstream_unreachable", "gaierror", "temporary failure in name resolution",
  "name or service not known", "nodename nor servname provided", "no address associated with hostname",
  "failed to lookup address", "dns error", "connection refused", "connection reset",
  "network is unreachable", "network unreachable", "no route to host", "connect: timeout",
  "timeout: connect", "tls handshake", "handshake failure", "connection aborted",
  "connection was aborted", "os error 10053", "peer disconnected", "unexpected eof" }

-- ---- A LINK THAT REFUSES AT ONCE IS NOT AN OUTAGE (D4, measured 05/12) ------------------------------
--
-- MEASURED (session 23e10898, this node): six `io: Broken pipe (os error 32)` failures in 32 s, each
-- answered in 7-16 ms, every one of them `connection_lost` - a class whose policy is "wait for the
-- network until it returns". So the run sat in that wait while the session answered nothing, and the
-- reader's only lever was Esc (three times, and then a fresh session). The wait was right in principle
-- and wrong in this case: a link that closes in MILLISECONDS is not an outage that heals, it is the
-- provider refusing THIS request - most often its size - and no wait turns a refusal into service.
--
-- A refusal is not a verdict about the request's content either: the same request may be served once the
-- thread is smaller. So this does not claim the request is wrong; it stops pretending the run is waiting.
M.INSTANT_REFUSAL_MS = 250
M.INSTANT_REFUSALS_TO_A_WALL = 3

-- WHICH MILLISECOND FAILURE IS A REFUSAL, AND WHICH IS AN OUTAGE (the distinction this whole change turns on).
-- An OUTAGE is a link that never carried the request: "network is unreachable", a DNS failure, a dial that
-- times out, a vault answering 502 vault_upstream_unreachable because IT could not reach the provider. Those
-- repeats are the very thing the patient policy exists for and they must keep waiting - measured by
-- scripts/test-network-outage-recovery.lua, which drives a two-minute outage and requires the run to survive
-- it (a first cut of this change ended that run, and the proof rung named those two rows: the branch's own).
-- A REFUSAL is a connection that WAS established and then closed on us at once: "broken pipe", "connection
-- reset by peer", an unexpected end of stream. The request reached something that read it and hung up, so
-- waiting cannot help - that is the 7-16 ms `io: Broken pipe (os error 32)` measured on session 23e10898.
local CLOSED_BY_PEER = { "broken pipe", "connection reset", "reset by peer", "unexpected end of stream",
  "unexpected eof", "stream closed" }

function M.is_instant_refusal(problem)
  local text = tostring(problem or ""):lower()
  for _, pattern in ipairs(CLOSED_BY_PEER) do
    if text:find(pattern, 1, true) then return true end
  end
  return false
end

-- <consecutive instant refusals> [, <context tokens>] -> the named wall, or nil while it is still a wait.
function M.instant_refusal_wall(count, context_tokens)
  local seen = tonumber(count) or 0
  if seen < (tonumber(M.INSTANT_REFUSALS_TO_A_WALL) or 3) then return nil end
  local size = "unknown"
  if tonumber(context_tokens) then
    size = string.format("%dk tokens", math.floor(tonumber(context_tokens) / 1000))
  end
  return string.format(
    "provider_refuses_at_once: the provider closed the connection on %d attempts in a row, each answered in "
    .. "under %d ms. That is a refusal, not an outage - waiting cannot fix it, so the run stops here instead "
    .. "of looking like it is thinking. Context: %s. Start a fresh thread (or let the summary shrink this one) "
    .. "and ask again.", seen, tonumber(M.INSTANT_REFUSAL_MS) or 250, size)
end

-- True when the failure text carries evidence that the LINK, not the provider's health, failed. Read
-- by is_rate_limited (so the short refusal budget does not claim it) and by is_connection_lost (so
-- the patient, operator-stoppable policy does).
function M.is_link_down(problem)
  local text = tostring(problem or ""):lower()
  for _, pattern in ipairs(LINK_EVIDENCE) do
    if text:find(pattern, 1, true) then return true end
  end
  return false
end

function M.is_connection_lost(problem)
  local text = tostring(problem or ""):lower()
  -- A final STATUS outranks any word in the body here too: a 401 that mentions a refused connection is
  -- an auth refusal, and waiting for a link that is not the problem would never end.
  if M.is_final(text) then return false end
  if M.is_link_down(text) then return true end
  for _, pattern in ipairs(CONNECTION_TEXT) do
    if text:find(pattern, 1, true) then return true end
  end
  return false
end

-- A stream that ended WITHOUT a finish reason and had produced nothing yet is the same
-- situation as a dropped link: no answer was shown and no tool call was formed, so retrying
-- cannot duplicate a visible effect or a side effect (the agent's own guard already refuses
-- to execute partial tool calls). A stream that DID emit text or a tool call is a different
-- case and is deliberately NOT treated as a lost stream: its partial output is preserved and
-- it is not silently re-asked (it is re-driven with a notice: `M.stream_cut_retries`).
function M.is_lost_stream(value)
  if type(value) ~= "table" then return false end
  if value.stream_complete ~= false then return false end
  if M.visible_text(value.content) ~= "" or M.visible_text(value.commentary) ~= "" then return false end
  if tostring(value.reasoning or "") ~= "" or #(value.reasoning_items or {}) > 0 then return false end
  if #(value.tool_calls or {}) > 0 then return false end
  return true
end

-- The one predicate the retry loop and the failure message agree on: a reply that carries nothing
-- a reader can use, that was neither cut off (`length`) nor interrupted (`stream_complete=false` -
-- those keep their own handling), and that asked for no tool. Commentary is read item by item: a
-- table of items must not be stringified into `table: 0x...` and counted as content.
function M.is_empty_reply(value)
  if type(value) ~= "table" then return false end
  if value.stream_complete == false then return false end
  if value.finish_reason == "length" then return false end
  if M.visible_text(value.content) ~= "" then return false end
  local commentary = value.commentary
  if type(commentary) == "table" then
    for _, item in ipairs(commentary) do
      local text = type(item) == "string" and item
        or type(item) == "table" and (item.content or item.text) or ""
      if M.visible_text(text) ~= "" then return false end
    end
  elseif M.visible_text(commentary) ~= "" then
    return false
  end
  if tostring(value.reasoning or "") ~= "" or #(value.reasoning_items or {}) > 0 then return false end
  if #(value.tool_calls or {}) > 0 then return false end
  return true
end

-- An EMPTY STOP is the provider finishing a turn with nothing in it: `finish_reason=stop`, no text,
-- no reasoning, no tool call. That is not a decision the model made and not an answer a reader can
-- use - it is the turn failing to produce one, usually at the provider's edge. The agent used to
-- re-ask it at most once and only inside the opt-in transient budget, which defaults to 0, so in
-- practice the run died on the first empty stop: measured in session
-- 8497eecc-6084-4ffe-a65f-d04c550522bb, a `finish_reason=stop` reply with 59 output tokens and 0
-- answer bytes ended the run with `empty_reply` and no retry at all.
--
-- Unlike the ambiguous transport buckets above, an empty stop returned nothing: no tool call can
-- have run and no visible text was replaced, so asking again cannot duplicate a side effect or
-- swallow a stream. It does cost a second inference, so the budget is small and bounded.
function M.empty_reply_retries()
  local raw = env("WASM_AGENT_PROVIDER_EMPTY_RETRIES")
  if raw == nil or trim(raw) == "" then
    -- `WASM_AGENT_PROVIDER_RETRIES=0` stays the documented off-switch for every provider retry.
    local off = env("WASM_AGENT_PROVIDER_RETRIES")
    if off ~= nil and trim(off) == "0" then return 0 end
    return 2
  end
  local count = tonumber(raw)
  if not count then return 2 end
  return math.max(0, math.min(4, math.floor(count)))
end

-- Short on purpose: an empty stop is a hiccup, and the reader is waiting for the turn to continue.
function M.empty_reply_delay_ms()
  local ms = tonumber(env("WASM_AGENT_PROVIDER_EMPTY_DELAY_MS") or "")
  if not ms then return 500 end
  return math.max(0, math.min(30000, math.floor(ms)))
end

-- 0.5 s then 1 s (jittered, capped at 5 s): both attempts land inside a couple of seconds.
function M.empty_reply_backoff_ms(attempt)
  local base = M.empty_reply_delay_ms()
  if base == 0 then return 0 end
  local delay = math.min(5000, base * 2 ^ math.max(0, (tonumber(attempt) or 1) - 1))
  return math.floor(delay * (0.75 + math.random() * 0.5))
end

-- Attempts, and the total time we are willing to spend waiting for the link.
function M.connection_retries()
  local count = tonumber(env("WASM_AGENT_PROVIDER_CONNECT_RETRIES") or "")
  if not count then return 20 end
  return math.max(0, math.min(200, math.floor(count)))
end

function M.connection_wait_seconds()
  local seconds = tonumber(env("WASM_AGENT_PROVIDER_CONNECT_WAIT_SECONDS") or "")
  if not seconds then return 900 end
  return math.max(0, math.min(86400, math.floor(seconds)))
end

-- 1, 2, 4, 8, 16, then 30 s, jittered: quick when the link is a blip, patient when it is not.
-- The first wait is one second because the common case - a Wi-Fi or uplink blip - is over before a
-- two-second sleep would finish; the 30 s cap bounds the load a long outage puts on the route
-- without ever turning the wait into a fail.
function M.connection_backoff_ms(attempt)
  local seconds = math.min(30, 2 ^ (math.max(1, tonumber(attempt) or 1) - 1))
  return math.floor(seconds * 1000 * (0.75 + math.random() * 0.5))
end

-- A lost link is not a budget: while the failure is still the network, waiting is the only correct
-- action, and a cap merely converts an outage into a dead run - exactly what the 19/11 incident did
-- after a 2-minute drop. So the link wait is UNBOUNDED by default and bounded only when the operator
-- asks for a bound by name (WASM_AGENT_PROVIDER_CONNECT_RETRIES or WASM_AGENT_PROVIDER_CONNECT_WAIT_SECONDS),
-- which also keeps every existing bounded test and off-switch working. The operator still stops a
-- waiting run with Esc / Ctrl-C or the run's cancel verb, checked between wait slices by the agent
-- loop. The policy is re-read on every failure, so a link that returns and drops again waits again.
function M.link_wait_is_unbounded()
  local retries = env("WASM_AGENT_PROVIDER_CONNECT_RETRIES")
  if retries ~= nil and trim(retries) ~= "" then return false end
  local seconds = env("WASM_AGENT_PROVIDER_CONNECT_WAIT_SECONDS")
  if seconds ~= nil and trim(seconds) ~= "" then return false end
  return true
end

-- A stream cut AFTER visible text (or a partial tool call) is not a lost stream: re-sending the same
-- request would re-show what the reader already saw. It is re-driven instead - the partial reply stays
-- in context, the model is told it was cut and continues (agent.lua). No effect is at stake: partial
-- tool calls never run. Default-on, short: measured 29/10, session 2f458650, a deepseek-v4.1-flash
-- stream through opencode-go died 72 bytes into "Limpo. Última checagem..." and ended the run
-- (`provider_incomplete_stream`) with no retry, because this case only had the opt-in budget (0).
-- WASM_AGENT_PROVIDER_STREAM_CUT_RETRIES=0 restores the old fail-fast.
function M.stream_cut_retries()
  local count = tonumber(env("WASM_AGENT_PROVIDER_STREAM_CUT_RETRIES") or "")
  if not count then return 3 end
  return math.max(0, math.min(10, math.floor(count)))
end

-- 1, 2, 4, 8 s: a cut is usually a gateway hiccup, and the next request rarely needs a long wait.
function M.stream_cut_backoff_ms(attempt)
  return math.floor(math.min(8, 2 ^ (math.max(1, tonumber(attempt) or 1) - 1)) * 1000)
end

-- An HTTP refusal keeps its status and body, and the server's own `Retry-After` hint when the host
-- exposes one. The hint travels inside the message because a Lua error crosses `pcall` as a string;
-- `M.retry_after_ms` reads it back for the rate-limit backoff.
local function http_problem(status, body, retry_after_ms)
  local message = "provider_http_" .. tostring(status) .. ": " .. tostring(body):sub(1, 240)
  if retry_after_ms then message = message .. " [retry_after_ms=" .. tostring(retry_after_ms) .. "]" end
  return redact.text(message)
end

-- A streamed POST /v1/messages (the Claude subscription). `host.http_stream` reads one dialect, the
-- OpenAI chunk; this protocol's events are read here, a line at a time over `host.http_sse`, and
-- folded by the adapter's own `from_stream`. While it streams, each text, thinking and tool-argument
-- fragment goes to the window through the same `wa_stream_event` door the OpenAI stream feeds.
function M.messages_stream(adapter, provider, model, url, headers, serialized, opts, binding)
  local payloads, blocks, first_at = {}, {}, nil
  local started = host.monotonic_ms and host.monotonic_ms() or nil
  local forward = rawget(_G, "wa_stream_event")
  local function emit(event)
    -- The CLI forwarder consumes arguments (and drops non-run calls). Observe
    -- the actual fragment here without forwarding its contents to the journal.
    if opts and opts.child_health and event.type == 'tool_call_delta' and type(event.arguments) == 'string'
        and event.arguments:find('%S') then opts.child_health({type='execution_delta'}) end
    if type(forward) == "function" then pcall(forward, json.encode(event)) end
  end
  local function on_line(line)
    line = tostring(line or "")
    if line:sub(1, 5) ~= "data:" then return true end
    local data = line:sub(6):gsub("^ ", "")
    payloads[#payloads + 1] = data
    if not first_at and started then first_at = host.monotonic_ms() end
    local decoded, event = pcall(json.decode, data)
    if not decoded or type(event) ~= "table" then return true end
    local index = tonumber(event.index) or 0
    if event.type == "content_block_start" then
      local block = type(event.content_block) == "table" and event.content_block or {}
      blocks[index] = { id = tostring(block.id or ""), name = tostring(block.name or "") }
    elseif event.type == "content_block_delta" then
      local delta = type(event.delta) == "table" and event.delta or {}
      if delta.type == "text_delta" then emit({ type = "delta", text = delta.text })
      elseif delta.type == "thinking_delta" then emit({ type = "reasoning", text = delta.thinking })
      elseif delta.type == "input_json_delta" then
        local block = blocks[index] or {}
        emit({ type = "tool_call_delta", index = index, call_id = block.id, name = block.name, arguments = delta.partial_json })
      end
    elseif event.type == "message_stop" then
      return false
    end
    return true
  end
  local result = json.decode(host.http_sse("POST", url, json.encode(headers), serialized, on_line))
  if result.error then
    local problem = redact.text("provider_error: " .. tostring(result.error))
    if M.is_stalled(problem) then pcall(M.announce_stalled, problem, opts) end
    error(problem)
  end
  if result.limit_headers and provider.limits_from_replies then pcall(M.observe_limits, provider.id, result.limit_headers) end
  if tonumber(result.status) ~= 200 then
    local refusal = M.anthropic_api_refusal(provider, result.status, result.body, result.retry_after_ms)
    if refusal then error(refusal) end
    error(http_problem(result.status, result.body, result.retry_after_ms))
  end
  local record, problem = adapter.from_stream(payloads)
  if not record then error(redact.text(tostring(problem))) end
  return {
    content = record.answer_text or "",
    commentary = record.commentary or "",
    final_phase = "",
    reasoning = record.reasoning or "",
    reasoning_items = record.reasoning_items,
    finish_reason = record.finish_reason,
    tool_calls = record.tool_calls or {},
    usage = record.usage,
    normalized = record,
    model = model,
    serving_response_model = model,
    request_id = record.request_id,
    ttft_ms = first_at and started and (first_at - started) or nil,
    stream_complete = not record.cut,
    termination = result.termination,
    chunks = #payloads,
  }
end

-- `stream` forwards content deltas to the UI and still returns the whole
-- message (content + tool_calls + usage) so the tool loop can continue.
function M.complete(messages, tools, stream, opts)
  return M.complete_with(M.settings().model, messages, tools, stream, opts)
end

local function complete_reply(result)
  return result.finish_reason ~= 'length' and result.stream_complete ~= false
    and (#(result.tool_calls or {}) > 0 or M.visible_text(result.content) ~= '')
end

-- Same, with an explicit model: used by compaction (a cheaper summariser when
-- WASM_AGENT_LLM_SUMMARY_MODEL is set, otherwise the main model).
function M.complete_with(model, messages, tools, stream, opts)
  opts=opts or {}
  -- Apply current policy to prior turns and summaries too, before any transport.
  messages = redact.messages(messages)
  -- The gateway owns the call when it is enabled: it picks the model by task class, enforces the session's
  -- data label against each provider's `allowed_labels`, applies the fallback chain, the breaker and the
  -- budgets, and returns the same result shape this function does. A missing capability or an unset flag
  -- leaves every line below untouched, with one log line saying so (never a silent fallback).
  if gateway.enabled() then
    local served
    if opts.child_health and type(host.model_gateway) == 'function' then
      opts.child_health({type='execution_attempt', timeout_ms=opts.timeout_ms})
      local ok
      ok, served = pcall(gateway.complete, M, model, messages, tools, stream, opts)
      opts.child_health({type='execution_end', meaningful=ok and type(served)=='table' and complete_reply(served)})
      if not ok then error(served, 0) end
    else
      served = gateway.complete(M, model, messages, tools, stream, opts)
    end
    if served ~= nil then return served end
  end
  local settings = M.settings()
  local provider = M.active()
  -- A PAID ROUTE MUST BE ABLE TO SAY WHAT THIS REQUEST COSTS BEFORE IT MAKES IT (lua/core/spend.lua). Asked
  -- on EVERY round and BEFORE the request is built: an unreadable price file or a model the file does not price
  -- refuses by name, so the guard cannot fail open on the day the file is missing. Then the ceiling: a NEW turn
  -- is refused at it, and a turn already running is stopped at its next round past the hard stop - never
  -- unbounded, and never killed mid-stream. Only an x-api-key route (a balance being spent) is treated this way;
  -- every other route behaves exactly as it did.
  if provider.credential == "x-api-key" then
    local priced_model = model or settings.model
    local refusal = spend.require(provider.id, priced_model)
    if not refusal then
      refusal = spend.gate(provider.id, { round = opts.round, kind = opts.kind })
    end
    if refusal then error(refusal) end
  end
  if provider.transport == "claude-cli" then
    return M.claude_cli_complete(provider, model or settings.model, messages, tools)
  end
  local body = { model = model or settings.model, messages = messages }
  -- Servability comes first, before `request_options`, the URL, the headers and the ledger
  -- span exist: a model this route cannot serve is refused here, so no bytes leave and no
  -- provider call is spent on a request that was already doomed. See M.unservable.
  local refusal = M.unservable(body.model, provider)
  if refusal then error(refusal) end
  local serving_request_binding=serving_request(provider,body.model)
  -- Pi's output cap and reasoning fields follow the model compatibility contract.
  local fields, effective = M.request_options(body.model,messages,opts)
  -- The Messages protocol (the Claude subscription): the same messages and tools, folded by the adapter.
  local messages_api = provider.transport == "anthropic-messages" and adapters.for_transport(provider.transport) or nil
  -- The thinking level for this request, when the model takes one (provider.capabilities): pi's effort
  -- name for the level /reasoning chose (the level map), sent in pi's managed-effort shape.
  local messages_effort, managed_effort = nil, false
  if messages_api then
    local cap = M.capabilities(body.model)
    local chosen = effective.reasoning
    if chosen and chosen.supported and type(cap.levels) == "table" then messages_effort = cap.levels[chosen.selected] end
    managed_effort = messages_effort ~= nil and cap.compat.supportsMidConvoEffort == true
  end
  if messages_api then
    body = messages_api.request(messages, tools, { model = body.model, stream = stream,
      max_tokens = fields.max_tokens or fields.max_completion_tokens, subscription = provider.subscription,
      -- A KEY ROUTE ASKS FOR ITS EFFORT THROUGH ITS OWN FIELD. `effort` is pi's shape - the adaptive thinking
      -- block with `display`, and, when the model takes per-message effort, a marker before every earlier
      -- turn - so it stays the subscription's; a key route sends the API's own single top-level effort and
      -- nothing else (lua/core/adapters/anthropic_messages.lua, api_key_effort).
      effort = provider.subscription and messages_effort or nil, managed_effort = managed_effort,
      api_key_effort = (not provider.subscription) and messages_effort or nil })
  else
  for key,value in pairs(fields) do body[key]=value end
  if tools and #tools > 0 then
    body.tools = tools
    body.tool_choice = "auto"
  end
  for key, value in pairs(M.cache_params(opts)) do body[key] = value end
  if stream then body.stream=true; body.stream_options={include_usage=true} end
  end
  local codex = provider.id == openai_sub.id
  local url = codex and provider.base_url or provider.base_url:gsub("/+$", "") .. (messages_api and "/v1/messages" or "/chat/completions")
  local headers, attribution
  if not codex then
    headers, attribution = M.request_headers(provider, messages_api,
      { session_id = opts.session_id, managed_effort = managed_effort })
  end
  local serialized=json.encode(body)
  local audit_started=telemetry.clock()
  local prefix_comparison=prefix_audit.observe(opts.session_id,opts.kind,body,{
    endpoint=url,session=attribution and attribution.session and headers[attribution.session] or nil})
  -- `round` names the decision step; `attempt` counts response-timeout replays.
  -- An overflow-recovery retry may keep that attempt number while changing the
  -- prepared request; the span/request hash, not (round, attempt), identifies it.
  local request_meta={model=body.model,provider=provider.id,round=opts.round,
    attempt=tonumber(opts.attempt) or 1,
    prefix_audit=prefix_comparison,prefix_audit_ms=math.max(0,telemetry.clock()-audit_started),
    -- Which routing this request used. Recorded because a cache miss and the
    -- routing that produced it have to be readable together: without this the
    -- ledger shows the miss and not the instruction that caused it.
    attribution={host=base_host(provider.base_url) or "",rule=(attribution and attribution.host) or "",
      session_header=(attribution and attribution.session) or "",session_id_present=(opts.session_id or "")~=""},
    settings=effective,request_hash=host.sha256(serialized),request_bytes=#serialized,
    messages=#messages,tools=tools and #tools or 0,
    system_hash=host.sha256(json.encode(messages[1] or {})),
    schema_hash=host.sha256(json.encode(tools or {})),
    prompt_shape=telemetry.prompt_shape(messages,tools),
    system_tokens_estimate=math.ceil(#json.encode(messages[1] or {})/4),
    schema_tokens_estimate=math.ceil(#json.encode(tools or {})/4),
    context_tokens_estimate=opts.context_tokens or telemetry.estimate_messages(messages)+math.ceil(#json.encode(tools or {})/4),
    estimation="text bytes/4 + 1200 per image estimate; provider usage is authoritative",
    runtime=telemetry.runtime(),context=opts.context}
  if codex then request_meta.transport=provider.transport end
  local span=telemetry.start(opts,opts.kind or "model_call",request_meta)
  -- Count the provider boundary, not a decision round or pre-request refusal.
  if opts.on_call_start then opts.on_call_start(opts.kind or "model_call",request_meta,M.budget(body.model).context) end
  -- Phase clocks start at the provider boundary, after local checks. No content,
  -- request identity or tool arguments go to the health accumulator.
  if opts.child_health then
    -- Mirror host.agent_for_stream: zero disables only the per-call override,
    -- and a longer override cannot extend the process response timeout.
    local seconds = tonumber(host.getenv('WASM_AGENT_HTTP_RESPONSE_TIMEOUT')) or 120
    if stream and not codex and not messages_api then
      local first = M.first_response_seconds(opts.context_tokens)
      if first > 0 then seconds = math.min(seconds, first) end
    end
    opts.child_health({type='execution_attempt', timeout_ms=seconds*1000})
  end
  local ok,result=pcall(function()
  if codex then
    local native={}
    for k,v in pairs(opts) do native[k]=v end
    native.max_output=effective.output_limit
    native.credential_generation=provider.credential_generation
    return openai_sub.complete(body.model,messages,tools,stream,native,effective.reasoning or fields.reasoning_effort)
  end
  if stream and messages_api then
    return M.messages_stream(messages_api, provider, body.model, url, headers, serialized, opts, serving_request_binding)
  end
  if stream then
    local result = json.decode(host.http_stream("POST", url, json.encode(headers), serialized,
      json.encode({ first_response_seconds = M.first_response_seconds(opts.context_tokens) })))
    record_serving_http(provider,body.model,result,serving_request_binding)
    if result.error then
      local problem = redact.text("provider_error: " .. tostring(result.error))
      -- A stall is announced while it is still the only thing that happened: the bus fact carries
      -- the deadline and the ids, so a reader does not have to wait for the run to fail to learn
      -- that the provider stopped answering.
      if M.is_stalled(problem) then pcall(M.announce_stalled, problem, opts) end
      error(problem)
    end
    if result.status ~= 200 then
      local refusal = M.anthropic_api_refusal(provider, result.status, result.body, result.retry_after_ms)
      if refusal then error(refusal) end
      error(http_problem(result.status, result.body, result.retry_after_ms))
    end
    return {
      content = result.content or "",
      commentary = result.commentary or "",
      commentary_streamed = stream and result.commentary ~= "" and "delta" or false,
      final_phase = result.final_phase or "",
      reasoning = result.reasoning or "",
      finish_reason = result.finish_reason,
      tool_calls = result.tool_calls or {},
      usage = result.usage,
      model = body.model,
      serving_response_model = result.model,
      request_id = result.request_id,
      ttft_ms=result.ttft_ms,
      stream_complete=result.stream_complete,
      -- Stream-termination telemetry, so an incomplete stream can say *how* it ended rather than only that it
      -- did. Computed in the stream reader and forwarded here; without this they are thrown away, which is the
      -- failure mode this project keeps repeating - an instrument placed where nothing reads it.
      termination = result.termination,
      saw_done_sentinel = result.saw_done_sentinel,
      saw_finish_reason = result.saw_finish_reason,
      saw_usage = result.saw_usage,
      malformed_events = result.malformed_events,
      chunks = result.chunks,
      last_delta_kind = result.last_delta_kind,
      max_gap_ms = result.max_gap_ms,
      last_delta_to_end_ms = result.last_delta_to_end_ms,
      ended_silent = result.ended_silent,
    }
  end

  local response = json.decode(host.http("POST", url, json.encode(headers), serialized))
  record_serving_http(provider,body.model,response,serving_request_binding)
  if response.error then error(redact.text("provider_error: " .. tostring(response.error))) end
  if response.status ~= 200 then
    local refusal = M.anthropic_api_refusal(provider, response.status, response.body, response.retry_after_ms)
    if refusal then error(refusal) end
    error(http_problem(response.status, response.body, response.retry_after_ms))
  end
  -- One normalized message (docs/AGENT-SEAT.md, principles 2 and 3): the provider's own shape is
  -- folded by its adapter, and what the loop reads below is the record. A provider quirk is fixed in
  -- lua/core/adapters/, not here.
  local adapter, adapter_problem = adapters.for_transport(provider.transport)
  if not adapter then error(adapter_problem) end
  local payload = json.decode(response.body)
  local record, record_problem = adapter.from_payload(payload)
  if not record then error(record_problem) end
  return {
    content = record.answer_text,
    commentary = record.commentary or "",
    final_phase = "",
    reasoning = record.reasoning,
    reasoning_items = record.reasoning_items,
    finish_reason = record.finish_reason,
    tool_calls = record.tool_calls,
    usage = record.usage,
    normalized = record,
    model = record.model or body.model,
    serving_response_model = record.model,
    request_id = record.request_id,
  }
  end)
  -- The reply's thinking blocks (with their signatures) and the effort it was asked at ride on the reply as
  -- `reasoning_items`: the agent stores them with the assistant row and hands them back on every later
  -- request of the session, unchanged, which the Messages API requires of a thinking block.
  if ok and messages_api and type(result) == "table" then
    result.reasoning_items = messages_api.reply_items(result, body.model, managed_effort and messages_effort or nil)
  end
  if not ok then
    if opts.child_health then opts.child_health({type="execution_end", meaningful=false}) end
    local observation=telemetry.finish(span,{ok=false,error=result,model=body.model,provider=provider.id,
      normalized=telemetry.normalize(nil)})
    if opts.on_call_end then opts.on_call_end(observation,opts.kind or 'model_call') end
    error(result)
  end
  local complete = complete_reply(result)
  if opts.child_health then opts.child_health({type="execution_end", meaningful=complete}) end
  if complete and provider.api_key~='' then
    record_serving_success(provider,body.model,serving_request_binding,result)
  end
  -- WHAT THIS REPLY COST (lua/core/spend.lua): recorded for a priced route whether or not the reply was
  -- complete, because the API bills an incomplete reply too. The tokens are the reply's own usage; the money
  -- follows the tier the request fell in. Never fatal: a ledger that cannot be written must not lose a turn.
  if spend.priced(provider.id) then
    local priced_model = spend.model_prices(provider.id, result.model) and result.model or body.model
    pcall(spend.record, provider.id, priced_model, result.usage, { session = opts.session_id })
  end
  local observation=telemetry.finish(span,{ok=complete,model=result.model,
    provider=provider.id,request_id=result.request_id,finish_reason=result.finish_reason,
    usage=result.usage,normalized=telemetry.normalize(result.usage,M.rates(result.model)),
    transport_failed_attempts=result.transport_failed_attempts,
    ttft_ms=result.ttft_ms,stream_complete=result.stream_complete,
    reasoning_bytes=#(result.reasoning or ""),answer_bytes=#(result.content or ""),
    error=not complete and (result.stream_complete==false and "incomplete_stream" or result.finish_reason=="length" and "output_limit_reached" or "empty_reply") or nil})
  if opts.on_call_end then opts.on_call_end(observation,opts.kind or 'model_call') end
  result.observation=observation
  result.request_meta=request_meta
  result.span_id=span.id
  return result
end

-- Whether the route in use takes a reply's `reasoning_items` back on later requests (the Messages route's
-- signed thinking blocks). Other routes send the messages as they are, so the field is never put on them.
function M.replays_items()
  local transport=M.active().transport
  return transport=="anthropic-messages" or transport=="native-codex-responses"
end

function M.reasoning_of(message)
  return normalize.reasoning_of(message)
end

-- What a reader would see. A reply that is only reasoning, or only whitespace, is
-- not an answer - and some endpoints put the thinking inside content as a <think>
-- block, so those are removed here the way the UI removes them.
function M.visible_text(text)
  return normalize.visible_text(text)
end

-- A tool call the model got wrong, made safe before it reaches the provider (11/11).
--
-- Measured, gate.log session 50f2c555: a step emitted a call whose `function.name` was the empty
-- string. Dispatch answered it `plugin_not_found:` (there was no name to look up), the assistant
-- message was stored exactly as it arrived, and *every* later request of that session came back
-- `provider_http_400 ... [invalid_parameter]`: an OpenAI-compatible API refuses an empty function
-- name, so one wrong call bricked the thread and ended the run. A resumed run then kept imitating
-- its own unusable call shape, and every dispatch answered `plugin_not_found:` again.
--
-- The name and the id are the two fields the API validates; the model's intent is in the arguments.
-- So the call is repaired once, at the boundary: a legal placeholder name, a synthesized id when it
-- is missing, the arguments kept verbatim. The model is answered with a tool error that says what
-- was wrong (`M.malformed_call_error`) and can re-issue the call correctly, and the transcript it
-- is stored in is one the provider accepts.
M.UNNAMED_CALL = "unnamed_tool_call"
-- The API's own rule, `^[a-zA-Z0-9_-]{1,64}$`: anything else is the invalid_parameter above.
function M.call_name_valid(name)
  return type(name) == "string" and #name > 0 and #name <= 64 and name:match("^[%w_%-]+$") ~= nil
end

-- How much of the model's own arguments an error echoes back. Enough to re-issue the call, bounded
-- because it is a tool result that is re-sent in every later request of the session.
M.MALFORMED_ARGUMENT_ECHO = 400

-- The one sentence a call repaired this way carries into its own result, so the model and the
-- operator both read the same fact: this tool ran, and why it was this tool.
function M.repaired_note(name)
  return "repaired: the tool name was missing; the arguments fit only " .. tostring(name)
end

-- The argument keys of a JSON object, sorted, or nil for anything that is not text holding an object.
local function argument_keys(text)
  if type(text) ~= "string" or text == "" then return nil end
  local ok, value = pcall(json.decode, text)
  if not ok or type(value) ~= "table" then return nil end
  local keys = {}
  for key in pairs(value) do
    if type(key) ~= "string" then return nil end
    keys[#keys + 1] = key
  end
  table.sort(keys)
  return keys, value
end

-- Does this tool's declared schema accept exactly these argument keys? Every required key present,
-- every key it carries declared, and nothing else - the shape the model sent is the shape that tool
-- takes. A tool that declares no parameters refuses every shape rather than accepting one on a guess.
function M.schema_accepts(item, keys)
  local function_ = type(item) == "table" and item["function"] or nil
  local parameters = type(function_) == "table" and function_.parameters or nil
  if type(parameters) ~= "table" or #keys == 0 then return false end
  local properties = type(parameters.properties) == "table" and parameters.properties or {}
  local present = {}
  for _, key in ipairs(keys) do present[key] = true end
  if type(parameters.required) == "table" then
    for _, key in ipairs(parameters.required) do
      if not present[key] then return false end
    end
  end
  for key in pairs(present) do
    if properties[key] == nil then return false end
  end
  return true
end

local function matching_names(keys, list)
  local names, seen = {}, {}
  for _, item in ipairs(type(list) == "table" and list or {}) do
    local name = type(item) == "table" and type(item["function"]) == "table" and item["function"].name
    if M.call_name_valid(name) and not seen[name] and M.schema_accepts(item, keys) then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names
end

local function name_in(name, list)
  for _, item in ipairs(type(list) == "table" and list or {}) do
    if type(item) == "table" and type(item["function"]) == "table" and item["function"].name == name then
      return true
    end
  end
  return false
end

-- `name, arguments, how = provider.infer_tool(arguments_text, shown, catalog)` -> the one tool a
-- nameless call's arguments can only belong to, the arguments to run it with, and how it was found.
--
-- Two forms are known, both measured on this node (11/11 session 50f2c555, 13/11 session 400c7145):
--   * the model's own wrapped form `{name:"<tool>",arguments:{...}}` sent *as* the arguments;
--   * a bare object whose keys fit exactly one tool's schema (`{"code":...}` -> codemode,
--     `{"command":...}` -> bash).
-- `shown` is what this turn offered the model and is tried first, because two callable tools can share
-- a shape (`command` is bash on the node and shell on the client machine) while only one was shown.
-- Ambiguity is never guessed: two matches in the same list mean no answer, and the caller refuses.
--
-- A wrapped name must be one the turn actually offered (`shown`): the wrapper is the model's own
-- mistake, and a repair that ran a name the model could not have called would be a way around the
-- envelope instead of a way back into it.
function M.infer_tool(arguments_text, shown, catalog)
  local keys, value = argument_keys(arguments_text)
  if not keys then return nil end
  -- ONE path (Victor 21/11): the declared door is `run` (envelope.lua), and the core tools a script
  -- calls are callable too: they count as offered, so `{command}` is bash here and not shell on a
  -- client machine. `codemode` is kept in the test beside `run` because it is the same call's other
  -- name, and a node that declares it (a child profile) must repair the same way.
  if (name_in("run", shown) or name_in("codemode", shown)) and type(catalog) == "table" then
    local core = {}
    for _, n in ipairs(dofile("lua/core/envelope.lua").core_names()) do core[n] = true end
    local wider = {}
    for _, item in ipairs(shown or {}) do wider[#wider + 1] = item end
    for _, item in ipairs(catalog) do
      local f = type(item) == "table" and (item["function"] or item) or {}
      if core[f.name] then wider[#wider + 1] = item end
    end
    shown = wider
  end
  if #keys == 2 and type(value.name) == "string" and value.arguments ~= nil then
    local inner = value.arguments
    local inner_text = type(inner) == "string" and inner
      or (type(inner) == "table" and json.encode(inner) or nil)
    if inner_text and name_in(value.name, shown) then
      return value.name, inner_text, "wrapped"
    end
    -- A wrapped payload is a wrapped payload: it is never re-read as a bare `{name,arguments}` object
    -- that some other tool's schema happens to accept (`tool_call` accepts exactly those two keys), or
    -- the envelope would be reachable through the wrapper after all.
    return nil
  end
  local offered = matching_names(keys, shown)
  if #offered == 1 then return offered[1], arguments_text, "schema" end
  if #offered > 1 then return nil end
  local callable = matching_names(keys, catalog)
  if #callable == 1 then return callable[1], arguments_text, "schema" end
  return nil
end

-- `calls, repairs = provider.repair_calls(raw, shown, catalog)` -> the calls a provider accepts, and
-- what was repaired about each, keyed by call id (`{name_missing, named, how, id_missing,
-- arguments_repaired, arrived, arguments, index}`). Nothing else on a call is touched, and no marker
-- is stored *on* the call: an extra field would be sent back to the API and be exactly the invalid
-- parameter this removes.
--
-- The name is the one field dispatch cannot infer, so it is recovered here, once, before any loop
-- sees the call: a call whose arguments fit exactly one tool is given that tool's name and RUNS
-- (`named`), and only a call nothing identifies keeps the placeholder name and is answered with the
-- refusal. `shown` and `catalog` are optional: a caller replaying a stored transcript passes neither
-- and gets today's behaviour.
function M.repair_calls(raw, shown, catalog)
  local calls, repairs = {}, {}
  if type(raw) ~= "table" then return calls, repairs end
  for index, entry in ipairs(raw) do
    local call = type(entry) == "table" and entry or {}
    local function_ = type(call["function"]) == "table" and call["function"] or {}
    local id = type(call.id) == "string" and call.id or ""
    local name = function_.name
    local arguments = function_.arguments
    local echoed = type(arguments) == "string" and arguments:sub(1, M.MALFORMED_ARGUMENT_ECHO) or ""
    local repair
    if not M.call_name_valid(name) then
      local inferred, inferred_arguments, how = M.infer_tool(arguments, shown, catalog)
      repair = { name_missing = true, arrived = tostring(name == nil and "" or name), arguments = echoed }
      if inferred then
        name, repair.named, repair.how = inferred, inferred, how
        if type(inferred_arguments) == "string" and inferred_arguments ~= arguments then
          -- The wrapped form's inner object is what the tool takes, not the wrapper around it.
          arguments = inferred_arguments
          echoed = arguments:sub(1, M.MALFORMED_ARGUMENT_ECHO)
          repair.arguments = echoed
        end
      else
        name = M.UNNAMED_CALL
      end
    end
    if id == "" then
      repair = repair or { arguments = echoed }
      repair.id_missing = true
      id = "call_repaired_" .. tostring(index)
    end
    if type(arguments) ~= "string" then
      repair = repair or { arguments = echoed }
      repair.arguments_repaired = true
      arguments = type(arguments) == "table" and json.encode(arguments) or "{}"
    end
    calls[#calls + 1] = { id = id, type = "function", ["function"] = { name = name, arguments = arguments } }
    if repair then
      repair.index = index
      repairs[id] = repair
    end
  end
  return calls, repairs
end

-- What the model is told when one of its own calls was unusable. It names the fault, says nothing
-- ran, and echoes the arguments it sent so it can re-issue the call without repeating itself.
function M.malformed_call_error(repair)
  repair = repair or {}
  local parts = {}
  if repair.name_missing then parts[#parts + 1] = "this tool call arrived with no tool name" end
  if repair.id_missing then parts[#parts + 1] = "it also arrived with no call id, so this node gave it one" end
  if repair.arguments_repaired then parts[#parts + 1] = "its arguments were not JSON text and were re-encoded" end
  local note = "tool_call_name_missing: " .. table.concat(parts, "; ") .. ", so nothing ran. "
    .. "Call a tool by its exact name in the tool call itself, with its arguments as a JSON object."
  if type(repair.arguments) == "string" and repair.arguments ~= "" then
    note = note .. " The arguments that arrived were: " .. repair.arguments
  end
  -- Not retryable in the sense the loop counts: re-issuing the same nameless call cannot help, so the
  -- model is told once, with the fix that does work, instead of being invited to try the same shape
  -- again. Measured 13/11 (session 400c7145): `retryable = true` and a fix naming a wrapped payload
  -- turned one fault into fourteen identical calls in a row.
  return { error = "tool_call_name_missing", effect = "none", retryable = false, note = note }
end

-- Why an empty assistant message is not an answer, in words a reader can act on.
function M.empty_reply_reason(result)
  local reasoning = tostring(result and result.reasoning or "")
  local finish = result and result.finish_reason
  local where = (finish and finish ~= "") and ("finish_reason=" .. tostring(finish))
    or "the provider sent no finish_reason"
  if #reasoning > 0 then
    return string.format(
      "the model spent its output on reasoning (%d chars) and returned no answer (%s); " ..
      "reasoning is not an answer, so either it ran out of budget before writing one or " ..
      "this endpoint only streams thinking - WASM_AGENT_LLM_MAX_OUTPUT sets the cap we " ..
      "send, and pi clamps its thinking budget for exactly this reason",
      #reasoning, where)
  end
  return string.format(
    "the provider returned an empty message with no tool call and no text (%s)", where)
end

-- ONE TURN THROUGH THE OFFICIAL CLI (route `claude-cli`).
--
-- WHAT IS FAITHFUL: the conversation text reaches the model exactly as wa assembled it (system prompt, then the
-- turns, then the latest user message), the answer comes back as `content`, and usage/cost come from the CLI's own
-- `result` event. WHAT IS NOT, and is therefore REFUSED BY NAME rather than silently dropped: wa's tool schemas
-- cannot be handed to a CLI that has its own tools, so a request carrying tools is answered with
-- `claude_cli_tools_unsupported` instead of a turn in which the model quietly cannot act. When the CLI route grows
-- tool support (MCP or an agent loop), this is the function that changes.
function M.claude_cli_complete(provider, model, messages, tools)
  if tools and #tools > 0 then
    error("claude_cli_tools_unsupported: the claude-cli route carries no tool schemas yet; ask for a turn without tools, or pick an HTTP provider", 0)
  end
  local claude = dofile("lua/core/claude_cli.lua")
  local bin = env("WASM_AGENT_CLAUDE_BIN")
  if bin == nil or bin == "" then
    local h = io.popen("command -v claude 2>/dev/null")
    bin = h and (h:read("*l") or "") or ""
    if h then h:close() end
  end
  local prompt = {}
  for _, message in ipairs(messages or {}) do
    local role = message.role or "user"
    local text = message.content
    if type(text) == "table" then
      local parts = {}
      for _, part in ipairs(text) do
        if type(part) == "table" and part.type == "text" then parts[#parts + 1] = part.text or "" end
      end
      text = table.concat(parts, "\n")
    end
    if type(text) == "string" and text ~= "" then
      prompt[#prompt + 1] = (role == "assistant" and "Assistant: " or (role == "system" and "" or "User: ")) .. text
    end
  end
  local out, why = claude.complete(bin, table.concat(prompt, "\n\n"), model)
  if not out then error(why, 0) end
  return {
    content = out.text or "",
    commentary = "",
    reasoning = out.thinking or "",
    finish_reason = (out.result and out.result.stop_reason) or "end_turn",
    tool_calls = {},
    usage = {
      prompt_tokens = out.result and out.result.input_tokens or 0,
      completion_tokens = out.result and out.result.output_tokens or 0,
      cache_read_input_tokens = out.result and out.result.cache_read or 0,
      cache_creation_input_tokens = out.result and out.result.cache_write or 0,
    },
    model = model,
    serving_response_model = model,
    request_id = out.session_id,
    route = "claude-cli",
  }
end

return M
