#!/usr/bin/env bash
# EVERY DATA FILE THE CORE READS, FROM A BINARY WITH NO CHECKOUT (mission paid-route-works-from-an-installed-binary).
#
# FOUND 02/12: the published binary ran `wa conform claude-haiku-5-5` with an API key in a scratch home and
# scored 0/10 - every call refused BEFORE the model, `model_prices_unreadable: no price file at
# config/model-prices.json`. The binary embeds the Lua (rust/wa-host/build.rs) and not config/, and
# lua/core/spend.lua fell back to a path RELATIVE TO THE WORKING DIRECTORY, so the paid route was dead on
# every binary install. The rows missed it because they run from a checkout.
#
# So this row is the CLASS, not the one file: every data file the Lua core reads through a tree-relative or
# LUA_ROOT path that the binary does not embed, asked for by a node with NO WASM_AGENT_LUA_ROOT and cwd=/,
# with the install produced the way scripts/deploy.sh produces it (the parts set, scripts/deploy-shipped.json):
#
#   config/model-prices.json        lua/core/spend.lua           refused (the paid route is dead)
#   config/features/features.json   lua/core/feature_health.lua  the tree path, which no binary node has
#   lua/core/schema.sql             lua/core/memory.lua          EMBEDDED (its relative fallback is a trap)
#   AGENTS.<role>.md (4)            lua/core/agent.lua           EMBEDDED
#   ui/fonts/*.ttf                  lua/core/font_setup.lua      resolved beside the binary (the precedent)
#   skills/<name>/SKILL.md          lua/core/skills.lua          the node config, installed by upgrade.sh
#
# and then the paid route END TO END: the existing stub row (scripts/test-anthropic-api-key.lua) run from the
# same binary, at cwd=/, with no lua root.
#
# What each file does on a binary node TODAY is printed by the probe, so this row is also the STEP 0 report.
#
# A row needs the tree's own binary: fast.sh builds it and exports WA_BIN (scripts/lib/fast-binary.sh).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${WA_BIN:-}"
[ -n "$BIN" ] && [ -x "$BIN" ] || { echo "binary-data-files: no wa binary (set WA_BIN)" >&2; exit 2; }

S="$(mktemp -d "${TMPDIR:-/tmp}/binary-data-XXXXXX")" || exit 2
cleanup() { rm -rf "$S"; }
trap cleanup EXIT INT TERM
# THE INSTALL IS A DIRECTORY WITH THE BINARY IN IT, which is what scripts/deploy.sh makes: INSTALL_DIR holds
# the program AND the tree's config/ data (config/release-keys.txt is already shipped there). The node's own
# state is separate, under HOME/.wasm-agent.
INSTALL="$S/install"
NODE_HOME="$S/home"
# `ship_file` in scripts/deploy.sh creates the directory it copies into, so this does too.
mkdir -p "$INSTALL/config" "$INSTALL/ui" "$NODE_HOME/.wasm-agent" "$S/run" || exit 2
cp "$BIN" "$INSTALL/wa" && chmod +x "$INSTALL/wa" || { echo "binary-data-files: the binary could not be installed" >&2; exit 2; }
# ---- what the install ships beside the program: the parts set, file for file ---------------------
install -m 0644 "$ROOT/config/model-prices.json" "$INSTALL/config/model-prices.json" || exit 2
cp -R "$ROOT/ui/fonts" "$INSTALL/ui/fonts" || exit 2
# ---- what an install puts in the node's state (deploy.sh step 6b, upgrade.sh's skills) ------------
install -m 0644 "$ROOT/config/features/features.json" "$NODE_HOME/.wasm-agent/features.json" || exit 2
cp -R "$ROOT/skills" "$NODE_HOME/.wasm-agent/skills" || exit 2

