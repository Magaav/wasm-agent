-- Human-only command front door shared by native CLI and slash REPL; never model inference.
local json=dofile('lua/vendor/json.lua')
local binding=dofile('lua/core/binding.lua')
local authority=dofile('lua/core/authority.lua')
local M={}
-- Test seam for the environment question below (unset = host.getenv).
M.getenv=nil
local function confirmation(read,output,word)
  output('Type '..word..' to confirm, or cancel:')
  local line=read();return line and line:gsub('^%s+',''):gsub('%s+$','') or ''
end
local function fingerprint(pin) return pin.public_key end
local function describe(output,r)
  output('Node: '..tostring(r.name):gsub('[^%w_.%-]','?'):sub(1,80)..' | ID: '..r.node_id)
  output('Key: '..r.public_key)
  if r.code then output('Pairing phrase: '..r.code:sub(1,4)..'-'..r.code:sub(5,8)..'-'..r.code:sub(9,12)) end
  if r.scope then output('Scope: '..r.scope..' | consent: '..binding.lifetime_label(r)) end
end
-- Served chat reruns the preview when the next message arrives. Bind that word to
-- what was actually shown, never a new registration with the same display name.
local function approve(ctx,read,output,word,shown)
  local digest=host.sha256(json.encode(shown))
  if ctx.expected and ctx.expected~=digest then
    ctx.changed=true
    return ''
  end
  ctx.digest,ctx.word=digest,word
  return confirmation(read,output,word)
end
local function slash_result(result,output)
  if result.binding_accepted then
    output('Binding accepted · '..result.node_id..' · mesh '..result.enrollment)
    if result.enrollment=='incomplete' then output('Do not repeat acceptance. '..tostring(result.next_step)) end
    if result.enrollment=='signed_member' then output('If not installed: /bind '..result.node_id..' sync') end
    output('Check: /fleet '..result.node_id)
  elseif result.error then
    if result.network_role then output('Registry changed to '..result.network_role..'; peer update unconfirmed. Check before retrying.') end
    output('Binding · '..tostring(result.error):gsub('[^%w_%-]',' '):sub(1,100))
  elseif result.state then
    output('Binding · '..result.state..' · '..tostring(result.network_role or 'guest')..' · '..(result.attached and 'attached' or 'not attached'))
    if result.consent then output(result.consent) end
    if result.attachment_note then output(result.attachment_note) end
    if result.state=='pending' then output('Pairing code expired. Review /bind renew.') end
  elseif result.ok and result.role then
    output('Network role: '..result.role..' · SSH and signed mesh level unchanged')
    if result.access and not result.access.ok then output('Connector sync incomplete. Check before retrying.') end
  elseif result.ok then output('Binding updated.')
  else output('Outcome unknown. Check /fleet before retrying.') end
  result.reported=true
