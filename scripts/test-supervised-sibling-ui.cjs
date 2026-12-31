// Exercise the actual chat selector and continuation without a browser or a node.
const assert = require('node:assert/strict');
const vm = require('node:vm');
const source = require('node:fs').readFileSync('ui/app.js','utf8');
const between = (start,end) => source.slice(source.indexOf(start),source.indexOf(end,source.indexOf(start)));
const calls=[];
const thread='sibling:one';
const task={parent_session_id:'owner',settled:true,subagent_id:'attempt'};
const ctx={attachments:[],session:'account',activeNode:'local',crypto:require('node:crypto'),
  nativeSessionTask:async()=>task,orchestratorRequest:async body=>{
    calls.push(body);
    if(calls.length===1)throw Error('lost reply');
    return {session_id:thread,subagent_id:'next'};
  }};
vm.runInNewContext(between('function supervisedSibling(', 'let sessionList =')+
  between('let siblingSubmission =','async function send('),ctx);
const chat={id:thread,parent_session_id:'owner',objective:'subagent'};
assert(ctx.topLevelChat(chat));
assert(ctx.topLevelChat({id:'owner',objective:'chat'}));
assert(!ctx.topLevelChat({...chat,id:'ordinary'}));
assert(!ctx.topLevelChat({id:'remote',objective:'remote'}));
(async()=>{
  const submit=()=>ctx.messageSibling(thread,'again',()=>true);
  await assert.rejects(submit(),/lost reply/);
  assert.equal((await submit()).subagent_id,'next');
  assert.equal(calls[0].action,'message');
  assert.equal(calls[0].thread,'owner');
  assert.equal(calls[0].id,'attempt');
  assert.equal(calls[0].idempotency_key,calls[1].idempotency_key);
  task.settled=false;
  await assert.rejects(submit(),/Wait/);
  assert.equal(calls.length,2);
  console.log('supervised sibling UI ok');
})().catch(e=>{console.error(e);process.exitCode=1});
