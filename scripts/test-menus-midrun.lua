-- A COMMAND'S MENU OPENS AT ONCE, AND WHAT WAITS IS AN EFFECT THE COMMAND ITSELF DECLARES
-- (mission menus-open-mid-run, Victor 30/11: "/reasoning gets queued after triggered, it should get
-- queued after we open the menu, pick a different reasoning then select it").
--
-- The rule is ONE field on the command's row (`lua/core/commands.lua`), not an `if` per command:
--
--   * a command with a menu or a page opens mid-run, because the client draws it from a published
--     snapshot (`lua/core/local_views.lua`) while this interpreter is inside the model call;
--   * what waits is an EFFECT - "next_request" (recorded now, carried by the next request, the running
--     turn keeps what it was pinned to) or "after_turn" (it needs the interpreter, or it would change
--     what the running turn is doing) - and "now" is the default, Victor's own rule: "default to any
--     command should run mid-run. only the said exceptions should be queued".
--
-- What this holds, without a terminal, a model or a network:
--   * every `menu = true` row is published as a page and is NOT declared `after_turn` (a menu that
--     queues whole is the bug this mission exists to fix), and every published name is a command the
--     registry promises - the two lists cannot drift apart in silence;
--   * the reasoning page carries one `run` line per level, the current level marked, and the SAME
--     page without `run` lines is the blocking walk's (`lua/core/model_cli.lua`, one builder);
--   * a page built for a snapshot reads no network: `/model` declines until its catalogue is already
--     in this process, and `list_models({cached = true})` asks the host nothing;
--   * a pick is RECORDED, says so in one sentence, and moves nothing in a turn that is pinned: the
--     level in flight stays, the next request carries the new one, an unchanged pick and an unknown
--     level change nothing.
--
-- Hermetic: no model, no network (the host's HTTP is replaced with one that raises while the snapshot
-- is built), and it refuses the real ~/.wasm-agent before it reads anything.
local function refuse(why) print("REFUSED test-menus-midrun: " .. why); os.exit(2) end
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-menus-midrun")
if why_home then refuse(why_home) end

local failed, checks = 0, 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print("FAIL " .. label) end
end

local commands = dofile("lua/core/commands.lua")
local local_views = dofile("lua/core/local_views.lua")
local model_cli = dofile("lua/core/model_cli.lua")
local provider = dofile("lua/core/provider.lua")
local balloon = dofile("lua/core/balloon.lua")

local function contains(list, wanted)
  for _, entry in ipairs(list) do if entry == wanted then return true end end
  return false
end

-- ---- the rule, in one field ---------------------------------------------------------------
local known = {}
for _, effect in ipairs(commands.EFFECTS) do known[effect] = true end
for _, effect in ipairs({ "now", "next_request", "after_turn" }) do
  ok(known[effect] == true, "the three effects a command may declare are named: " .. effect)
end
for _, row in ipairs(commands.commands) do
  if row.effect ~= nil then
    ok(known[row.effect] == true, row.name .. " declares an effect this file knows: " .. tostring(row.effect))
  end
  if row.effect == "after_turn" then
    ok(type(row.why) == "string" and row.why ~= "", row.name .. " says WHY its effect waits (one reason each)")
  end
end
ok(commands.effect("/reasoning") == "next_request", "/reasoning applies at the next request")
ok(commands.effect("/thinking") == "next_request", "/thinking (the alias) answers the same row")
ok(commands.effect("/model") == "next_request", "/model applies at the next request")
ok(commands.effect("/reload") == "after_turn", "/reload waits for the turn")
ok(commands.effect("/new") == "after_turn", "/new waits for the turn")
ok(commands.effect("/undo") == "after_turn", "/undo waits for the turn")
ok(commands.effect("/sessions") == "now", "/sessions is a view: now")
ok(commands.effect("/exit") == "after_turn", "/exit waits for the turn")
ok(commands.effect("/not-a-command") == "now", "an unknown name is not an exception: now")
local list = commands.after_turn()
ok(#list > 0, "the queue-whole list is not empty")
for _, entry in ipairs(list) do
  ok(entry.why ~= "", entry.name .. " carries its reason on the list")
  ok(commands.row(entry.name) ~= nil, entry.name .. " is a command this registry promises")
end

-- ---- every menu has a page, and every page is a command -----------------------------------
local menus = commands.menus()
ok(contains(menus, "/reasoning") and contains(menus, "/thinking") and contains(menus, "/model"),
  "the two reasoning spellings and the model picker are menus")
local published = local_views.names()
for _, name in ipairs(menus) do
  ok(contains(published, name), name .. " is published for the client, so it can open mid-run")
  local row = commands.row(name)
  ok(row ~= nil and row.effect ~= "after_turn", name .. " opens: its effect is not after_turn")
end
for _, row in ipairs(commands.commands) do
  if row.local_view then ok(contains(published, row.name), row.name .. " (a read-only view) is published") end
end
for _, name in ipairs(published) do
  ok(commands.row(name) ~= nil, "published page " .. name .. " is a command this registry promises")
end

-- ---- the page itself, with a model that has levels ----------------------------------------
ok(provider.set_provider("opencode-go") == true, "the fixture route is selectable")
ok(provider.set_model("deepseek-v4.1-flash") == true, "the fixture model is selectable")
local info = provider.reasoning()
ok(info.supported == true and #info.levels >= 2, "the fixture model has reasoning levels")
local page = model_cli.page("/reasoning", { run = true })
ok(type(page) == "table" and type(page.options) == "table" and #page.options == #info.levels,
  "one page per level")
local marked, run_lines = nil, 0
for _, option in ipairs(page.options) do
  if option.hint == "current" then marked = option.label end
  if tostring(option.run or "") == "/reasoning " .. tostring(option.label) then run_lines = run_lines + 1 end
end
ok(run_lines == #info.levels, "each level's option queues that choice with a `run` line")
ok(marked == info.selected, "the level in force is the one marked current: " .. tostring(marked))
local walk = model_cli.page("/reasoning", {})
ok(walk ~= nil and walk.options[1].run == nil, "the blocking walk's page carries no run lines")

-- ---- a snapshot never reads the network -----------------------------------------------
local saved_http = host.http
host.http = function() error("the catalogue was read while a snapshot was built") end
local asked = 0
local ok_read, cached_models = pcall(provider.list_models, nil, { cached = true })
ok(ok_read and cached_models == nil, "list_models({cached = true}) asks nothing and says it does not know")
ok(model_cli.page("/model", { run = true, cached = true }) == nil,
  "`/model` declines a snapshot until its catalogue is in this process")
host.http = saved_http
-- A catalogue this process already has is what a mid-run `/model` draws, and its options queue too.
-- It lives in the CORE store, not in `provider`, because `dofile` gives every module its own copy of
-- that file: the page a run in flight draws is built by another instance (`local_views` ->
-- `model_cli`), so a module-local cache was one it could never see. This primes that shared table,
-- which is what one `/model` between runs leaves behind.
local shared = dofile("lua/core/reload.lua").state("provider")
shared.catalogue = shared.catalogue or {}
shared.catalogue["opencode-go"] = { at = host.now(), models = { "deepseek-v4.1-flash", "deepseek-v4-pro" } }
local models_page = model_cli.page("/model", { run = true, cached = true })
ok(models_page ~= nil and #models_page.options == 2, "a cached catalogue gives the /model page mid-run")
ok(models_page.options[1].run == "/model deepseek-v4.1-flash", "and each model queues its own pick")
ok(model_cli.page("/model", {}) ~= nil, "the blocking walk reads the same cached page")

-- ---- a pick is recorded, one sentence says so, and the running turn keeps its own ---------
if not balloon.publishing() then
  print("SKIP test-menus-midrun: no host.local_view in this binary, so no page can open mid-run")
else
  local delivered, refusal = local_views.publish("/reasoning",
    { command = "/reasoning", captured_at = host.now(), views = { page } })
  ok(delivered == true, "the reasoning page passes the client's own spec check: " .. tostring(refusal))
end

provider.pin()
local in_flight = provider.reasoning().selected
local said = {}
local function sink(text) said[#said + 1] = tostring(text) end
local io = { print = sink, paint = function(text) return text end }
ok(model_cli.apply("/reasoning", "max", io) == true, "picking max is recorded")
ok(provider.reasoning().selected == in_flight,
  "the running turn keeps the level it was pinned to: " .. tostring(in_flight))
ok(provider._pinned and provider._pinned.reasoning.selected == in_flight, "and that is the pinned level")
provider.unpin()
ok(provider.reasoning().selected == "max", "the next request carries the new level")
local sentence = table.concat(said, "\n")
ok(sentence:find("reasoning: max from the next request", 1, true) ~= nil,
  "one line says when it applies: " .. sentence)
said = {}
ok(model_cli.apply("/reasoning", "max", io) == true, "picking the level already in force is not an error")
ok(provider.reasoning().selected == "max", "and it changes nothing")
ok(table.concat(said, "\n"):find("from the next request", 1, true) == nil, "it queues no change")
said = {}
ok(model_cli.apply("/reasoning", "xhigh", io) == false, "a level this model does not serve is refused")
ok(provider.reasoning().selected == "max", "and the refusal changes nothing")
ok(table.concat(said, "\n"):find("not a level of", 1, true) ~= nil, "the refusal names the levels: " .. table.concat(said, "\n"))
-- The line a mid-run page queues and the line the reader types are the same door.
ok(model_cli.run("/thinking low", io) == true and provider.reasoning().selected == "low",
  "/thinking <level> is the alias for the same choice")

print(string.format("menus midrun: %d ok, %d failed", checks - failed, failed))
if failed > 0 then os.exit(1) end
