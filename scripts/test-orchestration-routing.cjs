// Actual coordinator/native child and private Git; deterministic provider, no paid inference.
// Phase 6 (orchestration = permission only), with real coordinator inference: talk (no child), a short
// direct task done here with no route, and a concrete implementation where the coordinator writes
// directly (no floor), delegates with no route_task, and acts again after the admission.
//
// RUN IT: `node scripts/test-orchestration-routing.cjs <built-wa> <evidence-dir>` (docs/ORCHESTRATION-MODE.md),
// or with NO ARGUMENTS - which is how scripts/test-discriminates.sh runs every changed test, on the code BEFORE
// the change. The argument-free form used to die on the line below (`path.resolve(undefined)`:
// ERR_INVALID_ARG_TYPE) before any assertion ran, so the discriminator could not name its failure and the
// landing was blocked as `unclassified`. The defaults are the same run: the binary the runner already exported
// (WA_BIN/FAST_BIN - always a node of THIS build) and an evidence directory of its own that does not exist yet
// (the `fresh evidence required` assertion below is kept as it was).
const fs=require('node:fs'),path=require('node:path'),os=require('node:os'),http=require('node:http'),assert=require('node:assert/strict');
const {spawn,spawnSync}=require('node:child_process'),{DatabaseSync}=require('node:sqlite'),{pathToFileURL}=require('node:url');
const repo=path.resolve(__dirname,'..');
const binary=path.resolve(process.argv[2]||process.env.WA_BIN||process.env.FAST_BIN||'rust/target/debug/wa.exe');
const out=path.resolve(process.argv[3]||path.join(os.tmpdir(),'wa-orchestration-routing-'+process.pid+'-'+Date.now()));
const embedded=process.argv.includes('--embedded');assert(!fs.existsSync(out),'fresh evidence required');fs.mkdirSync(out,{recursive:true});
const fixture=out+'/fixture',main=fixture+'/main',remote=fixture+'/remote.git',home=fixture+'/home';fs.mkdirSync(home,{recursive:true});
const git=(root,...args)=>{const r=spawnSync('git',args,{cwd:root,encoding:'utf8',windowsHide:true});assert.equal(r.status,0,r.stdout+r.stderr);return r.stdout.trim();};
git(out,'init','--bare',remote);git(out,'init','-b','main',main);git(main,'config','core.autocrlf','false');git(main,'config','user.name','fixture');git(main,'config','user.email','fixture@invalid');fs.writeFileSync(main+'/base','base');git(main,'add','.');git(main,'commit','-m','baseline');git(main,'remote','add','origin',remote);git(main,'push','-u','origin','main');
let calls=0,parentCalls=0,childCalls=0,held=null,released=false,child,provider,providerError=null;const sockets=new Set();
(async()=>{try{
 const {isolatedEnvironment}=await import(pathToFileURL(repo+'/harness-evaluator/scripts/agent-benchmark-environment.mjs').href);
 provider=http.createServer((req,res)=>{
  if(req.url==='/release'){released=true;if(held){held();held=null;}res.end('ok');return;}
  let raw='';req.on('data',b=>raw+=b);req.on('end',()=>{try{
   const body=JSON.parse(raw);calls++;const isChild=body.messages[0].content.includes('You are a subagent');
   const send=message=>{const reason=message.tool_calls?'tool_calls':'stop',usage={prompt_tokens:20,completion_tokens:5,total_tokens:25};
    if(body.stream){res.writeHead(200,{'content-type':'text/event-stream'});const delta=message.tool_calls?{tool_calls:message.tool_calls.map((call,index)=>({...call,index}))}:{content:message.content};res.end('data: '+JSON.stringify({choices:[{delta,finish_reason:reason}],usage})+'\n\ndata: [DONE]\n\n');}
    else {res.writeHead(200,{'content-type':'application/json'});res.end(JSON.stringify({choices:[{message,finish_reason:reason}],usage}));}};
   const tool=(name,args)=>send({content:'',tool_calls:[{id:'fixture-'+calls,type:'function',function:{name,arguments:JSON.stringify(args)}}]});
   const tail=start=>body.messages.slice(start);
   let lastUserIndex=-1;body.messages.forEach((message,index)=>{if(message.role==='user')lastUserIndex=index;});
   const lastUser=String(body.messages[lastUserIndex]&&body.messages[lastUserIndex].content||'');
   const turn=tail(lastUserIndex+1),lastTool=turn.filter(message=>message.role==='tool').at(-1);
   const lastResult=lastTool?JSON.parse(lastTool.content):null;
   if(!isChild){
    parentCalls++;
    assert(body.messages[0].content.includes('it is permission, not a routing requirement'),'permission-only policy present');
    const names=(body.tools||[]).map(item=>item.function&&item.function.name);
    assert(names.includes('subagent'),'subagent is declared from the start in orchestration mode');
    assert(!names.includes('route_task'),'route_task is not forced into the envelope');
    if(lastUser.includes('READ-ONLY QUESTION')){
     assert.equal(parentCalls,1,'the question is the first coordinator turn');
     send({content:'NO-TOOL-ANSWER'});return;
    }
    if(lastUser.includes('SHORT DIRECT TASK')){
     if(!lastTool){tool('write',{path:out+'/direct-note.txt',content:'short direct note\n'});return;}
     assert.equal(lastTool.name,'write',JSON.stringify(lastResult));assert(lastResult.applied||lastResult.ok,'short direct write applied with no route: '+JSON.stringify(lastResult));send({content:'SHORT-DIRECT-ANSWER'});return;
    }
    assert.equal(lastUser,'go','raw continuation preserved');
    assert(body.messages.some(message=>message.role==='user'&&message.content.includes('PRIVATE CONTEXT TASK:')),'coordinator sees original task context');
    const delegated=turn.some(message=>message.role==='tool'&&message.name==='subagent');
    if(!lastTool){tool('write',{path:out+'/coordinator-direct.txt',content:'coordinator direct work\n'});return;}
    if(lastTool.name==='write'&&!delegated){
     assert(lastResult.applied||lastResult.ok,'mode-on coordinator write runs with no route: '+JSON.stringify(lastResult));
     tool('subagent',{action:'start',profile:'orchestration-worker',prompt:'PRIVATE RESOLVED TASK: implement task.txt, verify it, commit, integrate, report.',context:'This resolves the prior PRIVATE CONTEXT TASK, not the word go.',idempotency_key:'coordinator-decision-first'});return;
    }
    if(lastTool.name==='subagent'){
     assert(lastResult.subagent_id&&!lastResult.error,JSON.stringify(lastResult));
     tool('write',{path:out+'/coordinator-after-admission.txt',content:'coordinator follow-up after admission\n'});return;
    }
    assert.equal(lastTool.name,'write',JSON.stringify(lastResult));
    assert(lastResult.applied||lastResult.ok,'coordinator acts after the admission: '+JSON.stringify(lastResult));
    send({content:'COORDINATOR-READY-REPORT'});return;
   }
   childCalls++;
   if(parentCalls===0){send({content:'BASELINE-PREMATURE-DELEGATION'});return;}
   const childNames=(body.tools||[]).map(item=>item.function&&item.function.name);
   assert(!childNames.includes('subagent')&&!childNames.includes('route_task'),'a child has neither mode tool');
   assert(body.messages.some(message=>message.role==='user'&&message.content.includes('PRIVATE RESOLVED TASK:')),'child receives bounded resolved task, not bare go');
   if(!lastTool){const write=()=>tool('write',{path:'task.txt',content:'worker task verified\n'});if(released)write();else held=write;}
   else if(lastTool.name==='write'){const db=new DatabaseSync(home+'/memory.db',{readOnly:true});const sid=db.prepare("SELECT id FROM sessions WHERE objective='subagent' ORDER BY started_at DESC LIMIT 1").get().id;db.close();tool('bash',{command:"git add task.txt && git commit -m 'private task' -m 'Agent: wasm-agent role=child session="+sid+"' && test -f task.txt"});}
   else if(lastTool.name==='bash')tool('integrate',{});
   else if(lastTool.name==='integrate'){const result=JSON.parse(body.messages.filter(message=>message.role==='tool').at(-1).content);assert(result.ok,JSON.stringify(result));send({content:'WORKER-MERGED-REPORT'});}
   else throw Error('unexpected child tool '+lastTool.name);
  }catch(error){
   // A JUDGMENT THIS FIXTURE MAKES ABOUT THE REQUEST IS FINAL. The 500 below is the honest answer to the model;
   // the node then retries the same request, gets the same 500, and gives up only after ten attempts (measured on
   // the base tree: 159 s of a 180 s per-test bound, so the discriminator could have called a real assertion a
   // TIMEOUT). The request cannot become right on a retry - the fixture is what decides what it must contain - so
   // the first one ends the run, and the error thrown at the exit below is the assertion's own message.
   if(!providerError)providerError=error;
   if(!res.headersSent)res.writeHead(500);res.end(String(error));
   if(child&&child.exitCode===null)child.kill();}});
 });
 provider.on('connection',s=>{sockets.add(s);s.on('close',()=>sockets.delete(s));});await new Promise(r=>provider.listen(0,'127.0.0.1',r));const port=provider.address().port;
 const log=fs.openSync(out+'/node.log','a');
 child=spawn(binary,['--db',home+'/memory.db'],{cwd:repo,env:isolatedEnvironment(home,{WASM_AGENT_LUA_ROOT:embedded?'':repo,WASM_AGENT_ALLOW_DEV_HOME:'1',WASM_AGENT_CODEMODE:'off',WASM_AGENT_COMPLETION_WAKE:'0',WASM_AGENT_ENVELOPE_MODE:'full',WASM_AGENT_PROVIDER:'opencode-go',WASM_AGENT_LLM_MODEL:'fixture',WASM_AGENT_LLM_BASE_URL:'http://127.0.0.1:'+port,WASM_AGENT_LLM_API_KEY:'private-mock-only',WA_GRAPH_WATCH:'0',WA_SCRIPT:repo+'/scripts/test-orchestration-routing.lua',WA_ROUTING_SOURCE:main,WA_ROUTING_OUT:out,WA_ROUTING_RELEASE:'http://127.0.0.1:'+port+'/release'}),stdio:['ignore',log,log],windowsHide:true});
 const code=await new Promise((resolve,reject)=>{const timer=setTimeout(()=>{child.kill();reject(Error('fixture deadline'));},180000);child.once('error',reject);child.on('exit',c=>{clearTimeout(timer);resolve(c);});});fs.closeSync(log);
 // THE FIXTURE'S OWN JUDGMENT OUTRANKS THE EXIT CODE: when the model judge rejected a request, that reason is the
 // failure, not the child's log. The child was stopped at that first rejection (see the provider above).
 if(providerError)throw providerError;
 const text=fs.readFileSync(out+'/node.log','utf8');assert.equal(code,0,text);const proof=JSON.parse(text.trim().split(/\r?\n/).findLast(line=>line.startsWith('{')));assert(proof.ok);
 assert.equal(parentCalls,7);assert.equal(childCalls,4);assert.equal(calls,11);
 assert.equal(fs.readFileSync(out+'/direct-note.txt','utf8'),'short direct note\n');
 assert.equal(fs.readFileSync(out+'/coordinator-direct.txt','utf8'),'coordinator direct work\n');
 assert.equal(fs.readFileSync(out+'/coordinator-after-admission.txt','utf8'),'coordinator follow-up after admission\n');
 assert.equal(git(main,'status','--porcelain'),'');assert.equal(git(main,'rev-parse','HEAD'),proof.landed);assert.equal(git(main,'ls-remote','origin','refs/heads/main').split(/\s+/)[0],proof.landed);assert.equal(fs.readFileSync(main+'/task.txt','utf8'),'worker task verified\n');
 const receipt={ok:true,checks:proof.checks+12,skipped:0,calls,parentCalls,childCalls,embedded,evidence:out,real_provider_calls:0};fs.writeFileSync(out+'/receipt.json',JSON.stringify(receipt,null,2));console.log(JSON.stringify(receipt));
}finally{if(child&&child.exitCode===null)child.kill();for(const s of sockets)s.destroy();if(provider)await new Promise(r=>provider.close(r));}})().catch(error=>{
 // A FAILURE MUST BE NAMEABLE FROM THE LOG ALONE. scripts/test-discriminates.sh asserts that a changed test
 // fails on the code before the change and reads the failing assertion out of that log (ASSERT_RE: 'assertion
 // failed|lua error:|FAIL|AssertionError|...'). console.error alone leaves the stack on stderr, and a throw that
 // happens before the fixture ever starts (a missing argument, a binary that cannot spawn) reads there as a bare
 // TypeError - `unclassified`, which blocks a landing. So the message goes to STDOUT, by name, as
 // scripts/test-esc-stops-pty.mjs already does, and the exit code stays 1.
 const message=(error&&(error.message||String(error)))||'the routing fixture failed with no error';
 console.log('FAIL - '+message);
 console.error(error);
 process.exitCode=1;
});
