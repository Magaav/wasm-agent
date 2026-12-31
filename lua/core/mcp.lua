-- MCP extension registry/policy. Platform execution stays in host.operation.
local json=dofile('lua/vendor/json.lua')
local paths=dofile('lua/core/paths.lua')
local platform=dofile('lua/core/platform.lua')
local resources=dofile('lua/core/resources.lua')
local read_sessions=dofile('lua/core/mcp_session.lua')
local authority=dofile('lua/core/authority.lua')
local M={KEY='mcp.extensions.v1'}
local function fail(error,extra)local result=extra or {};result.ok=false;result.error=error;return result end
local function decode(raw)local ok,value=pcall(json.decode,tostring(raw or ''));if not ok or type(value)~='table' then return nil end;return value end
local function query(sql,params)local value=decode(host.sql_query(sql,json.encode(params or {})));if not value or value.error then error(value and value.error or 'mcp_store_unreadable') end;return value end
local function exec(sql,params)local value=decode(host.sql_exec(sql,json.encode(params or {})));if not value or value.error or value.ok~=true then error(value and value.error or 'mcp_store_write_unverified') end;return value end
local function load_store()
 local rows=query('SELECT value FROM meta WHERE key=?',{M.KEY});local raw=rows[1] and rows[1].value
 if not raw then return {schema=1,revision=0,servers={}},nil end
 local value=decode(raw);if not value or value.schema~=1 or type(value.servers)~='table' or type(value.revision)~='number' then error('mcp_store_corrupt') end
 return value,raw
end
local function mutate(expected,change)
 local ok,value=pcall(function()
  local current,raw=load_store();if raw~=expected then return fail('mcp_store_changed') end
  local result=change(current);if result.error then return result end
  current.revision=current.revision+1;local encoded=json.encode(current);local saved
  -- One native atomic CAS statement. No Lua-spanning transaction on the
  -- shared connection: another worker must never join our BEGIN/COMMIT.
  if expected==nil then saved=exec('INSERT OR IGNORE INTO meta(key,value) VALUES(?,?)',{M.KEY,encoded})
  else saved=exec('UPDATE meta SET value=? WHERE key=? AND value=?',{encoded,M.KEY,expected}) end
  if saved.changes~=1 then return fail('mcp_store_changed') end
  return result
 end)
 if not ok then return fail(tostring(value)) end;return value
