-- /login and /model for the Claude subscription, driven by scripted panel answers against a vault the
-- caller started (scripts/test-anthropic-subscription.py, which points that vault at a local stub).
-- Not a scripts/test-*.lua row on its own: without that vault it has nothing to sign in to.
local provider = dofile("lua/core/provider.lua")
local manager = dofile("lua/core/provider_management.lua")
local model_cli = dofile("lua/core/model_cli.lua")
local balloon = dofile("lua/core/balloon.lua")
local vault = dofile("lua/core/vault.lua")
local json = dofile("lua/vendor/json.lua")

local failed, checks = 0, 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print("FAIL " .. label) end
end

ok(vault.base("anthropic") ~= nil, "the caller set WASM_AGENT_VAULT_URL to its vault")

-- The list names the route.
local listing = balloon.text(manager.login_views(manager.state("local-operator"), {}), balloon.WIDTH)
ok(listing:find("Anthropic (Claude subscription)", 1, true) ~= nil, "/login lists Anthropic (Claude subscription)")

-- Sign in: the list -> Anthropic -> Sign in -> paste code#state -> Close.
local printed, specs = {}, {}
local function scripted(answers)
  return function(spec)
    specs[#specs + 1] = spec
    local answer = table.remove(answers, 1) or { action = "cancel" }
    if type(answer) == "function" then answer = answer(spec) end
    return answer
  end
end
local anthropic_index
for index, row in ipairs(manager.state().providers) do if row.id == "anthropic" then anthropic_index = index end end
-- The link, as the page's copy fence carries it: every fence row copies the whole link.
local function fence_link(spec)
  for _, line in ipairs(spec and spec.lines or {}) do
    if type(line) == "table" and type(line.copy) == "string" then return line.copy end
  end
end
local answers = {
  { action = "select", index = anthropic_index },
  { action = "select", index = 1 },
  -- A click on the fence: the page answers it as its copy key, and comes back saying so.
  { action = "key", key = "copy", index = 1, line = 3, via = "click" },
  function(spec)
    local url = fence_link(spec)
    local state = url and url:match("[?&]state=([^&]+)")
    return { action = "submit", text = "code-three#" .. tostring(state) }
  end,
  { action = "cancel" },
}
local copied = {}
local io_ = { print = function(text) printed[#printed + 1] = tostring(text) end,
  copy = function(text, opts) copied[#copied + 1] = { text = text, quiet = type(opts) == "table" and opts.quiet == true }; return true end }
io_.show = function(pages) return balloon.flow(pages, { open = scripted(answers), close = function() end }) end
manager.login_cli(io_)
local code_specs = {}
for _, spec in ipairs(specs) do if spec.input == "secret" then code_specs[#code_specs + 1] = spec end end
local code_spec = code_specs[1]
ok(code_spec ~= nil, "the code is asked for in a secret field")
local link = fence_link(code_spec)
ok(link ~= nil and link:match("^https://claude%.ai/oauth/authorize%?") ~= nil, "the page carries the sign-in link in a copy fence: " .. tostring(link))
-- PAGE MESSAGES STAY IN THEIR PAGE (Victor 29/11, moved from 28/11's "still printed into the transcript"): the
-- chat behind the page is not written to - not the link, not a copy notice.
ok(not table.concat(printed, "\n"):find("oauth/authorize", 1, true), "the link is not printed into the chat: " .. table.concat(printed, " | "))
-- BUG 1 (28/11): the link is usable WITHOUT leaving the page - on the clipboard the moment it is shown, said
-- on the page, and shown on the page whole.
ok(#copied >= 1 and copied[1].text == link and copied[1].quiet, "the sign-in link goes to the clipboard when shown, quietly (the page says it)")
local page_lines = code_spec and code_spec.lines or {}
ok(tostring(page_lines[1] or ""):find("link copied to the clipboard", 1, true) ~= nil, "the page says the link was copied: " .. tostring(page_lines[1]))
local fence, pieces = {}, {}
for index = 2, #page_lines do
  local line = page_lines[index]
  if type(line) ~= "table" then break end
  fence[#fence + 1] = line
end
for index = 2, #fence - 1 do pieces[#pieces + 1] = (tostring(fence[index].text):gsub("^\226\148\130 ", "")) end
local every_row_copies = #fence > 2
for _, line in ipairs(fence) do every_row_copies = every_row_copies and line.copy == link end
ok(#fence > 2 and tostring(fence[1].text):find("^\226\148\140\226\148\128 ") and tostring(fence[#fence].text) == "\226\148\148\226\148\128",
  "the link sits in a fence: an opening row, its rows, a closing row")
ok(every_row_copies, "every row of the fence copies the whole link (a click anywhere on it)")
local widest = 0
for _, line in ipairs(fence) do widest = math.max(widest, #tostring(line.text)) end
ok(link ~= nil and table.concat(pieces) == link, "the page shows the whole link, byte for byte, in its own rows")
ok(#pieces > 1 and not table.concat(pieces):find("\226\128\166", 1, true),
  "no row of the link is cut with an ellipsis (" .. #pieces .. " rows, widest " .. widest .. " bytes)")
ok(tostring(code_spec and code_spec.hint or ""):find("Ctrl+Y", 1, true) ~= nil, "the page names the copy key: " .. tostring(code_spec and code_spec.hint))
-- The click: copied again, quietly, and the SAME page comes back saying so (the chat's notice row is not used).
local again = code_specs[2]
ok(#copied == 2 and copied[2].text == link and copied[2].quiet, "a click on the fence copies the link again, quietly")
ok(again ~= nil and tostring(again.lines[1] or ""):find("Copied the sign-in link (" .. #tostring(link) .. " characters)", 1, true) ~= nil,
  "the page itself confirms the copy: " .. tostring(again and again.lines[1]))
ok(fence_link(again) == link, "and the link is still on the page, so the code can be pasted under it")
local no_copy = manager.link_lines(link or "", 40)
ok(table.concat(no_copy) == link, "link_lines keeps every byte at any width")
-- The chat prints through the redactor: the link must come out whole, or the person cannot open it.
ok(link and dofile("lua/core/redact.lua").text(link) == link, "the sign-in link survives the transcript redactor")
local shown = json.encode(specs) .. table.concat(printed, "\n")
ok(shown:find("signed in as three@example.com", 1, true) ~= nil, "the outcome names the signed-in account")
ok(not shown:find("sk-ant-", 1, true), "no page and no printed line carries a token")
ok(provider.active().id == "anthropic", "the subscription is the provider in use")
ok(provider.active().api_key == vault.PLACEHOLDER, "the route holds only the placeholder")

local after = balloon.text(manager.login_views(manager.state("local-operator"), {}), balloon.WIDTH)
ok(after:find("signed in as three@example.com", 1, true) ~= nil, "/login shows the active account")
ok(after:find("Use one@example.com", 1, true) ~= nil, "/login offers the other signed-in accounts, no login needed")
ok(after:find("refused", 1, true) ~= nil, "/login shows the refused account as refused")

-- /model lists the subscription's ids, and picking one sets it.
local want = { "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2" }
ok(table.concat(provider.list_models(), ",") == table.concat(want, ","), "/model lists " .. table.concat(want, ", "))
local model_specs = {}
local picked = model_cli.model({ print = function() end, panel = function(spec)
  model_specs[#model_specs + 1] = spec
  for index, option in ipairs(spec.options) do
    if option.label == "claude-opus-5-5" then return { action = "select", index = index } end
  end
  return { action = "cancel" }
end })
ok(picked == true and provider.settings().model == "claude-opus-5-5", "picking claude-opus-5-5 in /model sets it")
ok(model_specs[1] and json.encode(model_specs[1]):find("Anthropic (Claude subscription)", 1, true), "/model names the provider")

-- BUG 2: /reasoning lists the Claude model's levels (pi's), with pi's default, and a level can be chosen.
local info = provider.reasoning("claude-opus-5-5")
ok(info.supported and table.concat(info.levels, ",") == "low,medium,high,xhigh,max",
  "/reasoning lists pi's levels for claude-opus-5-5: " .. table.concat(info.levels or {}, ","))
ok(info.selected == "medium", "the default level is pi's (medium): " .. tostring(info.selected))
local fable = provider.reasoning("claude-fable-5-2")
ok(table.concat(fable.levels, ",") == "minimal,low,medium,high,xhigh,max", "Fable 5.2's levels: " .. table.concat(fable.levels, ","))
local reasoning_specs = {}
local set = model_cli.reasoning({ print = function() end, panel = function(spec)
  reasoning_specs[#reasoning_specs + 1] = spec
  for index, option in ipairs(spec.options) do
    if option.label == "xhigh" then return { action = "select", index = index } end
  end
  return { action = "cancel" }
end })
local labels = {}
for _, option in ipairs(reasoning_specs[1] and reasoning_specs[1].options or {}) do labels[#labels + 1] = option.label end
ok(table.concat(labels, ",") == "low,medium,high,xhigh,max", "the /reasoning panel offers them: " .. table.concat(labels, ","))
ok(set == true and provider.reasoning("claude-opus-5-5").selected == "xhigh", "picking xhigh in /reasoning sets it")

print(string.format("anthropic /login and /model: %d checks, %d failed", checks, failed))
os.exit(failed == 0 and 0 or 1)