# THE INSTALLED NODE'S ENVIRONMENT: no lua root, no prices override, no vault, no provider, its own home and
# ledger, and cwd=/ - the shape that found this.
node_run() { # <script> [args...]
  local script="$1"; shift
  ( cd / && env -u WASM_AGENT_LUA_ROOT -u WASM_AGENT_MODEL_PRICES -u WA_FEATURES_FILE -u WASM_AGENT_SKILLS \
      -u WASM_AGENT_VAULT_URL -u WASM_AGENT_VAULT_DIR -u WASM_AGENT_VAULT_KEYSTORE \
      -u WASM_AGENT_VAULT_PASSPHRASE -u OPENAI_API_KEY -u ANTHROPIC_API_KEY -u OPENCODE_API_KEY \
      -u GIT_DIR -u GIT_INDEX_FILE -u GIT_WORK_TREE \
      HOME="$NODE_HOME" WASM_AGENT_HOME="$NODE_HOME" WASM_AGENT_DB="$NODE_HOME/.wasm-agent/memory.db" \
      WASM_AGENT_MANAGED=0 WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= \
      WA_INSTALL_DIR="$INSTALL" WA_EXPECT_INSTALL="$INSTALL" WA_SCRIPT="$script" \
      "$INSTALL/wa" --db "$NODE_HOME/.wasm-agent/memory.db" "$@" )
}

