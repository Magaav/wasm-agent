-- Conversation-owned delegation preference, not an automatic task router.
-- The coordinator assesses full conversation context before requesting any child.
--
-- The mode is permission plus one recorded decision. A turn is routed by the coordinator -
-- "direct" for a quick answer, a read-only inspection or a short one-step task it does here,
-- "delegate" for a concrete implementation or multi-step change it hands to a child - and an
-- effectful direct call is refused until that route exists. The floor reads the mode state,
-- the route record and the admission record only: never the user's text. It is not a router,
-- it starts nothing, and blind delegation is a failure, not the goal: a wrong route is a
-- recorded misroute, not a shortcut.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua')
local users=dofile('lua/core/users.lua')
local nodes=dofile('lua/core/nodes.lua')
local M={}
M.PROFILE='orchestration-worker'
local function key(id) return 'orchestration-mode:'..id end
local function admitted_key(id) return 'orchestration-admitted:'..id end
local function route_key(id) return 'orchestration-route:'..id end
function M.read(id)
  local raw=memory.meta_get(key(id))
  if not raw then return {enabled=false,revision=0,thread=id} end
  local ok,value=pcall(json.decode,raw)
  if not ok or type(value)~='table' or type(value.enabled)~='boolean' or type(value.revision)~='number'
      or value.revision<0 or value.revision%1~=0 then error('orchestration_mode_corrupt') end
  value.thread=id;return value
end
-- Can this session reach `subagent`? It must be in the session's catalogue and, when the session runs code
-- mode, its policy fact must let a script call it (lua/core/tool_policy.lua); without code mode, orchestration
-- declares it beside the other tools (lua/core/envelope.lua). Read on a copy of ctx: the code-mode pin writes
-- into the ctx it is given.
-- THE NODE'S OWN DEFAULT (Victor, 08/12): every node starts with top-level orchestration ON and a limit of
-- one running child per session, and the operator changes either on THAT node's /orchestration screen
-- (lua/core/orchestration_cli.lua). Nothing here is pushed to another node. Until the screen saves a value
-- the node reads the bootstrap below, whose limit is lua/core/tool_policy.lua's `subagent.top.limit`.
local NODE_KEY='orchestration-node-default'
local NODE_LIMIT_MAX=8
M.NODE_LIMIT_MAX=NODE_LIMIT_MAX
function M.node_default()
  local raw=memory.meta_get(NODE_KEY)
  if raw then
    local ok,value=pcall(json.decode,raw)
    if ok and type(value)=='table' and type(value.enabled)=='boolean' and tonumber(value.limit)
        and tonumber(value.limit)>=1 and tonumber(value.limit)<=NODE_LIMIT_MAX then
      return {enabled=value.enabled,limit=math.floor(tonumber(value.limit)),revision=tonumber(value.revision) or 0,source='set'}
    end
  end
  local fact=dofile('lua/core/tool_policy.lua').FACTS.subagent.top
  -- A node with no saved value may be started with WASM_AGENT_ORCHESTRATION_DEFAULT=off (a headless node, or a
  -- test row about something else that drives a fresh `wa chat` through effects); the screen's saved value wins.
  local from_env=tostring(host.getenv('WASM_AGENT_ORCHESTRATION_DEFAULT') or ''):lower()
  if from_env=='off' or from_env=='on' then
    return {enabled=from_env=='on',limit=tonumber(fact.limit) or 1,revision=0,source='environment'}
  end
  return {enabled=true,limit=tonumber(fact.limit) or 1,revision=0,source='bootstrap'}
end
-- The operator at THIS node only: never a child, never a peer's call, never a non-master role.
function M.set_node_default(args,ctx)
  ctx=ctx or {};args=args or {}
  if ctx.subagent or ctx.remote or not users.is_master(ctx.role) then return {error='orchestration_operator_only'} end
  if args.enabled~=nil and type(args.enabled)~='boolean' then return {error='orchestration_enabled_required'} end
  local limit=args.limit
  if limit~=nil then
    limit=tonumber(limit)
    if not limit or limit%1~=0 or limit<1 or limit>NODE_LIMIT_MAX then
      return {error='orchestration_limit_out_of_range: the subagent limit is a whole number from 1 to '..NODE_LIMIT_MAX,effect='none'}
    end
  end
  return memory.transaction(function()
    local current=M.node_default()
    local value={enabled=current.enabled,limit=current.limit,revision=current.revision+1}
    if args.enabled~=nil then value.enabled=args.enabled end
    if limit~=nil then value.limit=limit end
    memory.meta_set(NODE_KEY,json.encode(value))
    value.source='set'
    return {ok=true,node_default=value}
  end)
