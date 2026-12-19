-- A scratch wa-vault and an MCP stub for a row (mission connector-token-via-vault): the vault rows' one harness.
--
-- PARENT (no WA_ROW_VAULT_MARK): start vault/wa_vault.py (a temp WA_VAULT_DATA, free loopback ports, a throwaway admin
-- token) and a node MCP stub that answers only "Bearer <the file stub/expected>" and logs each request WITHOUT its
-- header values, then run the SAME row again as a child `wa` with a clean environment pointed at that vault, and stop
-- both. CHILD: answer the vault url, the scratch dir and the stub url - or refuse, when WASM_AGENT_VAULT_URL is not
-- the vault the parent started (a row never writes into a vault it did not start).
local M = {}
local json = dofile('lua/vendor/json.lua')
local function q(text) return "'" .. tostring(text):gsub("'", "'\\''") .. "'" end
local function decode(raw) local ok, value = pcall(json.decode, tostring(raw or '')); return ok and value or nil end
local function sh(command, stdin, timeout)
  local answer = decode(host.exec(command, stdin or '', timeout or 60, json.encode({ tool = 'bash' }))) or {}
  return tonumber(answer.code) or 1, tostring(answer.stdout or ''), tostring(answer.stderr or '')
end

M.sh = sh
M.decode = decode
M.q = q

function M.start(row)
  local MARK = host.getenv('WA_ROW_VAULT_MARK')
  if MARK and MARK ~= '' then return M.child(MARK) end
  -- ---------------------------------------------------------------- parent: start the vault, the stub, the child
  local root = host.getenv('WASM_AGENT_LUA_ROOT') or '.'
  local runtime = decode(host.runtime_info()) or {}
  local bin = host.getenv('FAST_BIN') or host.getenv('WA_FAST_BIN') or tostring(runtime.binary_path or '')
  if bin == '' then print('SKIP ' .. row .. ': no wa binary to run the child with'); os.exit(0) end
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
    'env -i PATH="$PATH" WASM_AGENT_HOME="$S/child" GATE_ROOT="$S" TMPDIR="$S" WASM_AGENT_LUA_ROOT="$ROOT" WA_SCRIPT=' .. row .. ''
      .. ' WASM_AGENT_VAULT_URL="$URL" WA_ROW_VAULT_MARK="$S/vault-owner" WA_ROW_STUB_PORT=$SP WA_ROW_SCRATCH="$S" timeout 300 "$BIN" --db "$S/child/t.db" 2>&1',
  }, '\n')
  assert(host.write_file(scratch .. '/run.sh', script .. '\n'), 'the runner is written')
  local exit, out, err = sh('bash ' .. q(scratch .. '/run.sh') .. ' ' .. q(scratch) .. ' ' .. q(root) .. ' ' .. q(bin) .. ' ' .. q(mcp.node_program()), '', 400)
  io.write(out)
  if err ~= '' then io.write(err) end
  local passed = exit == 0 and out:find(' ok (', 1, true) ~= nil
  sh('rm -rf ' .. q(scratch))
  if not passed then print(row .. ' FAILED in its child (exit ' .. tostring(exit) .. ')'); os.exit(1) end
  os.exit(0)
end

function M.child(MARK)
  local VAULT = host.getenv('WASM_AGENT_VAULT_URL') or ''
  local owned = (host.read_file(MARK) or ''):gsub('%s+$', '')
  if VAULT == '' or owned ~= VAULT then
    error('this row refuses a vault it did not start: WASM_AGENT_VAULT_URL=' .. VAULT .. ' is not the one named in ' .. MARK)
  end
  local S = host.getenv('WA_ROW_SCRATCH')
  return { vault = VAULT, scratch = S, stub = 'http://127.0.0.1:' .. tostring(host.getenv('WA_ROW_STUB_PORT')) .. '/mcp',
    requests = function()
      local list = {}
      for line in tostring(host.read_file(S .. '/stub/requests.log') or ''):gmatch('[^\n]+') do list[#list + 1] = decode(line) end
      return list
    end,
    expect = function(token) return host.write_file(S .. '/stub/expected', token) end,
    -- The files under `paths` that hold `canary`, one per line. host.exec takes no stdin (its second argument is the
    -- cwd), so the pattern is a file in this row's scratch root - outside every path a row greps - removed after.
    grep = function(canary, paths)
      local pattern = S .. '/canary.pattern'
      assert(host.write_file(pattern, canary .. '\n'), 'the canary pattern is written')
      local quoted = {}
      for _, path in ipairs(paths) do quoted[#quoted + 1] = q(path) end
      local _, hits = sh('grep -rlaF -f ' .. q(pattern) .. ' ' .. table.concat(quoted, ' ') .. ' 2>/dev/null; rm -f ' .. q(pattern), '', 60)
      return (hits:gsub('%s+$', ''))
    end }
end

return M
