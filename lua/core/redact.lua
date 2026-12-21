-- Central secret redaction.
--
-- Anything that leaves the process - logs, errors, tool results, trace rows,
-- diagnostics, test output - should pass through here first. Per-call-site care
-- is how secrets leak (a diff of two config files printed both in full, because
-- a CRLF/LF mismatch made every line "changed"), so the rule lives in one place
-- and is applied at the boundaries instead.
--
-- Masking keeps the last four characters so an operator can tell *which* key
-- was involved without being able to use it: `sk-...7f2a`.
local M = {}

local function mask(value)
  value = tostring(value or "")
  if #value < 12 then return "<redacted>" end
  return value:sub(1, 3) .. "..." .. value:sub(-4)
end

M.mask = mask

-- Value shapes that are credentials no matter what they are called.
local VALUE_PATTERNS = {
  -- OpenAI/opencode style, and the long random strings they resemble.
  { "(sk%-[%w_%-]+)", function(v) return mask(v) end },
  -- GitHub, GitLab, Slack, AWS, Google.
  { "((ghp_|github_pat_|glpat%-|xox[baprs]%-|AKIA|AIza)[%w_%-]+)", function(v) return mask(v) end },
  -- JWTs (header.payload.signature).
  { "(eyJ[%w_%-]+%.[%w_%-]+%.[%w_%-]+)", function(v) return mask(v) end },
}

-- `NAME=value`, `NAME: value`, `NAME="value"` where NAME looks like a secret.
local NAME_PATTERN =
  "([%w_%.%-]*(API_?KEY|_KEY|KEY|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|AUTH)[%w_%.%-]*\"?%s*[=:]%s*[\"']?)([^\"'%s,}]+)"

-- The marker words the NAME=value pattern needs, and the gate that skips asking for them when none is
-- present. THE GATE IS AN OPTIMIZATION WITH THE SAME ANSWER, not a weaker scan: the pattern below cannot
-- match without one of these words, so a text that contains none of them has nothing for it to find.
--
-- It exists because that pattern is QUADRATIC in the length of an unbroken token: `[%w_%.%-]*` consumes
-- the rest of the text at every start position before the alternation fails. Measured on this node with a
-- run of one repeated character: 10 KB 0.40 s, 20 KB 1.66 s, 40 KB 6.74 s - four times the work for twice
-- the text, so a 1 MB argument would have cost hours. It reached the operator as a `bash` call that never
-- came back: the refusal for its own oversize `stdin` was redacted on the way out and the redaction never
-- finished (mission tool-args-honest-and-same-on-peers, item 4). The same shape hits any long token in a
-- tool result, a log line or a refusal.
local NAME_WORDS = { "KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH" }
local function names_a_secret(text)
  for _, word in ipairs(NAME_WORDS) do
    if text:find(word, 1, true) then return true end
  end
  return false
end