end
-- Written into a NEW top-level session by its interactive front door (wa chat, /new): the session then
-- carries its own setting, like one the operator toggled, so every reader of M.read is unchanged and a
-- session that already exists - or one a test, a wake or a peer starts - is never flipped by the default.
-- A role whose scripts cannot reach `subagent` is left off: the default never builds the 08/12 deadlock.
function M.apply_default(id,ctx)
  ctx=ctx or {}
  if ctx.subagent or ctx.remote or type(id)~='string' or id=='' then return nil end
  if memory.meta_get(key(id)) then return nil end
  local default=M.node_default()
  if not default.enabled then return nil end
  if dofile('lua/core/tool_policy.lua').fence('subagent',{role=ctx.role or 'master'}) then return nil,'subagent_fenced' end
  local value={enabled=true,revision=1,thread=id,source='node_default'}
  memory.meta_set(key(id),json.encode(value))
  return value
end
function M.reaches_subagent(ctx)
  local role=ctx.role or 'master'
  local probe={role=role,user_id=ctx.user_id,session_id=ctx.session_id}
  local listed=false
  for _,item in ipairs(dofile('lua/core/tools.lua').all(role,probe,memory)) do
    if (item['function'] or {}).name=='subagent' then listed=true;break end
  end
  if not listed then return false,'this session has no subagent tool' end
  local pinned_ok,pinned=pcall(dofile('lua/core/codemode_policy.lua').pin,memory,role,probe)
  if pinned_ok and type(pinned)=='table' and pinned.enabled then
    local fenced=dofile('lua/core/tool_policy.lua').fence('subagent',probe)
    if fenced then return false,'subagent cannot run inside this session\'s scripts ('..fenced..')' end
  end
  return true
end
function M.control(args,ctx)
  if ctx.subagent or ctx.remote or not users.is_master(ctx.role) or not nodes.is_master() then return {error='orchestration_operator_only'} end
  local parent=memory.session(ctx.session_id)
  if not parent or parent.user_id~=ctx.user_id or parent.objective=='subagent' then return {error='forbidden_parent_session'} end
  if args.mode_action=='get' or not args.mode_action then return {ok=true,orchestration=M.read(ctx.session_id),route=M.routing(ctx.session_id)} end
  return memory.transaction(function()
    local value=M.read(ctx.session_id)
    if args.mode_action~='toggle' and args.mode_action~='set' then return {error='invalid_orchestration_action'} end
    if args.revision~=value.revision then return {error='orchestration_mode_conflict',orchestration=value} end
    local enabled=args.enabled
    if args.mode_action=='toggle' then enabled=not value.enabled end
    if type(enabled)~='boolean' then return {error='orchestration_enabled_required'} end
    -- THE DEADLOCK GUARD (08/12): mode-on refuses every effect until a child exists, so a session that cannot
    -- reach `subagent` would be able to do nothing at all. Refused by name, before the mode is written.
    if enabled and not value.enabled then
      local reached,why=M.reaches_subagent(ctx)
      if not reached then
        return {error='orchestration_needs_subagent: '..why..' - orchestration would refuse every effect and could start no child',
          missing='subagent',effect='none',orchestration=value}
      end
    end
    value={enabled=enabled,revision=value.revision+1,thread=ctx.session_id}
    memory.meta_set(key(ctx.session_id),json.encode(value))
    return {ok=true,orchestration=value}
  end)
end
function M.is_task(text)
  local value=tostring(text)
  -- An appended session update is node state, not a task the reader asked for: it must not be read as
  -- a fresh instruction to route or delegate.
  return not value:match('^%[Sentinel notice%]') and not value:match('^%[Child completion notice%]')
    and not value:match('^%[session update%]')
end
-- Compatibility for old internal callers: mode is permission, never a dispatch.
-- A raw continuation cannot become a child before coordinator inference/context.
-- KEPT, not dead: `scripts/test-orchestration-mode.lua:25` calls it (five texts) and asserts nil.
function M.route() return nil end

