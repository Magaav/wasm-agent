-- A remote connector whose token wa-vault holds (C2b of mission mcp-creation-is-boring; mission
-- connector-token-via-vault item 1). HERMETIC: this row starts its own wa_vault.py (a temp WA_VAULT_DATA, free
-- loopback ports) and its own MCP stub, then runs itself again as a child `wa` pointed at that vault. The child
-- refuses any WASM_AGENT_VAULT_URL its parent did not start, and never opens the Rust vault directory.
--
-- What it pins (the node's side; the client's side is specified in the mission's REPORT.md):
--   1. M.validate takes vault_headers = {Header = entry} on http only, one header, an https (or loopback) upstream,
--      and never a header that is also an environment reference.
--   2. ruling 3: the vault is used over loopback, https or an address of this host only.
--   3. the words of C2-DESIGN section 5 and ruling 2, from the one owner mcp.reason.
--   4. creation without a stored token answers needs token and sends nothing; vault.set_mcp_token stores through
--      /login/mcp/<entry>, the row records the generation and set_at, and the routed request names the vault route,
--      the placeholder and that generation - and no value.
--   5. the token (a random canary made here) is found nowhere in the child's home: memory.db, request files,
--      operation logs, journals.
-- Run: WASM_AGENT_HOME=<scratch> GATE_ROOT=<scratch> WASM_AGENT_LUA_ROOT=$PWD WA_SCRIPT=scripts/test-mcp-http-vault.lua wa --db <scratch>/t.db
local json = dofile('lua/vendor/json.lua')
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason_refused = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason_refused then error('this test refuses to run (' .. reason_refused .. ')') end
local function q(text) return "'" .. tostring(text):gsub("'", "'\\''") .. "'" end
local function decode(raw) local ok, value = pcall(json.decode, tostring(raw or '')); return ok and value or nil end
local function sh(command, stdin, timeout)
  local answer = decode(host.exec(command, stdin or '', timeout or 60, json.encode({ tool = 'bash' }))) or {}
  return tonumber(answer.code) or 1, tostring(answer.stdout or ''), tostring(answer.stderr or '')
end

local MARK = host.getenv('WA_ROW_VAULT_MARK')
if not MARK or MARK == '' then
  -- ---------------------------------------------------------------- parent: start the vault, the stub, the child
  local root = host.getenv('WASM_AGENT_LUA_ROOT') or '.'
  local runtime = decode(host.runtime_info()) or {}
  local bin = host.getenv('FAST_BIN') or host.getenv('WA_FAST_BIN') or tostring(runtime.binary_path or '')
  if bin == '' then print('SKIP mcp-http-vault: no wa binary to run the child with'); return end
  local base = (os.getenv('GATE_ROOT') or os.getenv('TMPDIR')):gsub('/+$', '')
  local code, scratch = sh('mktemp -d ' .. q(base .. '/mcp-http-vault.XXXXXX'))
  scratch = scratch:gsub('%s+$', '')
  assert(code == 0 and scratch ~= '', 'a scratch directory for the vault and the stub')
  local mcp = dofile('lua/core/mcp.lua')
  assert(host.write_file(scratch .. '/stub/stub.js', table.concat({
    "const http=require('http'),fs=require('fs');const [port,logFile,expectFile]=process.argv.slice(2);",
    "http.createServer((req,res)=>{let body='';req.on('data',c=>body+=c);req.on('end',()=>{",
    " const expected=fs.existsSync(expectFile)?fs.readFileSync(expectFile,'utf8').trim():'';",
    " const auth=req.headers['authorization'];",
    " fs.appendFileSync(logFile,JSON.stringify({method:req.method,auth:auth===('Bearer '+expected)?'expected':(auth?'other':'none'),",
    "  placeholder:JSON.stringify(req.headers).includes('wa-vault-brokered'),generation:'x-wa-vault-generation' in req.headers})+'\\n');",
    " if(req.method==='DELETE'){res.writeHead(200);return res.end();}",
    " if(!expected||auth!=='Bearer '+expected){res.writeHead(401,{'content-type':'application/json'});return res.end('{\"error\":\"unauthorized\"}');}",
    " let m;try{m=JSON.parse(body)}catch{res.writeHead(400);return res.end()}",
    " if(m.id===undefined){res.writeHead(202);return res.end();}",
    " const send=r=>{res.writeHead(200,{'content-type':'application/json','mcp-session-id':'row-session'});res.end(JSON.stringify(Object.assign({jsonrpc:'2.0',id:m.id},r)))};",
    " if(m.method==='initialize')return send({result:{protocolVersion:m.params.protocolVersion,capabilities:{tools:{}},serverInfo:{name:'row',version:'1'}}});",
    " if(m.method==='tools/list')return send({result:{tools:[{name:'echo',description:'echo',inputSchema:{type:'object',properties:{text:{type:'string'}}}}]}});",
    " if(m.method==='tools/call')return send({result:{content:[{type:'text',text:'row:'+m.params.arguments.text}]}});",
    " send({error:{code:-32601,message:'no'}});});}).listen(+port,'127.0.0.1');",
  }, '\n')), 'the stub is written')
  local script = table.concat({
    'set -u', 'S=$1; ROOT=$2; BIN=$3; NODE=$4',
    [[port(){ python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'; }]],
    'VP=$(port); AP=$(port); SP=$(port)',
    'mkdir -p "$S/vault" "$S/child"',
    'env -i PATH="$PATH" HOME="$S/vault" WA_VAULT_ADMIN_TOKEN=row-admin-token-not-a-secret-0123456789 WA_VAULT_DATA="$S/vault" WA_VAULT_PROXY_PORT=$VP WA_VAULT_ADMIN_PORT=$AP'
      .. ' WA_VAULT_BIND=127.0.0.1 WA_VAULT_OPENCODE_BASE=http://127.0.0.1:9/unused PYTHONDONTWRITEBYTECODE=1 python3 "$ROOT/vault/wa_vault.py" >"$S/vault.log" 2>&1 & V=$!',
    '"$NODE" "$S/stub/stub.js" $SP "$S/stub/requests.log" "$S/stub/expected" >"$S/stub/out.log" 2>&1 & U=$!',
    [[trap 'kill $V $U 2>/dev/null; wait $V $U 2>/dev/null' EXIT]],
    'for i in $(seq 100); do kill -0 $V 2>/dev/null || { echo "the scratch vault exited: $(tail -2 "$S/vault.log")"; exit 1; }; (exec 3<>/dev/tcp/127.0.0.1/$VP) 2>/dev/null && (exec 3<>/dev/tcp/127.0.0.1/$SP) 2>/dev/null && break; sleep 0.1; done',
    'URL=http://127.0.0.1:$VP; printf %s "$URL" >"$S/vault-owner"',
    'env -i PATH="$PATH" WASM_AGENT_HOME="$S/child" GATE_ROOT="$S" TMPDIR="$S" WASM_AGENT_LUA_ROOT="$ROOT" WA_SCRIPT=scripts/test-mcp-http-vault.lua'
      .. ' WASM_AGENT_VAULT_URL="$URL" WA_ROW_VAULT_MARK="$S/vault-owner" WA_ROW_STUB_PORT=$SP WA_ROW_SCRATCH="$S" timeout 300 "$BIN" --db "$S/child/t.db" 2>&1',
  }, '\n')
  assert(host.write_file(scratch .. '/run.sh', script .. '\n'), 'the runner is written')
  local exit, out, err = sh('bash ' .. q(scratch .. '/run.sh') .. ' ' .. q(scratch) .. ' ' .. q(root) .. ' ' .. q(bin) .. ' ' .. q(mcp.node_program()), '', 400)
  io.write(out)
  if err ~= '' then io.write(err) end
  local passed = out:find('mcp-http-vault ok', 1, true) ~= nil
  sh('rm -rf ' .. q(scratch))
  if not passed then print('mcp-http-vault FAILED in its child (exit ' .. tostring(exit) .. ')'); os.exit(1) end
  return
end

-- ---------------------------------------------------------------- child: the vault is the row's own, or nothing runs
local VAULT = host.getenv('WASM_AGENT_VAULT_URL') or ''
local owned = (host.read_file(MARK) or ''):gsub('%s+$', '')
if VAULT == '' or owned ~= VAULT then
  error('this row refuses a vault it did not start: WASM_AGENT_VAULT_URL=' .. VAULT .. ' is not the one named in ' .. MARK)
end
local S = host.getenv('WA_ROW_SCRATCH')
local STUB = 'http://127.0.0.1:' .. tostring(host.getenv('WA_ROW_STUB_PORT')) .. '/mcp'

assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok)
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local mcp = dofile('lua/core/mcp.lua')
local vault = dofile('lua/core/vault.lua')
local checks, failed, pending = 0, 0, {}
local function check(ok, label) checks = checks + 1; if not ok then failed = failed + 1; print('FAIL ' .. label) end end
local function has(text, needle) return tostring(text or ''):find(needle, 1, true) ~= nil end
local function stub_requests()
  local list = {}
  for line in tostring(host.read_file(S .. '/stub/requests.log') or ''):gmatch('[^\n]+') do list[#list + 1] = decode(line) end
  return list
end

-- ---------------------------------------------------------------- 1. the definition
local good = { id = 'cloud', transport = 'http', url = STUB, vault_headers = { Authorization = 'row-entry' }, tools = { echo = 'write' } }
local function with(changes) local copy = {}; for k, v in pairs(good) do copy[k] = v end; for k, v in pairs(changes) do copy[k] = v end; return copy end
check(mcp.validate(good) == nil, 'an http connector may name a vault entry for a header: ' .. tostring(mcp.validate(good)))
check(mcp.validate(with({ url = 'https://cloud.example/mcp' })) == nil, 'an https upstream is accepted')
check(mcp.validate({ id = 's', transport = 'stdio', program = '/bin/true', args = {}, vault_headers = { Authorization = 'x' }, tools = {} }) == 'mcp_vault_headers_require_http', 'stdio does not take vault_headers')
check(mcp.validate(with({ url = 'http://cloud.example/mcp' })) == 'mcp_vault_headers_require_https', 'a token is bound to https only (loopback http for tests)')
check(mcp.validate(with({ headers = { Authorization = 'ROW_VAR' } })) == 'mcp_vault_header_also_in_headers', 'a header is the vault\'s or an env reference, never both')
check(mcp.validate(with({ vault_headers = { Authorization = 'a', ['X-Api-Key'] = 'b' } })) == 'mcp_vault_headers_take_one_header', 'one header per connector')
check(mcp.validate(with({ vault_headers = { Host = 'a' } })) == 'invalid_mcp_vault_headers', 'a framing header is refused')
check(mcp.validate(with({ vault_headers = { Authorization = 'bad entry' } })) == 'invalid_mcp_vault_headers', 'an entry name is a vault entry name')

-- ---------------------------------------------------------------- 2. ruling 3: where the vault may be
check(mcp.vault_base('http://127.0.0.1:8810/') == 'http://127.0.0.1:8810', 'a loopback vault is used')
check(mcp.vault_base('https://vault.example') == 'https://vault.example', 'an https vault is used')
local plain, why_plain = mcp.vault_base('http://203.0.113.9:8810')
check(plain == nil and why_plain == 'plain', 'a vault over plain http on the network is refused: ' .. tostring(why_plain))
check(select(2, mcp.vault_base(nil)) == 'unset', 'no vault is said as unset')
for address in pairs(mcp.own_addresses()) do
  if address ~= '127.0.0.1' then check(mcp.vault_base('http://' .. address .. ':8810') ~= nil, 'an address of this host is accepted: ' .. address); break end
end

-- ---------------------------------------------------------------- 3. the words (C2-DESIGN section 5, ruling 2)
local function reason_of(answer, extra)
  local row = { definition = good, probe = answer, enabled = false }
  for k, v in pairs(extra or {}) do row[k] = v end
  return mcp.reason(row) or {}
end
local words = {
  { { ok = false, error = 'mcp_vault_unset' }, 'vault down', { 'vault down', 'nothing was asked or sent' } },
  { { ok = false, error = 'mcp_vault_plain_http', cause = 'http://203.0.113.9:8810' }, 'vault refused', { 'the vault at http://203.0.113.9:8810 is reached over plain http on the network; a token is not sent there' } },
  { { ok = false, error = 'mcp_vault_token_missing', cause = 'never_stored' }, 'needs token', { 'needs token row-entry', 'nothing was sent to 127.0.0.1', '/mcp cloud login' } },
  { { ok = false, error = 'wa_vault:vault_credential_absent' }, 'needs token', { 'needs token row-entry', '/mcp cloud login' } },
  { { ok = false, error = 'wa_vault:vault_stale_generation', vault_set_at = 1765630000000 }, 'token changed', { 'token changed outside wa (', 'no call was sent', 'replace it: /mcp cloud login' } },
  { { ok = false, error = 'wa_vault:vault_no_route' }, 'vault too old', { 'vault too old for connector tokens' } },
  { { ok = false, error = 'mcp_http_401' }, 'token refused', { 'token refused: 127.0.0.1 answered 401 to row-entry', 'replace it: /mcp cloud login' } },
  { { ok = false, error = 'fetch failed', cause = 'ECONNREFUSED 127.0.0.1:8810' }, 'vault down', { 'did not answer (ECONNREFUSED' } },
  { { ok = false, error = 'mcp_http_428' }, 'client too old', { 'does not name the token generation' } },
}
for _, case in ipairs(words) do
  local got = reason_of(case[1])
  check(got.word == case[2], case[1].error .. ' is "' .. case[2] .. '": ' .. json.encode(got))
  for _, phrase in ipairs(case[3]) do check(has(got.why, phrase) or has(got.next, phrase), case[1].error .. ' says "' .. phrase .. '": ' .. json.encode(got)) end
end
local called = mcp.reason({ definition = good, enabled = true, probe = { ok = true, tools = {} }, last_call = { ok = false, error = 'wa_vault:vault_stale_generation' } }) or {}
check(called.word == 'token changed', 'a call refused for a changed token says so on the row too: ' .. json.encode(called))

-- ---------------------------------------------------------------- 4. creation, store, route
local ctx = { user_id = 'master', session_id = 'row-mcp-http-vault' }
local put = tools.dispatch(memory, 'mcp', { action = 'put', definition = good, expected_revision = mcp.inventory().revision }, 'master', ctx) or {}
check(put.ok == true and put.state_word == 'needs token' and has(put.reason, 'needs token row-entry'),
  'created with no stored token: needs token, named: ' .. json.encode(put):sub(1, 400))
check(#stub_requests() == 0, 'and nothing reached the upstream')
local before = mcp.vault_route(good)
check(before == nil, 'no route is planned before a token is stored')

local CANARY = 'rowcanary' .. host.uuid():gsub('-', '') .. host.uuid():gsub('-', '')
assert(host.write_file(S .. '/stub/expected', CANARY))
local stored, message = vault.set_mcp_token('row-entry', { value = CANARY, upstream = STUB, header = 'Authorization' })
check(type(stored) == 'table' and stored.generation == 1 and stored.upstream_host == STUB:match('^http://([^/]+)'),
  'the vault stores the entry through /login/mcp and answers presence only: ' .. json.encode(stored or { message = message }))
check(not has(json.encode(stored or {}), CANARY), 'and its answer has no value')
local recorded = mcp.record_vault_token('cloud', stored)
check(recorded.ok == true and recorded.generation == 1, 'the row records the generation the user stored: ' .. json.encode(recorded))
local entries = vault.mcp_entries()
check(type(entries) == 'table' and type(entries['row-entry']) == 'table' and entries['row-entry'].generation == 1, 'the vault lists the entry: ' .. json.encode(entries))

local routed, refusal = mcp.vault_route(good)
check(type(routed) == 'table' and routed.url == VAULT .. '/mcp/row-entry' and type(routed.vault) == 'table'
  and routed.vault.generation == '1' and routed.vault.placeholder == 'wa-vault-brokered' and routed.vault.header == 'Authorization'
  and routed.vault.generation_header == 'X-Wa-Vault-Generation' and routed.vault.upstream == STUB and routed.vault_headers == nil,
  'the request names the vault route, the placeholder and the generation: ' .. json.encode(routed or refusal))
check(not has(json.encode(routed or {}), CANARY), 'and carries no value')
local moved = mcp.vault_route(with({ url = 'http://127.0.0.1:9/other' }))
check(moved == nil, 'a url that changed after the store is never routed: the token does not follow a url')

-- ---------------------------------------------------------------- the probe, through whichever client this node has
local probe = tools.dispatch(memory, 'mcp', { action = 'probe', id = 'cloud', expected_revision = mcp.inventory().revision }, 'master', ctx) or {}
local upstream = stub_requests()
if probe.ok == true then
  check(#upstream > 0, 'the probe reached the upstream through the vault')
  for _, request in ipairs(upstream) do
    check(request.auth == 'expected' and not request.placeholder and not request.generation,
      'the upstream got the stored token, never the placeholder or the generation: ' .. json.encode(request))
  end
else
  pending[#pending + 1] = 'probe through the vault (the client does not speak the vault route yet: ' .. tostring(probe.state_word) .. ', ' .. tostring(probe.error) .. ')'
  check(#upstream == 0, 'a client that cannot speak the vault route sends nothing upstream: ' .. json.encode(upstream))
  check(probe.state_word ~= nil and probe.reason ~= nil, 'and the answer says why: ' .. json.encode(probe):sub(1, 300))
end

-- ---------------------------------------------------------------- 5. the canary is nowhere in this node's home
local code, hits = sh('grep -rlaF -f /dev/stdin ' .. q(host.paths().home) .. ' || true', CANARY .. '\n', 60)
check(code == 0 and hits:gsub('%s', '') == '', 'the token is found nowhere in the node\'s home: ' .. hits)
CANARY = nil

for _, item in ipairs(pending) do print('PENDING ' .. item) end
if failed > 0 then print(string.format('mcp-http-vault FAILED %d of %d checks', failed, checks)); os.exit(1) end
print(string.format('mcp-http-vault ok (%d checks, %d pending the client)', checks, #pending))
