-- A host capability is called by a name the node REGISTERS, or this row refuses it by name.
--
-- WHY (measured, deploy-hold-never-fails-our-load, 23-24/11). r4b's sweep called `host.delete_file`.
-- The host exposes `remove_file`, so the name was nil, the remover was nil on every live tick, and the
-- sweep deleted nothing - while its own test was green, because the test injected a remover instead of
-- calling the capability. A nil `host.<name>` never raises: the call site skips its work and looks
-- fine. The scan itself is scripts/lib/host-capability-names.lua (the registered list is DERIVED from
-- `pub const REGISTRY` in rust/wa-capabilities/src/capabilities.rs, never typed here); this row is its
-- controls, its refusals, and the real tree.
--
-- WHERE IT RUNS. scripts/fast.sh runs every scripts/test-*.lua that scripts/fast-path.exclude does not
-- name, so this row is in the fast path by default; scripts/test.sh runs the same Lua set in the gate.
-- Hermetic: it writes only under its own scratch WASM_AGENT_HOME and calls no provider, no network and
-- no node.
local json = dofile('lua/vendor/json.lua')
-- Every row that touches state proves it is not on the operator's home before it writes anything.
local scratch = dofile('scripts/lib/scratch-home.lua')
local why_home = scratch.guard('test-host-capability-names.lua')
if why_home then print('REFUSED ' .. why_home); os.exit(2) end
local names = dofile('scripts/lib/host-capability-names.lua')

local checks = 0
local function check(value, label) assert(value, label); checks = checks + 1 end
local function contains(haystack, needle, label)
  check(type(haystack) == 'string' and haystack:find(needle, 1, true) ~= nil,
    (label or 'text') .. ': expected ' .. needle .. ' in ' .. tostring(haystack))
