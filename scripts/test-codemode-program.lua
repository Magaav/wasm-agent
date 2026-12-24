-- One real, supervised Bash operation per pipeline; no interpreter-specific binary needed for this row.
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({home=os.getenv('WASM_AGENT_HOME') or '',scratch=os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or ''})
if reason then error(reason) end
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local policy = dofile('lua/core/codemode_policy.lua')
dofile('lua/core/server.lua')
local sid = memory.start_session('', 'program helper', {user_id='master'})
local ctx = {session_id=sid,user_id='master',role='master'}
memory.set_session_worktree(sid,host.paths().home)
policy.pin(memory,'master',ctx)
local last
local function run(js,count)
  local r=tools.dispatch(memory,'codemode',{code='const v=await (async()=>{\n'..js..'\n})(); text(JSON.stringify(v));'},'master',ctx)
  assert(r.ok and #(r.calls or {})==count and r.items[1].text,json.encode(r):sub(1,700))
  last=r
  return json.decode(r.items[1].text)
end
local grants={{['function']={name='bash'}},{['function']={name='skill'}}}
local blocked=function() return {status='blocked'} end
local function cue(opts) return policy.prompt({},opts) end
assert(cue({grants=grants}):find('codemode-compose',1,true))
local bash_only=cue({grants={grants[1]}})
for _,part in ipairs({'tools.program(stage','tools.pipeline(stages','[runtime, source, ...stringArgs]',
                      'options.input','8192 bytes','result.ok','result.value'})do
  assert(bash_only:find(part,1,true),'missing program guidance: '..part)
end
assert(not bash_only:find('codemode-compose',1,true))
assert(not cue({grants=grants,execution=blocked}):find('tools.program',1,true))
assert(not cue({grants={grants[2]}}):find('tools.program',1,true))
local lookup=dofile('lua/core/codemode.lua').lookup(grants,blocked)
assert(lookup.describe('program').found==false)
assert(run([=[
 const names=['program','pipeline','programResult'];
 const exact=await searchTools('select:program,tools.pipeline,tools.programResult');
 const qualified=await tools.searchTools({names:names.map(n=>'tools.'+n)});
 const word=await searchTools('tools.pipeline');
 const list=await searchTools('*',{limit:200});
 return names.every((n,i)=>typeof tools[n]==='function' && exact[i].name===n &&
   exact[i].builtin && exact[i].callable && exact[i].code && exact[i].description.includes('8192') &&
   qualified[i].name===n && list.filter(x=>x.name===n).length===1) && word.some(x=>x.name==='pipeline');
]=],0))
assert(run([=[try{await tools.program(['bash','-c','cat']);}catch(e){return e.message.includes("['bash',source]")}]=],0))
assert(run([=[
 const h=await tools.bash({command:'echo done'});
 const p=await read(h.op);
 return h.op===h.operation_id && !Object.keys(h).includes('op') && p.content==='done\n' && p.next_offset===5;
]=],1))
local v=run([=[return tools.pipeline([['bash','cat'],['bash','cat']],{input:{tag:"' $HOME $(echo no)\n🍇"}});]=],1)
assert(v.ok and v.value.tag=="' $HOME $(echo no)\n🍇" and #v.codes==2 and v.op,json.encode(v))
assert(not last.calls[1].stderr_bytes and not last.summary:find('stderr'),last.summary)
local q=run([=[return tools.program(['bash',`printf '%s' "$1"`,JSON.stringify(["a ' b; $(echo no)","\n"])])]=],1)
assert(q.ok and q.value[1]=="a ' b; $(echo no)" and q.value[2]=='\n',json.encode(q))
local bad=run([=[return tools.pipeline([['bash','echo 5'],['bash','cat; echo warning >&2; exit 7'],['bash','cat']])]=],1)
assert(not bad.ok and bad.error=='stage' and bad.codes[1]==0 and bad.codes[2]==7 and bad.codes[3]==0 and bad.value==nil and bad.stderr:find('warning'),json.encode(bad))
assert(bad.hint:find('2') and bad.hint:find('combined') and bad.stderr=='warning\n',json.encode(bad))
assert(last.calls[1].stderr_bytes==8 and last.summary:find('stages [0,7,0]',1,true),last.summary)
local invalid=run([=[return tools.program({argv:['bash','x.sh'],files:{'x.sh':'echo 1; echo 2'}})]=],1)
assert(not invalid.ok and invalid.error=='json',json.encode(invalid))
assert(invalid.hint:find('one final JSON value'))
local too=run([=[return tools.program(['bash','echo 1234'],{maxBytes:4})]=],1)
assert(not too.ok and too.error=='limit',json.encode(too))
assert(too.hint:find('5 bytes exceeds 4'))
local refused=run([=[let n=0;for(const call of [()=>tools.pipeline([]),()=>tools.pipeline([['bash','echo 1'],['other','x']]),()=>tools.pipeline([['bash','cat']],{node:'remote'}),()=>tools.program({argv:['bash','-c']}),()=>tools.program(['bash','cat'],{input:NaN}),()=>tools.program(['bash','cat','\0']),()=>tools.program({argv:['bash','m'],files:{m:'1',n:'2'}})]){try{await call()}catch(e){n++}}return n;]=],0)
assert(refused==7,refused)
local exact=run([=[return tools.program(['bash','echo 1234'],{maxBytes:5})]=],1)
assert(exact.ok and exact.value==1234,json.encode(exact))
local truncated=run([=[return tools.program(['bash','printf "%30000s" 1'])]=],1)
assert(not truncated.ok and not truncated.value,json.encode(truncated))
assert(truncated.error=='incomplete' and truncated.hint:find('stdout'),json.encode(truncated))
local clipped=run([=[return tools.program(['bash','printf "%30000s" x >&2; echo true'])]=],1)
assert(clipped.error=='incomplete' and clipped.hint:find('stderr'),clipped.error)
assert(not clipped.stderr:find('wa-pipe:',1,true) and clipped.stderr:sub(-1)=='x'
  and not clipped.codes and clipped.value==nil,'clipped stderr must not expose the wrapper or imply trusted exits')
local raw_page=run('return await read('..json.encode(clipped.op)..',{stream:"stderr",offset:29998})',0)
assert(raw_page.content:find('x\nwa-pipe:8192:1:0\n',1,true),'the original stream keeps its status trailer')
local warning=tools.dispatch(memory,'codemode',{
  code=[=[const r=await tools.program(['bash','echo warn >&2; echo 5']); return r.value;]=]
},'master',ctx)
local shown=dofile('lua/core/tool_output.lua').project('codemode',warning)
assert(warning.ok and shown:find('bash exited 0 and the returned value dropped its stderr: warn',1,true),shown)
local guard_check=run([=[return tools.program(['bash','type -t rm | grep -q function && echo 17'])]=],1)
assert(guard_check.ok and guard_check.value==17,json.encode(guard_check))
local failed=run([=[return tools.pipeline([['bash','sleep .3; echo 8; exit 4'],['bash','cat']],{wait_s:0})]=],1)
assert(failed.state=='pending' and failed.op,json.encode(failed))
local joined=run('return tools.programResult(await wait('..json.encode(failed.op)..',{nothrow:true}));',0)
assert(not joined.ok and joined.codes[1]==4 and joined.codes[2]==0 and not joined.value,json.encode(joined))
local h=run([=[return tools.pipeline([['bash','sleep .4; echo 42'],['bash','cat']],{wait_s:0,maxBytes:2});]=],1)
assert(h.state=='pending' and h.op,json.encode(h))
local resumed=run('const h='..json.encode(h)..'; return tools.programResult(await wait(h.op,{nothrow:true}));',0)
assert(not resumed.ok and resumed.error=='limit' and resumed.op==h.op,json.encode(resumed))
assert(run('return (await pending()).count',0)==0)
print('ok codemode-program: checked values, literal argv, all exits, refusals, bounded resume')