-- The effects that are the *work*: writing files, running a command, changing a worktree and
-- landing a tip. Reads, discovery, memory and status stay direct.
-- `write_many`/`edit_many` are not entries: the batch tools were retired 12/11 (`lua/core/retired.lua`
-- refuses both names ahead of this guard), so a name no dispatch can reach does not belong here.
local DIRECT_EFFECT={write=true,edit=true,bash=true,shell=true,
  integrate=true,spell_run=true,operation=true,session_worktree=true}
-- Shell verbs whose whole effect is reading. Anything unlisted - an interpreter, a wrapper, a
-- heredoc - counts as an effect: a wrong "read-only" would let the work through, while a
-- wrong "effect" costs one refusal that names the required route.
local READ_VERBS={rg=true,grep=true,ls=true,cat=true,head=true,tail=true,wc=true,pwd=true,
  echo=true,printf=true,stat=true,file=true,diff=true,du=true,df=true,date=true,uname=true,
  basename=true,dirname=true,realpath=true,readlink=true,sha256sum=true,md5sum=true,
  sort=true,uniq=true,cut=true,tr=true,jq=true,column=true,test=true,['true']=true,['false']=true,
  nl=true,cd=true}
local GIT_READ={status=true,diff=true,log=true,show=true,['rev-parse']=true,['ls-files']=true,
  ['ls-tree']=true,['cat-file']=true,blame=true,describe=true,['show-ref']=true,
  ['for-each-ref']=true,grep=true,shortlog=true,['merge-base']=true,['diff-tree']=true,
  ['count-objects']=true}
local VERSION_ONLY={node=true,npm=true,cargo=true,go=true,python=true,python3=true,deno=true,
  bun=true,rustc=true}
-- `find` predicates that act instead of test: run a program, delete, or write a file.
local FIND_ACTS={['-exec']=true,['-execdir']=true,['-ok']=true,['-okdir']=true,['-delete']=true,
  ['-fls']=true,['-fprint']=true,['-fprint0']=true,['-fprintf']=true}