end
local function refusals_with(list, needle)
  local found = {}
  for _, text in ipairs(list) do
    if tostring(text):find(needle, 1, true) then found[#found + 1] = text end
  end
  return found
end

local home = host.getenv('WASM_AGENT_HOME') or ''
local root = home .. '/host-capability-names-fixture'
local function fixture(name, text)
  local dir = root .. '/' .. name
  assert(host.write_file(dir .. '/case.lua', text), 'the fixture ' .. name .. ' is writable')
  return dir
end
local function scan_fixture(dir)
  local registered = assert(names.registry(host.read_file))
  local scan, reason, detail = names.scan_tree(dir, registered)
  assert(scan, tostring(reason) .. ': ' .. tostring(detail))
  return scan, registered
end

-- ---------------------------------------------------------------- the registry, derived
local registered, reason, detail = names.registry(host.read_file)
check(registered ~= nil, 'the registered capability list is readable: ' .. tostring(reason) .. ' ' .. tostring(detail))
check(registered.count >= 150, 'the registry derives ' .. tostring(registered.count) .. ' capabilities (fewer than 150 means the derivation broke)')
check(registered.names.sql_exec == true and registered.names.remove_file == true,
  'known capabilities are in the derived list (sql_exec, remove_file)')
check(registered.names.delete_file == nil, 'host.delete_file - r4b - is NOT a registered capability')

-- ---------------------------------------------------------------- what is a call and what is prose
local clean = fixture('clean', table.concat({
  '-- host.delete_file is what r4b called; the host exposes remove_file',
  'local note = "host.delete_file is not a capability"',
  'host.sql_exec(\'UPDATE t SET x = 1\')',
  'local rows = host.sql_rows(\'SELECT 1\')',
  'print(note, rows)',
}, '\n') .. '\n')
local clean_scan = scan_fixture(clean)
local empty_allow = {entries = {}}
check(#clean_scan.findings == 2, 'the clean fixture\'s two real calls are found (' .. #clean_scan.findings .. ')')
local clean_names = {}
for _, finding in ipairs(clean_scan.findings) do clean_names[finding.name] = true end
check(clean_names.delete_file == nil, 'a comment and a string that NAME an unregistered capability are not calls')
check(#names.judge(clean_scan, empty_allow, registered, 'fixture') == 0, 'the clean fixture is refused for nothing')

local bracketed = fixture('bracketed', table.concat({
  '--[[ host.delete_file in a long comment ]]',
  'local text = [[ host.delete_file inside a long string ]]',
  'host.sleep(1)',
  'print(text)',
}, '\n') .. '\n')
local bracketed_scan = scan_fixture(bracketed)
check(#bracketed_scan.findings == 1 and bracketed_scan.findings[1].name == 'sleep',
  'a long comment and a long string are not calls either (' .. #bracketed_scan.findings .. ' findings)')

-- ---------------------------------------------------------------- r4b itself
local unknown = fixture('unknown', table.concat({
  '-- the sweep deletes one file, the way r4b did',
  'host.delete_file(path)',
}, '\n') .. '\n')
local unknown_scan, unknown_registered = scan_fixture(unknown)
check(#unknown_scan.findings == 1, 'one unknown access, one finding (' .. #unknown_scan.findings .. ')')
check(unknown_scan.findings[1].name == 'delete_file', 'the finding names delete_file')
check(unknown_scan.findings[1].line == 2, 'the finding carries the line of the call (got '
  .. tostring(unknown_scan.findings[1].line) .. ')')
local refused = names.judge(unknown_scan, empty_allow, unknown_registered, 'fixture')
check(#refused == 1, 'an unregistered name with no allow entry is one refusal (' .. #refused .. ')')
contains(refused[1], 'host_capability_name_unknown', 'the refusal token')
contains(refused[1], 'host.delete_file', 'the refusal names the call')
contains(refused[1], 'is not a registered capability', 'the refusal says what is wrong')
local misspelled = fixture('misspelled', 'host.remove_fil(path)\n')
local misspelled_scan, misspelled_registered = scan_fixture(misspelled)
local misspelled_refused = names.judge(misspelled_scan, empty_allow, misspelled_registered, 'fixture')
check(#misspelled_refused == 1, 'a near miss is one refusal')
contains(misspelled_refused[1], 'did you mean remove_file?', 'a near miss names the capability it probably meant')

-- A literal subscript is checked exactly like a field: `host["x"]` hides nothing.
local subscript = fixture('subscript', 'host["sql_exec"](\'SELECT 1\')\nhost["remove_fil"](\'x\')\n')
local subscript_scan, subscript_registered = scan_fixture(subscript)
check(#subscript_scan.findings == 2, 'both literal subscripts are findings (' .. #subscript_scan.findings .. ')')
check(subscript_scan.findings[2].name == 'remove_fil' and subscript_scan.findings[2].line == 2,
  'the second subscript is the unknown one, on line 2')
check(#names.judge(subscript_scan, empty_allow, subscript_registered, 'fixture') == 1,
  'only the unknown literal subscript is refused')

-- ---------------------------------------------------------------- what a text scan cannot resolve
local dynamic = fixture('dynamic', 'local method = \'sql_exec\'\nhost[method](\'SELECT 1\')\n')
local dynamic_scan, dynamic_registered = scan_fixture(dynamic)
check(#dynamic_scan.findings == 1 and dynamic_scan.findings[1].kind == 'dynamic',
  'host[expr] is a dynamic finding, not a pass')
local dynamic_refused = names.judge(dynamic_scan, empty_allow, dynamic_registered, 'fixture')
check(#dynamic_refused == 1, 'an unresolved dynamic access is one refusal')
contains(dynamic_refused[1], 'host_capability_dynamic_access', 'the dynamic refusal token')
local dynamic_allow, dynamic_allow_refusals = names.allow_from_text(
  dynamic_scan.findings[1].file .. ' host[] the name comes from this file\'s own literal list\n',
  'fixture', root)
check(#dynamic_allow_refusals == 0, 'a dynamic entry with a reason parses (' .. #dynamic_allow_refusals .. ')')
check(#names.judge(dynamic_scan, dynamic_allow, dynamic_registered, 'fixture') == 0,
  'a dynamic access allow-listed with a reason passes')

local shadow = fixture('shadow', 'local host = \'https://example.invalid\'\nprint(host)\n')
local shadow_scan, shadow_registered = scan_fixture(shadow)
check(#shadow_scan.findings == 1 and shadow_scan.findings[1].kind == 'shadow',
  'a file that rebinds `host` is a shadow finding')
contains(names.judge(shadow_scan, empty_allow, shadow_registered, 'fixture')[1],
  'host_capability_host_shadowed', 'the shadow refusal token')
local alias = fixture('alias', 'local host = host\nprint(host.sql_exec)\n')
local alias_scan = scan_fixture(alias)
check(#alias_scan.findings == 1 and alias_scan.findings[1].name == 'sql_exec',
  'local host = host is the capability table under another name, still checked')
check(#names.judge(alias_scan, empty_allow, registered, 'fixture') == 0, 'the alias fixture is refused for nothing')

-- ---------------------------------------------------------------- the allow-list is a record, not a silencer
local bad_path = unknown_scan.findings[1].file
local no_reason, no_reason_refusals = names.allow_from_text(bad_path .. ' delete_file because\n',
  'fixture', root)
check(#no_reason_refusals == 1, 'a short reason is one refusal')
contains(no_reason_refusals[1], 'host_capability_allow_reason_missing', 'the reason refusal token')
check(#no_reason.entries == 0, 'an entry without a reason is not an entry')
local unparsed, unparsed_refusals = names.allow_from_text(bad_path .. '\n', 'fixture', root)
check(#unparsed.entries == 0 and #unparsed_refusals == 1, 'a one-column line is refused')
contains(unparsed_refusals[1], 'host_capability_allow_entry_unparsed', 'the unparsed entry token')
local outside, outside_refusals = names.allow_from_text(
  'scripts/test-host-capability-names.lua delete_file the fixture is written from this row\n',
  'fixture', root)
check(#outside.entries == 0 and #outside_refusals == 1, 'an entry for a file outside the scanned tree is refused')
contains(outside_refusals[1], 'host_capability_allow_path_outside_tree', 'the outside-tree token')
local duplicate, duplicate_refusals = names.allow_from_text(
  bad_path .. ' delete_file the sweep is allowed to probe the old name\n'
  .. bad_path .. ' delete_file the sweep is allowed to probe the old name\n', 'fixture', root)
check(#duplicate.entries == 1 and #duplicate_refusals == 1, 'a duplicated entry is refused, the first kept')
contains(duplicate_refusals[1], 'host_capability_allow_duplicate', 'the duplicate token')
local good, good_refusals = names.allow_from_text(
  bad_path .. ' delete_file fixture: this row must be able to refuse an unregistered name\n',
  'fixture', root)
check(#good_refusals == 0 and #good.entries == 1, 'a well-formed entry parses')
check(#names.judge(unknown_scan, good, unknown_registered, 'fixture') == 0,
  'an allow entry with a reason suppresses its own finding')
local stale, stale_refusals = names.allow_from_text(
  clean_scan.files[1] .. ' delete_file fixture: nothing in that file calls it, so the entry is dead\n',
  'fixture', root)
check(#stale_refusals == 0, 'the stale entry itself parses')
local stale_judged = names.judge(clean_scan, stale, unknown_registered, 'fixture')
check(#stale_judged == 1, 'an entry that no longer names an access is one refusal')
contains(stale_judged[1], 'host_capability_allow_stale', 'the stale entry token')

-- ---------------------------------------------------------------- a derivation that cannot answer never passes
local short = names.registry_from_text('pub const REGISTRY: &[Capability] = &[\n'
  .. '    plain!("sql_exec", WritesFiles, crate::host::sql_exec, "one"),\n];\n', 'fixture')
check(short == nil, 'a registry with almost no entries is refused')
local _, short_reason = names.registry_from_text('pub const REGISTRY: &[Capability] = &[\n'
  .. '    plain!("sql_exec", WritesFiles, crate::host::sql_exec, "one"),\n];\n', 'fixture')
check(short_reason == 'host_capability_registry_too_short', 'the too-short token: ' .. tostring(short_reason))
local _, const_reason = names.registry_from_text('pub const REGISTRY: &[Capability] = &[\n'
  .. '    plain!(SQL_EXEC_NAME, WritesFiles, crate::host::sql_exec, "one"),\n];\n', 'fixture')
check(const_reason == 'host_capability_registry_entry_unparsed',
  'an entry whose name is not a literal is refused, not skipped: ' .. tostring(const_reason))
local _, missing_reason = names.registry_from_text('', 'fixture')
check(missing_reason == 'host_capability_registry_unreadable', 'an unreadable registry is refused')
local empty_dir = root .. '/empty'
check(host.write_file(empty_dir .. '/readme.txt', 'no lua here\n'), 'the empty fixture is writable')
local _, tree_reason = names.scan_tree(empty_dir, registered)
check(tree_reason == 'host_capability_tree_empty', 'a tree with no .lua file is refused, never green: ' .. tostring(tree_reason))
local _, list_reason = names.scan_tree(root .. '/does-not-exist', registered)
check(list_reason == 'host_capability_list_failed', 'a directory that cannot be read is refused: ' .. tostring(list_reason))

-- ---------------------------------------------------------------- the shipped tree, the real allow-list
local real_scan, real_reason, real_detail = names.scan_tree(names.TREE, registered)
check(real_scan ~= nil, 'the shipped tree is scannable: ' .. tostring(real_reason) .. ' ' .. tostring(real_detail))
check(#real_scan.files >= 150, names.TREE .. '/ holds ' .. #real_scan.files .. ' Lua files')
local allow_text, allow_why = host.read_file(names.ALLOW)
check(type(allow_text) == 'string', names.ALLOW .. ' is readable: ' .. tostring(allow_why))
local allow, allow_refusals = names.allow_from_text(allow_text, names.ALLOW)
for _, refusal in ipairs(allow_refusals) do print('REFUSED ' .. refusal) end
check(#allow_refusals == 0, 'every entry in ' .. names.ALLOW .. ' states a reason (' .. #allow_refusals .. ' refused)')
local judged = names.judge(real_scan, allow, registered, names.ALLOW)
for _, refusal in ipairs(judged) do print('REFUSED ' .. refusal) end
check(#judged == 0, 'every host.<name> in ' .. names.TREE .. '/ is registered or allow-listed with a reason ('
  .. #judged .. ' refused)')

local dynamic_count = 0
for _, finding in ipairs(real_scan.findings) do
  if finding.kind == 'dynamic' or finding.kind == 'shadow' then dynamic_count = dynamic_count + 1 end
end
print(json.encode({ok = true, checks = checks, capabilities = registered.count, files = #real_scan.files,
  accesses = #real_scan.findings, unresolved = dynamic_count, allow = #allow.entries, paid_calls = 0}))