end
function M.run(command,arg,read,output,ctx)
  local repl=read~=nil
  read=read or function()return io.read('*l')end;output=output or print;arg=arg or ''
  ctx=ctx or {}
  -- A master's own top-level session is the operator's surface (lua/core/authority.lua): bind, accept
  -- and revoke do not ask it to retype the consent word. Promote and demote still ask everyone.
  local auto=authority.asking_master_session({getenv=M.getenv,ctx=ctx})~=nil
  local function confirm(word,shown)
    if not auto then return approve(ctx,read,output,word,shown) end
    if ctx.expected then
      local digest=host.sha256(json.encode(shown))
      if ctx.expected~=digest then ctx.changed=true; return '' end
      ctx.digest,ctx.word=digest,word
    end
    return word
  end
  arg=arg:match('^%s*(.-)%s*$')
  if repl and command=='bind' then
    local code=arg:gsub('%-','')
    if #code==12 and code:match('^%x+$') and (#arg==12 or arg:match('^%x%x%x%x%-%x%x%x%x%-%x%x%x%x$')) then
      command,arg='accept',code:lower()
    elseif arg:match('^[%w_.%-]+%s+sync$') then command='fleet'
    elseif arg:match('^[%w_.%-]+$') and not ({status=true,run=true,renew=true,permanent=true})[arg] then
      command='fleet'
    elseif arg=='' then
      output('Join here · or pair another device with /bind <code> · check /fleet <node>')
      local saved,problem=binding.saved()
      if saved and saved.consent then arg='status'
      elseif problem then output('Binding · '..problem);return {ok=false,error=problem}
      elseif binding.default_service()=='' and ctx.served then
        output('Pair this device: /bind https://your-fabric  ·  On the other device: /bind <code>')
        return {ok=true,usage=true}
      end
    end
  end
  if repl and (command=='accept' or command=='promote' or command=='demote' or command=='revoke') and not dofile('lua/core/nodes.lua').is_master() then
    output('Fleet · master_required');return {ok=false,error='master_required',reported=true}
  end
  if command=='fleet' then
    local ok,reply=pcall(function()
      return dofile('lua/core/fleet_console.lua').run(arg,read,output,ctx,M.run,approve)
    end)
    if ok then return reply end
    ctx.digest=nil
    output('Fleet · outcome unknown. Check the node before retrying.')
    return {ok=false,error='fleet_unconfirmed'}
  end
  local result
  if command=='bind' then
    if arg=='status' then result=binding.status()
    elseif arg:match('^check%s+') then result=binding.check(arg:match('^check%s+(.+)$'))
    elseif arg=='run' then
      if repl then local refused={ok=false,error='binding_run_native_cli_only; this conversation already owns its transport'};output(json.encode(refused));return refused end
      result=host.binding_transport and json.decode(host.binding_transport('start')) or {error='binding_host_upgrade_required'}
      output(json.encode(result));if not result.ok then return result end
      output('Outbound capability runtime active; Ctrl+C exits. No model or inbound listener.')
      while true do host.sleep(2) end
    else
      -- `permanent` is the operator's named no-expiry intent: `wa bind permanent`, `/bind permanent
      -- <service>`. Anything else keeps the ordinary 24-hour consent, so renew never drifts into it.
      local rest,lifetime=arg,'standard'
      if rest=='permanent' or rest:match('^permanent%s') then lifetime='permanent';rest=rest:gsub('^permanent%s*','') end
      local renew=rest=='renew';local service=rest
      if renew then local s,e=binding.saved();if not s then result={error=e or 'not_bound'} else service=s.service end end
      if not result then
        if service=='' and repl and binding.default_service()~='' then service=binding.default_service() end
        if service=='' then
          local suggested=binding.default_service()
          output(suggested~='' and ('Fabric HTTPS URL ['..suggested..']:') or 'Fabric HTTPS URL (e.g. https://fabric.example.com):')
          service=(read() or ''):gsub('^%s+',''):gsub('%s+$','');if service=='' then service=suggested end
        end
        local preview=binding.inspect(service)
        if not preview.ok then result=preview else
          output('Fabric: '..preview.service..' | binding protocol 1 | lifetimes: '..table.concat(preview.lifetimes or {'standard'},','))
          output('Existing identity: '..preview.identity.node_id..' | local conversation/model preserved')
          for _,p in ipairs(preview.operators) do output('Operator: '..p.node_id..' | key '..fingerprint(p)) end
          output('WARNING: these operators may run commands and access files with your current OS-user-account authority. This is NOT a workspace sandbox; root is not requested.')
          if lifetime=='permanent' then
            output('PERMANENT: this consent has NO EXPIRY instead of the 24-hour default. It stays bound and in sync until you revoke it.')
            output('RISK: a lost or stolen device, or a compromised relay, keeps access until you revoke it (/unbind) or an administrator revokes/demotes it.')
            output('An administrator must affirm this separately: a standard request is never upgraded, and asking alone grants nothing.')
          end
          output(lifetime=='permanent' and 'Consent: no expiry (permanent binding). Compare operator fingerprints through a trusted channel. No login service/jobs enabled.'
            or 'Consent: 24 hours. Compare operator fingerprints through a trusted channel. No login service/jobs enabled.')
          result=binding.begin(preview,confirm(lifetime=='permanent' and 'PERMANENT' or 'BIND',{preview.service,preview.operators,preview.identity.node_id,lifetime,renew}),renew,lifetime)
        end
      end
    end
  elseif command=='unbind' then result=binding.unbind()
  elseif command=='nodes' then
    if arg=='pending' then result=binding.pending() else result={nodes=dofile('lua/core/nodes.lua').list()} end
  elseif command=='accept' then
    local preview=binding.accept_preview(arg)
    if not preview.ok then result=preview else
      describe(output,preview.binding.request);output('Request digest: '..preview.binding.digest)
      local permanent=binding.lifetime_of(preview.binding.request)=='permanent'
      if permanent then
        output('PERMANENT: this request asks for NO EXPIRY. Accepting grants a permanent binding, not a 24-hour one.')
        output('RISK: that node keeps access until you revoke or demote it, even if the device is lost or its relay is compromised.')
      end
      output('Compare pairing phrase on both devices. Accept as guest; NOT master or administrator.')
      result=binding.accept(preview,confirm(permanent and 'ACCEPT-PERMANENT' or 'ACCEPT',preview))
    end
  elseif command=='promote' or command=='demote' or command=='revoke' then
    local preview=binding.target(arg)
    if not preview.ok then result=preview else
      local req=preview.binding.request
      if not req or req.node_id~=preview.node.node_id or req.public_key~=preview.node.public_key
         or (ctx.selected_key and ctx.selected_key~=req.public_key) then
        output('Binding identity mismatch. No change.');return {ok=false,error='binding_identity_mismatch'}
      end
      local shown={preview.service,preview.node.node_id,preview.node.public_key,preview.node.role,preview.binding}
      describe(output,req)
      if command=='revoke' then
        output('Revoke this network binding only. Signed mesh and SSH grants are separate; in-flight work may finish.')
        result=binding.revoke(preview,confirm('REVOKE',shown))
      else
        local word=command=='promote' and 'PROMOTE' or 'DEMOTE'
        output(command=='promote' and 'Grant network master: peer discovery, requests and connector sync. NOT administrator, SSH or a mesh level change.' or 'Grant network guest: preserve local CLI/model authority.')
        result=binding.role(preview,command=='promote' and 'master' or 'guest',approve(ctx,read,output,word,shown))
      end
    end
  else result={error='binding_command_invalid'} end
  -- A submitted request ends in ONE copy-able line: paste it on any node of the same fabric and that is
  -- the whole hand-off (`wa accept <code>` is what the administrator side takes). The pairing phrase stays
  -- on that line as a shell comment, so a copy-paste into a terminal still runs exactly the command and
  -- both consoles can still compare the phrase. 31/10: the actionable line was buried under a JSON dump
  -- plus a side note, and the operator asked for one line.
  if ctx.changed then
    output('Preview changed. Nothing applied. Review it again.')
    return {ok=false,error='preview_changed',reported=true}
  end
  if result.ok and result.state=='pending' and result.code and (not result.pairing_expires_at or result.pairing_expires_at>host.now()) then
    if not repl then
      -- Naming who keeps the transport is the difference between "this consent is live" and "start a
      -- second process": beside a running node the CLI stands by and the node attaches by itself.
      if result.attachment=='standby' then
        output('The running node keeps the outbound transport: this consent is saved, nothing has to stay open.')
      else
        output('Saved consent is not a connected runtime: keep this foreground process, or run: wa bind run')
      end
    end
    if repl then output('On the master: /bind '..result.code..'  ·  compare both phrases') end
    output('wa accept '..result.code..'   # phrase '..(result.phrase or result.code))
  elseif repl and command~='nodes' then
    if not (ctx.served and ctx.word and not ctx.expected) then slash_result(result,output) end
  else
    output(json.encode(result))
  end
  return result
end
return M