-- The environment prefixes a read may carry: locale, time zone and terminal presentation. Every
-- other name is refused - PATH/IFS, *_CONFIG_PATH (ripgrep's config adds --pre), PERL5OPT,
-- PYTHON*, NODE_OPTIONS, GIT_*, LD_*, BASH_ENV, *PAGER, EDITOR - an allowlist, because each tool
-- grows new variables that load or run code and a denylist only learns about them afterwards.
local SAFE_ENV={LANG=true,LANGUAGE=true,TZ=true,NO_COLOR=true,TERM=true,COLUMNS=true,LINES=true}
local function safe_env(name)
  return SAFE_ENV[name]==true or name:match('^LC_[%u_]+$')~=nil
end

-- `word` names the long option `full` or an abbreviation of it at least `min` characters long (GNU
-- getopt and git's parse-options accept unique prefixes: `--compress-p` is `--compress-program`).
local function long_option(word,full,min)
  local name=word:match('^(%-%-[^=]*)')
  if not name or #name<(min or #full) then return false end
  return full:sub(1,#name)==name
end
-- a short-flag cluster (`-iz`, `-Ovim`) that contains `flag`
local function short_flag(word,flag)
  return word:sub(1,1)=='-' and word:sub(2,2)~='-' and word:find(flag,2,true)~=nil
end

-- Read verbs with a flag that runs a program, writes a file or changes the system: answers true
-- when the word is such a flag. A false refusal costs one routed call, a false read lets the work
-- through, so short-flag clusters are matched by letter and long options by abbreviation.
local VERB_ACTS={
  -- --pre/--pre-glob run a preprocessor per file, --hostname-bin runs a program, -z/--search-zip
  -- spawns gzip/xz/bzip2/... per compressed file: a read in effect, but it runs other programs and
  -- the guard's claim is that only the listed verb runs.
  rg=function(t) return t=='--pre' or t:match('^%-%-pre=')~=nil or long_option(t,'--pre-glob',9)
    or long_option(t,'--hostname-bin',6) or long_option(t,'--search-zip',9) or short_flag(t,'z') end,
  -- -o/--output FILE writes, --compress-program runs a program for its temporary files
  sort=function(t) return short_flag(t,'o') or long_option(t,'--output',3)
    or long_option(t,'--compress-program',4) end,
  -- -C/--compile writes magic.mgc, -z/-Z may fork an external decompressor
  file=function(t) return short_flag(t,'C') or short_flag(t,'z') or short_flag(t,'Z')
    or long_option(t,'--compile',4) or long_option(t,'--uncompress',4) end,
  -- -s/--set sets the system clock
  date=function(t) return short_flag(t,'s') or long_option(t,'--set',4) end,
}

-- Quote-aware split of a shell command into simple commands, each a list of words
-- {text, dynamic}. `dynamic` is true when the word's final text is decided by the shell (an unquoted
-- or double-quoted `$`, an unquoted glob) - a word whose value the guard cannot read. Answers nil for
-- anything the guard refuses to read at all: command or process substitution, a subshell, an
-- unterminated quote, input redirection/heredoc, or an output redirection to anything but /dev/null
-- or another descriptor. A separator inside quotes is text, never a separator.
local function shell_split(text)
  local commands,words={},{}
  local word,quoted,dynamic=nil,false,false
  local i,n=1,#text
  local function finish()
    if word~=nil then words[#words+1]={text=word,dynamic=dynamic,quoted=quoted} end
    word,quoted,dynamic=nil,false,false
  end
  local function separate()
    finish()
    if #words>0 then commands[#commands+1]=words end
    words={}
  end
  local function redirect_target(from)
    -- the target of an output redirection: `&N`/`&-` or /dev/null, attached or after blanks
    local j=from
    if text:sub(j,j)=='&' then
      local digits=text:match('^[%d%-]+',j+1)
      if not digits then return nil end
      return j+1+#digits
    end
    while text:sub(j,j)==' ' or text:sub(j,j)=='\t' do j=j+1 end
    if text:sub(j,j+8)=='/dev/null' then
      local after=text:sub(j+9,j+9)
      if after=='' or after:match('[%s;&|]') then return j+9 end
    end
    return nil
  end
  while i<=n do
    local c=text:sub(i,i)
    if c=='\\' then
      if i==n then return nil end
      word=(word or '')..text:sub(i+1,i+1); i=i+2
    elseif c=="'" then
      local close=text:find("'",i+1,true)
      if not close then return nil end
      word=(word or '')..text:sub(i+1,close-1); quoted=true; i=close+1
    elseif c=='"' then
      local j=i+1; local buf={}
      while true do
        if j>n then return nil end
        local d=text:sub(j,j)
        if d=='"' then break end
        if d=='`' or (d=='$' and text:sub(j+1,j+1)=='(') then return nil end
        if d=='$' then dynamic=true end
        if d=='\\' and j<n then buf[#buf+1]=text:sub(j+1,j+1); j=j+2
        else buf[#buf+1]=d; j=j+1 end
      end
      word=(word or '')..table.concat(buf); quoted=true; i=j+1
    elseif c=='`' or c=='(' or c==')' or c=='\r' then
      return nil
    elseif c=='$' then
      if text:sub(i+1,i+1)=='(' then return nil end
      word=(word or '')..c; dynamic=true; i=i+1
    elseif c=='<' then
      return nil
    elseif c=='>' then
      -- `N>`, `>`, `>>`, `>|`: digits right before it are the descriptor, any other text a word
      if word~=nil and not quoted and word:match('^%d+$') then word,quoted,dynamic=nil,false,false else finish() end
      local j=i+1
      if text:sub(j,j)=='>' or text:sub(j,j)=='|' then j=j+1 end
      local after=redirect_target(j)
      if not after then return nil end
      i=after
    elseif c=='&' then
      if text:sub(i+1,i+1)=='>' then
        finish()
        local j=i+2
        if text:sub(j,j)=='>' then j=j+1 end
        local after=redirect_target(j)
        if not after or text:sub(j,j)=='&' then return nil end
        i=after
      else
        separate(); i=i+(text:sub(i+1,i+1)=='&' and 2 or 1)
      end
    elseif c=='|' then
      separate(); i=i+((text:sub(i+1,i+1)=='|' or text:sub(i+1,i+1)=='&') and 2 or 1)
    elseif c==';' or c=='\n' then
      separate(); i=i+1
    elseif c==' ' or c=='\t' then
      finish(); i=i+1
    else
      if (c=='*' or c=='?' or c=='[') then dynamic=true end
      word=(word or '')..c; i=i+1
    end
  end
  separate()
  return commands
end

-- `sed` is a read only as `sed -n` printing lines: no in-place edit, no script file, and a script
-- whose commands (outside its /regex/ addresses) are only line selection and printing - so no
-- `w`/`W` file write, no `e` execution, no `r`/`R`, and no `s` (whose `w`/`e` flags write and run).
local SED_SHORT={n=true,E=true,r=true,s=true,u=true,z=true}
local SED_LONG={['--quiet']=true,['--silent']=true,['--regexp-extended']=true,['--separate']=true,
  ['--unbuffered']=true,['--null-data']=true,['--posix']=true,['--sandbox']=true,['--debug']=true}
local function sed_script_reads(script)
  local rest=script:gsub('\\.',''):gsub('/[^/]*/','')
  return rest:match('^[%d%s,%$;!pPl=qQ{}~+nN]*$')~=nil
end
local function sed_reads(words,i)
  local quiet,scripts,operands=false,{},{}
  local k=i+1
  while words[k] do
    local w=words[k]
    if w.dynamic then return false end
    local t=w.text
    if t=='-e' or t=='--expression' then
      if not words[k+1] or words[k+1].dynamic then return false end
      scripts[#scripts+1]=words[k+1].text; k=k+2
    elseif t:match('^%-%-expression=') then
      scripts[#scripts+1]=t:sub(14); k=k+1
    elseif t:sub(1,2)=='--' then
      if t=='--quiet' or t=='--silent' then quiet=true end
      if not SED_LONG[t] then return false end
      k=k+1
    elseif t:sub(1,1)=='-' and #t>1 then
      local p=2
      while p<=#t do
        local f=t:sub(p,p)
        if f=='e' then
          local inline=t:sub(p+1)
          if inline~='' then scripts[#scripts+1]=inline
          else
            if not words[k+1] or words[k+1].dynamic then return false end
            scripts[#scripts+1]=words[k+1].text; k=k+1
          end
          break
        end
        if not SED_SHORT[f] then return false end
        if f=='n' then quiet=true end
        p=p+1
      end
      k=k+1
    else
      operands[#operands+1]=t; k=k+1
    end
  end
  if not quiet then return false end
  if #scripts==0 then
    if #operands==0 then return false end
    scripts[1]=table.remove(operands,1)
  end
  for _,script in ipairs(scripts) do if not sed_script_reads(script) then return false end end
  return true
end

local function find_reads(words,i)
  for k=i+1,#words do
    local w=words[k]
    if w.dynamic then return false end
    if FIND_ACTS[w.text] or w.text:match('^%-fprint') or w.text:match('^%-fls') then return false end
  end
  return true
end

-- git is a read only in the session's own working directory: no `-C`, `--git-dir`, `-c` or other
-- global option but `--no-pager`, no GIT_* environment, and never after a `cd` in the same command
-- (read_only_command checks that). A repository's own config can run programs on a read -
-- core.fsmonitor on status/diff, diff.external and textconv on diff/log/show/blame, core.pager,
-- gpg.program with log.showSignature - and no fixed set of -c overrides closes every such key across
-- git versions. So the guard trusts the working-directory repository (the operator's checkout, which
-- the orchestrator cannot write: its write/edit/bash effects are routed) and refuses to point git
-- at any other one. Flags that run or write on the command line stay refused: --output (writes),
-- --ext-diff (diff.external), -O/--open-files-in-pager (git grep runs the named pager).
local function git_reads(words,i)
  local k=i+1
  while words[k] and words[k].text=='--no-pager' do k=k+1 end
  local sub=words[k] and words[k].text
  if not (sub=='--version' or sub=='-v' or (sub and GIT_READ[sub])) then return false end
  for j=k+1,#words do
    local t=words[j].text
    if words[j].dynamic or long_option(t,'--output',4) or long_option(t,'--ext-diff',4)
      or long_option(t,'--open-files-in-pager',4) or short_flag(t,'O') then return false end
  end
  return true
end

-- True only for a command that cannot change anything: every simple command is an allowlisted
-- verb (`cd`; `sed -n` printing; `find` without an acting predicate; `git [--no-pager]` with an
-- allowlisted subcommand in the working directory, never after a `cd`; no verb flag that runs a
-- program or writes - VERB_ACTS; only locale/terminal environment prefixes - SAFE_ENV), split by a quote-aware reader so a `|`, `;` or `>` inside quotes
-- is text. Refused: any redirection except to /dev/null or another descriptor, input redirection and
-- heredocs, command/process substitution, subshells, and an environment prefix that makes a read
-- verb run something else. A null sink (`2>/dev/null`, `2>&1`) is not a write.
function M.read_only_command(command)
  local text=tostring(command or '')
  if text=='' then return false end
  local commands=shell_split(text)
  if not commands or #commands==0 then return false end
  local moved=false -- a `cd` earlier in the line: git and toolchain shims would read another tree's config
  for _,words in ipairs(commands) do
    local i=1
    while words[i] and not words[i].quoted and words[i].text:match('^[%a_][%w_]*=') do
      if not safe_env(words[i].text:match('^([%a_][%w_]*)=')) then return false end
      i=i+1
    end
    local first=words[i]
    if not first or first.dynamic then return false end
    local verb=first.text
    if verb=='cd' then moved=true end
    if moved and (verb=='git' or VERSION_ONLY[verb]) then return false end
    if VERB_ACTS[verb] then
      for k=i+1,#words do
        if words[k].dynamic or VERB_ACTS[verb](words[k].text) then return false end
      end
    end
    if verb=='git' then
      if not git_reads(words,i) then return false end
    elseif verb=='sed' then
      if not sed_reads(words,i) then return false end
    elseif verb=='find' then
      if not find_reads(words,i) then return false end
    elseif VERSION_ONLY[verb] then
      local rest=words[i+1] and words[i+1].text
      if rest and rest~='--version' and rest~='-v' and rest~='version' then return false end
    elseif READ_VERBS[verb] then
      -- `uniq IN OUT` names its output file as a second operand (`sort -o` is in VERB_ACTS)
      if verb=='uniq' then
        local operands=0
        for k=i+1,#words do
          if words[k].dynamic then return false end
          if words[k].text:sub(1,1)~='-' then operands=operands+1 end
        end
        if operands>1 then return false end
      end
    else
      return false
    end
  end
  return true
end

function M.effectful(name,args)
  if not DIRECT_EFFECT[name] then return false end
  args=args or {}
  if name=='bash' or name=='shell' then return not M.read_only_command(args.command) end
  if name=='operation' then return tostring(args.action or 'start')=='start' end
  if name=='session_worktree' then return tostring(args.action or 'status')~='status' end
  return true
end

-- True when this conversation is in orchestration mode. A child, a sessionless call and a
-- corrupt record are all not-the-mode's-business here.
function M.mode_on(ctx)
  local sid=ctx and ctx.session_id
  if type(sid)~='string' or sid=='' then return false end
  local ok,state=pcall(M.read,sid)
  return ok and state.enabled==true
end

-- The turn a record belongs to. `run_id` is this run (a steering note only adds a later user
-- row to it); `user_seq` is the newest user row, so a resumed run of the same turn matches too.
local function same_turn(record,ctx,sid)
  local run=tostring(ctx.run_id or '')
  if run~='' and tostring(record.run_id or '')==run then return true end
  return (tonumber(record.user_seq) or 0)>=(memory.latest_user_seq(sid) or 0)
end

-- Written by `subagents.start` once a child is admitted, and only while the mode is on.
function M.record_admission(ctx,receipt)
  local sid=ctx and ctx.session_id
  if type(sid)~='string' or sid=='' then return false end
  if not M.mode_on(ctx) then return false end
  receipt=receipt or {}
  memory.meta_set(admitted_key(sid),json.encode{run_id=tostring(ctx.run_id or ''),
    user_seq=memory.latest_user_seq(sid),subagent_id=tostring(receipt.subagent_id or ''),
    child_session=tostring(receipt.session_id or ''),profile=tostring(receipt.profile or ''),
    thread=sid})
  return true
end

-- The admission record, or nil. An unreadable record is reported as invalid, never as "admitted".
function M.admission(session_id)
  local raw=memory.meta_get(admitted_key(session_id))
  if not raw then return nil end
  local ok,value=pcall(json.decode,raw)
  if not ok or type(value)~='table' then return {invalid=true} end
  return value
end

function M.delegated(ctx,sid)
  local marker=M.admission(sid)
  if not marker or marker.invalid then return false end
  return same_turn(marker,ctx,sid)
end

-- The routing decision the coordinator recorded, or nil. It is a decision, not an action:
-- recording one starts nothing and executes nothing.
function M.routing(session_id)
  local raw=memory.meta_get(route_key(session_id))
  if not raw then return nil end
  local ok,value=pcall(json.decode,raw)
  if not ok or type(value)~='table' or (value.route~='direct' and value.route~='delegate') then
    return {invalid=true}
  end
  return value
end

function M.record_route(args,ctx)
  args=args or {}
  ctx=ctx or {}
  local sid=ctx.session_id
  if type(sid)~='string' or sid=='' then return {error='session_required'} end
  if ctx.subagent then return {error='orchestration_operator_only'} end
  if not M.mode_on(ctx) then return {error='orchestration_mode_not_enabled',not_started=true} end
  local route=tostring(args.route or '')
  if route~='direct' and route~='delegate' then return {error='route_direct_or_delegate_required',effect='none'} end
  local function sentence(value,limit)
    local text=tostring(value or ''):gsub('%s+',' '):gsub('^%s+',''):gsub('%s+$','')
    if #text>limit then text=text:sub(1,limit) end
    return text
  end
  local task=sentence(args.task,400)
  if task=='' then return {error='route_task_required',effect='none',
    detail='state the task in your own words, so the route can be judged from what you understood'} end
  local reason=sentence(args.reason,400)
  local record={route=route,task=task,reason=reason,run_id=tostring(ctx.run_id or ''),
    user_seq=memory.latest_user_seq(sid),thread=sid,at=host.now()}
  memory.meta_set(route_key(sid),json.encode(record))
  pcall(function()
    dofile('lua/core/telemetry.lua').event(sid,tostring(ctx.run_id or ''),'','orchestration_route',
      route,{route=route,task_chars=#task,has_reason=reason~=''})
  end)
  return {ok=true,route=route,task=task,reason=reason,started_child=false,effect='none',
    note=route=='delegate'
      and 'Routed delegate: start the child (subagent action="start", profile="'..M.PROFILE
        ..'") with the bounded prompt and the relevant context, then continue from its report. '
        ..'Direct effects stay refused until that child exists.'
      or 'Routed direct: a read-only inspection or a short one-step task may be done here. A '
        ..'concrete implementation or multi-step change belongs in a delegated turn instead.'}
end

function M.refusal(name,kind)
  local tool=tostring(name or '')
  local refusal={effect='none',not_started=true,tool=tool,mode='on',route=kind,
    required_profile=M.PROFILE,
    handoff={tool='subagent',arguments={action='start',profile=M.PROFILE,
      title='<short task-specific heading>',prompt='<the bounded task, authored here>',
      context='<the relevant context, decisions and acceptance criteria>'}}}
  if kind=='delegate' then
    refusal.error='orchestration_delegate_required'
    refusal.note='This turn is routed delegate, so the coordinator did not run `'..tool
      ..'` itself. Start the child (subagent action="start", profile="'..M.PROFILE
      ..'", with the bounded prompt and the context/acceptance criteria) and continue from its '
      ..'report. If the route was wrong for genuinely short work, record route_task '
      ..'route="direct" with the reason and do it here; a concrete implementation routed direct '
      ..'is a misroute, not a shortcut.'
  else
    refusal.error='orchestration_route_required'
    refusal.note='Orchestration mode is on and this turn has no routing decision yet, so `'..tool
      ..'` was refused before it ran and no child was started. Decide first, in this same '
      ..'request: route_task route="direct" for a quick answer, a read-only inspection or a short '
      ..'one-step task you will do here (task in your own words, one-line reason), or route_task '
      ..'route="delegate" for a concrete implementation or multi-step change, followed by the '
      ..'child (subagent action="start", profile="'..M.PROFILE..'", bounded prompt and context). '
      ..'Questions and pure reads need no route at all. Do not re-issue this call unchanged.'
  end
  return refusal
end

-- The floor. `nil` means: not mode-on, a child's own call, read-only, a recorded direct route
-- for this turn, or a child already admitted for it.
function M.guard(name,args,ctx)
  ctx=ctx or {}
  if ctx.subagent then return nil end
  if not M.effectful(name,args) then return nil end
  local sid=ctx.session_id
  if type(sid)~='string' or sid=='' then return nil end
  if not M.mode_on(ctx) then return nil end
  if M.delegated(ctx,sid) then return nil end
  local routing=M.routing(sid)
  if routing and not routing.invalid and same_turn(routing,ctx,sid) then
    if routing.route=='direct' then return nil end
    return M.refusal(name,'delegate')
  end
  return M.refusal(name,'unrouted')
end
return M