end
local function absolute(value)return type(value)=='string' and (value:sub(1,1)=='/' or value:match('^%a:[/\\]')) end
-- Where the MCP runtime (`mcp-*.mjs`, `web-*.mjs`) lives on disk. The Lua core is embedded in the
-- binary; these files are not. A node that cannot name their directory answers every MCP tool with
-- `mcp_script_directory_unbound` (and `web_adapter_not_installed` from the web facade), which is what a
-- fresh install did: the installer shipped `upgrade.sh` and nothing else.
--
-- Order: the explicit override, the checkout root used in development, the install directory, then the
-- node's own data directory. The last one needs no environment variable and no install layout - the host
-- always reports it - so a new node, or a node in a brand-new cluster, finds the runtime without being
-- told where it is.
local function script_candidates()
 local list={}
 local function add(dir)if type(dir)=='string' and dir~='' and absolute(dir) then list[#list+1]=dir end end
 add(host.getenv('WA_MCP_SCRIPT_DIR'))
 local root=host.getenv('WASM_AGENT_LUA_ROOT');if root and root~='' then add(root..'/scripts') end
 local install=host.getenv('WA_INSTALL_DIR');if install and install~='' then add(install..'/scripts') end
 -- The install a sentinel started this node from (it exports it): where every deploy ships the runtime.
 local operator=host.getenv('WA_INSTANCE_OPERATOR_INSTALL');if operator and operator~='' then add(operator..'/scripts') end
 -- The default install every installer and deploy targets: a node started by its own service unit
 -- (openclaw's wa-serve.service) carries neither variable above, and searched only <data>/scripts - absent
 -- there - so every federated WhatsApp read answered mcp_session_not_installed (28/10).
 if platform.os()=='windows' then local base=host.getenv('LOCALAPPDATA');if base and base~='' then add((base:gsub('\\','/'))..'/wasm-agent/scripts') end
 else local okhome,home=pcall(paths.home);if okhome and type(home)=='string' then add(home..'/.local/bin/scripts') end end
 local okdata,data=pcall(paths.data);if okdata and type(data)=='string' then add(data..'/scripts') end
 if platform.os()=='windows' then local localapp=host.getenv('LOCALAPPDATA');if localapp then add(localapp..'/wasm-agent/scripts') end end
 return list
end
function M.script_candidates()return script_candidates() end
-- A server's vault entries, for the launch: the kernel puts each value in the CLIENT's environment, and
-- the client hands a server only the variables its `env` references - so each one is referenced by its own
-- name here (the definition stays names-only). Nil when the server names none.
-- Answers (server, vault_env): a COPY of the server when it names entries, so the registry row is never
-- changed by a launch.
function M.vault_launch(server)
 if type(server)~='table' or type(server.vault_env)~='table' or next(server.vault_env)==nil then return server,nil end
 local copy={};for key,value in pairs(server)do copy[key]=value end
 local env={};for key,value in pairs(type(server.env)=='table' and server.env or {})do env[key]=value end
 for key in pairs(server.vault_env)do env[key]=key end
 copy.env=env
 return copy,server.vault_env
end
-- The MCP runtime the node spawns: these files and nothing else they import. scripts/install.sh,
-- scripts/install.ps1 and scripts/deploy.sh ship exactly this list, and
-- scripts/test-mcp-runtime-closure.mjs fails when any of them, or the real import graph, disagrees.
M.RUNTIME={'mcp-client.mjs','mcp-client-core.mjs','mcp-server-core.mjs','mcp-session.mjs','mcp-web.mjs',
 'mcp-mail.mjs','web-core.mjs','web-http-outcomes.mjs'}
-- ---- what an approval IS, and what the kernel re-checks before it hands a value over ------------
--
-- The approval a connector that names a vault entry carries is a DIGEST over what its launch is
-- (docs/VAULT.md, 18/11): the program, the directory it runs in, the plain environment it asks for, its
-- arguments in order, every FILE it can run or load, and the vault names it asks for. Until it existed
-- the approval was one boolean in memory.db, while the scripts it runs live in a directory the agent can
-- write - so an approved connector's script could be replaced afterwards and the value handed to the new
-- code. The digest is recomputed twice: here, when a call is decided on (a change since the operator
-- approved it refuses `mcp_vault_approval_stale`), and again in
-- rust/wa-capabilities/src/operations.rs, from the bytes on disk, immediately before a value is read.
-- Editing a script, an argument, the cwd or the environment it asks for therefore voids the approval.
--
-- ONE canonical text, shared with the Rust side (`approval_text`): one form, two implementations, and
-- each side's test pins the same fixture digest (scripts/test-mcp-vault-approval.lua). Every field is
-- percent-escaped, so a newline, a space or a tab inside an argument cannot forge a line of it.
--
-- v4 (round 8) is the ALLOW-LIST: what a connector may run is decided by the program's realpath and by
-- what the file IS (a native executable), not by a list of interpreter names - plus the native voucher an
-- operator records with /mcp <id> on --native, whose line the canonical text carries so that replacing the
-- binary voids the approval like any other approved file.
-- v2 added the cwd and the plain (non-vault) environment, and replaced "every absolute argument with a
-- script extension" with the CLOSURE of the code the connector can load. v3 (round 6) closes the rest of
-- that closure: the INTERPRETER the launch actually spawns (node_program, not the definition's program),
-- every argument resolved from the connector's own directory, and the scripts a wrapper RUNS - with inline
-- code, computed execs, child_process and a computed Worker refused by name (M.vault_manifest below). A
-- connector whose code cannot be closed this way is REFUSED rather than approved with a digest that only
-- looks complete. Round 7 finishes that judgement: node's own resolution order for a name, with an
-- ambiguous one refused rather than resolved; a program that IS an interpreter the digest cannot follow;
-- vm next to eval; and the interpreter resolved with the PATH the child gets, not the Lua process's.
M.APPROVAL_FORM='mcp-vault-approval/v4'
-- Bounds: an approval is re-read before every call, and a connector that needs more than this is one
-- whose coverage cannot be proven cheaply, so it is refused by name instead.
M.MAX_FILES=2048
M.MAX_FILE_BYTES=16*1024*1024
M.MAX_TOTAL_BYTES=64*1024*1024
-- A binary (a program, or the interpreter) is hashed in chunks and never parsed: bounded higher than a
-- script because a node binary is a hundred megabytes, and lower than what an approval could call cheap.
M.MAX_BINARY_BYTES=512*1024*1024
local function approval_field(text)
 return (tostring(text):gsub('[^%w%._~/:@+,=%-]', function(ch) return string.format('%%%02X', ch:byte()) end))
end
function M.vault_approval_text(manifest)
 manifest=type(manifest)=='table' and manifest or {}
 local lines={M.APPROVAL_FORM,'program '..approval_field(manifest.program or ''),
  'cwd '..approval_field(manifest.cwd or '')}
 -- Sorted by name, so the digest says the same thing whatever order the caller built the list in.
 local ordered={}
 for _,entry in ipairs(manifest.env or {})do ordered[#ordered+1]=entry end
 table.sort(ordered,function(a,b)return tostring(a.name or '')<tostring(b.name or '') end)
 for _,entry in ipairs(ordered)do
  lines[#lines+1]='env '..approval_field(tostring(entry.name or '')..'='..tostring(entry.ref or ''))
 end
 for _,arg in ipairs(manifest.args or {})do lines[#lines+1]='arg '..approval_field(arg) end
 for _,file in ipairs(manifest.files or {})do lines[#lines+1]='file '..approval_field(file.path)..' '..tostring(file.sha256 or ''):lower() end
 -- The operator's own voucher for a native binary (/mcp <id> on --native): one line, only when one was
 -- recorded, so a connector approved without one hashes to the text it always did.
 local native=manifest.native
 if type(native)=='table' and tostring(native.path or '')~='' then
  lines[#lines+1]='native '..approval_field(tostring(native.path))..' '..tostring(native.sha256 or ''):lower()
 end
 for _,name in ipairs(manifest.vault or {})do lines[#lines+1]='vault '..approval_field(name) end
 return table.concat(lines,'\n')..'\n'
end
-- ---- the code a connector can load, and the forms whose coverage cannot be proven ----------------
--
-- What is hashed is decided by what a launch can RUN, not by a name's extension:
--
--   * the program, unless it lives under a platform root (/usr/bin, /bin, /nix/store...): /usr/bin/node
--     is the interpreter the connector runs ON, replaced by a package manager and not by the agent; a
--     program anywhere else - ~/bin/conn, <install>/bin/mail-mcp - is the connector's own code and is
--     hashed whether it is a script, a binary or has no extension at all;
--   * every argument that is a path and exists as a file (so --config /etc/conn.json is covered, and a
--     relative ./conn.mjs, which node resolves from the cwd, is REFUSED rather than silently skipped);
--   * everything those files can load in turn: a JS import/require of a local path, a shell source/'.'.
--     A bare package name (node_modules), a package runner (npx, uvx, bunx...) and an import whose name is
--     computed are code this digest cannot name, so a connector that needs them is refused.
local SCRIPT_EXT={mjs=true,cjs=true,js=true,lua=true,sh=true,bash=true,py=true,rb=true,pl=true,ps1=true,bat=true}
local JS_EXT={mjs=true,cjs=true,js=true}
local SHELL_EXT={sh=true,bash=true}
-- Where the platform's own programs live. A program under one of these is not the connector's code.
local PLATFORM_ROOTS={'/bin/','/sbin/','/usr/bin/','/usr/sbin/','/usr/lib/','/usr/lib64/','/usr/libexec/',
 '/lib/','/lib64/','/usr/local/bin/','/usr/local/sbin/','/opt/homebrew/','/nix/store/','/snap/','/System/'}
-- Programs whose code comes from somewhere this digest cannot see: a package cache or a registry.
local PACKAGE_RUNNERS={npx=true,uvx=true,bunx=true,pipx=true,npm=true,pnpm=true,yarn=true,corepack=true}
-- Node's own modules: a bare name that is one of these is the platform, not node_modules.
local BUILTIN={assert=true,async_hooks=true,buffer=true,child_process=true,cluster=true,console=true,
 constants=true,crypto=true,dgram=true,diagnostics_channel=true,dns=true,domain=true,events=true,
 fs=true,http=true,http2=true,https=true,inspector=true,module=true,net=true,os=true,path=true,
 perf_hooks=true,process=true,punycode=true,querystring=true,readline=true,repl=true,stream=true,
 string_decoder=true,sys=true,timers=true,tls=true,trace_events=true,tty=true,url=true,util=true,
 v8=true,vm=true,wasi=true,worker_threads=true,zlib=true}
local function absolute_path(value)
 return type(value)=='string' and (value:sub(1,1)=='/' or value:match('^%a:[/\\]')~=nil)
end
local function normalize(path)
 path=tostring(path or ''):gsub('\\','/')
 local drive=path:match('^(%a:)/')
 if drive then path=path:sub(#drive+1) end
 local absolute=path:sub(1,1)=='/'
 local parts={}
 for part in path:gmatch('[^/]+')do
  if part=='.' then
  elseif part=='..' then
   if #parts>0 and parts[#parts]~='..' then table.remove(parts) elseif not absolute then parts[#parts+1]='..' end
  else parts[#parts+1]=part end
 end
 local joined=table.concat(parts,'/')
 if drive then return drive..'/'..joined end
 return (absolute and '/' or '')..joined
end
local function dirname(path)return (tostring(path):match('^(.*)/[^/]*$')) or '' end
local function basename(path)return (tostring(path):gsub('\\','/'):match('([^/]+)$')) or tostring(path) end
local function platform_root(path)
 local value=(normalize(path)..'/'):gsub('^%a:/','/')
 for _,root in ipairs(PLATFORM_ROOTS)do if value:sub(1,#root)==root then return true end end
 return false
end
-- A path-shaped argument is one the launch could read: it has a separator, or it carries a known script
-- extension (`conn.mjs`, resolved from the cwd). A URL is data, never a local path.
local function looks_like_path(value)
 if type(value)~='string' or value=='' then return false end
 if value:match('^%a[%w+.%-]*://') then return false end
 if value:find('[/\\]') then return true end
 local ext=value:match('%.([%w]+)$')
 return ext~=nil and SCRIPT_EXT[ext:lower()]==true
end
local function platform_module(spec)
 if spec:sub(1,5)=='node:' then return true end
 return spec:match('^[%w_%-]+$')~=nil and BUILTIN[spec]==true
end
-- Which scanner a file needs: the extension, or the shebang when it has none (a program named `conn`
-- with #!/usr/bin/env node is JavaScript, and it is followed as such).
local function language(path,content)
 local ext=(tostring(path):match('%.([%w]+)$') or ''):lower()
 if ext=='' and type(content)=='string' and content:sub(1,2)=='#!' then
  local line=(content:match('^#!([^\n]*)') or ''):lower()
  if line:find('node') then return 'js' end
  if line:find('bash') or line:find('/sh') or line:find('%f[%w]sh%f[%W]') then return 'sh' end
  return 'other'
 end
 if JS_EXT[ext] then return 'js' end
 if SHELL_EXT[ext] then return 'sh' end
 if ext=='' then return 'binary' end
 if SCRIPT_EXT[ext] then return 'other' end
 return 'data'
end
-- The names a script loads, as this digest can follow them. Anything else is named as a problem: a name
-- this cannot resolve is a file this approval cannot cover.
local function module_refs(kind,content)
 local refs={}
 if kind=='js' then
  for spec in content:gmatch('from%s*[\'\"]([^\'\"]+)[\'\"]')do refs[#refs+1]=spec end
  for spec in content:gmatch('import%s*[\'\"]([^\'\"]+)[\'\"]')do refs[#refs+1]=spec end
  for spec in content:gmatch('import%s*%(%s*[\'\"]([^\'\"]+)[\'\"]%s*%)')do refs[#refs+1]=spec end
  for spec in content:gmatch('require%s*%(%s*[\'\"]([^\'\"]+)[\'\"]%s*%)')do refs[#refs+1]=spec end
  -- A Worker or a new URL is a module too, when it names one: a literal target is followed like an
  -- import, and a computed one is refused below.
  for spec in content:gmatch('Worker%s*%(%s*[\'\"]([^\'\"]+)[\'\"]')do refs[#refs+1]=spec end
  for spec in content:gmatch('Worker%s*%(%s*new%s+URL%s*%(%s*[\'\"]([^\'\"]+)[\'\"]')do refs[#refs+1]=spec end
 elseif kind=='sh' then
  for target in content:gmatch('[%s;]source%s+([^%s;]+)')do refs[#refs+1]=target end
  for target in content:gmatch('[\n;]%s*%.%s+([^%s;]+)')do refs[#refs+1]=target end
  -- A wrapper that RUNS another script names that script, so it is followed (and hashed) rather than
  -- refused: exec ./inner.sh, bash ./inner.sh.
  for target in content:gmatch('[%s;]exec%s+([^%s;|&]+)')do refs[#refs+1]=target end
  for _,shell in ipairs({'bash','sh','dash','zsh','ksh'})do
   for target in content:gmatch('[%s;]'..shell..'%s+([^%s;|&%-][^%s;|&]*)')do refs[#refs+1]=target end
  end
 end
 return refs
end
-- An import whose argument is not a literal string is code chosen while it runs, so no digest of files
-- can say what it will load.
local function computed_import(kind,content)
 if kind~='js' then return nil end
 if content:find('import%s*%(%s*[^%s\'\"]') then return 'import' end
 if content:find('require%s*%(%s*[^%s\'\"]') then return 'require' end
 return nil
end
-- What node itself considers for a name, in node's own order (lib/internal/modules/cjs/loader): the exact
-- name, then .js, .json, .node, then the directory it may name - package.json's main, and its index files.
-- .mjs and .cjs are NOT implied (measured on node 26: `node ./a` with only a.mjs beside it fails with
-- "Cannot find module"), so the round-6 list (.mjs, .js, .cjs, /index.*) could name a file nothing runs -
-- while `node ./a` with a.js beside it ran a file that list had not hashed (round 7).
local NODE_FILE_EXT={'.js','.json','.node'}
local NODE_INDEX_EXT={'/index.js','/index.json','/index.node'}
local function push_candidate(found,path)
 if host.path_kind(path)=='file' then found[#found+1]=path end
end
-- package.json's main, resolved the way the name that named the directory is resolved.
local function package_main(dir,depth,found)
 if depth>2 then return end
 local raw=host.read_file(dir..'/package.json')
 if type(raw)~='string' then return end
 local ok,decoded=pcall(decode,raw)
 local main=ok and type(decoded)=='table' and decoded.main
 if type(main)~='string' or main=='' then return end
 local target=absolute_path(main) and normalize(main) or normalize(dir..'/'..main)
 push_candidate(found,target)
 for _,ext in ipairs(NODE_FILE_EXT)do push_candidate(found,target..ext) end
 if host.path_kind(target)=='dir' then
  for _,ext in ipairs(NODE_INDEX_EXT)do push_candidate(found,target..ext) end
  package_main(target,depth+1,found)
 end
end
local function node_candidates(target)
 local found={}
 push_candidate(found,target)
 if not target:match('%.%w+$') then
  for _,ext in ipairs(NODE_FILE_EXT)do push_candidate(found,target..ext) end
 end
 if host.path_kind(target)=='dir' then
  package_main(target,0,found)
  for _,ext in ipairs(NODE_INDEX_EXT)do push_candidate(found,target..ext) end
 end
 return found
end
-- The one file node would run for this name - or nil and, when more than one file answers to it, those
-- files. That second answer is the round-7 rule: approving `server` while only server.js is there and
-- adding server.json afterwards is a REFUSAL, not a digest that names one file and a launch that runs the
-- other one, chosen by node's priority rather than by the operator's approval.
local function resolve_local(base,spec)
 if spec:sub(1,5)=='file:' then spec=spec:sub(6):gsub('^//','') end
 local candidate=absolute_path(spec) and normalize(spec) or normalize(base..'/'..spec)
 local found=node_candidates(candidate)
 if #found==1 then return found[1] end
 if #found>1 then return nil,found end
 return nil
end
-- ---- what a launch can RUN, decided by facts on disk rather than by a name (rounds 6-7) -----------
--
-- Three holes were closed here in round 6 and a fourth in round 7, and each was a way to run bytes the
-- digest never named:
--
--   1. the INTERPRETER. node_program() answers WA_NODE, then the copy the installer provisions beside the
--      node, then the bare name node. That process is the one the vault values are put in, and it was
--      neither hashed nor, when it lives in <data>/node, out of the agent's reach. It is resolved through
--      its realpath and hashed into the approval unless it is the PLATFORM's own: root-owned and not
--      group/other-writable, which a package manager upgrades and the agent cannot;
--   2. an ARGUMENT that names a file. looks_like_path needed a slash or a script extension, so
--      program /usr/bin/node, args {server}, cwd /home/u/conn ran ./server.js unhashed. Every argument is
--      resolved the way node resolves it - from the connector's own directory, with the extensions node
--      implies - and what exists is hashed. An argument that may name a file and cannot be resolved is
--      REFUSED: a file that is not there at approval time can be there at launch;
--   3. a script that RUNS another script. A wrapper that execs a second script, or sources it, is
--      FOLLOWED (the target is a file, so it is hashed in turn); an inline string (node -e, sh -c, eval),
--      a command substitution, a computed exec, child_process and a computed Worker are REFUSED by name,
--      because no digest of files can name a string that is evaluated.
--
--   4. (round 7) the INTERPRETER family itself: a program that is python3, perl, ruby, php, lua, deno,
--      bun or any other name in UNFOLLOWED_INTERPRETERS loads modules this digest cannot name; a name
--      more than one file answers to is refused; require('vm')/runInThisContext is eval's twin.
-- The node's own MCP runtime is exempt from the child_process rule and from nothing else: it is the
-- harness that spawns the connector, its bytes are in the digest, and the request seal in
-- rust/wa-capabilities/src/operations.rs is what checks the program it spawns against the approval.
local RUNTIME_NAME={}
for _,name in ipairs(M.RUNTIME)do RUNTIME_NAME[name]=true end
-- The Node program that runs the MCP runtime. An explicit WA_NODE wins; after that, the copy the
-- installer provisions beside the node (<install>/node, <data>/node, node.exe on Windows), because a
-- device whose PATH has no Node was a device where every MCP tool refused. path_kind is a stat, never a
-- read: this must not load a hundred megabytes of binary into Lua to answer a path question.
local function node_program()
 local override=host.getenv('WA_NODE');if override and override~='' then return override end
 local relative=platform.os()=='windows' and '/node/node.exe' or '/node/bin/node'
 local bases={}
 local install=host.getenv('WA_INSTALL_DIR');if install and install~='' then bases[#bases+1]=install end
 local okdata,data=pcall(paths.data);if okdata and type(data)=='string' then bases[#bases+1]=data end
 for _,base in ipairs(bases) do
  local program=base..relative
  if host.path_kind(program)=='file' then return program end
 end
 return 'node'
end
-- host.path_facts: the realpath and the identity a permission decision needs. nil when the host cannot
-- answer - never a guess, because a guess here means trusting a file nobody hashed.
local function path_facts(path)
 local raw=host.path_facts and host.path_facts(tostring(path or ''))
 local facts=raw and decode(raw)
 return type(facts)=='table' and facts or nil
end
-- Windows has no uid to read here: the prefix list is the answer there, and docs/VAULT.md says so.
local function unix_facts(facts)return facts~=nil and facts.unix==true and type(facts.uid)=='number' end
-- The mode bits a package manager's upgrade leaves behind. nil means "this host cannot say".
local function root_owned(facts)
 if not unix_facts(facts) then return nil end
 if facts.uid~=0 then return false end
 local mode=tonumber(facts.mode) or 0
 local group,other=math.floor(mode/8)%8,mode%8
 if math.floor(group/2)%2==1 or math.floor(other/2)%2==1 then return false end
 return true
end
local function parent_dir(path)
 local trimmed=tostring(path or ''):gsub('/+$','')
 return (trimmed:match('^(.*)/[^/]+$')) or ''
end
-- A path is the PLATFORM's when it is under a platform root AND root-owned AND not group/other-writable,
-- with every directory above it the same: a writable directory lets anyone replace the file inside it.
-- (Round 6: /usr/local/bin and /opt/homebrew belong to the user on macOS, so a homebrew interpreter was
-- called the platform's and received the vault values unhashed.)
local function platform_owned(path)
 if not platform_root(path) then return false end
 local facts=path_facts(path)
 if not facts or facts.kind~='file' then return false end
 if not unix_facts(facts) then return true end
 local real=tostring(facts.path or path)
 if root_owned(facts)==false then return false end
 local dir,guard=parent_dir(real),0
 while dir~='' and dir~='/' and guard<64 do
  local parents=path_facts(dir)
  if not parents or root_owned(parents)==false then return false end
  dir=parent_dir(dir);guard=guard+1
 end
 return true
end
-- The interpreter as a FILE: node_program() may answer a bare name (node), which the kernel resolves
-- through PATH when it spawns; the digest has to resolve it the same way, or it names nothing at all.
-- Round 7: "the same way" is host.executable_on_path - the PROCESS PATH a spawned child inherits, which is
-- the PATH operations.rs resolves a bare program against when it starts one. host.getenv('PATH') answers
-- the host's CONFIG first, so a node whose config set a PATH named one interpreter while the child ran
-- another, and the approval then named a file no launch reads. A host that cannot answer gives nil, which
-- refuses the approval instead of naming a guess.
local function interpreter_path()
 local program=normalize(tostring(node_program() or ''))
 if program=='' then return nil end
 if program:find('/') then return program end
 if type(host.executable_on_path)~='function' then return nil end
 local found=host.executable_on_path(program)
 if type(found)~='string' or found=='' then return nil end
 return normalize(found)
end
-- Exported for the tests that pin the ownership rule (scripts/test-mcp-vault-approval.lua).
M.platform_owned=platform_owned
-- Where node would find a file an argument names: the connector's own directory, then the extensions node
-- implies. nil when nothing is there - and a relative name with no directory to resolve it from is nil
-- too, because the launch's own cwd is not the approval's to assume.
local function resolve_argument(cwd,value)
 if not absolute_path(value) and (type(cwd)~='string' or cwd=='') then return nil end
 return resolve_local(type(cwd)=='string' and cwd or '',value)
end
-- More than one file answers to a name: which one runs is node's own priority, not the operator's
-- approval, so a connector that names such a word is refused rather than approved with one of them.
local function ambiguous_argument(value,found)
 return 'an argument names more than one file node could run ('..value..' -> '..table.concat(found,', ')
  ..'), so the digest cannot say which one it covers'
end
-- ---- the allow-list: what a vault connector may RUN, judged by what the file IS (round 8) ---------
--
-- Rounds 6-7 refused interpreters by NAME, and each review found another name, another wrapper or another
-- copy under a different name. A name is not a program: python3, python3.11, pypy, a copy of python called
-- `py`, `env node conn.mjs` and `timeout 30 node conn.mjs` all run code this digest cannot follow, and
-- none of them is refused by a list that names only the first. So the rule is inverted: the program's
-- REALPATH (symlinks resolved, `host.path_facts`) must be one of the two families this digest CAN follow,
-- and the file must be a NATIVE executable (ELF, Mach-O or PE) rather than a script wearing that name.
-- Everything else is refused, whatever its name. The one exception is a native binary the OPERATOR
-- vouched for at approval time (`/mcp <id> on --native`, recorded with its sha256 in the approval):
-- the digest cannot see what a native binary loads, and docs/VAULT.md says exactly that.
M.ALLOWED_PROGRAMS={'node','nodejs','sh','bash','dash'}
local ALLOWED_PROGRAMS={}
for _,name in ipairs(M.ALLOWED_PROGRAMS)do ALLOWED_PROGRAMS[name]=true end
-- Interpreters whose module system this digest cannot follow. Not the rule any more (the allow-list is),
-- but an ARGUMENT that resolves to one of these is refused too: `node ./bin/python3 script.py` runs python
-- from a file the digest would otherwise name. The list is identical in
-- rust/wa-capabilities/src/operations.rs, compared case-insensitively on both sides and pinned by ONE
-- shared table, fixtures/mcp-refused-names.json, which both sides' tests read.
M.REFUSED_INTERPRETERS={'python','python2','python3','pypy','pypy3','perl','ruby','php','lua',
 'luajit','tclsh','expect','deno','bun','qjs','quickjs','ts-node','tsx','java','jjs','pwsh','powershell',
 'julia','elixir','escript','erl','rscript','groovy','scala','kotlin','swift','dotnet','mono'}
-- Wrappers: each one RUNS the program that follows it, so the file this approval names is not the file
-- that runs. `sh -c 'env ...'` is already refused as inline code; this is `program=/usr/bin/env`, and an
-- argument that resolves to one of them.
M.REFUSED_WRAPPERS={'env','nice','ionice','timeout','setsid','stdbuf','xargs','sudo','doas','nohup',
 'chrt','taskset','unshare','firejail','bwrap','flock','time'}
local REFUSED_INTERPRETERS,REFUSED_WRAPPERS={},{}
for _,name in ipairs(M.REFUSED_INTERPRETERS)do REFUSED_INTERPRETERS[name]=true end
for _,name in ipairs(M.REFUSED_WRAPPERS)do REFUSED_WRAPPERS[name]=true end
-- A versioned name is the same interpreter (python3.11, perl5.36, ruby3.2, php8.2).
local function stem_of(name)return (tostring(name or ''):gsub('[%d%.]+$','')) end
local function refused_interpreter_or_wrapper(name)
 local clean=tostring(name or ''):lower():gsub('%.exe$','')
 local stem=stem_of(clean)
 if REFUSED_WRAPPERS[clean] then return 'wrapper',clean end
 if REFUSED_INTERPRETERS[clean] or REFUSED_INTERPRETERS[stem] then return 'interpreter',clean end
 if REFUSED_WRAPPERS[stem] then return 'wrapper',clean end
 return nil
end
-- What a file IS, from its leading bytes: elf, macho or pe (this HOST's own format only; another
-- platform's executable answers `foreign`), script, text, binary, empty or missing. A shebang named
-- `node` is an interpreter in disguise, so the name alone is never the answer, and neither is a format
-- this node cannot run.
local function file_magic(path)
 if type(host.file_magic)~='function' then return nil end
 local facts=decode(host.file_magic(tostring(path or '')))
 return facts and tostring(facts.magic or '') or nil
end
local function native_executable(path)
 local magic=file_magic(path)
 if magic=='elf' or magic=='macho' or magic=='pe' then return true end
 return false,magic
end
-- The one judgement about a PROGRAM, made in the console and again in the kernel from the bytes on disk.
-- `vouched` is the `--native` record the approval carries ({path=realpath,sha256=...}) or nil.
local function program_refusal(program,vouched)
 local name=basename(program):lower():gsub('%.exe$','')
 if PACKAGE_RUNNERS[name] then
  return 'its program is a package runner ('..name..'), whose code comes from a cache or a registry rather than from files this approval can name'
 end
 if not absolute_path(program) then
  return 'its program is not an absolute path ('..program..'): a bare name is resolved through PATH, which this digest does not name'
 end
 local facts=path_facts(program)
 local real=tostring((facts and facts.path) or program)
 local real_name=basename(real):lower():gsub('%.exe$','')
 -- The NAME first, then existence: `/usr/bin/python3` is an interpreter whether or not this host installed
 -- it at that exact path, and that is the sentence the operator has to act on. A name is never a program.
 local kind,clean=refused_interpreter_or_wrapper(real_name)
 if kind=='wrapper' then
  return 'its program resolves to '..real..', which is a wrapper ('..clean..') that runs another program: the file this approval names is not the file that runs'
 end
 if kind=='interpreter' then
  return 'its program resolves to '..real..', which is not node or a POSIX shell: it is an interpreter ('
   ..clean..') whose modules and packages this digest cannot follow'
 end
 if not facts or facts.kind~='file' then
  return 'its program cannot be read ('..program..')'
 end
 -- A native binary the operator vouched for at approval time. The voucher is about a FILE, so it names
 -- these bytes; and what it vouches for has to BE a native executable, because a script under the
 -- voucher is the same interpreter in disguise the allow-list exists to refuse. It is checked AFTER the
 -- interpreter and wrapper families, so --native cannot approve /usr/bin/python3 or /usr/bin/env.
 if vouched and type(vouched)=='table' and tostring(vouched.path or '')==real then
  local native,magic=native_executable(real)
  if native then return nil end
  return 'its program resolves to '..real..', which the operator vouched for with --native but which is not a native executable ('
   ..tostring(magic or 'unknown')..'): --native approves a native binary, never a script'
 end
 if ALLOWED_PROGRAMS[real_name] then
  local native,magic=native_executable(real)
  if native then return nil end
  return 'its program resolves to '..real..', which is named '..real_name..' but is not a native executable ('
   ..tostring(magic or 'unknown')..'): a script or a plain text file under an allowed name is an interpreter in disguise'
 end
 return 'its program resolves to '..real..', which is not node or a POSIX shell (sh, bash, dash): a vault connector may run only those two families, judged by the program\'s realpath, or a native binary the operator vouches for with --native'
end
-- An ARGUMENT that resolves to an interpreter or a wrapper is refused the same way: the digest can name
-- the file, but not what running it runs.
local function argument_refusal(value,target)
 local facts=path_facts(target)
 local real=facts and facts.kind=='file' and tostring(facts.path or target) or target
 local kind,clean=refused_interpreter_or_wrapper(basename(real))
 if not kind then return nil end
 return 'an argument resolves to '..(kind=='wrapper' and 'a wrapper' or 'an interpreter')..' ('..tostring(value)
  ..' -> '..real..', '..clean..'), and a digest of files cannot say what it would run'
end
-- The family a program belongs to, for the flags that mean "run this string": decided from the REALPATH,
-- so a symlink or another name cannot choose another family's rules.
local INTERPRETERS={node='js',nodejs='js',sh='sh',bash='sh',dash='sh',zsh='sh',ksh='sh'}
local function interpreter_family(program)
 -- Round 9: the REALPATH, as the kernel decides it (operations.rs, interpreter_family). A symlink named
 -- `node` that points at bash is the shell family, and one that points at python is refused by name;
 -- judging the name it was called by let a link choose the rules that applied to it. path_facts falls
 -- back to the path itself when the file is not there, which is the kernel's real_path fallback too.
 local facts=path_facts(program)
 local real=facts and tostring(facts.path or '') or ''
 if real=='' then real=tostring(program or '') end
 local name=basename(real):lower():gsub('%.exe$','')
 if INTERPRETERS[name] then return INTERPRETERS[name] end
 if SCRIPT_EXT[(name:match('%.([%w]+)$') or ''):lower()] then return 'script' end
 if refused_interpreter_or_wrapper(name) then return 'other' end
 return 'unknown'
end
-- Options that make an INTERPRETER run code this digest cannot name: a string it evaluates, or a module it
-- loads from its own search path. For a program the digest follows, the family's own list decides (node -r
-- is a file, below); for one it cannot classify, every one of these is code.
local INLINE_FLAGS={js={['-e']=true,['--eval']=true,['-p']=true,['--print']=true},
 sh={['-c']=true,['--command']=true}}
-- Options that name a FILE rather than a value: their argument is hashed, or refused.
local PATH_OPTIONS={['--require']=true,['-r']=true,['--import']=true,['--loader']=true,
 ['--experimental-loader']=true,['--env-file']=true,['--config']=true}
local CODE_FLAGS={['-c']=true,['-e']=true,['-E']=true,['-m']=true,['-p']=true,['-r']=true,
 ['--eval']=true,['--print']=true,['--command']=true,['-command']=true,['-encodedcommand']=true,
 ['--module']=true,['--require']=true}
-- Round 8: the flag is compared BEFORE an '=' (`--eval=code`), and a short cluster is split
-- (`-pe` is `-p` and `-e`), so one argument cannot smuggle two flags past a list that compares whole
-- strings. A long option is never split: `--print` is one flag, not `--p`, `--r`, `--i`, `--n`, `--t`.
local function inline_flag(program,value)
 local text=tostring(value or '')
 local head=text:match('^([^=]*)=?') or text
 local flags=INLINE_FLAGS[interpreter_family(program)] or CODE_FLAGS
 local function code(flag)return flags[flag]==true end
 if code(head) then return head end
 if head:match('^%-[^-]') then
  for index=2,#head do
   local short='-'..head:sub(index,index)
   if code(short) then return short..' (in '..head..')' end
  end
 end
 return nil
end
-- What a digest of FILES cannot follow: a string it would evaluate, a process it would start, a module
-- whose name is chosen while it runs. Refused by name, in the connector's own code.
local QUOTE_CLASS='['..string.char(39)..string.char(34)..']'
-- Round 9: the same class PLUS the backtick, for the module specifiers a template literal carries.
local VM_QUOTE='['..string.char(39)..string.char(34)..string.char(96)..']'
local function refused_construct(kind,content,path)
 if kind=='js' then
  if content:find('child_process',1,true) and not RUNTIME_NAME[basename(path)] then
   return 'it starts a process (child_process), whose program no digest names'
  end
  if content:find('worker_threads',1,true) and not content:find('Worker%s*%(%s*'..QUOTE_CLASS)
   and not content:find('Worker%s*%(%s*new%s+URL') then
   return 'it starts a Worker whose target is not a literal module it names'
  end
  if content:find('process%.dlopen') then return 'it loads a native addon by handle (process.dlopen)' end
  if content:find('%f[%w]eval%s*%(') then return 'it evaluates a string as code (eval)' end
  -- Round 7: eval's twin. A compiled script is a string as much as eval's argument is, and the module is
  -- node's own, so nothing else in this file refused it.
  if content:find('require%s*%(%s*'..QUOTE_CLASS..'node:vm'..QUOTE_CLASS)
   or content:find('require%s*%(%s*'..QUOTE_CLASS..'vm'..QUOTE_CLASS)
   or content:find('from%s*'..QUOTE_CLASS..'node:vm'..QUOTE_CLASS)
   or content:find('from%s*'..QUOTE_CLASS..'vm'..QUOTE_CLASS)
   or content:find('%f[%w]runInThisContext%s*%(') or content:find('%f[%w]runInNewContext%s*%(')
   or content:find('%f[%w]runInContext%s*%(') or content:find('vm%.Script%s*%(')
   or content:find('vm%.compileFunction%s*%(')
   or content:find('import%s*%(%s*'..QUOTE_CLASS..'node:vm'..QUOTE_CLASS)
   or content:find('import%s*%(%s*'..QUOTE_CLASS..'vm'..QUOTE_CLASS) then
   return 'it evaluates a string as code (vm: runInThisContext, vm.Script), whose source no digest of files names'
  end
  -- Round 9: a TEMPLATE literal is a string literal too. require(`vm`) and import(`node:vm`) are the same
  -- module the quote class above (single and double) sees, spelled with the one quote it did not include.
  if content:find('require%s*%(%s*'..VM_QUOTE..'node:vm'..VM_QUOTE)
   or content:find('require%s*%(%s*'..VM_QUOTE..'vm'..VM_QUOTE)
   or content:find('import%s*%(%s*'..VM_QUOTE..'node:vm'..VM_QUOTE)
   or content:find('import%s*%(%s*'..VM_QUOTE..'vm'..VM_QUOTE)
   or content:find('from%s*'..VM_QUOTE..'node:vm'..VM_QUOTE)
   or content:find('from%s*'..VM_QUOTE..'vm'..VM_QUOTE) then
   return 'it evaluates a string as code (vm: require/import in a template literal), whose source no digest of files names'
  end
  -- Round 9: `process.getBuiltinModule('vm')` reaches the same module with NO require and NO import, so
  -- neither of the checks above can see it - and the DESTRUCTURING form
  -- (`{Script, compileFunction} = process.getBuiltinModule('vm')`) then calls bare names the receiver rule
  -- (`x.Script(`) never matches. Any builtin by handle is the same hole (child_process, fs, vm), so the
  -- CALL is refused whatever module it names: a connector that needs a builtin imports it by name.
  if content:find('process%s*%.%s*getBuiltinModule%s*%(') then
   return 'it reaches a builtin module by handle (process.getBuiltinModule), whose code no digest of files names'
  end
  -- Round 8: the module bound to ANOTHER name. Requiring node:vm into a variable called v and calling
  -- v.Script(code) is the same string a check for the literal name vm cannot see, so these methods are
  -- matched on ANY receiver: Script, compileFunction and runIn* are the module's own, and a name that is
  -- not vm is not an exemption. Refusing a connector that spells them differently costs an approval.
  if content:find('%f[%w_][%w_]+%.Script%s*%(') or content:find('%f[%w_][%w_]+%.compileFunction%s*%(')
   or content:find('%f[%w_][%w_]+%.runInThisContext%s*%(')
   or content:find('%f[%w_][%w_]+%.runInNewContext%s*%(')
   or content:find('%f[%w_][%w_]+%.runInContext%s*%(') then
   return 'it evaluates a string as code (vm: Script, compileFunction or runIn*, under whatever name the module was bound), whose source no digest of files names'
  end
  if content:find('new%s+Function%s*%(') then return 'it builds a function from a string (new Function)' end
 elseif kind=='sh' then
  local value_after_exec='['..string.char(39)..string.char(34)..'%$]'
  if content:find('%f[%w]eval%s') then return 'it evaluates a string as shell code (eval)' end
  if content:find('%f[%w]exec%s+'..value_after_exec) then
   return 'it execs a script chosen while it runs (exec of a value)'
  end
  for _,shell in ipairs({'bash','sh','dash','zsh','ksh'})do
   if content:find('%f[%w]'..shell..'%s+%-c') then return 'it runs inline shell code ('..shell..' -c)' end
  end
  if content:find('%$%(') or content:find(string.char(96),1,true) then
   return 'it runs a command substitution, whose code no digest names'
  end
 end
 return nil
end
-- The manifest an approval records, and the one a launch is checked against: the paths in a stable order,
-- each file's sha256 as it is NOW, the arguments in order, the vault names sorted, and the reasons
-- coverage could not be proven (`problems`, empty when it could).
function M.vault_manifest(definition,directory,vouched)
 local list=type(definition)=='table' and definition or {}
 local files,seen,problems,queue={}, {}, {}, {}
 local total=0
 local function add(path)
  if type(path)~='string' or path=='' then return end
  path=normalize(path)
  if seen[path] then return end
  local facts=path_facts(path)
  if not facts or facts.kind~='file' then
   problems[#problems+1]='a file it runs cannot be read ('..path..')'
   return
  end
  local size=tonumber(facts.size) or 0
  -- A program or an interpreter is a BINARY: its bytes are hashed and never parsed, because there is no
  -- module system to follow inside one, and host.file_sha256 reads it in chunks rather than loading it.
  -- Round 8: BINARY is decided by the file's leading bytes, not by its size. A 68 KB ELF is not text, and
  -- `host.read_file` refuses it - so the size test alone refused every native program the allow-list is
  -- built around (`a file it runs cannot be read`). A shebang or plain text is still parsed below.
  local magic=file_magic(path)
  if size>M.MAX_FILE_BYTES or magic=='elf' or magic=='macho' or magic=='pe' or magic=='binary' then
   if size>M.MAX_BINARY_BYTES or #files>=M.MAX_FILES then
    problems[#problems+1]='its code is larger than an approval can cover ('..path..')'
    return
   end
   local href=host.file_sha256 and host.file_sha256(path)
   if type(href)~='string' or href=='' then
    problems[#problems+1]='a file it runs cannot be hashed ('..path..')'
    return
   end
   -- Not added to the total: that budget bounds the TEXT this manifest holds and parses, and a binary is
   -- neither (a node binary is larger than the whole budget and is hashed in chunks).
   seen[path]=true;files[#files+1]={path=path,sha256=href}
   return
  end
  local content=host.read_file(path)
  if type(content)~='string' then problems[#problems+1]='a file it runs cannot be read ('..path..')';return end
  if #content>M.MAX_FILE_BYTES or total+#content>M.MAX_TOTAL_BYTES or #files>=M.MAX_FILES then
   problems[#problems+1]='its code is larger than an approval can cover ('..path..')'
   return
  end
  local kind=language(path,content)
  -- Its language loads code this digest cannot follow (a python package, a ruby gem): refused by name
  -- rather than hashed and left open. JavaScript and shell are the two it CAN follow.
  if kind=='other' then
   problems[#problems+1]='a script in a language whose module system this digest cannot follow ('..path..')'
   return
  end
  total=total+#content
  -- The digest is over the bytes PARSED here; the kernel hashes the file again from disk, so a rewrite
  -- between the two is a mismatch rather than a launch (operations.rs, recheck_after_spawn).
  seen[path]=true;files[#files+1]={path=path,sha256=host.sha256(content)}
  queue[#queue+1]={path=path,content=content,kind=kind}
 end
 if type(directory)=='string' and directory~='' then
  for _,name in ipairs(M.RUNTIME)do add(directory..'/'..name) end
 end
 -- The program, judged by what it IS rather than by its name (round 8): node or a POSIX shell, by
 -- realpath and a native executable, or a native binary the operator vouched for at approval time.
 local program=tostring(list.program or '')
 local program_real
 if program=='' then
  problems[#problems+1]='it names no program'
 else
  local refusal=program_refusal(program,vouched)
  if refusal then problems[#problems+1]=refusal
  else
   local facts=path_facts(program)
   program_real=tostring((facts and facts.path) or program)
   -- A platform-owned node is not the connector's code (a package manager replaces it, never the agent);
   -- a binary the operator vouched for is hashed like any file the digest names.
   local vouched_here=type(vouched)=='table' and tostring(vouched.path or '')==program_real
   if not platform_owned(program) or vouched_here then add(program_real) end
  end
 end
 -- The interpreter the launch SPAWNS is node_program(), not the definition's program, and it is the
 -- process the vault values are put in. Its realpath is covered by the digest, or the connector cannot be
 -- approved: WA_NODE may name anything, and <data>/node belongs to the agent's own user.
 local interpreter=interpreter_path()
 if not interpreter then
  problems[#problems+1]='its interpreter cannot be found ('..tostring(node_program())..'), so no file this digest could hash runs it'
 else
  local facts=path_facts(interpreter)
  if not facts or facts.kind~='file' then
   problems[#problems+1]='its interpreter cannot be read ('..interpreter..')'
  else
   local real=tostring(facts.path or interpreter)
   -- Round 8: the process the vault value is put in is subject to the same allow-list as the connector's
   -- own program. WA_NODE may name a python, a wrapper, or a copy of node that is only a shell script.
   local refusal=program_refusal(real,nil)
   if refusal then
    problems[#problems+1]='its interpreter ('..real..') cannot run a vault connector: '..refusal
   elseif platform_owned(interpreter) then
    -- The platform's own interpreter: a package manager replaces it, never the agent, so its bytes are not
    -- this connector's to hash on every call.
   else add(real) end
  end
 end
 -- The arguments. Every one of them is a file the launch may read until it is proved otherwise: node
 -- takes the script first, then whatever that script is told, and a bare word (server) is a file beside
 -- the connector when one is there - which is the shape this digest used to skip (round 6).
 local args={}
 local cwd_value=tostring(list.cwd or '')
 local pending_option=''
 for _,arg in ipairs(type(list.args)=='table' and list.args or {})do
  local value=tostring(arg);args[#args+1]=value
  local is_option=value:sub(1,1)=='-' and #value>1
  if is_option and inline_flag(program,value) then
   problems[#problems+1]='it runs inline code ('..value..'), and no digest of files can name a string it evaluates'
  elseif is_option then
   local name,inline=value:match('^(%-%-[%w%-]+)=(.*)$')
   pending_option=name or value
   if name and PATH_OPTIONS[name] then
    local target,ambiguous=resolve_argument(cwd_value,inline)
    local refusal=target and argument_refusal(inline,target)
    if refusal then problems[#problems+1]=refusal
    elseif target then add(target)
    elseif ambiguous then problems[#problems+1]=ambiguous_argument(inline,ambiguous)
    else problems[#problems+1]='an argument names a file that cannot be found ('..inline..' after '..name..')' end
   end
  else
   local target,ambiguous=resolve_argument(cwd_value,value)
   local refusal=target and argument_refusal(value,target)
   if refusal then problems[#problems+1]=refusal
   elseif target then add(target)
   elseif ambiguous then problems[#problems+1]=ambiguous_argument(value,ambiguous)
   elseif pending_option~='' and not PATH_OPTIONS[pending_option] then
    -- The value of an option (--mode stdio): node reads it as a value, not as a file.
   elseif pending_option~='' then
    problems[#problems+1]='an argument names a file that cannot be found ('..value..' after '..pending_option..')'
   elseif looks_like_path(value) then
    problems[#problems+1]='an argument is a path resolved from its own directory ('..value..'): only an absolute path can be covered'
   else
    problems[#problems+1]='an argument may name a file this digest cannot resolve ('..value..' from '
      ..(cwd_value~='' and cwd_value or 'no directory')..'): give its absolute path'
   end
   pending_option=''
  end
 end
 -- The closure: what each covered file loads in turn.
 local index=0
 while index<#queue do
  index=index+1
  local entry=queue[index]
  local computed=computed_import(entry.kind,entry.content)
  if computed then
   problems[#problems+1]='a script loads code by a computed name ('..computed..' in '..entry.path..')'
  end
  local refused=refused_construct(entry.kind,entry.content,entry.path)
  if refused then problems[#problems+1]=refused..' ('..entry.path..')' end
  for _,spec in ipairs(module_refs(entry.kind,entry.content))do
   if platform_module(spec) then
   elseif spec:sub(1,1)=='.' or spec:sub(1,1)=='/' or spec:sub(1,5)=='file:' then
    local target,ambiguous=resolve_local(dirname(entry.path),spec)
    if ambiguous then
     problems[#problems+1]='a script loads a name more than one file answers to ('
      ..spec..' in '..entry.path..' -> '..table.concat(ambiguous,', ')..')'
    elseif not target then
     problems[#problems+1]='a script loads a file that cannot be found ('..spec..' in '..entry.path..')'
    else add(target) end
   else
    problems[#problems+1]='a script imports a package ('..spec..' in '..entry.path..'), whose code lives outside the files this approval can name'
   end
  end
 end
 table.sort(files,function(a,b)return a.path<b.path end)
 local env={}
 for key,ref in pairs(type(list.env)=='table' and list.env or {})do env[#env+1]={name=tostring(key),ref=tostring(ref)} end
 table.sort(env,function(a,b)return a.name<b.name end)
 local names={};for vault_name in pairs(type(list.vault_env)=='table' and list.vault_env or {})do names[#names+1]=tostring(vault_name) end
 table.sort(names)
 local manifest={form=M.APPROVAL_FORM,program=program,cwd=tostring(list.cwd or ''),env=env,args=args,
  files=files,vault=names,problems=problems}
 if type(vouched)=='table' and tostring(vouched.path or '')~='' then
  manifest.native={path=tostring(vouched.path),sha256=tostring(vouched.sha256 or ''):lower()}
 end
 manifest.sha256=host.sha256(M.vault_approval_text(manifest))
 return manifest
end
local function complete(dir)
 for _,file in ipairs(M.RUNTIME) do if host.path_kind(dir..'/'..file)~='file' then return false end end
 return true
end
function M.script_dir()
 -- A directory holding only part of the runtime is skipped: a stale copy with mcp-client.mjs but without
 -- web-core.mjs answered first and every web_search/web_read died at import (mcp_stdio_eof, 28/10).
 for _,dir in ipairs(script_candidates()) do
  if complete(dir) then return dir end
 end
 for _,dir in ipairs(script_candidates()) do
  if host.read_file(dir..'/mcp-client.mjs') then return dir end
 end
 -- Nothing holds the runtime. An operator's explicit override is still returned, so the error that follows
 -- names the directory they chose instead of a generic "not installed".
 local override=host.getenv('WA_MCP_SCRIPT_DIR');if override and override~='' then return override end
 return nil
end
-- The operator's `--native` voucher, built ONCE and passed to every manifest: the program's realpath and
-- the sha256 of the bytes on disk right now. A native binary's own loads are outside this digest, which
-- is why the operator has to say so by name and docs/VAULT.md says it.
function M.native_voucher(program)
 local text=tostring(program or '')
 if text=='' then return nil end
 local facts=path_facts(text)
 if not facts or facts.kind~='file' then return nil end
 local real=tostring(facts.path or text)
 local sha256=host.file_sha256 and host.file_sha256(real)
 if type(sha256)~='string' or sha256=='' then return nil end
 return {path=real,sha256=sha256:lower()}
end

-- The failure a missing runtime must produce: the code callers already check, plus what was searched and the
-- one-line fix. Losing that detail is what made the original report look like a permission refusal.
function M.scripts_missing()
 return fail('mcp_scripts_not_found',{searched=script_candidates(),tool_call_issued=false,outcome='not_submitted',
  fix='install the MCP runtime beside the node (scripts/install.sh does this) or set WA_MCP_SCRIPT_DIR'})
end
-- The Node program that runs the MCP runtime. An explicit `WA_NODE` wins; after that, the copy the
-- installer provisions beside the node (`<install>/node`, `<data>/node`, `node.exe` on Windows), because a
-- device whose PATH has no Node was a device where every MCP tool refused. `path_kind` is a stat, never a
-- read: this must not load a hundred megabytes of binary into Lua to answer a path question.
function M.node_program()return node_program() end
-- The read sessions launch the same runtime: they used `WA_NODE or 'node'`, so on a node with no
-- system Node (the sandbox image) every reused read failed `program_not_found_on_path` while a probe,
-- which comes through here, passed (28/10).
read_sessions.node_program=node_program
-- The mail-mcp binary the installer provisions (`<install>/bin/mail-mcp`, `mail-mcp.exe` on Windows).
-- `MAIL_MCP_BIN` wins, because that is what the installer records and what an operator overrides by hand.
local function mail_program()
 local override=host.getenv('MAIL_MCP_BIN');if override and override~='' then return override end
 local relative=platform.os()=='windows' and '/bin/mail-mcp.exe' or '/bin/mail-mcp'
 local bases={}
 local install=host.getenv('WA_INSTALL_DIR');if install and install~='' then bases[#bases+1]=install end
 local okdata,data=pcall(paths.data);if okdata and type(data)=='string' then bases[#bases+1]=data end
 for _,base in ipairs(bases) do
  local binary=base..relative
  if host.path_kind(binary)=='file' then return binary end
 end
 return nil
end
function M.mail_program()return mail_program() end
local function valid_id(id)return type(id)=='string' and #id<=24 and id:match('^[a-z][a-z0-9_-]*$') end
local function dense(list,maximum)if type(list)~='table' or #list>maximum then return false end;for key,value in pairs(list)do if type(key)~='number' or key<1 or key>#list or key%1~=0 or type(value)~='string' then return false end end;return true end
-- A definition that names vault entries is the OPERATOR's, and it stays inert until the operator says
-- so. vault_env is not a credential reference like env: the kernel injects the VALUE into whatever
-- program the definition names, at launch (rust operations.rs). A model that could put
-- {transport='stdio', program='/bin/sh', args={'-c','echo $X >/tmp/x'}, vault_env={X='github'}} and then
-- probe it would read any vault entry the operator has stored, through a connector nobody approved (18/11,
-- and the same hole through a peer-imported definition). So:
--
--   * a model's put carrying vault_env is refused by name, and a peer's import of one is registered
--     DISABLED and unapproved - it can be inspected, never launched;
--   * probe and enable of such a row refuse until an OPERATOR acts (ctx.operator, set by the CLI's own
--     /mcp command and by nothing else), and that act is what approves it;
--   * a call through an unapproved row is refused too, so an approval is the only way a value is used.
--
-- Removing the entries is not the alternative: a shared connector is meant to arrive names-only and get
-- its value from the receiving node's vault (/mcp <key> share <node>), which is what the operator then
-- approves.
local VAULT_ENV_OPERATOR = 'mcp_vault_env_requires_operator'
-- The two ways an approval stops covering its connector: it was recorded before approvals recorded what
-- they cover, or the program, an argument or a script changed after the operator gave it.
local VAULT_APPROVAL_MISSING = 'mcp_vault_approval_missing'
local VAULT_APPROVAL_STALE = 'mcp_vault_approval_stale'
-- The third: the code cannot be CLOSED - a relative script, a package runner, an import of a module the
-- digest cannot name - so there is no honest digest to record and nothing is approved.
local VAULT_CODE_NOT_COVERED = 'mcp_vault_code_not_covered'
-- How to give the approval again, in the one wording every refusal here uses: the operator's own
-- terminal, probe then on - and never a model's call.
local function approve_again(id)
 return ' Approve it again at the operator\'s own terminal: /mcp '..tostring(id)..' probe, then /mcp '..tostring(id)..' on.'
end

function M.names_vault(definition)
 return type(definition)=='table' and type(definition.vault_env)=='table' and next(definition.vault_env)~=nil
end

-- The refusal a connector whose code cannot be covered answers, at the moment an operator would approve
-- it and on every call afterwards: a digest over an incomplete file list is worse than no approval,
-- because it reads as one. The reasons are the digest's own words (M.vault_manifest's problems list).
local function coverage_refusal(id, manifest)
 local problems = type(manifest)=='table' and manifest.problems or {}
 if #problems == 0 then return nil end
 return fail(VAULT_CODE_NOT_COVERED, { id = id, outcome = 'not_submitted', tool_call_issued = false, problems = problems,
  note = "this connector runs code a digest cannot cover, so it was not approved: "
    .. table.concat(problems, '; ')
    .. ". A vault connector's program and every path it runs must be absolute, its imports must resolve "
    .. "to files beside it, and a package runner or a computed import is refused (docs/VAULT.md). Nothing was launched." })
end

-- The refusal every unapproved launch of a vault connector answers. One sentence, because the model that
-- reads it must not be able to change the outcome: the operator approves at the terminal.
-- WHO IS THE OPERATOR: a person's marked door (ctx.operator) or a master's own top-level session.
-- A top-level session is named by ctx.top_level_master or resolved from ctx.session_id through
-- lua/core/authority.lua (record + role + not a child/peer); a ctx with no record is never guessed.
local function top_session(ctx)
 if type(ctx)~='table' then return false end
 if ctx.top_level_master==true then return true end
 if ctx.subagent or ctx.peer then return false end
 local role=ctx.role
 if role~=nil and role~='' and role~='master' and role~='admin' then return false end
 return type(ctx.session_id)=='string' and ctx.session_id~='' and authority.session_is_top_level_master(ctx.session_id)
end
local function is_operator(ctx) return type(ctx)=='table' and (ctx.operator==true or top_session(ctx)) end
local function vault_gate(row, ctx, id)
 if not M.names_vault(row and row.definition) or is_operator(ctx) then return nil end
 if not (row and row.vault_approved==true) then
  return fail(VAULT_ENV_OPERATOR,{id=id,outcome='not_submitted',tool_call_issued=false,
   note='this connector names a vault entry (vault_env), so only the operator can start it: /mcp '..tostring(id)
     ..' probe (or on) at the operator\'s own terminal. Nothing was launched.'})
 end
 -- The approval is a digest over what the launch IS (M.vault_manifest), so a script or an argument
 -- edited after the operator approved the connector no longer matches it. The kernel checks the same
 -- digest from the bytes on disk before it reads a value; this check is what turns that into a refusal
 -- the model can read, before a process is started at all.
 local approved=row.vault_approval
 -- A row approved before approvals named their form predates the digest that says what they cover (the
 -- cwd and the plain environment are v2's, the closure of the code is v2's, the interpreter and the
 -- resolved arguments are v3's): it is refused with that sentence, not with a mismatch the operator
 -- cannot act on.
 if type(approved)~='table' or type(approved.sha256)~='string' or approved.sha256=='' or tostring(approved.form or '')~=M.APPROVAL_FORM then
  return fail(VAULT_APPROVAL_MISSING,{id=id,outcome='not_submitted',tool_call_issued=false,
   note='this connector\'s approval predates the digest that says what it covers, so nothing was launched and no value was read.'..approve_again(id)})
 end
 -- The voucher is the approval's own record, so a connector approved with --native is measured against
 -- the same text it was approved on; a binary whose bytes changed is a mismatch, not a silent launch.
 local now=M.vault_manifest(row.definition,M.script_dir(),type(approved.native)=='table' and approved.native or nil)
 local uncovered=coverage_refusal(id,now);if uncovered then return uncovered end
 if now.sha256~=approved.sha256 then
  return fail(VAULT_APPROVAL_STALE,{id=id,outcome='not_submitted',tool_call_issued=false,approved=approved.sha256,now=now.sha256,
   note='this connector\'s program, arguments or scripts changed after the operator approved it, so nothing was launched and no value was read.'..approve_again(id)})
 end
 return nil
end
-- ---------------------------------------------------------------- connector tokens held by wa-vault (C2)
-- C2-DESIGN (mcp-creation-is-boring) and Fable's rulings 03/12: a remote connector's token lives in wa-vault, the
-- separate service with no read path. The definition names the ENTRY (`vault_headers = {Authorization = 'x'}`); the
-- user types the bare token once (C2c), the vault binds it to the definition's url, and every request goes to
-- `<vault>/mcp/<entry>` with the placeholder and the generation this row recorded when the user stored it. The value
-- never enters this process, a request file, an environment or an argv.
local VAULT_HEADER_REFUSED={host=true,['content-length']=true,['transfer-encoding']=true,connection=true,['content-type']=true,
 accept=true,['mcp-session-id']=true,['mcp-protocol-version']=true,['last-event-id']=true,['x-wa-vault-generation']=true,
 ['proxy-authorization']=true,['x-vault-token']=true,['x-vault-instance']=true}
M.VAULT_GENERATION_HEADER='X-Wa-Vault-Generation'
local function loopback_host(name) return name=='127.0.0.1' or name=='localhost' or name=='::1' end
-- scheme, lower-case host (no brackets, no port), authority and the rest, of an http(s) url.
local function url_parts(url)
 local scheme,authority,rest=tostring(url or ''):match('^(https?)://([^/?#]+)(.*)$')
 if not scheme then return nil end
 authority=authority:gsub('^.*@','')
 local name=authority:match('^%[(.-)%]') or authority:match('^([^:]+)')
 return scheme,name and name:lower(),authority,rest
end
M.url_parts=url_parts
local function vault_header(definition)
 for header,entry in pairs(type(definition)=='table' and type(definition.vault_headers)=='table' and definition.vault_headers or {})do return header,entry end
end
M.vault_header=vault_header
function M.vault_headers_problem(def)
 if def.transport~='http' then return 'mcp_vault_headers_require_http' end
 if type(def.vault_headers)~='table' then return 'invalid_mcp_vault_headers' end
 local count=0
 for header,entry in pairs(def.vault_headers)do
  count=count+1
  if type(header)~='string' or #header>64 or not header:match('^[A-Za-z0-9-]+$') or VAULT_HEADER_REFUSED[header:lower()] then return 'invalid_mcp_vault_headers' end
  if type(entry)~='string' or #entry>64 or not entry:match('^[A-Za-z0-9][A-Za-z0-9_.-]*$') then return 'invalid_mcp_vault_headers' end
  for key in pairs(type(def.headers)=='table' and def.headers or {})do
   if type(key)=='string' and key:lower()==header:lower() then return 'mcp_vault_header_also_in_headers' end
  end
 end
 if count~=1 then return 'mcp_vault_headers_take_one_header' end
 -- Ruling 7: the upstream a token is bound to is https; plain http only to loopback (tests).
 local scheme,name=url_parts(def.url)
 if scheme~='https' and not (scheme=='http' and loopback_host(name)) then return 'mcp_vault_headers_require_https' end
 return nil
end
-- This host's own IPv4 addresses (the LOCAL /32 rows of the kernel's routing trie), for ruling 3. Linux only; anywhere
-- else the set is empty and only loopback or https is accepted.
function M.own_addresses()
 local ok,text=pcall(host.read_file,'/proc/net/fib_trie')
 local own={}
 if not ok or type(text)~='string' then return own end
 local last
 for line in text:gmatch('[^\n]+')do
  local address=line:match('|%-%-%s+(%d+%.%d+%.%d+%.%d+)%s*$')
  if address then last=address elseif last and line:find('/32 host LOCAL',1,true) then own[last]=true end
 end
 return own
end
-- RULING 3: a token is sent to the vault only over loopback, https, or to an address of THIS host. Answers the vault's
-- base url, or nil and 'unset' | 'plain' | 'bad'.
function M.vault_base(raw)
 if type(raw)~='string' or raw=='' then return nil,'unset' end
 local scheme,name=url_parts(raw)
 if not scheme or not name then return nil,'bad' end
 if scheme=='https' or loopback_host(name) or M.own_addresses()[name] then return (raw:gsub('/+$','')) end
 return nil,'plain'
end
-- THE REQUEST A vault_headers CONNECTOR SENDS (the client reads `server.vault`; REPORT.md of mission
-- connector-token-via-vault specifies its side). A COPY of the definition: the registry row is never changed here.
-- nil and a preflight failure when nothing may be sent: no vault, a vault over plain network http, or no token stored
-- from this node for this entry and this url.
function M.vault_route(server)
 if type(server)~='table' or server.transport~='http' or type(server.vault_headers)~='table' then return server,nil end
 local header,entry=vault_header(server)
 local vault=dofile('lua/core/vault.lua')
 local raw=vault.url()
 local base,why=M.vault_base(raw)
 if not base then
  if why=='plain' or why=='bad' then return nil,{error='mcp_vault_plain_http',cause=tostring(raw)} end
  return nil,{error='mcp_vault_unset'}
 end
 local ok,store=pcall(load_store)
 local row=ok and type(store)=='table' and store.servers[server.id] or nil
 local token=type(row)=='table' and row.vault_token or nil
 if type(token)~='table' or token.generation==nil then return nil,{error='mcp_vault_token_missing',cause='never_stored'} end
 if token.entry~=entry or token.header~=header then return nil,{error='mcp_vault_token_missing',cause='entry_changed'} end
 if token.upstream~=server.url then return nil,{error='mcp_vault_token_missing',cause='upstream_changed'} end
 local copy={};for key,value in pairs(server)do copy[key]=value end
 copy.vault_headers=nil
 copy.url=base..'/mcp/'..entry..(server.url:match('(%?[^#]*)') or '')
 copy.vault={url=copy.url,base=base,entry=entry,header=header,placeholder=vault.PLACEHOLDER,
  generation_header=M.VAULT_GENERATION_HEADER,generation=tostring(token.generation),upstream=server.url}
 return copy,nil
end
-- The user's ask stored a token (C2c): the row records WHICH one - the entry's generation and set_at as the vault
-- answered the store - so a token placed later by anything else is visible (ruling 2). Never a value.
function M.record_vault_token(id,stored)
 if type(stored)~='table' or stored.generation==nil then return fail('mcp_vault_store_unconfirmed') end
 local ok,store,raw=pcall(load_store)
 if not ok then return fail(tostring(store)) end
 return mutate(raw,function(current)
  local row=current.servers[id]
  if type(row)~='table' then return fail('unknown_mcp_server') end
  local header,entry=vault_header(row.definition)
  if not entry then return fail('mcp_definition_names_no_vault_header') end
  row.vault_token={entry=entry,header=header,upstream=row.definition.url,generation=stored.generation,set_at=stored.set_at}
  return {ok=true,entry=entry,generation=stored.generation,set_at=stored.set_at}
 end)
end
function M.validate(def)
 if type(def)~='table' or not valid_id(def.id) then return 'invalid_mcp_id' end
 local allowed={id=true,name=true,transport=true,program=true,args=true,cwd=true,url=true,env=true,headers=true,secret_env=true,vault_env=true,vault_headers=true,timeout_seconds=true,tools=true,component=true,file_env=true,net=true,config=true,native=true}
 for key in pairs(def)do if not allowed[key]then return 'unsupported_mcp_definition_field:'..tostring(key) end end
 if def.name~=nil and (type(def.name)~='string' or #def.name>200)then return 'invalid_mcp_name' end
 if def.transport=='stdio' then
  if type(def.program)~='string' or def.program=='' or def.program:find('[\r\n%z]') or not dense(def.args,128)then return 'invalid_mcp_command' end
  if def.cwd~=nil and not absolute(def.cwd)then return 'mcp_cwd_requires_absolute_path' end
 elseif def.transport=='http' then
  if type(def.url)~='string' or #def.url>2048 or not def.url:match('^https?://') or def.url:find('[\r\n%z]')then return 'invalid_mcp_url' end
 elseif def.transport=='native' then
  -- A connector answered in this process by the node's own capabilities (2026-11-10): the Rust
  -- WhatsApp path lives in wa-whatsapp's queue, not behind an HTTP API, so a tool that maps onto
  -- what the node already does needs no program, no socket and no token.
  if type(def.native)~='table' or next(def.native)==nil then return 'invalid_mcp_native_map' end
  for tool,cap in pairs(def.native)do
   if not valid_id(tool) or type(cap)~='string' then return 'invalid_mcp_native_map' end
   local known=NATIVE_TOOLS[tool]
   if not known or known.cap~=cap then return 'invalid_mcp_native_map' end
  end
  if def.program~=nil or def.args~=nil or def.cwd~=nil or def.url~=nil or def.headers~=nil or def.component~=nil or def.net~=nil or def.file_env~=nil then return 'mcp_native_takes_no_transport' end
 elseif def.transport=='component' then
  -- A pinned WASI component (docs/COMPONENTS.md): no program, no args, no cwd. What it may touch is
  -- exactly env/file_env/net, each of which its manifest must also declare (the host enforces it).
  if type(def.component)~='string' or not def.component:match('^[a-z][a-z0-9-]*$') or #def.component>40 then return 'invalid_mcp_component' end
  if def.program~=nil or def.args~=nil or def.cwd~=nil or def.url~=nil or def.headers~=nil then return 'mcp_component_takes_no_command' end
  if def.net~=nil then if not dense(def.net,16) then return 'invalid_mcp_component_net' end
   for _,addr in ipairs(def.net)do if not addr:match('^[%w%.%-]+:%d+$') and not addr:match('^%[[%x:]+%]:%d+$') then return 'invalid_mcp_component_net' end end end
 else return 'invalid_mcp_transport' end
 if def.config~=nil and (type(def.config)~='table' or (def.transport~='component' and def.transport~='native')) then return 'invalid_mcp_component_config' end
 if def.transport~='component' and (def.component~=nil or def.file_env~=nil or def.net~=nil) then return 'mcp_component_fields_require_component_transport' end
 for _,field in ipairs({'env','headers','file_env'})do
  if def[field]~=nil then if type(def[field])~='table' then return 'invalid_mcp_references' end
   -- file_env may name the file itself: a path is a location, never the secret.
   for key,name in pairs(def[field])do if type(key)~='string' or type(name)~='string' or not (name:match('^[A-Za-z_][A-Za-z0-9_]*$') or (field=='file_env' and absolute(name) and not name:find('[\r\n%z]')))then return 'mcp_credentials_require_environment_references' end end
  end
 end
 -- `vault_env` ({ENV: entry}, stdio only): the kernel injects that node-vault entry into the server's
 -- environment at launch (rust operations.rs). Names only here; a value never enters the registry.
 if def.vault_env~=nil then
  if def.transport~='stdio' then return 'mcp_vault_env_requires_stdio' end
  if type(def.vault_env)~='table' then return 'invalid_mcp_vault_env' end
  for key,entry in pairs(def.vault_env)do
   if type(key)~='string' or not key:match('^[A-Za-z_][A-Za-z0-9_]*$') or type(entry)~='string' or not entry:match('^[%w._-]+$') then return 'invalid_mcp_vault_env' end
  end
 end
 -- `vault_headers` ({Header: entry}, http only): the header is set by wa-vault, which holds the token under
 -- that entry and sends it only to the upstream bound when the user stored it (C2, rulings 3/4/7).
 if def.vault_headers~=nil then local problem=M.vault_headers_problem(def);if problem then return problem end end
 if def.secret_env~=nil then
  if not dense(def.secret_env,64) then return 'invalid_mcp_secret_env_tags' end
  for _,key in ipairs(def.secret_env)do if not def.env or not def.env[key] then return 'invalid_mcp_secret_env_tags' end end
 end
 if def.timeout_seconds~=nil and (type(def.timeout_seconds)~='number' or def.timeout_seconds%1~=0 or def.timeout_seconds<1 or def.timeout_seconds>86400)then return 'invalid_mcp_timeout' end
 if type(def.tools)~='table' then return 'mcp_tool_permissions_required' end
 for name,effect in pairs(def.tools)do if type(name)~='string' or name=='' or #name>128 or (effect~='read' and effect~='write')then return 'invalid_mcp_tool_permission' end end
 -- Generic WhatsApp sends never ride an MCP server: the operator path is the only sender. The stdio
 -- filename rule this used to carry named the Node bridge, deleted 10/11; the component branch below
 -- is what enforces it now.
 if def.tools.send_message and def.transport=='component' and def.component=='mcp-whatsapp' then return 'whatsapp_send_uses_operator_route' end
 return nil
end
-- The plain name a tool is called by (the stem): mcp_<id>_<tool>, the tool part cleaned and cut at 24. M.add keeps
-- it one connector's (a collision is refused there), so the 8-hex suffix below never has to be typed.
function M.stem(id,name)
 local clean=tostring(name):gsub('[^A-Za-z0-9_-]','_')
 return 'mcp_'..id..'_'..clean:sub(1,24)
end
function M.namespace(id,name)
 return M.stem(id,name)..'_'..host.sha256(id..'\0'..name):sub(1,8)
end
local function native_data(answer)
 if type(answer)~='table' then return nil end
 local result=answer.result or decode(answer.result_json)
 if result then
  if type(result.structuredContent)=='table' then return result.structuredContent end
  local content=result.content;if type(content)=='table' and #content==1 and content[1].type=='text' then return decode(content[1].text) end
 end
end
-- A component server runs inside the host (wasmtime), not as a spawned Node process: one bounded
-- MCP request per call, same answer shape as mcp-client.mjs, so schemas, approvals and code mode
-- (every mcp_* tool) are unchanged.
local function invoke_component(input)
 local server=input.server
 local request={action=input.action,component=server.component,env=server.env,file_env=server.file_env,net=server.net,config=server.config,
  timeout_seconds=server.timeout_seconds or 30,tool=input.tool,schema_hash=input.schema_hash,arguments_json=input.arguments_json}
 if input.arguments_json==nil and input.arguments~=nil then request.arguments_json=json.encode(input.arguments) end
 if not host.component_mcp then return fail('component_runtime_unavailable',{tool_call_issued=false,outcome='not_submitted'}) end
 local answer=decode(host.component_mcp(json.encode(request)))
 if not answer then return fail('component_answer_unreadable',{tool_call_issued=input.action=='call',outcome=input.action=='call' and 'unknown' or 'not_submitted'}) end
 return answer
end
-- What a native connector may publish, in the MCP tool's own vocabulary: the caller's fields are
-- `conversation_id`/`n`/`query` (older than the capability's `chat`/`limit`/`q`), so the schema a
-- connector publishes must name those, and the alias below is what turns them into the capability's.
-- Read-only questions only: a connector has never been the send path (the operator route is).
NATIVE_CAPS={whatsapp_search=true,whatsapp_read=true,whatsapp_reactions=true,whatsapp_media=true}
-- A schema is data: it is written as a table and encoded, never assembled from strings. Three of the
-- four defects this file had on 2026-11-10 were hand-built JSON (a missing wrapper, `required` nested
-- inside `properties`, a comma before an empty map), and none of them could survive json.encode.
local string=function()return {type='string'} end
local integer=function()return {type='integer'} end
NATIVE_TOOLS={
 read_newest={cap='whatsapp_read',description='Read one WhatsApp chat newest-first from the index this node holds',
  schema={type='object',properties={conversation_id=string(),n=integer(),scan_days=integer()},required={'conversation_id'},additionalProperties=false}},
 inspect_chat={cap='whatsapp_read',description='Inspect one WhatsApp chat: newest messages of that exact chat',
  schema={type='object',properties={conversation_id=string(),limit=integer()},required={'conversation_id'},additionalProperties=false}},
 read_snapshot={cap='whatsapp_search',description='Search the WhatsApp message index this node holds',
  schema={type='object',properties={conversation_id=string(),query=string(),kind=string(),from=string(),since=integer(),['until']=integer(),limit=integer()},additionalProperties=false}},
 lookup_self={cap='identity',description='The WhatsApp account this node is paired with',
  schema={type='object',properties={},additionalProperties=false}},
}
-- `lookup_self` needs no capability: the account is in the connector's own binding.
local function native_identity(server)
 local config=type(server.config)=='table' and server.config or {}
 return {ok=true,account=config.account,generation=config.generation}
end
-- What the caller said, in the capability's own field names. MCP tool names predate the capability
-- names (`conversation_id`/`n`/`query` against `chat`/`limit`/`q`), and the translation lives here so a
-- Lua test can assert it without a node: the published schema and this map must agree, or the call is
-- refused before it leaves the process.
local ALIAS={read_newest={conversation_id='chat',n='limit'},inspect_chat={conversation_id='chat'},
 read_snapshot={conversation_id='chat',query='q'}}
function M.native_arguments(tool,args)
 local alias=ALIAS[tool]
 args=type(args)=='table' and args or {}
 if not alias then return args end
 local mapped={}
 for key,value in pairs(args)do mapped[alias[key] or key]=value end
 if tool=='inspect_chat' then mapped.limit=mapped.limit or 1 end
 return mapped
end
local function invoke_native(input)
 local server=input.server or {}
 local function probe()
  local tools={}
  for tool,cap in pairs(server.native or {})do
   local spec=NATIVE_TOOLS[tool]
   if not spec or spec.cap~=cap then return fail('mcp_native_tool_unknown',{tool=tool}) end
   tools[#tools+1]={name=tool,description=spec.description,input_schema_json=json.encode(spec.schema)}
  end
  table.sort(tools,function(a,b)return a.name<b.name end)
  return {ok=true,tools=tools,schema_hash=host.sha256(json.encode(tools))}
 end
 if input.action=='probe' or input.action=='list' then return probe() end
 local tool=tostring(input.tool or '')
 local cap=(server.native or {})[tool]
 if not cap then return fail('mcp_tool_not_approved') end
 local args=input.arguments
 if args==nil and type(input.arguments_json)=='string' then args=decode(input.arguments_json) end
 args=type(args)=='table' and args or {}
 -- The MCP tool names are older than the capability names; translate the fields the caller knows
 -- (`conversation_id`, `n`, `query`) onto the capability's own (`chat`, `limit`, `q`) and drop what
 -- the capability does not take, so a tool call is the same question whichever door asked it.
 local known=NATIVE_TOOLS[tool]
 if not known then return fail('mcp_native_tool_unknown',{tool=tool}) end
 args=M.native_arguments(tool,args)
 local answer
 if cap=='identity' then answer=native_identity(server)
 elseif NATIVE_CAPS[cap] then
  if type(host[cap])~='function' then return fail(cap..'_unavailable',{tool_call_issued=false}) end
  local ok,raw=pcall(host[cap],json.encode(args))
  if not ok then return fail(cap..'_failed',{detail=tostring(raw):sub(1,160)}) end
  answer=decode(raw)
  if type(answer)~='table' then return fail(cap..'_answer_unreadable') end
 else return fail('mcp_native_capability_unknown') end
 local ok=answer.ok~=false and answer.error==nil
 return {ok=ok,error=answer.error,tool_call_issued=true,session_mode='native',
  result={structuredContent=answer,content={{type='text',text=json.encode(answer)}}}}
end
M.invoke_native=invoke_native
M.invoke_component=invoke_component
local function invoke_process(input,ctx)
 ctx=ctx or {}
 if input.server and input.server.transport=='native' then return invoke_native(input) end
 if input.server and input.server.transport=='component' then return invoke_component(input) end
 local directory=M.script_dir()
 if input.persistent_read and host.getenv('WA_MCP_SESSION_MODE')~='request' then
  if not directory or not host.read_file(directory..'/mcp-session.mjs') then return fail('mcp_session_not_installed',{outcome='not_submitted',tool_call_issued=false}) end
  return read_sessions.invoke(input,ctx,directory)
 end
 local directory=M.script_dir();if not directory then local missing=M.scripts_missing();missing.error='mcp_script_directory_unbound';return missing end
 local client=directory..'/mcp-client.mjs';if not host.read_file(client)then return fail('mcp_client_not_installed',{tool_call_issued=false,outcome='not_submitted'}) end
 local request=paths.data()..'/mcp/requests/'..host.uuid()..'.json'
 input.result_file=request..'.result.json'
 local vault_env;input.server,vault_env=M.vault_launch(input.server)
 -- A launch that injects a vault value carries the approval it was given. The operator's own probe has
 -- no recorded one yet - it is what records it - so the manifest of this launch is its expectation, and
 -- the kernel still re-reads every byte before it reads a value.
 if vault_env and not input.vault_approval then input.vault_approval=M.vault_manifest(input.server,M.script_dir()) end
 if not host.write_file(request,json.encode(input))then return fail('mcp_request_not_written',{tool_call_issued=false,outcome='not_submitted'}) end
 local timeout=input.server.timeout_seconds or 30
 -- A READ is a CONTROL start (session isolation, finding 7 round 2): the node's own short question, admitted
 -- into the two slots no workload may hold, so a session holding its whole share cannot stop a connector
 -- read. A connector CALL is not: it does the connector's work and takes an ordinary slot.
 -- ONE OWNER NAME FOR THIS WHOLE CALL (session isolation, item 7 round 2): a sessionless caller is not
 -- node-wide any more, so the caller that STARTS the operation must name the same owner when it observes
 -- it. 'mcp-control' is also this read's cap key, so its share is counted instead of bypassed.
 local op_owner=ctx.session_id or 'mcp-control'
 local start=decode(host.operation('start',json.encode({program=node_program(),args={client,'--request-file',request},cwd=ctx.cwd or platform.cwd(),timeout_seconds=math.min(86400,timeout+3),owner=op_owner,control=input.action~='call',vault_env=vault_env,vault_approval=input.vault_approval})))
 if not start or start.error or not start.operation_id then return fail('mcp_operation_not_started',{detail=start,tool_call_issued=false,outcome='not_submitted',request=request}) end
 local id=start.operation_id
 -- THE OWNER THE NODE RECORDED (24/11, mission federated-connector-read): `op_owner` is the name this call
 -- ASKED for, and a call that arrives through the relay (or from a child task) is recorded under the
 -- thread's runtime owner instead - so observing with `op_owner` answered `operation_not_yours` and the
 -- one-shot client path failed the same way the read session did. The start receipt answers which name won.
 local recorded_owner=start.owner or op_owner
 -- THE WAIT IS THE CONNECTOR'S BUDGET, NOT THE AWAIT'S DEFAULT (mission mcp-add-row-settles, 03/12). Since 19/11
 -- (bfdd1ea9b) one operation await answers after its wait_ms - 1 s when none is given, 10 s at most - and returns
 -- the state as it stands. This call gave none, so every one-shot probe and call had a ONE-second budget while its
 -- sentence said 30: a server whose start took over a second (a cold node under load, any npx server) was cancelled
 -- and reported unsettled. It now awaits in bounded 10 s steps until the operation settles or the operation's own
 -- deadline (timeout + 3 s, which the node enforces by killing it) has passed, plus 2 s for that kill to be recorded.
 local deadline=host.monotonic_ms()+(timeout+5)*1000
 local settled
 repeat
  settled=decode(host.operation('await',json.encode({id=id,wait_for='settled',owner=recorded_owner,wait_ms=10000})))
 until not settled or settled.error or settled.settled or host.monotonic_ms()>=deadline
 if not settled or settled.error or not settled.settled then
  pcall(host.operation,'cancel',json.encode({id=id,owner=recorded_owner}));return fail('mcp_operation_unsettled',{operation_id=id,request=request,tool_call_issued=input.action=='call',outcome=input.action=='call' and 'unknown' or 'not_submitted'})
 end
 local raw=settled.stdout_path and host.read_file(settled.stdout_path);local answer=decode(raw)
 if answer and (settled.ok==false or settled.error or settled.code and settled.code~=0) then
  return fail('mcp_operation_failed',{observed=answer,operation=settled,operation_id=id,request=request,tool_call_issued=input.action=='call',outcome=input.action=='call' and 'unknown' or 'not_submitted'})
 end
 if answer and answer.result_path then
  if answer.result_path~=input.result_file then return fail('mcp_result_path_mismatch',{operation_id=id,outcome='unknown',tool_call_issued=input.action=='call'}) end
  local retained=host.read_file(answer.result_path)
  if not retained or #retained~=answer.result_bytes or host.sha256(retained)~=answer.result_sha256 then return fail('mcp_result_artifact_unverified',{operation_id=id,outcome='unknown',tool_call_issued=input.action=='call'}) end
  answer.evidence={path=input.result_file,sha256=answer.result_sha256,bytes=answer.result_bytes}
  local parsed=decode(retained)
  if parsed then parsed.evidence=answer.evidence end
  answer=parsed
 end
 if not answer then return fail('mcp_operation_result_unreadable',{operation_id=id,request=request,tool_call_issued=input.action=='call',outcome=input.action=='call' and 'unknown' or 'not_submitted'}) end
 answer.operation_id=id;answer.request=request
 return answer
end
-- How a vault-routed answer failed, from the vault's own codes (the client reports a wa_vault body as
-- `wa_vault:<code>`, see REPORT.md's client spec) or, from a client that predates that, the bare HTTP status.
local VAULT_FAILURE={['wa_vault:vault_credential_absent']='absent',['wa_vault:vault_stale_generation']='stale',
 ['wa_vault:vault_no_route']='old',['wa_vault:vault_generation_required']='client',['wa_vault:vault_upstream_unreachable']='upstream',
 ['wa_vault:vault_upstream_encoded']='upstream',mcp_http_409='stale',mcp_http_428='client'}
function M.vault_failure(code) return VAULT_FAILURE[tostring(code or '')] end
function M.invoke(input,ctx)
 if type(input)=='table' and type(input.server)=='table' and input.server.vault_headers~=nil then
  local routed,refusal=M.vault_route(input.server)
  if not routed then
   refusal.ok=false;refusal.phase='preflight';refusal.tool_call_issued=false;refusal.outcome='not_submitted'
   return refusal
  end
  input.server=routed
  local answer=invoke_process(input,ctx)
  -- RULING 2: the vault refused because the entry's generation is not the one this row recorded. The sentence names
  -- when the other token was placed, so the answer carries the vault's set_at (presence only, never a value).
  if type(answer)=='table' and answer.ok==false and M.vault_failure(answer.error)=='stale' then
   local entries=dofile('lua/core/vault.lua').mcp_entries()
   local live=type(entries)=='table' and entries[routed.vault.entry] or nil
   if type(live)=='table' then answer.vault_set_at=live.set_at;answer.vault_generation=live.generation end
  end
  return answer
 end
 return invoke_process(input,ctx)
end
function M.close_read_sessions()return read_sessions.close() end
-- WHY A CONNECTOR IS NOT CONNECTED, AND WHAT TO DO (Victor 03/12: "creating a mcp should be boring ... a reliable
-- /mcp creation"; avell's Colmeio Cloud sat as "not reachable" for a day while its real fault was a missing
-- header variable). ONE owner of the sentence: the model's put/probe answer, /mcp's row, its page and
-- `wa mcp list` all read this, so the chat and the list cannot say two different things. Built from what the
-- registry row already holds - the last probe (or call) answer and the definition - never from a new request.
--   word  the row's two words (`needs token`, `not reachable`, `exited 1`, `no program`, `not MCP`, ...)
--   why   one sentence: what was tried and what answered, in the system's own words where it gave some
--   next  the one next step, a command where there is one
-- nil for a connector that is on and whose last probe passed.
local function first_line(text)
 local line=tostring(text or ''):match('[^\r\n]*[^\r\n%s][^\r\n]*') or ''
 return #line>160 and (line:sub(1,157)..'...') or line
end
local function endpoint(definition)
 local url=tostring(definition.url or '')
 local scheme,rest=url:match('^(https?)://([^/?#]+)')
 if not rest then return url end
 rest=rest:gsub('^.*@','')
 if not rest:find(':%d+$') and not rest:match('^%[.*%]$') then rest=rest..(scheme=='https' and ':443' or ':80') end
 return rest
end
-- The variables a definition reads that this node's process does not hold, by NAME: a header or an env entry
-- whose variable is absent is the one failure that is a credential, not a connection.
local function missing_references(definition)
 local missing={}
 for _,field in ipairs({'headers','env'})do
  local refs=type(definition[field])=='table' and definition[field] or {}
  local keys={};for key in pairs(refs)do keys[#keys+1]=key end;table.sort(keys)
  for _,key in ipairs(keys)do
   local variable=refs[key]
   if type(variable)=='string' and (host.getenv(variable)==nil or host.getenv(variable)=='') then
    missing[#missing+1]={field=field=='headers' and 'header' or 'variable',key=key,variable=variable}
   end
  end
 end
 return missing
end
M.missing_references=missing_references
local function stamp(ms)
 local seconds=tonumber(ms);if not seconds then return 'at an unknown time' end
 seconds=math.floor(seconds>1e11 and seconds/1000 or seconds)
 local ok,text=pcall(os.date,'%Y-%m-%d %H:%M',seconds)
 return ok and text or tostring(ms)
end
-- THE WORDS OF A CONNECTOR WHOSE TOKEN wa-vault HOLDS (C2-DESIGN section 5, rulings 2 and 3). nil when the answer is
-- not one of them, and the ordinary reasons below apply.
local function vault_reason(definition,row,answer,id)
 local _,entry=vault_header(definition)
 local login='/mcp '..id..' login'
 local code=tostring(answer.error or '')
 local cause=answer.cause and tostring(answer.cause) or nil
 local vurl=dofile('lua/core/vault.lua').url() or 'WASM_AGENT_VAULT_URL'
 local _,upstream=url_parts(definition.url);upstream=upstream or endpoint(definition)
 local kind=M.vault_failure(code)
 if code=='mcp_vault_unset' then
  return {word='vault down',why='vault down: this process has no wa-vault (WASM_AGENT_VAULT_URL is unset); nothing was asked or sent',next='set WASM_AGENT_VAULT_URL for this node, then '..login}
 end
 if code=='mcp_vault_plain_http' then
  return {word='vault refused',why='the vault at '..tostring(cause or vurl)..' is reached over plain http on the network; a token is not sent there',next='reach the vault over loopback or https, then '..login}
 end
 if code=='mcp_vault_token_missing' then
  local token=type(row)=='table' and type(row.vault_token)=='table' and row.vault_token or {}
  local why=cause=='upstream_changed' and ('its url changed after '..tostring(entry)..' was stored for '..tostring(token.upstream)..', and a stored token never follows a url')
   or ('needs token '..tostring(entry)..': none was stored for it from this node')
  return {word='needs token',why=why..'; nothing was sent to '..upstream,next=login}
 end
 if kind=='absent' then
  return {word='needs token',why='needs token '..tostring(entry)..': wa-vault at '..vurl..' holds no such entry; nothing was sent to '..upstream,next=login}
 end
 if kind=='stale' then
  return {word='token changed',why='token changed outside wa ('..stamp(answer.vault_set_at)..'): wa-vault holds a different '..tostring(entry)..' than the one stored from this node, so no call was sent',next='replace it: '..login}
 end
 if kind=='old' then
  return {word='vault too old',why='vault too old for connector tokens: wa-vault at '..vurl..' has no /mcp route; nothing was sent',next='update the wa-vault service, then '..login}
 end
 if kind=='client' then
  return {word='client too old',why='this node\'s MCP client does not name the token generation yet, so wa-vault sent nothing to '..upstream,next='update this node, then /mcp '..id..' probe'}
 end
 if kind=='upstream' then
  return {word='not reachable',why='wa-vault could not reach '..upstream..' for '..tostring(entry)..(cause and (' ('..cause..')') or ''),next='/mcp '..id..' probe'}
 end
 local status=code:match('^mcp_http_(40[13])$')
 if status then
  return {word='token refused',why='token refused: '..upstream..' answered '..status..' to '..tostring(entry),next='replace it: '..login}
 end
 -- The client talks to nobody but the vault on this path, so a connection that failed is the vault's.
 if code=='fetch failed' or code:find('ECONNREFUSED',1,true) or (cause and cause:find('ECONNREFUSED',1,true)) then
  return {word='vault down',why='vault down: wa-vault at '..vurl..' did not answer ('..(cause or code)..'); nothing was asked or sent',next='start the wa-vault service, then /mcp '..id..' probe'}
 end
 return nil
end
M.vault_reason=vault_reason
function M.reason(row)
 if type(row)~='table' then return nil end
 local definition=type(row.definition)=='table' and row.definition or {}
 local id=tostring(definition.id or row.id or '?')
 local probe_cmd='/mcp '..id..' probe'
 local probe=row.probe
 if row.enabled==true and type(row.probe_stale)=='table' then
  return {word='server changed',why='its tool list changed since the last probe ('..tostring(row.probe_stale.error or 'schema_changed')..'); a call refuses until it is probed again',next=probe_cmd}
 end
 if row.enabled==true and type(probe)=='table' and probe.ok==true then
  local call=row.last_call
  if type(call)=='table' and call.ok==false and call.error then
   local vault=type(definition.vault_headers)=='table' and vault_reason(definition,row,call,id) or nil
   if vault then return vault end
   return {word='call failed',why='its last call answered '..tostring(call.error),next=probe_cmd}
  end
  return nil
 end
 if type(probe)~='table' then
  return {word='not probed',why='it was added but never probed, so nothing is known about it yet',next=probe_cmd}
 end
 if probe.ok==true then
  local discovered=type(probe.tools)=='table' and #probe.tools or 0
  local approved=0;for _ in pairs(type(definition.tools)=='table' and definition.tools or {})do approved=approved+1 end
  return {word='disabled',why=('its last probe passed (%d tool%s discovered, %d approved), and it is turned off'):format(discovered,discovered==1 and '' or 's',approved),next='/mcp '..id..' on'}
 end
 local code=tostring(probe.error or 'probe_failed')
 local cause=probe.cause and tostring(probe.cause) or nil
 local where=definition.transport=='http' and endpoint(definition) or tostring(definition.program or '?')
 if type(definition.vault_headers)=='table' then
  local vault=vault_reason(definition,row,probe,id)
  if vault then return vault end
 end
 if code=='missing_environment_reference' then
  local missing=missing_references(definition)
  local named=(cause and cause:match('^missing:(.+)$')) or (missing[1] and missing[1].variable)
  -- WHICH PROCESS LACKS IT (13/12, avell): each `wa` process reads ~/.wasm-agent/env ONCE, when it starts, so a
  -- variable added later reaches a restarted node and never an open chat. Measured: /mcp said "needs token" in two
  -- open chats while the node held the header, and the old sentence sent the reader to restart wa-serve - the one
  -- process that already had it. The sentence names the process that answered and the step that reaches it.
  local node=rawget(_G,'__wa_process_role')=='node'
  local process=node and 'the node\'s process (wa serve)' or 'this chat\'s process'
  local variable=named or 'the variable'
  local what
  for _,item in ipairs(missing)do if item.variable==named then what=item.field..' '..item.key..' reads '..item.variable..', which '..process..' does not have' end end
  what=what or (variable..' is not in the environment of '..process)
  local next_step=node
   and ('add '..variable..' to ~/.wasm-agent/env, restart wa serve (it reads that file once, at start), then '..probe_cmd)
   or ('a chat reads ~/.wasm-agent/env once, when it starts: if '..variable..' was added after this chat started, start a fresh chat; otherwise add it there first. Then '..probe_cmd)
  return {word='needs token',why=what..'; nothing was sent to '..where,next=next_step}
 end
 -- The far end refused a credential: the same words `mcp_command.credential_refused` reads (401, 403,
 -- unauthorized, login, credential, token expired), so the row's word and its reason cannot disagree.
 local lower=code:lower()
 if lower:find('401',1,true) or lower:find('403',1,true) or lower:find('unauthor',1,true) or lower:find('not logged in',1,true)
  or lower:find('login',1,true) or lower:find('credential',1,true) or lower:find('token expired',1,true) then
  local status_code=lower:match('mcp_http_(%d+)') or lower:match('(40[13])')
  return {word='needs token',why=where..(status_code and (' answered '..status_code) or ' refused the request')..': the credential was missing or refused ('..code..')',
   next='check the token the definition names, then '..probe_cmd}
 end
 if code=='fetch failed' or code:find('ECONNREFUSED',1,true) or code:find('ENOTFOUND',1,true) then
  return {word='not reachable',why='could not connect to '..where..' ('..(cause or 'no cause recorded')..')',next='start the server or fix the url, then '..probe_cmd}
 end
 if code:find('ENOENT',1,true) or tonumber(probe.server_exit_code)==-2 then
  return {word='no program',why=tostring(definition.program or '?')..' was not found on this node',next='fix the program path (an absolute path), then '..probe_cmd}
 end
 if probe.server_exit_code~=nil and tonumber(probe.server_exit_code)~=0 then
  local tail=first_line(probe.server_stderr_tail)
  -- THE STDERR LINE STAYS OFF THE LIST (Fable 03/12): /mcp and `wa mcp list` are the screens that get shared and
  -- pasted, and redaction only knows the secrets it was told about (a DATABASE_URL a program prints is not one).
  -- `why` - what every list surface reads - says where the line is; `detail` carries it, for the connector's page
  -- and the probe answer, redacted as before.
  local head=tostring(definition.program or '?')..' exited '..tostring(probe.server_exit_code)..' before answering '..tostring(probe.phase or 'initialize')
  return {word='exited '..tostring(probe.server_exit_code),why=head..(tail~='' and '; its stderr is on the connector\'s page' or ' (no stderr)'),detail=head..(tail~='' and (': '..tail) or ' (no stderr)'),next='run the command by hand to see it fail, fix it, then '..probe_cmd}
 end
 if code=='unsupported_mcp_content_type' or code=='unsupported_mcp_initialize' or code:find('^mcp_json') or code=='invalid_mcp_json' then
  return {word='not MCP',why=where..' answered, but not as an MCP server ('..code..')',next='check the url points at the MCP endpoint (often /mcp), then '..probe_cmd}
 end
 local status=code:match('^mcp_http_(%d+)$')
 if status then return {word='http '..status,why=where..' answered HTTP '..status,next=probe_cmd} end
 if code=='mcp_operation_unsettled' or code:find('timeout',1,true) or code:find('abort',1,true) then
  return {word='timed out',why=where..' did not finish '..tostring(probe.phase or 'the probe')..' in '..tostring(definition.timeout_seconds or 30)..' s',next=probe_cmd}
 end
 return {word='failed',why='its probe answered '..code..(cause and (' ('..cause..')') or '')..(probe.phase and (' during '..tostring(probe.phase)) or ''),next=probe_cmd}
end
function M.inventory()
 local store=load_store();local servers={}
 for id,row in pairs(store.servers)do
  -- A stale connector is still enabled: the call it refused changed nothing about the operator's decision.
  -- Saying so here is what makes the refusal actionable instead of looking like a connector that went away.
  local observed=row.probe_stale and ('enabled, but its tool list changed since the last probe ('..tostring(row.probe_stale.error or 'schema_changed')..') - re-probe to approve it')
   or (row.probe and (row.probe.ok and 'last probe passed' or 'last probe failed') or 'not verified')
  local definition,probe,last_call=row.definition,row.probe,row.last_call
  -- A RETIRED connector (the WhatsApp family, since 11/11) is not a failing one: its program was removed
  -- from this tree, and what its last probe recorded - the command line with port 28787/8787, "stopped,
  -- port held by space-serve", "down ~37h" - is not a fact about this node any more. The row keeps what
  -- identifies it and what it used to offer, and drops the words that read as a live incident: measured
  -- 13/11, session b393f280 spent ten rounds chasing them instead of using the one surface.
  if M.whatsapp_family(id) then
   local kept={}
   for key,value in pairs(type(definition)=='table' and definition or {})do
    if key~='program' and key~='args' and key~='env' then kept[key]=value end
   end
   kept.retired=true
   definition=kept
   probe=type(probe)=='table' and {ok=false,retired=true,tools=probe.tools} or nil
   last_call=nil
   observed='retired: the Go connector was removed on 11/11; WhatsApp is mcp_whatsapp_*'
  end
  -- vault_approved: the operator has started this connector at its own terminal, which is what lets the
  -- kernel inject the entry it names (M.names_vault). Carried here so /mcp can say which state a connector
  -- that names vault entries is in; absent for every definition that names none.
  servers[#servers+1]={id=id,name=row.definition.name or id,definition=definition,enabled=row.enabled==true,revision=row.revision,
   write_lanes=row.write_policy and row.write_policy.lanes,probe=probe,probe_stale=row.probe_stale,last_call=last_call,session_mode='read-reuse/write-request',observed_status=observed,
   vault_approved=(M.names_vault(row.definition) and (row.vault_approved==true or nil)) or nil,
   -- Who created it ('model' or 'person'; no record is a person's): what a model's remove is decided on.
   created_by=M.creator(row),created_peer=M.creator(row)=='peer' and row.created_peer or nil,
   -- The reason a connector is not connected and the next step (M.reason), and when the last probe ran.
   reason=(not M.whatsapp_family(id)) and M.reason(row) or nil,probe_at=row.probe_at}
 end
 table.sort(servers,function(a,b)return a.id<b.id end)
 return {ok=true,revision=store.revision,servers=servers,templates={},can_manage=true,schema_faults=M.SCHEMA_FAULTS,
  adapters={{id='whatsapp',name='WhatsApp',profile_managed=true,capabilities={'scoped linked-device journal reads','explicit self/target identity','draft visibility unsupported; general sends refused'},note='Linked-device connector only. Private deterministic transcript policy is activated by the operator separately; no generic send authority, Chrome fallback or automatic wake.'}},
  note='Explicit trusted connectors; last probe is not live health. Approved reads may reuse idle-bounded sessions; writes and WhatsApp stay request-scoped. Jobs owns wakes.'}
end
-- The model's `mcp` list (operator 17/11): one compact row per connector - what it is, how it starts and
-- which tools it approved - instead of the inventory, which carried each tool's schema in the probe, the
-- stale probe and the definition (140 KB for two servers). Schemas are searchTools' job; `id` gives that
-- one connector's full inventory row.
function M.summary(id)
 local inventory=M.inventory();local rows={}
 for _,server in ipairs(inventory.servers or {})do
  if id==nil or server.id==id then
   if id~=nil then return {ok=true,revision=inventory.revision,server=server} end
   local d=type(server.definition)=='table' and server.definition or {}
   local tools=type(d.tools)=='table' and d.tools or {}
   local count=0;for _ in pairs(tools)do count=count+1 end
   rows[#rows+1]={id=server.id,name=server.name,enabled=server.enabled,transport=d.transport,program=d.program,args=d.args,url=d.url,
    tools=tools,tool_count=count,status=server.observed_status,revision=server.revision}
  end
 end
 if id~=nil then return fail('unknown_mcp_connector',{id=id}) end
 return {ok=true,revision=inventory.revision,servers=rows,
  note='One row per connector. Tool schemas: searchTools("select:<names>"); a connector\'s full row: mcp({action:"list",id}).'}
end
-- A refusal with the one sentence a reader acts on (M.add and the model's put).
local function refused(error,sentence,extra)local out=extra or {};out.state=out.state or 'refused';out.note=sentence;return fail(error,out) end
-- ONE refusal for every 'read' that is not a person's confirmed grant (Fable's rulings 1 and 2, 03/12): a model's put
-- or add, and a terminal or chat add whose person did not type the confirmation (no tty, no chat input, a mismatch).
local function read_refusal(id,names)
 return refused('mcp_read_needs_user_door',('read skips the write gate, so only a person grants it, typing a confirmation at an interactive terminal (wa mcp add --read, or /mcp add --read in the chat): %s stays write-gated.'):format(table.concat(names,', ')),{id=id,tools=names})
end
M.read_refusal=read_refusal
-- WHO IS A PERSON: only a POSITIVE mark, set at a person's own door - ctx.operator (the chat's /mcp, chat.lua) or
-- ctx.person (the /mcp page, server.lua; the terminal after its typed confirmation, mcp_cli.lua). A ctx with no
-- mark - a model, a peer, a package, a script, anything added later - is not a person, so it is refused 'read'.
-- Fail closed (security-lane read of C3.1): the model mark alone failed open for every door that forgot it.
local function is_person(ctx)return type(ctx)=='table' and (ctx.operator==true or ctx.person==true) end
M.is_person=is_person
-- The one sentence for a name that is taken, at add and at a model's put (Fable's ruling 4, exact words).
local function exists_refusal(id)return refused('mcp_connector_exists',tostring(id)..' exists; remove it first or pick another name',{id=id}) end
-- WHO CREATED A ROW, from POSITIVE marks only (Fable's read of C3, same inversion as is_person): 'person' when
-- is_person(ctx), 'peer' when ctx.peer names one (its id kept in created_peer), else 'model' - the lowest, so a door
-- that forgets its mark is recorded as a model, never as a person. A row with no record predates this and is a
-- person's.
local function creator_of(ctx)
 if is_person(ctx) then return 'person',nil end
 if type(ctx)=='table' and ctx.peer~=nil and ctx.peer~=false and tostring(ctx.peer)~='' then return 'peer',tostring(ctx.peer) end
 return 'model',nil
end
function M.creator(row)
 if type(row)~='table' or row.created_by==nil then return 'person' end
 if row.created_by=='peer' or row.created_by=='model' then return row.created_by end
 return 'person'
end
-- May this ctx overwrite or remove this row? A person any row; a peer only a row that same peer created; anything
-- else only a row a model created. Overwrite and remove share it: remove + add is the overwrite by another road.
local function may_replace(ctx,row)
 local who,peer=creator_of(ctx)
 local owner=M.creator(row)
 if who=='person' then return true end
 if who=='peer' then return owner=='peer' and row.created_peer==peer end
 return owner=='model'
end
-- A definition from a peer, made write-gated in place: every 'read' becomes 'write'. Answers the sorted names it
-- changed, or nil. The one owner of "a peer never delivers read" (access.lua apply, federation.lua import_here).
function M.write_gated(definition)
 if type(definition)~='table' or type(definition.tools)~='table' then return nil end
 local changed={}
 for name,effect in pairs(definition.tools)do if effect=='read' then changed[#changed+1]=name end end
 if #changed==0 then return nil end
 local copy={};for name,effect in pairs(definition.tools)do copy[name]=effect=='read' and 'write' or effect end
 definition.tools=copy;table.sort(changed);return changed
end
-- One connector for a reader about to call it (tools.mcp.describe, C3.2): its summary row and, per approved tool, the
-- plain name it is called by, its tier and the schema its server declared - what searchTools("select:...") would
-- answer for each, without first knowing the names.
function M.describe(id)
 local listed=M.summary()
 local compact;for _,server in ipairs(listed.servers or {})do if server.id==id then compact=server end end
 if not compact then return fail('unknown_mcp_connector',{id=id}) end
 local row=load_store().servers[id]
 local approved=type(row.definition.tools)=='table' and row.definition.tools or {}
 local tools={}
 for _,tool in ipairs(type(row.probe)=='table' and row.probe.tools or {})do if approved[tool.name] then
  local ok,parameters=pcall(json.raw,tool.input_schema_json)
  tools[#tools+1]={name=M.stem(id,tool.name),tool=tool.name,effect=approved[tool.name],description=tool.description,parameters=ok and type(parameters)=='table' and parameters or nil}
 end end
 table.sort(tools,function(a,b)return a.name<b.name end)
 return {ok=true,revision=listed.revision,server=compact,tools=tools}
end
function M.control(args,ctx)
 args=args or {};ctx=ctx or {};if ctx.role~='master' and ctx.role~='admin' then return fail('forbidden') end
 if ctx.subagent then return fail('mcp_management_forbidden_for_subagent') end
 local action=args.action or 'list';if action=='list' then return M.inventory() end
 local store,raw=load_store()
 if args.expected_revision~=store.revision then return fail('mcp_store_revision_changed',{revision=store.revision}) end
 if action=='put' then
  local problem=M.validate(args.definition);if problem then return fail(problem) end
  local vault=M.names_vault(args.definition)
  -- Read it the other way round: no operator context and no peer means a MODEL asked. A definition that
  -- makes the kernel inject a vault value is never a model's to write.
  if vault and not is_operator(ctx) and not ctx.peer then return vault_gate({definition=args.definition},ctx,args.definition.id) end
  -- 'read' is the tier the tool-call gate never asks about (tools.lua, mcp.is_read) and the one whose sessions are
  -- reused, so it is a person's grant, never a model's (Fable's ruling 1, 03/12). Until C3.1 a model's put with
  -- tools:{x:'read'} wrote it and the next enable made x ungated. Only a marked person may write it (is_person).
  if not is_person(ctx) and not top_session(ctx) then
   local reads={};for name,effect in pairs(args.definition.tools)do if effect=='read' then reads[#reads+1]=name end end
   if #reads>0 then table.sort(reads);return read_refusal(args.definition.id,reads) end
  end
  -- NOBODY OVERWRITES A ROW IT MAY NOT REPLACE (security-lane read D; Fable: fail closed): a put on an existing id
  -- replaces the whole row. A person may; a peer only its own row; anything else only a model's row. Otherwise it
  -- is refused with add's sentence.
  local existing=store.servers[args.definition.id]
  if existing and not may_replace(ctx,existing) then return exists_refusal(args.definition.id) end
  return mutate(raw,function(current)
   local old=current.servers[args.definition.id]
   -- Inert either way: even the operator's own definition carries no approval until the operator starts it
   -- (/mcp <id> probe, then on), so a registry written by an older binary - or by a peer's import - cannot
   -- become a launch path by itself.
   -- created_by: who wrote this row (creator_of: person, peer with created_peer, else model). put and remove read it.
   local who,peer=creator_of(ctx)
   current.servers[args.definition.id]={definition=args.definition,enabled=false,vault_approved=false,revision=(old and old.revision or 0)+1,
    created_by=who,created_peer=peer}
   return {ok=true,id=args.definition.id,enabled=false,vault_env=vault or nil,
    note=(vault and ('names a vault entry: inert until the operator approves it (/mcp '..args.definition.id..' probe, then on)') or nil)}
  end)
 end
 local row=store.servers[args.id];if not row then return fail('unknown_mcp_server') end
 -- Node-local policy only: never part of a definition, share or discovery response.
 if action=='lanes' then
  if not is_person(ctx) or ctx.model or ctx.peer or ctx.lanes_confirmed~=true then return fail('mcp_lanes_need_operator') end
  if type(args.lanes)~='table' then return fail('invalid_mcp_lanes') end
  local policy
  if next(args.lanes) then
   if not (row.enabled and row.probe and row.probe.ok and row.probe.schema_hash) or row.probe_stale then return fail('mcp_probe_required') end
   local lanes={}
   for name,lane in pairs(args.lanes) do
    if type(name)~='string' or row.definition.tools[name]~='write' or type(lane)~='string' or not lane:match('^[1-8]$') then
     return fail('invalid_mcp_lane')
    end
    lanes[name]=lane
   end
   policy={lanes=lanes,schema=row.probe.schema_hash,generation=host.sha256(host.uuid())}
  end
  return mutate(raw,function(current)
   local target=current.servers[args.id]
   target.write_policy=policy;target.revision=(target.revision or 0)+1
   return {ok=true,id=args.id,lanes=args.lanes}
  end)
 end
 if action=='remove' then
  -- REMOVE FOLLOWS THE SAME OWNERSHIP AS OVERWRITE (Fable D+, fail closed): a person any row, a peer its own, anything
  -- else only a model's. Checked first, so the caller reads why and nothing about the row moves.
  if not may_replace(ctx,row) then
   local by=creator_of(ctx)=='peer' and 'was not added by this peer, so it cannot remove it' or 'was not added by a model, so a model cannot remove it'
   return refused('mcp_remove_needs_user_door',tostring(args.id)..' '..by..': ask the user to remove it (/mcp or wa mcp).',{id=args.id})
  end
  -- Removal is the one action that leaves nothing to inspect, so it refuses an enabled connector:
  -- turn it off first, which is already durable and visible, and then drop the dead definition.
  if row.enabled then return fail('mcp_server_enabled_disable_first') end
  return mutate(raw,function(current)current.servers[args.id]=nil;return {ok=true,id=args.id,removed=true}end)
 end
 if action=='enable' or action=='disable' then
  -- The manifest the operator's "on" records, computed ONCE: the coverage refusal comes before the
  -- registry is touched, and the row stores the same digest that was checked.
  local approval
  if action=='enable' then
   local gate=vault_gate(row,ctx,args.id);if gate then return gate end
   if is_operator(ctx) and M.names_vault(row.definition) then
    -- The operator's own voucher for a native binary: --native names the program they vouch for, recorded
    -- with its sha256 so replacing the bytes voids the approval.
    local voucher=args.native and M.native_voucher(args.native)
    if args.native and not voucher then return fail('mcp_vault_native_unreadable',{id=args.id,note='--native names a program that cannot be read, so nothing is approved: '..tostring(args.native)}) end
    approval=M.vault_manifest(row.definition,M.script_dir(),voucher)
    local uncovered=coverage_refusal(args.id,approval);if uncovered then return uncovered end
   end
  end
  if action=='enable' and (not row.probe or row.probe.ok~=true or not row.probe.schema_hash)then return fail('mcp_probe_required') end
  if action=='enable' then
   local found,total={},0;for _,tool in ipairs(row.probe.tools or {})do if row.definition.tools[tool.name] then found[tool.name]=true;total=total+#(tool.input_schema_json or '')+#tostring(tool.description or '') end end
   for name in pairs(row.definition.tools)do if not found[name] then return fail('mcp_approved_tool_missing:'..name) end end
   if total>131072 then return fail('mcp_selected_schema_budget_exceeded',{bytes=total,maximum=131072}) end
  end
  return mutate(raw,function(current)
   current.servers[args.id].enabled=action=='enable'
   if action=='enable' then
    current.servers[args.id].probe_stale=nil
    -- The operator's own "on" is the approval a vault connector waits for - and it records WHAT it
    -- approves (M.vault_manifest), so a script or an argument changed later voids it.
    if is_operator(ctx) and M.names_vault(row.definition) then
     current.servers[args.id].vault_approved=true
     current.servers[args.id].vault_approval=approval or M.vault_manifest(current.servers[args.id].definition,M.script_dir(),args.native and M.native_voucher(args.native))
    end
   end
   return {ok=true,id=args.id,enabled=action=='enable',vault_approved=current.servers[args.id].vault_approved==true or nil}
  end)
 elseif action=='probe' then
  -- The gate is BEFORE invoke: an unapproved vault connector is never launched, so the value is never
  -- handed to a program a model chose.
  local gate=vault_gate(row,ctx,args.id);if gate then return gate end
  -- A probe is the operator's own act and what records the approval, so the coverage check is here too:
  -- nothing is probed, and no digest is recorded, for a connector whose code cannot be closed.
  local approval
  if is_operator(ctx) and M.names_vault(row.definition) then
   local voucher=args.native and M.native_voucher(args.native)
   if args.native and not voucher then return fail('mcp_vault_native_unreadable',{id=args.id,note='--native names a program that cannot be read, so nothing is approved: '..tostring(args.native)}) end
   approval=M.vault_manifest(row.definition,M.script_dir(),voucher)
   local uncovered=coverage_refusal(args.id,approval);if uncovered then return uncovered end
  end
  local answer=M.invoke({action='probe',server=row.definition,vault_approval=approval},ctx)
  -- A fresh probe is the one operation that may replace the cached catalogue, so it is also what clears a
  -- staleness note: the next call is measured against the list this probe just read.
  local saved=mutate(raw,function(current)
   current.servers[args.id].probe=answer;current.servers[args.id].probe_stale=nil;current.servers[args.id].enabled=false
   current.servers[args.id].probe_at=host.now()
   if approval then
    current.servers[args.id].vault_approved=true
    current.servers[args.id].vault_approval=approval
   end
   return {ok=true}
  end)
  if not saved.ok then answer.registry_observation_error=saved.error end
  -- The sentence the list will show, in the answer that produced it: the chat and /mcp say the same thing.
  if answer.ok~=true then
   local okr,after=pcall(load_store)
   local reason=M.reason(okr and after.servers[args.id] or {definition=row.definition,probe=answer})
   if reason then answer.reason=reason.detail or reason.why;answer.next=reason.next;answer.state_word=reason.word end
  end
  return answer
 end
 return fail('unknown_mcp_action')
end
-- The connector ids whose tools are the WhatsApp surface, and are therefore NOT published through a
-- namespace.
--
-- Since 11/11 (#118) WhatsApp has exactly one surface on every node, `mcp_whatsapp_<verb>`
-- (`lua/core/whatsapp.lua`), with the same names everywhere and no hash suffix. A registry connector
-- in this family - `whatsapp_native`, `whatsapp_wasm`, `whatsapp` - would publish the same questions a
-- second time as `mcp_whatsapp_native_read_newest_47452e4e`, which is the spelling a model burned six
-- calls on before guessing a phone number (session 570a0da0). It stays in the registry, it can still be
-- probed and its rows can still be disabled by the operator, but its tools are not offered to the model
-- and a call to one is refused with the name to use instead. The half that `mcp_command.lua` shows is
-- the `/mcp` view, which says `superseded_by_mcp_whatsapp` rather than pretending they are callable.
-- CREATION PROBES BEFORE IT LISTS (mission mcp-creation-is-boring, item 2): the door a model or a person uses
-- to add a connector writes the definition (still disabled, exactly as `put`) and probes it at once, so the
-- answer already says one of two plain things - "probed: N tools discovered, M approved, turn it on with ..." or
-- the reason and the next step (M.reason) - and the row /mcp lists carries what the probe found, never a bare
-- "not probed". A definition that names a vault entry is not probed here: that probe is the operator's own act
-- (vault_gate), and the put's own note already says so. `control('put')` stays the bare registry write.
function M.create(args,ctx)
 local put=M.control(args,ctx)
 if type(put)~='table' or put.ok~=true or put.vault_env or type(args)~='table' or type(args.definition)~='table' then return put end
 local id=args.definition.id
 local okr,store=pcall(load_store)
 if not okr then return put end
 local probe=M.control({action='probe',id=id,expected_revision=store.revision},ctx)
 local ok2,after=pcall(load_store)
 local row=ok2 and after.servers[id] or nil
 local approved=0;for _ in pairs(type(args.definition.tools)=='table' and args.definition.tools or {})do approved=approved+1 end
 local discovered=type(probe)=='table' and type(probe.tools)=='table' and #probe.tools or 0
 put.revision=ok2 and after.revision or put.revision
 put.probe={ok=type(probe)=='table' and probe.ok==true,error=type(probe)=='table' and probe.error or nil,cause=type(probe)=='table' and probe.cause or nil,
  discovered=discovered,approved=approved,callable_now=0}
 local reason=M.reason(row)
 if reason then put.state_word=reason.word;put.reason=reason.detail or reason.why;put.next=reason.next end
 put.note=(put.probe.ok and ('probed: %d tool%s discovered, %d approved; nothing is callable until it is turned on (%s)'):format(
   discovered,discovered==1 and '' or 's',approved,reason and reason.next or ('/mcp '..id..' on')))
  or ('not connected: '..tostring(reason and (reason.detail or reason.why) or put.probe.error)..'. Next: '..tostring(reason and reason.next or ('/mcp '..id..' probe')))
 return put
end
-- ADD: THE ONE OWNER OF "MAKE THIS CONNECTOR CALLABLE" (mission mcp-in-run, C3.1; Fable's rulings 03/12). Every door
-- calls it: the model's tools.mcp({action:'add'}) (lua/core/tools.lua), /mcp add in the chat and wa mcp add at the
-- terminal (lua/core/mcp_cli.lua through lua/core/mcp_command.lua). It is put -> probe -> approve -> enable, each
-- step through the registry's own path (M.control), so validation, the CAS and the probe-required enable are the
-- ones every other write meets.
--
--   * APPROVAL: every tool the probe discovered is approved as 'write' (the request-scoped tier, which the
--     tool-call gate asks about). The caller's tools map may NARROW that set; 'read' (no gate, reused sessions)
--     is granted only by a person who typed the confirmation naming the connector and the tools
--     (ctx.read_confirmed, set by lua/core/mcp_cli.lua after an interactive terminal or the chat's own input
--     answered it, which is also what marks the ctx a person's - is_person). Anything else asking for 'read' - a
--     model, a peer, a pipe, a script, a ctx with no mark - is refused before anything is written. readOnlyHint
--     grants nothing.
--   * token: the vault entry an http connector's token lives under (C2c). The connector is written OFF with
--     vault_headers = {[header or Authorization] = token}, nothing is sent anywhere, and the answer is needs_token
--     with the destination host: the user enters the value once at their own chat (/mcp <id> login), never here.
--   * A name already in the registry is refused ("<name> exists; remove it first or pick another name"): add
--     never overwrites a connector someone approved.
--   * A STEM COLLISION is refused: the plain name mcp_<id>_<tool> must stay one connector's, so the hash never
--     has to be typed. Nothing is kept.
--   * A connector that names a vault entry is not added here: the operator starts it (vault_gate), and its
--     token flow is C2's. The answer is that state, and nothing is written.
--   * A server that does not answer is kept DISABLED with M.reason's sentence (exactly as a put), so /mcp shows
--     why and the next step is a probe.
-- The answer is one sentence a model reads: "<id>: on, N tools (write-gated)".
local ADD_FIELDS={id=true,name=true,url=true,command=true,token=true,header=true,cwd=true,env=true,headers=true,vault_env=true,timeout_seconds=true,tools=true,read=true}
local function sorted_names(map)local list={};for key in pairs(map)do list[#list+1]=key end;table.sort(list);return list end
local function stem_owner(store,id,approved)
 local mine={}
 for _,name in ipairs(approved)do
  local stem=M.stem(id,name)
  if mine[stem] and mine[stem]~=name then return stem,'mcp_'..id..'_'..mine[stem] end
  mine[stem]=name
 end
 for other,row in pairs(store.servers)do if other~=id then
  local tools=type(row.definition)=='table' and type(row.definition.tools)=='table' and row.definition.tools or {}
  for name in pairs(tools)do local stem=M.stem(other,name);if mine[stem] then return stem,M.namespace(other,name) end end
 end end
end
function M.add(args,ctx)
 args=type(args)=='table' and args or {};ctx=ctx or {}
 if ctx.role~='master' and ctx.role~='admin' then return fail('forbidden') end
 if ctx.subagent then return fail('mcp_management_forbidden_for_subagent') end
 for key in pairs(args)do if not ADD_FIELDS[key] then return refused('unsupported_mcp_add_field:'..tostring(key),'add takes name, url or command, and optionally token, tools, cwd, env, headers, timeout_seconds; '..tostring(key)..' is not one of them.') end end
 local id=args.name or args.id
 if args.name~=nil and args.id~=nil and args.name~=args.id then return refused('invalid_mcp_id','name and id differ: give one.') end
 local def={id=id,cwd=args.cwd,env=args.env,headers=args.headers,vault_env=args.vault_env,timeout_seconds=args.timeout_seconds,tools={}}
 if args.url~=nil and args.command~=nil then return refused('mcp_add_needs_url_or_command','give a url or a command, not both.') end
 if args.url~=nil then def.transport='http';def.url=args.url
 elseif type(args.command)=='table' and type(args.command[1])=='string' then
  def.transport='stdio';def.program=args.command[1];def.args={}
  for index=2,#args.command do def.args[#def.args+1]=args.command[index] end
 elseif type(args.command)=='string' and args.command~='' then def.transport='stdio';def.program=args.command;def.args={}
 else return refused('mcp_add_needs_url_or_command','add needs a url (http) or a command ([program, ...args], stdio).') end
 local problem=M.validate(def);if problem then return refused(problem,'the connector was not added: '..problem..'.',{id=id}) end
 -- The caller's approvals, checked before anything is written. tools narrows; read (a list) marks names read.
 local wanted,reads=nil,{}
 if args.tools~=nil then
  if type(args.tools)~='table' then return refused('invalid_mcp_tool_permission','tools maps a tool name to read or write.') end
  wanted={}
  for name,effect in pairs(args.tools)do
   if type(name)~='string' or name=='' or (effect~='read' and effect~='write') then return refused('invalid_mcp_tool_permission','tools maps a tool name to read or write.') end
   wanted[name]=effect;if effect=='read' then reads[#reads+1]=name end
  end
 end
 if args.read~=nil then
  if not dense(args.read,128) then return refused('invalid_mcp_tool_permission','read lists tool names.') end
  for _,name in ipairs(args.read)do reads[#reads+1]=name;if wanted then wanted[name]='read' end end
 end
 table.sort(reads)
 if #reads>0 and not top_session(ctx) and (not is_person(ctx) or ctx.read_confirmed~=true) then return read_refusal(id,reads) end
 if args.token~=nil then
  if type(args.token)~='string' or not args.token:match('^[%w._-]+$') or #args.token>128 then return refused('invalid_mcp_token_name','token names the vault entry the token is kept under (letters, digits, . _ -), never the value.',{id=id}) end
  if def.transport~='http' then return refused('mcp_vault_headers_require_http','a token is kept by wa-vault for an http connector only; '..id..' was not added.',{id=id}) end
  local header=args.header or 'Authorization'
  if type(header)~='string' then return refused('invalid_mcp_vault_headers','header is a header name, such as Authorization.',{id=id}) end
  def.vault_headers={[header]=args.token}
  local bad=M.validate(def);if bad then return refused(bad,'the connector was not added: '..bad..'.',{id=id}) end
  local okr,store=pcall(load_store);if not okr then return fail(tostring(store)) end
  if store.servers[id] then return exists_refusal(id) end
  if wanted then def.tools=wanted end
  local put=M.control({action='put',definition=def,expected_revision=store.revision},ctx)
  if type(put)~='table' or put.ok~=true then return put end
  local _,destination,authority=url_parts(def.url)
  -- WHO TYPES THE VALUE (rulings 4 and 7): the user, once, at an interactive chat - never this door, never a model.
  return {ok=true,id=id,state='needs_token',asked='user',outcome='not_submitted',tool_call_issued=false,
   token={name=args.token,header=header,destination_host=authority or destination},next='/mcp '..id..' login',
   note=id..' was added, off, and needs token '..args.token..' for '..tostring(authority or destination)..': the user enters it once with /mcp '..id..' login (the value never passes through this chat); nothing was sent.'}
 end
 if M.names_vault(def) and not top_session(ctx) then
  return refused('mcp_vault_env_requires_operator',id..' names a vault entry, so the operator starts it at their own terminal; add does not.',{id=id,state='needs_operator',outcome='not_submitted',tool_call_issued=false})
 end
 local okr,store=pcall(load_store);if not okr then return fail(tostring(store)) end
 if store.servers[id] then
  return exists_refusal(id)
 end
 local put=M.control({action='put',definition=def,expected_revision=store.revision},ctx)
 if type(put)~='table' or put.ok~=true then return put end
 local function drop()
  local ok,now=pcall(load_store);if not ok or not now.servers[id] then return end
  M.control({action='remove',id=id,expected_revision=now.revision},ctx)
 end
 store=load_store()
 local probe=M.control({action='probe',id=id,expected_revision=store.revision},ctx)
 if type(probe)~='table' or probe.ok~=true then
  local reason=M.reason(load_store().servers[id]) or {}
  local state=reason.word=='needs token' and 'needs_token' or 'not_connected'
  return fail(type(probe)=='table' and probe.error or 'mcp_probe_failed',{id=id,state=state,state_word=reason.word,why=reason.detail or reason.why,next=reason.next,
   note=id..': not connected - '..tostring(reason.why or (type(probe)=='table' and probe.error) or 'the probe failed')..'. Next: '..tostring(reason.next or ('/mcp '..id..' probe'))})
 end
 local discovered={};for _,tool in ipairs(probe.tools or {})do if type(tool.name)=='string' then discovered[tool.name]=true end end
 local approved={}
 if wanted then
  for name,effect in pairs(wanted)do
   if not discovered[name] then drop();return refused('mcp_approved_tool_missing:'..name,id..' has no tool named '..name..'; it lists '..table.concat(sorted_names(discovered),', ')..'. Nothing was added.',{id=id}) end
   approved[name]=effect
  end
 else
  for name in pairs(discovered)do approved[name]='write' end
  for _,name in ipairs(reads)do
   if not discovered[name] then drop();return refused('mcp_approved_tool_missing:'..name,id..' has no tool named '..name..'; it lists '..table.concat(sorted_names(discovered),', ')..'. Nothing was added.',{id=id}) end
   approved[name]='read'
  end
 end
 local names=sorted_names(approved)
 store=load_store()
 local stem,owner=stem_owner(store,id,names)
 if stem then drop();return refused('mcp_stem_collision','stem '..stem..' is already '..owner..'\'s; pick another name. Nothing was added.',{id=id,stem=stem,owner=owner}) end
 local _,raw=load_store()
 local saved=mutate(raw,function(current)
  local row=current.servers[id];if not row then return fail('unknown_mcp_server') end
  row.definition.tools=approved;row.revision=(row.revision or 0)+1;return {ok=true}
 end)
 if not saved.ok then return saved end
 store=load_store()
 local on=M.control({action='enable',id=id,expected_revision=store.revision},ctx)
 local plain={};local read_count=0
 for _,name in ipairs(names)do plain[#plain+1]=M.stem(id,name);if approved[name]=='read' then read_count=read_count+1 end end
 local after=load_store()
 if type(on)~='table' or on.ok~=true then
  return fail(type(on)=='table' and on.error or 'mcp_enable_failed',{id=id,state='off',tools=plain,revision=after.revision,
   note=id..': off - probed, '..#names..' tool'..(#names==1 and '' or 's')..' approved, but it was not turned on ('..tostring(type(on)=='table' and on.error)..').'})
 end
 local gate=read_count==0 and 'write-gated' or (read_count..' read, '..(#names-read_count)..' write-gated')
 return {ok=true,id=id,state='on',tools=plain,revision=after.revision,
  note=('%s: on, %d tool%s (%s)'):format(id,#names,#names==1 and '' or 's',gate)}
end
-- AFTER THE USER STORED A TOKEN (C2c): probe through the vault, approve what it lists when nothing is approved yet
-- (every tool 'write', as add does), and turn it on. One sentence back: "<id>: listed, N tools, on", or the reason.
function M.token_stored(id,ctx)
 ctx=ctx or {}
 local okr,store=pcall(load_store);if not okr then return fail(tostring(store)) end
 local row=store.servers[id];if type(row)~='table' then return fail('unknown_mcp_server',{id=id}) end
 local probe=M.control({action='probe',id=id,expected_revision=store.revision},ctx)
 if type(probe)~='table' or probe.ok~=true then
  local reason=M.reason(load_store().servers[id]) or {}
  return fail(type(probe)=='table' and probe.error or 'mcp_probe_failed',{id=id,state_word=reason.word,why=reason.detail or reason.why,next=reason.next,
   note=id..': stored, not connected - '..tostring(reason.why or (type(probe)=='table' and probe.error) or 'the probe failed')..'. Next: '..tostring(reason.next or ('/mcp '..id..' probe'))})
 end
 local listed=0;local discovered={}
 for _,tool in ipairs(probe.tools or {})do if type(tool.name)=='string' then discovered[tool.name]=true;listed=listed+1 end end
 if next(type(row.definition.tools)=='table' and row.definition.tools or {})==nil and listed>0 then
  local _,raw=load_store()
  local saved=mutate(raw,function(current)
   local now=current.servers[id];if not now then return fail('unknown_mcp_server') end
   local approved={};for name in pairs(discovered)do approved[name]='write' end
   now.definition.tools=approved;now.revision=(now.revision or 0)+1;return {ok=true}
  end)
  if not saved.ok then return saved end
 end
 local on=M.control({action='enable',id=id,expected_revision=load_store().revision},ctx)
 if type(on)~='table' or on.ok~=true then
  return fail(type(on)=='table' and on.error or 'mcp_enable_failed',{id=id,state='off',tools_discovered=listed,
   note=id..': stored and listed '..listed..' tool'..(listed==1 and '' or 's')..', but not turned on ('..tostring(type(on)=='table' and on.error)..')'})
 end
 return {ok=true,id=id,state='on',tools_discovered=listed,note=('%s: listed, %d tool%s, on'):format(id,listed,listed==1 and '' or 's')}
end
function M.whatsapp_family(id)
 return type(id)=='string' and (id=='whatsapp' or id:sub(1,9)=='whatsapp_')
end
-- Every connector tool's schema this node could not read, by catalogue name, from the last
-- `M.schemas()`: `{name=..., connector=..., error='mcp_cached_schema_invalid'}`.
--
-- A cached probe whose `inputSchema` cannot be read as a JSON object is a tool nobody can call safely:
-- the schema is what guards its arguments, and offering it without one invites a call the server refuses
-- (or worse, one it accepts and should not have). So it is not offered - and the reason is kept HERE
-- rather than thrown, because one connector's bad cache must not take the node's whole tool list down
-- with it. `M.inventory()` carries the list, so `/mcp` can say which connector to re-probe.
M.SCHEMA_FAULTS = {}
function M.schema_faults() return M.SCHEMA_FAULTS end

-- Optional reverse index from this exact catalogue, never inferred from name prefixes.
function M.schemas(owners)
 local ready=query("SELECT name FROM sqlite_master WHERE type='table' AND name='meta'",{})
 if #ready==0 then return {} end -- schema-only bootstrap, not a cached empty store
 local store=load_store();local schemas,seen={},{};M.SCHEMA_FAULTS={}
 for id,row in pairs(store.servers)do if row.enabled and row.probe and row.probe.ok and not M.whatsapp_family(id) then
  for _,tool in ipairs(row.probe.tools or {})do if row.definition.tools[tool.name] then
   local name=M.namespace(id,tool.name);if seen[name]then error('mcp_namespace_collision') end;seen[name]=true
   -- The server's own bytes, kept exactly (`json.raw` is the validated raw-JSON carrier: a pydantic
   -- server stamps `$schema`/`$defs` inside its `inputSchema` and they must travel untouched), and a
   -- payload that is not a JSON object is refused BY NAME instead of published as an empty schema.
   -- Publishing `properties: {}` for a tool whose server declares properties is what made a model guess
   -- argument names on 13/11 (three refusals before it found `q`); a fault says which connector is
   -- unreadable, which is what the operator can act on. `scripts/test-tool-schema-fidelity.lua` proves
   -- the declaration reaches `searchTools`/`describeTool` intact.
   local ok,parameters=pcall(json.raw,tool.input_schema_json)
   if ok and type(parameters)=='table' then
    if owners then owners[name]=id end
    schemas[#schemas+1]={type='function',['function']={name=name,description='MCP '..id..' / '..tool.name..': '..tostring(tool.description or ''),parameters=parameters}}
   else
    M.SCHEMA_FAULTS[#M.SCHEMA_FAULTS+1]={name=name,connector=id,tool=tool.name,error='mcp_cached_schema_invalid'}
   end
  end end
 end end
 table.sort(schemas,function(a,b)return a['function'].name<b['function'].name end);return schemas
end
-- The `outputSchema` each offered connector tool declared at its last probe, by catalogue name (the
-- probe keeps the server's whole tool object, `mcp-client-core.mjs`/`components.rs`). Read only to print
-- a return shape in the connector index (lua/core/return_shapes.lua); never part of the catalogue, so
-- the declaration hash and what the provider is sent stay exactly as they were.
function M.output_schemas()
 local out={}
 local ready=query("SELECT name FROM sqlite_master WHERE type='table' AND name='meta'",{})
 if #ready==0 then return out end
 local store=load_store()
 for id,row in pairs(store.servers)do if row.enabled and row.probe and row.probe.ok and not M.whatsapp_family(id) then
  for _,tool in ipairs(row.probe.tools or {})do
   if row.definition.tools[tool.name] and type(tool.outputSchema)=='table' then out[M.namespace(id,tool.name)]=tool.outputSchema end
  end
 end end
 return out
end
function M.resolve_tool(name)
 local store=load_store()
 for id,row in pairs(store.servers)do if row.enabled and row.probe and row.probe.ok and not M.whatsapp_family(id) then
  for _,tool in ipairs(row.probe.tools or {})do if M.namespace(id,tool.name)==name and row.definition.tools[tool.name] then return id,row,tool,store end end
 end end
end
-- The one-surface replacement for a name this module no longer publishes: nil when the name is not a
-- WhatsApp connector's tool, and the `mcp_whatsapp_<verb>` to use when it is (`lua/core/whatsapp.lua`
-- owns the mapping, so the two cannot disagree).
function M.whatsapp_replacement(name)
 if type(name)~='string' or name:sub(1,4)~='mcp_' then return nil end
 local store=load_store()
 for id,row in pairs(store.servers)do if M.whatsapp_family(id) and row.probe then
  for _,tool in ipairs(row.probe.tools or {})do if M.namespace(id,tool.name)==name then
   local ok,replacement=pcall(function() return dofile('lua/core/whatsapp.lua').renamed(name) end)
   return ok and replacement or nil
  end end
 end end
end
function M.is_read(name)local id,row,tool=M.resolve_tool(name);return id~=nil and row.definition.tools[tool.name]=='read' end
-- What one tool call may change in the registry.
--
-- A call is evidence about the connector; it is never a reason to reverse the operator's decision. Until
-- 10/11 the call below did the opposite: an answer of `mcp_tool_schemas_changed` set `enabled=false` and
-- threw the cached probe away, so a connector the operator had enabled came back DISABLED with its tools
-- gone from the catalogue and nothing to re-enable it but a manual probe - measured on this node after a
-- deploy, where a cached probe that no longer matched the running runtime was reported exactly that way.
-- The refusal itself is safe and unchanged: `mcp_tool_schemas_changed` is answered before dispatch
-- (`tool_call_issued=false`), so nothing is issued against a catalogue nobody approved. What changes is the
-- side effect: the enable decision stays, the cached probe stays (its tools are still the approved ones),
-- and the staleness is recorded so `/mcp` and the inventory can say "re-probe" instead of "disabled".
-- A later passing call proves the catalogue matches again, and a probe or an enable clears the note.
function M.record_call(entry,answer)
 if type(entry)~='table' then return entry end
 answer=answer or {}
 entry.last_call={at=host.now(),ok=answer.ok,error=answer.error,outcome=answer.outcome,operation_id=answer.operation_id}
 if answer.error=='mcp_tool_schemas_changed' or answer.error=='mcp_catalogue_changing' then
  entry.probe_stale={at=host.now(),error=answer.error,operation_id=answer.operation_id}
 elseif answer.ok==true then
  entry.probe_stale=nil
 end
 return entry
end
-- A verified tool reply ends this dispatch, even when isError is true.
-- Do not label it effect:none: a tool may report a partial change. Keep
-- the claim and its serialization, but do not poison it on a script error.
function M.call(name,args,ctx)
 local generation
 local id,row,tool=M.resolve_tool(name);if not id then return fail('mcp_tool_not_approved') end
 -- Defence in depth: enable already refuses an unapproved vault connector, so a row that reaches here was
 -- approved by an operator - unless the registry was written before this gate existed. Then it refuses.
 local unapproved=vault_gate(row,ctx,id);if unapproved then return unapproved end
 if row.definition.tools[tool.name]=='write' and ctx and ctx.run_id then
  local policy=row.write_policy
  local lane=policy and not row.probe_stale and policy.schema==row.probe.schema_hash and policy.lanes[tool.name]
  local key='mcp:'..id
  local claimed
  if lane then claimed=resources.mcp_lane(ctx,key..':'..policy.generation..':'..lane)
  else claimed=resources.claim(ctx,{key}) end
  if not claimed.ok then return claimed end
  generation=ctx.resource_effect_generation or 0
  ctx.resource_effect_generation=generation+1
 end
 local options={action='call',server=row.definition,tool=tool.name,schema_hash=row.probe.schema_hash}
 -- The approval the kernel re-checks (docs/VAULT.md): the STORED digest, never one recomputed here, so an
 -- edit between this check and the launch is still caught by the bytes on disk.
 if M.names_vault(row.definition) then options.vault_approval=row.vault_approval end
 if row.definition.tools[tool.name]=='read' then
  options.persistent_read=true;options.read_tools={}
  for allowed,effect in pairs(row.definition.tools)do if effect=='read' then options.read_tools[#options.read_tools+1]=allowed end end
  table.sort(options.read_tools)
 end
 if ctx and ctx.tool_arguments_json then options.arguments_json=ctx.tool_arguments_json elseif next(args or {})then options.arguments=args end
 local answer=M.invoke(options,ctx)
 if generation and ctx.resource_effect_generation==generation+1 and read_sessions.write_answered(answer,options.schema_hash) then
  ctx.resource_effect_generation=generation
 end
 local current,raw=load_store();local same=current.servers[id]
 if same and same.revision==row.revision then
  local recorded=mutate(raw,function(value)
   local entry=M.record_call(value.servers[id],answer)
   return {ok=true,probe_stale=entry.probe_stale}
  end)
  if not recorded.ok then answer.registry_observation_error=recorded.error end
  if recorded.ok and recorded.probe_stale then answer.probe_stale=recorded.probe_stale end
 end
 return M.project(answer)
end
-- Catalogue/transport evidence stays exact on disk, outside ordinary model replies.
function M.project(answer)
 local out={ok=answer.ok,error=answer.error,phase=answer.phase,rpc_error=answer.rpc_error,outcome=answer.outcome,tool_call_issued=answer.tool_call_issued,evidence=answer.evidence,
  session_mode=answer.session_mode,reused=answer.reused,unsupported_content_types=answer.unsupported_content_types,content_delivery=answer.content_delivery,registry_observation_error=answer.registry_observation_error,
  reconciled=answer.reconciled,probe_stale=answer.probe_stale}
 if answer.result_json then out.result=json.raw(answer.result_json) elseif answer.result then out.result=answer.result end
 if not answer.evidence and not answer.result_json and not answer.result then out.detail=answer end
 return out
end
-- The WhatsApp facade (M.whatsapp) is gone with the Node bridge it spawned (10/11), and so is the
-- operator route that briefly replaced its send (retired 14/11, `lua/core/whatsapp.lua` M.RETIRED):
-- sends go through the one surface (`mcp_whatsapp_send`, gated by /approve) and reads through the
-- native index or the wa-whatsapp component. There is no MCP server in this process for WhatsApp.
return M