# ---- 1. THE CLASS: every data file resolves, from a binary with no checkout -----------------------
PROBE="$S/probe.lua"
cat > "$PROBE" <<'PROBE_LUA'
-- THE PROBE THIS ROW RUNS FROM THE BINARY (written into its scratch, never shipped): every data file
-- the core reads, asked for BY A NODE THAT HAS NO CHECKOUT - no WASM_AGENT_LUA_ROOT, cwd=/ - and answered
-- with a path. It prints one line per file and fails with a count.
--
-- The list is STEP 0 of the mission (paid-route-works-from-an-installed-binary): every data file the Lua
-- core reads through a tree-relative or LUA_ROOT path that the binary does NOT embed. The binary embeds
-- lua/**.lua and lua/**.sql (rust/wa-host/build.rs) and the four AGENTS.*.md notes; config/, ui/ and
-- skills/ are shipped BESIDE it by scripts/deploy.sh. The probe names each one, where it resolves from,
-- and what it answers, so a file that silently falls back to the working directory cannot pass.
if type(EMBEDDED) ~= 'table' then error('this probe is for the binary: EMBEDDED is absent') end
local json = dofile('lua/vendor/json.lua')
local install = tostring(host.getenv('WA_EXPECT_INSTALL') or '')
local home = tostring(host.getenv('HOME') or '')
local cwd = tostring(host.getenv('PWD') or '')

local checks, failures = 0, 0
local function ok(value, label)
  checks = checks + 1
  if not value then failures = failures + 1; print('FAIL ' .. label) end
  return value
end
local function absolute(path)
  return type(path) == 'string' and (path:sub(1, 1) == '/' or path:match('^%a:[/\\]') ~= nil)
end
local function under(path, root)
  return type(path) == 'string' and root ~= '' and path:sub(1, #root + 1) == root .. '/'
end
local function exists(path)
  local okk, kind = pcall(host.path_kind, path)
  return okk and kind == 'file'
end

print('probe: cwd=' .. cwd .. ' lua_root=' .. tostring(host.getenv('WASM_AGENT_LUA_ROOT')) .. ' install=' .. install)

-- 1. config/model-prices.json (lua/core/spend.lua). TODAY ON A BINARY NODE: refused before the model.
local spend = dofile('lua/core/spend.lua')
local prices, source = spend.prices()
if ok(type(prices) == 'table', 'the price file is readable: ' .. tostring(source)) then
  print('data config/model-prices.json -> ' .. tostring(source))
  ok(absolute(source), 'the price file resolved by an ABSOLUTE path: ' .. tostring(source))
  ok(under(source, install), 'and it is the install copy: ' .. tostring(source))
  ok(type(prices.providers) == 'table' and type(prices.providers['anthropic-api']) == 'table',
    'and it prices the paid route')
end
ok(spend.require('anthropic-api', 'claude-haiku-5-5') == nil,
  'the paid route passes the price guard from a binary with no checkout: '
    .. tostring(spend.require('anthropic-api', 'claude-haiku-5-5')))

-- 2. config/features/features.json (lua/core/feature_health.lua). TODAY ON A BINARY NODE: the tree path,
-- which does not exist - the verb refuses by name.
local health = dofile('lua/core/feature_health.lua')
local registry, why = health.load()
if ok(type(registry) == 'table', 'the feature registry is readable: ' .. tostring(why)) then
  print('data config/features/features.json -> ' .. tostring(registry.path) .. ' (' .. tostring(registry.kind) .. ')')
  ok(absolute(registry.path), 'the registry resolved by an ABSOLUTE path: ' .. tostring(registry.path))
  ok(registry.kind == 'installed', 'and it is the copy the install put in the node state: ' .. tostring(registry.kind))
end

-- 3. lua/core/schema.sql (lua/core/memory.lua). EMBEDDED, and its fallback is a relative read: assert the
-- embedded copy, and that the store it makes is usable from here.
ok(type(EMBEDDED['lua/core/schema.sql']) == 'string' and #EMBEDDED['lua/core/schema.sql'] > 0,
  'lua/core/schema.sql is embedded in the binary')
local memory = dofile('lua/core/memory.lua')
ok(pcall(memory.setup) and true, 'the memory store sets up from the embedded schema (no tree)')

-- 4. AGENTS.orchestrator.md / AGENTS.subagents.md / AGENTS.omarchy.md / AGENTS.sandbox.md
-- (lua/core/agent.lua). The relative name is tried first, then the node config, then EMBEDDED.
local agent = dofile('lua/core/agent.lua')
for _, kind in ipairs({ 'orchestrator', 'subagents' }) do
  local text, path = agent.role_instructions(kind, 'master')
  if ok(type(text) == 'string' and text ~= '', 'the ' .. kind .. ' role file is readable: ' .. tostring(path)) then
    print('data AGENTS.' .. kind .. '.md -> ' .. tostring(path))
    ok(tostring(path):sub(1, 9) == 'embedded:', 'and it came from the binary, not the working directory: ' .. tostring(path))
  end
end
-- The environment notes (AGENTS.omarchy.md, AGENTS.sandbox.md) are chosen by what this host IS, so the role
-- is asked twice with the host's answer supplied rather than with whatever this machine happens to be.
for _, case in ipairs({ { env = { OMARCHY_PATH = '/opt/omarchy' }, name = 'AGENTS.omarchy.md' },
                        { env = { WASM_AGENT_SANDBOX = '1' }, name = 'AGENTS.sandbox.md' } }) do
  local note = agent.environment_note('master', { env = case.env, read = function() return nil end })
  if ok(type(note) == 'table' and type(note.text) == 'string' and note.text ~= '',
      'the environment note ' .. case.name .. ' is readable: ' .. tostring(type(note) == 'table' and note.path or note)) then
    print('data ' .. case.name .. ' -> ' .. tostring(note.path))
    ok(tostring(note.path) == 'embedded:' .. case.name, 'and it came from the binary: ' .. tostring(note.path))
  end
end

-- 5. ui/fonts/*.ttf (lua/core/font_setup.lua). TODAY ON A BINARY NODE: found BESIDE the binary - the one
-- data directory an install already resolves that way, which is why the price file follows it.
local fonts = dofile('lua/core/font_setup.lua')
local font_dir = fonts.source_dir()
if ok(type(font_dir) == 'string' and font_dir ~= '', 'the font bundle is found: ' .. tostring(font_dir)) then
  print('data ui/fonts -> ' .. font_dir)
  ok(absolute(font_dir), 'the font bundle resolved by an ABSOLUTE path: ' .. tostring(font_dir))
  for _, face in ipairs(fonts.FONTS) do
    ok(exists(font_dir .. '/' .. face), 'the face ' .. face .. ' is in the bundle')
  end
end

-- 6. skills/<name>/SKILL.md (lua/core/skills.lua). Shipped into the node config by scripts/upgrade.sh; a
-- checkout's own skills/ are found by walking the working directory, which a node at / has none of.
local skills = dofile('lua/core/skills.lua')
local found = skills.list(true)
local count = type(found) == 'table' and #found or 0
if ok(count > 0, 'the skills are found from the node config: ' .. count) then
  local first = found[1]
  print('data skills/ -> ' .. count .. ' skill(s), e.g. ' .. tostring(first and first.name) .. ' at ' .. tostring(first and first.path))
  ok(type(first) == 'table' and tostring(first.path):find(home .. '/.wasm-agent/skills', 1, true) ~= nil,
    'and it came from the node config, not the working directory: ' .. tostring(first and first.path))
  ok(skills.find(tostring(first.name)) ~= nil and #(skills.content(skills.find(tostring(first.name))) or '') > 0,
    'and one of them loads by name and has a body')
end

-- 7. THE CLASS, not the instances: the paths printed above are the evidence, and every one that could
-- have been relative (the prices, the registry, the role files) has been asserted absolute or embedded.
ok(host.getenv('WASM_AGENT_LUA_ROOT') == nil or host.getenv('WASM_AGENT_LUA_ROOT') == '',
  'this node ran with NO lua root, so every file above came from the binary or its install')

print(string.format('binary data files: %d checks, %d failed', checks, failures))
os.exit(failures == 0 and 0 or 1)
PROBE_LUA
OUT="$(node_run "$PROBE" 2>&1)"; CODE=$?
printf '%s\n' "$OUT" | sed 's/^/  /'
if [ "$CODE" != 0 ]; then
  echo "FAIL binary-data-files: a data file the core reads did not resolve from a binary node (exit $CODE)"
  exit 1
fi
# The prices specifically, because they are the file the mission found: the answer must be the install's.
if ! printf '%s\n' "$OUT" | grep -F "data config/model-prices.json -> $INSTALL/config/model-prices.json" >/dev/null; then
  echo "FAIL binary-data-files: the price file did not resolve to the install's copy ($INSTALL/config/model-prices.json)"
  exit 1
fi

# ---- 2. THE PAID ROUTE, END TO END, from the same binary ------------------------------------------
# WHY THIS IS A PROBE AND NOT scripts/test-anthropic-api-key.lua: that row dofiles two checkout helpers
# (scripts/lib/test-provider.lua, scripts/lib/scratch-home.lua), and nothing outside lua/ is in the binary -
# with no lua root `dofile('scripts/lib/test-provider.lua')` fails with "embedded module missing". A row whose
# helpers only exist in a checkout cannot measure a node that has none. So the route is driven here the same
# way, through the binary's own modules, with the API's OWN reply body (copied below, byte for byte) and no
# network. The offline Lua row keeps its own job: headers, refusals, the price arithmetic, the ceiling.
cp "$ROOT/tests/fixtures/anthropic/text-reply.json" "$S/text-reply.json" || exit 2
PAID_PROBE="$S/paid.lua"
cat > "$PAID_PROBE" <<'PAID_LUA'
-- THE PAID ROUTE, END TO END, FROM THE BINARY: a key, the price file the install shipped, the day book in the
-- node's own state, and THE API'S OWN REPLY BODY (copied into the scratch by the row, byte for byte:
-- tests/fixtures/anthropic/text-reply.json). No network, no vault, no checkout - with no lua root the modules
-- running here are the ones the binary carries, so this is the route an installed node runs.
if type(EMBEDDED) ~= 'table' then error('this probe is for the binary: EMBEDDED is absent') end
local json = dofile('lua/vendor/json.lua')

local checks, failures = 0, 0
local function ok(value, label)
  checks = checks + 1
  if not value then failures = failures + 1; print('FAIL ' .. label) end
  return value
end

local body = host.read_file(tostring(host.getenv('WA_REPLY_FIXTURE') or ''))
if not ok(type(body) == 'string' and body ~= '', 'the captured API reply is readable') then
  print(string.format('binary paid route: %d checks, %d failed', checks, failures)); os.exit(1)
end
local decoded = json.decode(body)
ok(type(decoded) == 'table' and decoded.type == 'message' and type(decoded.content) == 'table'
  and decoded.content[1] and decoded.content[1].type == 'text', 'it is an assistant message with one text block')

-- The route's environment, installed the way an operator installs it: the key in the environment, the route
-- named, and NOTHING pointing at a price file - the install's copy is what must be found.
local real_getenv = host.getenv
local ENV = {
  ANTHROPIC_API_KEY = 'sk-ant-fixture-binary',
  WASM_AGENT_PROVIDER = 'anthropic-api',
  WASM_AGENT_SPEND_DAILY_USD = 'off',
}
host.getenv = function(name)
  local value = ENV[name]
  if value ~= nil then return value end
  if name == 'WASM_AGENT_MODEL_PRICES' then return nil end
  return real_getenv(name)
end

local asked = 0
host.http = function(method, url, headers, payload)
  asked = asked + 1
  local sent = json.decode(headers) or {}
  if tostring(url) ~= 'https://api.anthropic.com/v1/messages' then
    return json.encode({ status = 500, body = 'wrong url ' .. tostring(url) })
  end
  if tostring(sent['x-api-key']) ~= 'sk-ant-fixture-binary' then
    return json.encode({ status = 401, body = '{"error":{"message":"no key"}}' })
  end
  return json.encode({ status = 200, body = body })
end

local provider = dofile('lua/core/provider.lua')
local spend = dofile('lua/core/spend.lua')

-- THE GUARD, BEFORE ANY BYTES: this is the refusal the mission found - it must now PASS on a binary node.
ok(spend.prices_path():find('/install/config/model-prices.json', 1, true) ~= nil,
  'the prices come from the install: ' .. tostring(spend.prices_path()))
ok(spend.require('anthropic-api', 'claude-haiku-5-5') == nil,
  'the paid route passes the price guard: ' .. tostring(spend.require('anthropic-api', 'claude-haiku-5-5')))

local messages = { { role = 'user', content = 'In one sentence: what is a mutex?' } }
local called, reply = pcall(provider.complete_with, 'claude-haiku-5-5', messages, nil, false, { session_id = 'binary-paid' })
if not ok(called and type(reply) == 'table', 'the paid route answers: ' .. tostring(reply)) then
  print(string.format('binary paid route: %d checks, %d failed', checks, failures)); os.exit(1)
end
ok(asked == 1, 'exactly one request was made (' .. asked .. ')')
ok(tostring(reply.content) == tostring(decoded.content[1].text),
  'the reply text is the model answer: ' .. string.format('%q', tostring(reply.content)))
ok(reply.finish_reason == 'stop', 'and it finished as a stop: ' .. tostring(reply.finish_reason))
ok(type(reply.usage) == 'table' and tonumber(reply.usage.output_tokens) == tonumber(decoded.usage.output_tokens),
  'with the usage the API reported (' .. tostring(reply.usage and reply.usage.output_tokens) .. ' output tokens)')
ok(provider.visible_text(reply.content) ~= '' and provider.is_empty_reply(reply) == false,
  'a text-only reply is not an empty reply')

-- THE BOOK, on the node's own clock, in the node's own state: the money the mission is about.
local day = spend.today()
local day_path = spend.path_for(day)
ok(day == os.date('%Y-%m-%d', math.floor(host.now())), 'the day book names the real day: ' .. tostring(day))
ok(day_path:find(tostring(host.getenv('HOME')), 1, true) == 1, 'and it lives in this node state: ' .. day_path)
local bucket = spend.today_spend('anthropic-api')
if ok(type(bucket) == 'table' and tonumber(bucket.requests) == 1, 'the reply was recorded: ' .. tostring(bucket and bucket.requests)) then
  ok(tonumber(bucket.usd) > 0, 'with dollars priced from the install copy: ' .. tostring(bucket.usd))
  ok(tonumber(bucket.output) == tonumber(decoded.usage.output_tokens), 'and the reply own output count')
end

-- THE CEILING, on the file that record just wrote: a new turn at a ceiling under today's spend is refused BY
-- NAME. A gate that read a different day than the record wrote would find nothing and let it through.
ENV.WASM_AGENT_SPEND_DAILY_USD = '0.000001'
local refusal = spend.gate('anthropic-api', { round = 1 })
ok(tostring(refusal):find('anthropic_api_daily_ceiling', 1, true) ~= nil,
  'the ceiling refuses on the file the record wrote: ' .. tostring(refusal))
ok(tostring(refusal):find(day, 1, true) ~= nil, 'and names the real day: ' .. tostring(refusal))
ENV.WASM_AGENT_SPEND_DAILY_USD = 'off'
ok(spend.gate('anthropic-api', { round = 1 }) == nil, 'off is no ceiling, said on purpose')

host.getenv = real_getenv
print(string.format('binary paid route: %d checks, %d failed', checks, failures))
os.exit(failures == 0 and 0 or 1)
PAID_LUA
PAID="$(WA_REPLY_FIXTURE="$S/text-reply.json" node_run "$PAID_PROBE" 2>&1)"; PAID_CODE=$?
printf '%s\n' "$PAID" | sed 's/^/  /'
if [ "$PAID_CODE" != 0 ]; then
  echo "FAIL binary-data-files: the paid route did not work from the binary (exit $PAID_CODE)"
  printf '%s\n' "$PAID" | grep -E '^(FAIL|lua error)' | head -10 | sed 's/^/  /'
  exit 1
fi
if ! printf '%s\n' "$PAID" | grep -Eq '^binary paid route: [0-9]+ checks, 0 failed$'; then
  echo "FAIL binary-data-files: the paid-route probe printed no clean verdict line"
  exit 1
fi

echo "binary data files ok: the class resolves, and the paid route runs from a binary with no lua root and cwd=/"