-- The same pattern, run one WINDOW at a time instead of over the whole text (mission
-- tool-args-honest-and-same-on-peers, item 4). The gate above skips the scan when no marker word exists; a
-- text that mentions "KEY" anywhere would still have paid the quadratic cost over all of it, which is the
-- `bash` call with a long token in its input that never came back. Each window below holds one marker word
-- with room on both sides for the name and the value the pattern needs, so the pattern sees everything it
-- could match: the answer is the same, and the work is bounded per marker instead of per byte.
local NAME_WINDOW = 400
local function mask_names(text)
  local piece, copied, at = {}, 1, 1
  while at <= #text do
    local best, word
    for _, marker in ipairs(NAME_WORDS) do
      local start = text:find(marker, at, true)
      if start and (best == nil or start < best) then best, word = start, marker end
    end
    if not best then break end
    local from = math.max(1, best - NAME_WINDOW)
    local to = math.min(#text, best + #word + NAME_WINDOW)
    local sliced, count = text:sub(from, to):gsub(NAME_PATTERN, function(name, secret)
      -- Leave already-masked values alone so repeated passes are stable.
      if secret == "<redacted>" or secret:find("%.%%.%.") then return name .. secret end
      return name .. mask(secret)
    end)
    if count > 0 then
      piece[#piece + 1] = text:sub(copied, from - 1)
      piece[#piece + 1] = sliced
      copied = to + 1
      at = to + 1
    else
      at = best + #word
    end
  end
  piece[#piece + 1] = text:sub(copied)
  return table.concat(piece)
end

-- Redact a string. Applied repeatedly until it stops changing, because a
-- replacement can expose a neighbouring pattern (and because masking is
-- idempotent).
function M.text(value)
  local text = tostring(value or "")
  if text == "" then return text end
  for _ = 1, 3 do
    local before = text
    for _, pattern in ipairs(VALUE_PATTERNS) do
      text = text:gsub(pattern[1], pattern[2])
    end
    if names_a_secret(text) then text = mask_names(text) end
    text = text:gsub("([Bb]earer%s+)([%w_%.-]+)", function(prefix, token)
      if token == "<redacted>" or token:find("%.%%.%.") then return prefix .. token end
      return prefix .. mask(token)
    end)
    if text == before then break end
  end
  return text
end

-- Convenience for `NAME=value` pairs where the caller already knows the name is
-- sensitive: always masks, regardless of the value's shape.
function M.pair(name, value)
  return tostring(name) .. "=" .. mask(value)
end

-- The node's own configured secrets, by name. The shape patterns above catch credentials by
-- their look; these catch the node's *own* key, which a tool can reach by reading its config
-- file. Measured: a `bash` call dumped the config file into the transcript, and the shape
-- patterns missed the value because it has no `sk-` prefix - `M.text` was never applied to
-- tool results at all. This is exact-value replacement, so unlike the shape patterns it
-- cannot mangle ordinary text (`task-runner` contains `sk-`).
local SECRET_ENV = {
  "WASM_AGENT_LLM_API_KEY", "OPENAI_API_KEY", "OPENCODE_GO_API_KEY", "WASM_AGENT_PROMPT_CACHE_KEY",
}

local function escape_pattern(text)
  return (tostring(text):gsub("([^%w])", "%%%1"))
end

-- Secrets the node keeps in files rather than the environment: its own signing key and the OAuth
-- credentials it can log in with. `cat` of any of them would otherwise put a refresh token or the
-- node's private key into the transcript, the provider request and the sync journal sent to peers.
-- Re-read at each output boundary: rotation during a turn must not leak the
-- fresh token for a cache window.

local function json_secrets(path, label, out)
  local raw = host.read_file and host.read_file(path)
  if type(raw) ~= "string" or raw == "" then return end
  local ok, decoded = pcall(function() return dofile("lua/vendor/json.lua").decode(raw) end)
  if not ok or type(decoded) ~= "table" then return end
  local function walk(node, key)
    if type(node) == "table" then
      for k, v in pairs(node) do walk(v, tostring(k)) end
    elseif type(node) == "string" and #node >= 20 then
      local lowered = tostring(key or ""):lower()
      if lowered:find("token") or lowered:find("refresh") or lowered:find("access")
          or lowered:find("secret") or lowered:find("key") then
        out[#out + 1] = { name = label, escape = escape_pattern(node), value = node }
      end
    end
  end
  walk(decoded, "")
end

local function file_secret_values()
  local out = {}
  pcall(function()
    local paths = dofile("lua/core/paths.lua")
    for _, dir in ipairs({ paths.config(), paths.home() .. "/.wasm-agent" }) do
      local key = host.read_file(dir .. "/node.key")
      if type(key) == "string" then
        key = key:gsub("%s+", "")
        if #key >= 32 then out[#out + 1] = { name = "NODE_KEY", escape = escape_pattern(key), value = key } end
      end
    end
    local override=host.getenv('WASM_AGENT_NODE_KEY')
    if override and override~='' then
      local key=host.read_file(override)
      if type(key)=='string' then key=key:gsub('%s+','');if #key>=32 then out[#out+1]={name='NODE_KEY',escape=escape_pattern(key),value=key} end end
    end
    -- Compatibility only: the native matcher handles legacy files on newer hosts.
    for _, key in ipairs(dofile("lua/core/keys.lua").values()) do
      out[#out + 1] = { name = key.name, escape = escape_pattern(key.value), value = key.value, mask = key.mask }
    end
    -- The node's Codex CLI sign-in, legacy ChatGPT credentials and Pi auth are all exact-value secrets.
    local paths_ok, paths = pcall(dofile, "lua/core/paths.lua")
    if paths_ok and type(paths) == "table" then
      json_secrets(paths.data() .. "/openai-sub/codex/auth.json", "OPENAI_SUB_CREDENTIAL", out)
      json_secrets(host.getenv("WASM_AGENT_OPENAI_SUB_STORE") or (paths.data() .. "/openai-sub/credentials.json"),
        "OPENAI_SUB_CREDENTIAL", out)
      json_secrets(host.getenv("WASM_AGENT_PI_AUTH")
        or ((host.getenv("PI_CODING_AGENT_DIR") or (paths.home() .. "/.pi/agent")) .. "/auth.json"), "PI_AUTH_CREDENTIAL", out)
    end
  end)
  return out
end

function M.secret_values()
  local values = {}
  if host and host.getenv then
    for _, name in ipairs(SECRET_ENV) do
      local value = host.getenv(name)
      if type(value) == "string" and #value >= 8 then
        values[#values + 1] = { name = name, escape = escape_pattern(value), value = value }
      end
    end
  end
  if host and host.read_file then
    for _, secret in ipairs(file_secret_values()) do values[#values + 1] = secret end
  end
  -- A prefix must not leave the tail of a longer credential visible.
  table.sort(values, function(a,b) return #a.value > #b.value end)
  -- Never insert another credential as part of a replacement. Otherwise a
  -- second pass can expand the first mask again (including in field names).
  local function safe(marker)
    for _, item in ipairs(values) do
      if marker:find(item.value, 1, true) then return false end
    end
    return true
  end
  local fallback = safe("[hidden]") and "[hidden]" or (safe("***") and "***" or "")
  local checked = {}
  for _, item in ipairs(values) do
    local marker = item.mask or "<redacted>"
    if checked[marker] == nil then checked[marker] = safe(marker) and marker or fallback end
    item.mask = checked[marker]
  end
  return values
end

-- Batch strings before replacing any substring: a short legacy value must not
-- break a longer sealed one. Never ask for a vault value. Older Lua-only hosts
-- still receive their legacy exact-value and shape checks below.
local function sealed(input)
  if not host or not host.vault_mask then return nil end
  local fields, seen = {}, {}
  local function collect(v)
    if type(v) == 'string' and v ~= '' and not seen[v] then
      fields[#fields+1] = v; seen[v] = true
    elseif type(v) == 'table' then
      for k,x in pairs(v) do collect(k); collect(x) end
    end
  end
  collect(input)
  if #fields == 0 then return {} end
  local ok, clean = pcall(function()
    local codec = dofile('lua/vendor/json.lua')
    return codec.decode(host.vault_mask(codec.encode(fields)))
  end)
  local result = {}
  for i,original in ipairs(fields) do
    local value = ok and type(clean) == 'table' and #clean == #fields and clean[i]
    if value ~= original then result[original] = type(value) == 'string' and value or '[...masked]' end
  end
  return result
end

-- Where the node's own secret values appear in a string: `{NAME = count, ...}`. Never the
-- value. This is the detection half - a caller can report that it saw a secret even when it
-- is about to redact it, and an operator can be told before a turn is stored or sent.
function M.scan(text)
  local found = {}
  text = tostring(text or "")
  for _, secret in ipairs(M.secret_values()) do
    local _, count = text:gsub(secret.escape, "")
    if count > 0 then found[secret.name] = (found[secret.name] or 0) + count end
  end
  local masks = sealed(text)
  if masks and masks[text] then found.VAULT_MASK = 1 end
  return found
end

-- Redact the node's own secret values from a string, exactly. Returns the text and
-- `{NAME = count, ...}` for whatever it replaced.
function M.secrets(value)
  local text, hits = tostring(value or ""), {}
  local original, masks = text, sealed(text)
  if masks and masks[text] then text = masks[text]; hits.VAULT_MASK = 1 end
  for _, secret in ipairs(M.secret_values()) do
    local replaced, count = text:gsub(secret.escape, secret.mask or "<redacted>")
    if masks and masks[original] then count = select(2, original:gsub(secret.escape, '')) end
    if count > 0 then
      text = replaced
      hits[secret.name] = (hits[secret.name] or 0) + count
    end
  end
  return text, hits
end

-- Credential shapes in a tool result. Stricter than VALUE_PATTERNS above: the prefix must start a
-- token and the whole token must be long, because tool output is ordinary text (`task-runner`
-- contains `sk-`). These catch keys this node was never configured with - a pasted `sk-...` in a
-- file the agent read - which the exact-value pass cannot know about.
local RESULT_PREFIXES = { "sk%-", "sk_live_", "sk_test_", "rk_live_", "gsk_", "hf_", "ghp_", "gho_",
  "ghs_", "github_pat_", "glpat%-", "xoxb%-", "xoxp%-", "npm_", "AKIA", "AIza" }
local VAULT_MASK = dofile("lua/core/keys.lua").MASK
local function mask_shapes(text, hits)
  for _, prefix in ipairs(RESULT_PREFIXES) do
    text = text:gsub("%f[%w_]" .. prefix .. "[%w_%-]+", function(token)
      if #token < 20 then return token end
      hits.KEY_SHAPE = (hits.KEY_SHAPE or 0) + 1
      return VAULT_MASK
    end)
  end
  return text
end

-- A call that touched a `*.key` file - `read` of one, a shell command naming one - has every long
-- token in its result masked: what such a file holds is a key, whatever its shape. (wa-vault keeps
-- its own key files where the agent cannot reach them; this is for any other `.key` on disk.)
local function touches_key_file(ctx)
  if type(ctx) ~= "table" then return false end
  local args = type(ctx.args) == "table" and ctx.args or {}
  for _, field in ipairs({ "path", "file_path", "command", "pattern" }) do
    local value = args[field]
    if type(value) == "string" and value:find("%.key%f[^%w_]") then return true end
  end
  return false
end
M.touches_key_file = touches_key_file

local function mask_key_file(text, hits)
  return (text:gsub("[%w_%-%.%+=]+", function(token)
    if #token < 16 or token:find("^[%a_%.%-]+$") then return token end
    hits.KEY_FILE = (hits.KEY_FILE or 0) + 1
    return VAULT_MASK
  end))
end

-- Redact every string in a tool result, tables included, so the value is gone before the
-- result is projected, stored, journalled or sent to the provider - not only before it is
-- displayed. Tables are copied; the caller's table is left alone. Returns the copy and the
-- aggregated `{NAME = count, ...}` of what was found.
-- `ctx` (optional) is `{tool = name, args = table}`: the call the result came from.
local schema_fields = { ok=true, stdout=true, stderr=true, code=true, status=true,
  error=true, message=true, result=true, value=true, name=true, tool=true, args=true }

function M.value(v, ctx)
  local secrets = M.secret_values()
  local hits = {}
  local key_file = touches_key_file(ctx)
  local masks = sealed(v)
  local function walk(x, field)
    if type(x) == "string" then
      local original = x
      if masks and masks[x] then
        if ctx and not field then mask_shapes(x, hits) end
        x = masks[x]; hits.VAULT_MASK = (hits.VAULT_MASK or 0) + 1
      end
      for _, secret in ipairs(secrets) do
        local replaced, count = x:gsub(secret.escape, secret.mask or "<redacted>")
        if masks and masks[original] then count = select(2, original:gsub(secret.escape, '')) end
        if count > 0 then
          x = replaced
          hits[secret.name] = (hits[secret.name] or 0) + count
        end
      end
      if ctx and not field then
        x = mask_shapes(x, hits)
        if key_file then x = mask_key_file(x, hits) end
      end
      return x
    elseif type(x) == "table" then
      local out = {}
      for key, item in pairs(x) do
        -- Legacy short credentials can be a single letter in a protocol field.
        -- Only exempt known schema names from partial matches, never an exact key.
        local safe = key
        if type(key) == "string" then
          if schema_fields[key] then
            for _, secret in ipairs(secrets) do
              if key == secret.value then safe = walk(key, true); break end
            end
          else
            safe = walk(key, true)
          end
        end
        if out[safe] ~= nil then
          local i = 2
          while out[safe .. "#" .. i] ~= nil do i = i + 1 end
          safe = safe .. "#" .. i
        end
        out[safe] = walk(item)
      end
      -- Preserve only payload-free JSON shape tags. Never copy __json_raw or
      -- arbitrary metatables: all actual strings must pass through walk above.
      local tag=getmetatable(x)
      if next(x)==nil and type(tag)=='table' and (tag.__json_empty=='object' or tag.__json_empty=='null') then
        setmetatable(out,{__json_empty=tag.__json_empty})
      end
      return out
    end
    return x
  end
  return walk(v), hits
end

-- Never reattach a raw serializer: it writes the original bytes instead of the
-- scrubbed table. Preserve payload-free shape tags and protocol field names.
local protocol_fields = {role=true, content=true, type=true, text=true, tool_calls=true,
  tool_call_id=true, id=true, name=true, ['function']=true, arguments=true, input=true}
function M.messages(messages)
  local masks = sealed(messages)
  if not masks then return messages end
  local function copy(value)
    if type(value) == 'string' then return masks[value] or value end
    if type(value) ~= 'table' then return value end
    local result, tag = {}, getmetatable(value)
    for k, v in pairs(value) do
      local key = protocol_fields[k] and k or masks[k] or k
      if result[key] ~= nil then
        local i = 2
        while result[key .. '#' .. i] ~= nil do i = i + 1 end
        key = key .. '#' .. i
      end
      result[key] = copy(v)
    end
    if type(tag) == 'table' and tag.__json_raw then
      if next(result) == nil then setmetatable(result, {__json_empty='object'}) end
      return result
    end
    return setmetatable(result, tag)
  end
  return copy(messages)
end

-- User prose gets the same exact and credential-shape pass as script output.
-- Do not use this to rewrite a local command or its private input.
function M.user(text)
  if type(text) ~= 'string' or text == '' then return text end
  return (M.value(text, { tool = 'user' }))
end

return M
