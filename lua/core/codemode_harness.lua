-- Code mode's ergonomics layer, kept where the guest's *behaviour* can be tested from this tree.
--
-- The pinned Pi prelude (`.git`, vendored by `scripts/provision-codemode-assets.mjs`) hands a script
-- an async function whose tool calls are Promises, and it ends the script the moment the function's
-- promise settles. A script that forgets an `await` therefore ended *before* its calls were admitted
-- and answered `undefined`, and `.map` on the pending Promise answered `undefined` too - four calls
-- and thirteen seconds were spent learning the shape of a call the model had already made
-- (session 570a0da0, 11/11). The prelude is checksum-pinned third-party bytes and its globals are
-- frozen, so the fix lives here: a prologue and an epilogue are prepended and appended to the script
-- *text* the node sends, which is how this layer reaches both loops (native and the `codemode`
-- component) without touching a pinned asset or the host ABI.
--
-- What the layer guarantees (docs/CODEMODE.md):
--   * a returned Promise, or an array/object containing Promises, is settled before the value is
--     reported - `return searchTools("*")` answers the list, not `undefined`;
--   * `vars.<name>` is a session variable kept in the session store (`vars.x = v` writes, `delete
--     vars.x` or `vars.x = null` drops it), committed when the script finishes;
--   * calls still in flight when the script body ends are awaited, never reported `unexecuted`;
--   * a call can be used without `await` where JavaScript allows a value to travel: `return`, `text`,
--     `store` and `console` settle it, and `Promise.all`/`parallel([...])` still run calls concurrently;
--   * a pending value used as if it had settled (`.map`, a property, `for...of`) throws a TypeError
--     that names the call and says to write `await`, instead of answering `undefined`.
--
-- One line per statement and `/* */` comments only: the source below is joined into ONE line (see
-- `join`), so a script's own line 1 is line 2 of the compiled source and a stack frame is one line
-- off. `join` refuses anything that would make the join unsafe.
local M = {}

local SOURCE = [==[
var __h=(function(G){
var P=Promise;
var thenFn=P.prototype.then;
var arrayIsArray=Array.isArray;
var objectKeys=Object.keys;
var objectProto=Object.prototype;
var getProto=Object.getPrototypeOf;
var resolveP=function(value){ return P.resolve(value); };
var allP=function(list){ return P.all(list); };
var inflight=new Set();
var chain=resolveP();
var busy=0;
/* A host built before this layer has no results global: scripts then get one named error instead of "undefined is not a function". */
var rawResults=typeof G.results==='function'?G.results:function(){ throw new TypeError('results is unavailable on this node: its code-mode host predates explicit reuse and the retained-result reader'); };
function isThenable(value){ return value!==null&&(typeof value==='object'||typeof value==='function')&&typeof value.then==='function'; }
function preview(value){ try{ var text=typeof value==='string'?value:JSON.stringify(value); if(text===undefined||text===null){ return ''; } text=String(text); return text.length>72?text.slice(0,69)+'...':text; }catch(error){ return ''; } }
function pendingMessage(label,property){ return new TypeError(label+' has not resolved yet, so '+label+'.'+property+' is unavailable. Write await '+label+' (or return the call: the harness settles it), then use the value. A call settles only while the script waits for it; Promise.all([...]) or parallel([...]) waits for several at once.'); }
function guard(label,promise){
 var settled=false;
 var value;
 var failure;
 thenFn.call(promise,function(result){ settled=true; value=result; },function(error){ settled=true; failure=error; });
 var target=Object.create(P.prototype);
 return new Proxy(target,{
  get:function(object,property){
   if(property==='then'||property==='catch'||property==='finally'){ return function(){ return P.prototype[property].apply(promise,arguments); }; }
   if(property===Symbol.toStringTag){ return 'Promise'; }
   if(property==='constructor'){ return P; }
   if(!settled){ throw pendingMessage(label,typeof property==='symbol'?String(property):property); }
   if(failure){ throw failure; }
   if(value===undefined||value===null){ return undefined; }
   return value[property];
  },
  has:function(object,property){ if(!settled){ throw pendingMessage(label,typeof property==='symbol'?String(property):property); } return value!==undefined&&value!==null&&(property in Object(value)); },
  ownKeys:function(){ if(!settled){ throw pendingMessage(label,'own keys'); } return Reflect.ownKeys(Object(value)); },
  getOwnPropertyDescriptor:function(object,property){ if(!settled){ throw pendingMessage(label,typeof property==='symbol'?String(property):property); } return { value:value==null?undefined:value[property], writable:true, enumerable:true, configurable:true }; },
  set:function(object,property,next){ if(!settled){ throw pendingMessage(label,typeof property==='symbol'?String(property):property); } value[property]=next; return true; },
  deleteProperty:function(object,property){ if(!settled){ throw pendingMessage(label,typeof property==='symbol'?String(property):property); } delete value[property]; return true; }
 });
}
function track(label,promise){ inflight.add(promise); var drop=function(){ inflight.delete(promise); }; thenFn.call(promise,drop,drop); return guard(label,promise); }
async function drain(){
 var rounds=0;
 while(inflight.size>0&&rounds<10000){
  rounds++;
  var batch=[];
  inflight.forEach(function(entry){ batch.push(entry); });
  var swept=[];
  for(var index=0;index<batch.length;index++){ swept.push(thenFn.call(batch[index],function(){},function(){})); }
  await allP(swept);
 }
}
async function settle(value,seen,depth){
 depth=depth||0;
 if(depth>12){ return value; }
 if(isThenable(value)){ return settle(await value,seen,depth+1); }
 if(value===null||typeof value!=='object'){ return value; }
 if(seen.has(value)){ return seen.get(value); }
 if(arrayIsArray(value)){ var list=[]; seen.set(value,list); for(var index=0;index<value.length;index++){ list.push(await settle(value[index],seen,depth+1)); } return list; }
 var proto=getProto(value);
 if(proto===objectProto||proto===null){ var out={}; seen.set(value,out); var keys=objectKeys(value); for(var position=0;position<keys.length;position++){ out[keys[position]]=await settle(value[keys[position]],seen,depth+1); } return out; }
 return value;
}
function hasPending(value,depth){
 depth=depth||0;
 if(depth>6){ return false; }
 if(isThenable(value)){ return true; }
 if(value===null||typeof value!=='object'){ return false; }
 if(arrayIsArray(value)){ for(var index=0;index<value.length;index++){ if(hasPending(value[index],depth+1)){ return true; } } return false; }
 var proto=getProto(value);
 if(proto===objectProto||proto===null){ var keys=objectKeys(value); for(var position=0;position<keys.length;position++){ if(hasPending(value[keys[position]],depth+1)){ return true; } } }
 return false;
}
function enqueue(job){ busy++; chain=thenFn.call(chain,function(){ busy--; return job(); }); }
async function settleAll(value){
 var rounds=0;
 /* The output queue is awaited here, not only counted: a deferred text()/store() waits on a pending call, so its job is still in flight when the queue's counter reaches zero, and a script that ended then would drop the output after done (measured 11/11). */
 do { await drain(); await chain; rounds++; } while((inflight.size>0||busy>0)&&rounds<64);
 var out=await settle(value,new Map(),0);
 await drain();
 await chain;
 return out;
}
function parseAge(spec){
 if(typeof spec==='number'){ return spec>0?spec:null; }
 if(typeof spec!=='string'){ return null; }
 var match=/^\s*([0-9]+(?:\.[0-9]+)?)\s*(ms|s|m|h)?\s*$/i.exec(spec);
 if(!match){ return null; }
 var size=Number(match[1]);
 if(!(size>0)){ return null; }
 var unit=(match[2]||'s').toLowerCase();
 if(unit==='ms'){ return size/1000; }
 if(unit==='m'){ return size*60; }
 if(unit==='h'){ return size*3600; }
 return size;
}
function reuseResult(label,hit){
 var value=hit.value;
 if(value!==null&&typeof value==='object'&&!arrayIsArray(value)){
  var keys=objectKeys(value);
  var copy={};
  for(var index=0;index<keys.length;index++){ copy[keys[index]]=value[keys[index]]; }
  copy.reused_from=hit.reused_from;
  copy.age_s=hit.age_s;
  return copy;
 }
 return { reused_from:hit.reused_from, age_s:hit.age_s, value:value };
}
function callLabel(kind,name,args){ return kind+'.'+name+'('+preview(args)+')'; }
function withReuse(label,raw,args,reuse,name){
 return (async function(){
  var seconds=parseAge(reuse);
  if(seconds===null){ throw new TypeError(label+' reuse expects a duration such as "60s", "5m", "1h" or a number of seconds'); }
  var hit=await rawResults({ op:'reuse', tool:name, args:args===undefined?{}:args, max_age_s:seconds });
  if(hit&&hit.reused_from!==undefined&&hit.reused_from!==null){ return reuseResult(label,hit); }
  return await raw(args);
 })();
}
/* tools.mcp's member verbs (mission mcp-in-run, C3.2): sugar over its action forms, the same in both loops because this harness is prepended to the script text either loop runs. Each verb answers what its action form answers; the ones that change a connector read the registry revision first and fill expected_revision, and retry once when the registry moved under them. remove turns the connector off first, but only one a model created: any other is left as it is, and remove answers why. */
var REVISION_MOVED=/mcp_store_revision_changed|mcp_store_changed/;
function idOf(value){ return (value!==null&&typeof value==='object')?(value.id!==undefined?value.id:value.name):value; }
function mcpVerbs(fn,raw){
 var revised=async function(args){ var listed=await raw({ action:'list' }); args.expected_revision=listed&&listed.revision; try{ return await raw(args); }catch(error){ if(!REVISION_MOVED.test(String(error&&error.message||error))){ throw error; } listed=await raw({ action:'list' }); args.expected_revision=listed&&listed.revision; return await raw(args); } };
 var verb=function(word,run){ return function(value){ return track('tools.mcp.'+word+'('+preview(value)+')',run(value)); }; };
 fn.add=verb('add',function(spec){ return raw({ action:'add', definition:spec }); });
 fn.list=verb('list',function(value){ var id=idOf(value); return raw(id===undefined||id===null?{ action:'list' }:{ action:'list', id:id }); });
 fn.describe=verb('describe',function(value){ return raw({ action:'describe', id:idOf(value) }); });
 fn.probe=verb('probe',function(value){ return revised({ action:'probe', id:idOf(value) }); });
 fn.remove=verb('remove',function(value){ var id=idOf(value); return (async function(){ var listed=await raw({ action:'list', id:id }); if(listed&&listed.server&&listed.server.enabled&&listed.server.created_by==='model'){ await revised({ action:'disable', id:id }); } return await revised({ action:'remove', id:id }); })(); });
 return fn;
}
/* A command that RAN and failed is rejected with its answer as the message text (lua/core/bash_fails.lua, error bash_exit); the caught error also carries code, success, stdout, stderr and command as fields. */
function commandFields(promise){ if(!promise||typeof promise.then!=='function'){ return promise; } return thenFn.call(promise,undefined,function(error){ var text=error&&typeof error.message==='string'?error.message:''; if(text.charAt(0)==='{'&&text.indexOf('"bash_exit"')>0){ try{ var said=JSON.parse(text); if(said&&said.error==='bash_exit'){ ['code','success','stdout','stderr','command','node'].forEach(function(key){ if(said[key]!==undefined){ error[key]=said[key]; } }); } }catch(_){ } } throw error; }); }
function makeTool(name,raw){
 var fn=function(args,options){
  var label=callLabel('tools',name,args);
  var reuse=options&&options.reuse;
  if(reuse!==undefined&&reuse!==null&&reuse!==false){ return track(label,withReuse(label,raw,args,reuse,name)); }
  var answer=commandFields(raw(args));
  /* In-script compatibility only. Preserve the serialized Bash contract and byte budget. */
  if(name==='bash'){ answer=thenFn.call(answer,function(r){
   if(r&&r.operation_id&&!('op' in r)){ Object.defineProperty(r,'op',{value:r.operation_id,configurable:true,writable:true}); }
   return r;
  }); }
  return track(label,answer);
 };
 return name==='mcp'?mcpVerbs(fn,raw):fn;
}
function makeGlobal(name,raw){ return function(){ var args=[].slice.call(arguments); return track(name+'('+preview(args[0])+')',raw.apply(null,args)); }; }
/* A name that is not a tool answers with the names closest to it instead of "not a function" (14/11). Only string names are checked; symbols and the names a runtime probes (then, toJSON...) stay undefined. */
var probes={then:1,toJSON:1,constructor:1,valueOf:1,toString:1,inspect:1,prototype:1,length:1,name:1};
function nearest(name,keys){ var low=name.toLowerCase(); var parts=low.split(/[_\W]+/).filter(function(p){ return p.length>2; }); var scored=[]; for(var index=0;index<keys.length;index++){ var key=keys[index]; var k=key.toLowerCase(); var score=0; if(k.indexOf(low)>=0||low.indexOf(k)>=0){ score+=3; } for(var position=0;position<parts.length;position++){ if(k.indexOf(parts[position])>=0){ score+=1; } } if(score>0){ scored.push([score,key]); } } scored.sort(function(a,b){ return b[0]-a[0]||a[1].length-b[1].length; }); return scored.slice(0,4).map(function(entry){ return entry[1]; }); }
/* ONE SPELLING (mission peer-is-local, P3): tools.at(node).<tool>(args) is the tool's own call with one argument more - the same tool table, names, arguments and answers, on both loops. The node rides at the END of the argument text as "$node" and the host takes it out before anything reads the arguments (lua/core/codemode.lua at_strip). */
var AT_KEY='$node';
function retiredText(name){ if(typeof RETIRED_TOOLS==='object'&&RETIRED_TOOLS!==null&&Object.prototype.hasOwnProperty.call(RETIRED_TOOLS,name)){ return RETIRED_TOOLS[name]; } var peer=/^peer_(.+?)__(.+)$/.exec(name); if(peer&&typeof RETIRED_PEER==='string'){ return RETIRED_PEER.split('{name}').join(name).split('{node}').join(peer[1]).split('{tool}').join(peer[2]); } return null; }
/* The name a connector is printed by (its hash dropped, lua/core/codemode_policy.lua listed_names) is the one it is called by, on a node as here: the stem of exactly one catalogue name. */
function stemOf(names,property){ var stemmed=names.filter(function(n){ return n.indexOf(property+'_')===0&&/^[0-9a-f]+$/.test(n.slice(property.length+1)); }); return stemmed.length===1?stemmed[0]:null; }
/* Reject malformed containers before adding the selector; only omitted args default to an object. */
function atArguments(args,label){
 if(args===undefined){ return {}; }
 if(args===null||typeof args!=='object'||arrayIsArray(args)){ throw new TypeError('schema_type:arguments - '+label+' takes an argument object.'); }
 return args;
}
function makeAt(raw){ var names=objectKeys(raw); return function(node){ if(typeof node!=='string'||node===''){ throw new TypeError('tools.at(node) takes a node name: tools.at("openclaw").bash({command: "uname -a"}) - tools.nodes() lists them.'); } var kind='tools.at('+JSON.stringify(node)+')'; return new Proxy(Object.create(null),{ get:function(object,property){ if(typeof property!=='string'||probes[property]){ return undefined; } var key=Object.prototype.hasOwnProperty.call(raw,property)?property:stemOf(names,property); if(key===null){ var retired=retiredText(property); if(retired){ throw new TypeError(retired); } var close=nearest(property,names); throw new TypeError(kind+'.'+property+' is not a tool here.'+(close.length?' Closest: '+close.join(', ')+'.':'')+' searchTools("'+property.replace(/"/g,'')+'") finds tools by words.'); } return function(args){ var given=atArguments(args,kind+'.'+property); var sent=Object.create(null); var keys=objectKeys(given); for(var index=0;index<keys.length;index++){ if(keys[index]!==AT_KEY){ sent[keys[index]]=given[keys[index]]; } } sent[AT_KEY]=node; return track(callLabel(kind,property,args),commandFields(raw[key](sent))); }; } }); }; }
function wrapTools(raw,extras){ var out=Object.create(null); var keys=Reflect.ownKeys(raw); for(var index=0;index<keys.length;index++){ var key=keys[index]; if(typeof key==='string'){ out[key]=makeTool(key,raw[key]); } } Object.freeze(out); var names=objectKeys(out); return new Proxy(out,{ get:function(object,property){ if(typeof property!=='string'||property in object||probes[property]){ return object[property]; } if(extras&&Object.prototype.hasOwnProperty.call(extras,property)){ return extras[property]; } var stemmed=names.filter(function(n){ return n.indexOf(property+'_')===0&&/^[0-9a-f]+$/.test(n.slice(property.length+1)); }); if(stemmed.length===1){ return object[stemmed[0]]; } var hashed=/^(.+)_[0-9a-f]{8}$/.exec(property); if(hashed){ var base=hashed[1]; var same=names.filter(function(n){ return n===base||(n.indexOf(base+'_')===0&&/^[0-9a-f]{8}$/.test(n.slice(base.length+1))); }); if(same.length===1){ return object[same[0]]; } } var retired=retiredText(property); if(retired){ throw new TypeError(retired); } var close=nearest(property,names); throw new TypeError('tools.'+property+' is not a tool here.'+(close.length?' Closest: '+close.join(', ')+'.':'')+' searchTools("'+property.replace(/"/g,'')+'") finds tools by words.'); } }); }
function text(value){ if(busy===0&&!hasPending(value)){ G.text(value); return; } enqueue(async function(){ G.text(await settle(value,new Map(),0)); }); }
function image(value){ if(busy===0&&!hasPending(value)){ G.image(value); return; } enqueue(async function(){ G.image(await settle(value,new Map(),0)); }); }
function store(key,value){ if(busy===0&&!hasPending(value)){ G.store(key,value); return; } enqueue(async function(){ G.store(key,await settle(value,new Map(),0)); }); }
function load(key){ return G.load(key); }
/* Session variables (docs/CODEMODE.md, "Session variables"): vars.<name> is the session store's key "vars.<name>", so store/load stay the one persistence path. A write commits with the store's: when the script finishes; a script that throws keeps none of them. A delete is written as null, which the core drops from the row (the component seam refuses the prelude's bare [key] delete), so null and undefined both clear a variable. */
var VAR_PREFIX='vars.';
var VAR_MAX=65536;
var VARS_MAX=262144;
var varName=/^[A-Za-z_$][A-Za-z0-9_$]{0,63}$/;
var PLAIN=' Keep plain data: objects, arrays, strings, numbers, booleans, null.';
/* UTF-8 bytes through native calls only: a JavaScript loop over 60 KB of text spends the sandbox's fuel (three 60 KB writes ran it out, 15/11). */
var asciiOnly=/^[\x00-\x7f]*$/;
function utf8Bytes(text){ if(asciiOnly.test(text)){ return text.length; } try{ return unescape(encodeURIComponent(text)).length; }catch(error){ return text.length*3; } }
/* A function kept in vars is its SOURCE ({$fn:"..."}), revived in each script with that script's tools, console, vars, results, parallel and searchTools in scope: a helper defined once is reused across the session (CodeAct state). Its closure is not kept - only what the source names. */
var fnToString=Function.prototype.toString;
function makeVars(index){
 var sizes=Object.create(null);
 var fnScope=null;
 var proxy;
 var given=index!==null&&typeof index==='object'&&!arrayIsArray(index)?objectKeys(index):[];
 for(var position=0;position<given.length;position++){ if(varName.test(given[position])&&typeof index[given[position]]==='number'){ sizes[given[position]]=index[given[position]]; } }
 /* What this script read or wrote, with the JSON it had: a value changed in place (vars.list.push(x)) is written back when the script ends, so a variable behaves like one. */
 var held=new Map();
 function others(name){ var sum=0; var names=objectKeys(sizes); for(var position=0;position<names.length;position++){ if(names[position]!==name){ sum+=sizes[names[position]]; } } return sum; }
 function check(name){ if(typeof name!=='string'||!varName.test(name)){ throw new TypeError('vars.'+String(name)+' is not a variable name: use an identifier (letters, digits, _ or $, not starting with a digit, at most 64 characters).'); } }
 function kept(name,value){ if(typeof value!=='function'){ return value; } var source=fnToString.call(value); if(/\[native code\]\s*\}$/.test(source)){ throw new TypeError('vars.'+name+' cannot be kept: a built-in or tool function has no source. Keep your own function (function or arrow), or plain data.'); } return { $fn:source }; }
 function revive(name,value){ if(value===null||typeof value!=='object'||typeof value.$fn!=='string'||objectKeys(value).length!==1){ return value; } var s=fnScope||{}; try{ return (new Function('tools','console','vars','results','parallel','searchTools','return ('+value.$fn+');'))(s.tools,s.console,proxy,s.results,s.parallel,s.searchTools); }catch(error){ throw new TypeError('vars.'+name+' holds a function that does not compile here ('+String(error&&error.message||error)+'). Assign it again as a function or arrow expression.'); } }
 function encode(name,value){ var json; value=kept(name,value); try{ json=JSON.stringify(value); }catch(error){ throw new TypeError('vars.'+name+' cannot be kept: the value is not JSON-encodable ('+String(error&&error.message||error)+').'+PLAIN); } if(typeof json!=='string'){ throw new TypeError('vars.'+name+' cannot be kept: a '+typeof value+' is not JSON-encodable.'+PLAIN); } return json; }
 function remove(name){ G.store(VAR_PREFIX+name,null); delete sizes[name]; held.delete(name); }
 function write(name,value){
  if(value===undefined||value===null){ remove(name); return; }
  var json=encode(name,value);
  var bytes=utf8Bytes(json);
  if(bytes>VAR_MAX){ throw new RangeError('vars.'+name+' is '+bytes+' bytes of JSON, more than the '+VAR_MAX+' one variable may hold. Keep the IDs or a summary, or write the data to a file with a tool.'); }
  var after=others(name)+bytes;
  if(after>VARS_MAX){ throw new RangeError('vars are full: writing vars.'+name+' would make '+after+' bytes of JSON, more than the '+VARS_MAX+' a session may hold. delete vars.<name> for what you no longer need.'); }
  G.store(VAR_PREFIX+name,kept(name,value));
  sizes[name]=bytes;
  held.set(name,{ value:value, json:json });
 }
 function read(name){ if(held.has(name)){ return held.get(name).value; } if(!(name in sizes)){ return undefined; } var stored=G.load(VAR_PREFIX+name); if(stored===null||stored===undefined){ return undefined; } var value=revive(name,stored); held.set(name,{ value:value, json:JSON.stringify(stored) }); return value; }
 proxy=new Proxy({},{
  get:function(object,property){ if(typeof property!=='string'||!varName.test(property)){ return undefined; } return read(property); },
  set:function(object,property,value){ check(property); if(busy===0&&!hasPending(value)){ write(property,value); return true; } enqueue(async function(){ write(property,await settle(value,new Map(),0)); }); return true; },
  deleteProperty:function(object,property){ check(property); remove(property); return true; },
  has:function(object,property){ return typeof property==='string'&&(property in sizes); },
  ownKeys:function(){ return objectKeys(sizes).sort(); },
  getOwnPropertyDescriptor:function(object,property){ if(typeof property!=='string'||!(property in sizes)){ return undefined; } return { value:read(property), writable:true, enumerable:true, configurable:true }; },
  defineProperty:function(object,property){ throw new TypeError('vars.'+String(property)+': assign vars.<name> = value instead of defining a property.'); }
 });
 function flush(){ held.forEach(function(entry,name){ if(name in sizes&&encode(name,entry.value)!==entry.json){ write(name,entry.value); } }); }
 return { proxy:proxy, flush:flush, bind:function(scope){ fnScope=scope; } };
}
function makeConsole(raw){
 var out={};
 var levels=['log','info','warn','error','debug'];
 var pending=function(item){ return hasPending(item); };
 for(var index=0;index<levels.length;index++){
  out[levels[index]]=(function(level){ return function(){ var args=[].slice.call(arguments); if(busy===0&&!args.some(pending)){ raw[level].apply(raw,args); return; } enqueue(async function(){ var values=[]; for(var position=0;position<args.length;position++){ values.push(await settle(args[position],new Map(),0)); } raw[level].apply(raw,values); }); }; })(levels[index]);
 }
 return Object.freeze(out);
}
function parallel(items){
 var list=[];
 for(var index=0;index<items.length;index++){ var item=items[index]; list.push(typeof item==='function'?item():item); }
 return track('parallel([...])',allP(list));
}
/* btoa/atob: base64, the standard two (22/11). RE-MEASURED on the pinned QuickJS bytes: the guest ALREADY has both - the brief said it had neither, and btoa("hi") answers aGk= on the base commit. */
/* What it does not have is a sentence for the standard's own trap: btoa encodes one character per byte, so UTF-8 text above U+00FF throws an InvalidCharacterError that says nothing about the way out. */
/* These wrappers keep the runtime's own encoder - same bytes, same speed, no JavaScript loop over a large body - and replace only that message, plus a named error if a host without them ever reaches this line. */
var NATIVE_BTOA=typeof G.btoa==='function'?G.btoa:null;
var NATIVE_ATOB=typeof G.atob==='function'?G.atob:null;
var B64BEYONDBYTE=/[^\x00-\xff]/;
var B64UTF8='btoa takes one character per byte and this text goes above U+00FF. For UTF-8 text use btoa(unescape(encodeURIComponent(text))), and read it back with decodeURIComponent(escape(atob(text))).';
function btoa(value){
 var text=String(value===undefined?'undefined':value);
 if(NATIVE_BTOA===null){ throw new TypeError('base64 is unavailable on this node: its code-mode sandbox predates btoa/atob. '+B64UTF8); }
 try{ return NATIVE_BTOA(text); }catch(error){ if(B64BEYONDBYTE.test(text)){ throw new TypeError(B64UTF8); } throw error; }
}
function atob(value){
 var text=String(value===undefined?'undefined':value);
 if(NATIVE_ATOB===null){ throw new TypeError('base64 is unavailable on this node: its code-mode sandbox predates btoa/atob.'); }
 try{ return NATIVE_ATOB(text); }catch(error){ throw new TypeError('atob takes base64 text: A-Z, a-z, 0-9, + and / with = padding, and nothing else ('+String((error&&error.message)||error)+').'); }
}
var results=Object.freeze({
 get:function(hash){ return track('results.get('+preview(hash)+')',rawResults({ op:'get', hash:hash })); },
 last:function(count,options){ return track('results.last('+preview(count)+')',rawResults({ op:'last', n:count, tool:options&&options.tool })); },
 diff:function(before,after){ return track('results.diff('+preview(before)+', '+preview(after)+')',rawResults({ op:'diff', a:before, b:after })); }
});
var TIMER_CAP=(typeof TIMER_PAUSE_MS==='number'&&TIMER_PAUSE_MS>0)?TIMER_PAUSE_MS:5000;
var TIMER_CEILING=(typeof TIMER_BUDGET_MS==='number')?TIMER_BUDGET_MS:300000;
/* Timers are the one pause this sandbox has: setTimeout was its largest missing global (91 failures in 7 days, 27 of 36 recoverable scripts writing "await new Promise(r => setTimeout(r, ms))"), so every timer is a due time on a clock the script pause advances - the host sleep is the only place JS yields here - and a timer that would outlive the script is never kept implicitly: persistence is declared with tools.wake, not implied. */
var timers={ next:1, entries:[], spent:0, wake:null, stopped:false, notes:[], firing:false };
var timerSignal=function(){ var wake=timers.wake; timers.wake=null; if(wake){ wake(); } };
var timerNote=function(line){ if(timers.notes.indexOf(line)<0){ timers.notes.push(line); } };
var timerRemove=function(id){ timers.entries=timers.entries.filter(function(entry){ return entry.id!==id; }); };
var timerSchedule=function(fn, ms, args, repeat){
 var asked=Number(ms);
 var delay=isFinite(asked)?Math.max(0, Math.min(TIMER_CAP, Math.floor(asked))):0;
 var entry={ id:timers.next++, due:Date.now()+delay, ms:delay, fn:fn, args:args||[], repeat:!!repeat };
 timers.entries.push(entry);
 timerSignal();
 return entry.id;
};
var TIMER_CEILING_LINE='the '+String(Math.round(TIMER_CEILING/1000))+' s wait ceiling of one script: end it yourself with clearInterval(id) (or clearTimeout(id)), and if the work should outlive the script, schedule it with await tools.wake({in_seconds: <n>, reason: "<why>"}) - a wait inside a script ends with the script, a wake does not.';
var timerFire=function(entry){
 timerRemove(entry.id);
 if(entry.repeat){
  if(timers.spent+entry.ms>TIMER_CEILING){ timerNote('setInterval stopped at '+TIMER_CEILING_LINE); return; }
  timers.spent+=entry.ms;
  entry.due=entry.due+entry.ms;
  timers.entries.push(entry);
 }
 try{ var ran=entry.fn.apply(null, entry.args); if(ran&&typeof ran.then==='function'){ ran.catch(function(error){ timerNote('a timer callback failed: '+String((error&&error.message)||error)); }); } }catch(error){ timerNote('a timer callback failed: '+String((error&&error.message)||error)); }
};
var timerDue=function(){
 if(timers.firing){ return; }
 timers.firing=true;
 var guard=0;
 while(guard++<100000){
  if(!timers.entries.length){ break; }
  timers.entries.sort(function(a,b){ return a.due-b.due; });
  if(timers.entries[0].due>Date.now()){ break; }
  timerFire(timers.entries[0]);
 }
 timers.firing=false;
};
var timerDrain=async function(){
 while(!timers.stopped){
  timerDue();
  if(!timers.entries.length){ await new Promise(function(resolve){ timers.wake=resolve; }); continue; }
  timers.entries.sort(function(a,b){ return a.due-b.due; });
  var wait=Math.max(0, timers.entries[0].due-Date.now());
  if(wait>0){
   if(timers.spent+wait>TIMER_CEILING){ timerRemove(timers.entries[0].id); timerNote('a timer stopped at '+TIMER_CEILING_LINE); continue; }
   timers.spent+=wait;
   try{ await sleepVia(wait); }catch(error){ var went=timers.entries[0]; timerRemove(went.id); timerNote((went.repeat?'setInterval':(went.ms===0?'setTimeout':('a timer'))) + ' could not wait: '+String((error&&error.message)||error)+' - one pause is 0 to 5000 ms and a script pauses 30000 ms in total, so end a repeating timer with clearInterval(id), and if the work should outlive the script schedule it with await tools.wake({in_seconds: <n>, reason: "<why>"}) - a wait inside a script ends with the script, a wake does not.'); }
  }
 }
};
var sleepVia=(typeof G.sleep==='function')?G.sleep.bind(G):(typeof sleep==='function'?sleep:null);
var timerSleep=async function(ms){
 if(!sleepVia){ throw new TypeError('this sandbox has no sleep: a timer cannot pause here.'); }
 var slept=await sleepVia(ms);
 timerDue();
 return slept;
};
var setTimeoutFn=function(fn, ms){ if(typeof fn!=='function'){ throw new TypeError('setTimeout takes a function first: setTimeout(() => { ... }, ms) - use await sleep(ms) to pause without one.'); } return timerSchedule(fn, ms, Array.prototype.slice.call(arguments,2), false); };
var clearTimerFn=function(id){ timerRemove(Number(id)); };
var setIntervalFn=function(fn, ms){ if(typeof fn!=='function'){ throw new TypeError('setInterval takes a function first: setInterval(() => { ... }, ms) - clear it with clearInterval(id).'); } return timerSchedule(fn, ms, Array.prototype.slice.call(arguments,2), true); };
var setImmediateFn=function(fn){ return setTimeoutFn.apply(null, [fn, 0].concat(Array.prototype.slice.call(arguments,1))); };
return {
 enter:async function(index,body){
  var vars=makeVars(index);
  /* The script helpers are reachable as tools.<name> too (14/11: tools.searchTools(...) read as "not a tool"): one name, wherever the model reaches for it. */
  var helpers={ searchTools:makeGlobal('searchTools',G.searchTools), describeTool:makeGlobal('describeTool',G.describeTool), showCall:makeGlobal('showCall',G.showCall), describe:makeGlobal('describe',G.describe), results:results, parallel:parallel, vars:vars.proxy };
  /* factory-boring item 26 (measured 13-14/12): hints say wait(op) and a script wrote tools.wait(op), which answered "tools.wait is not a tool here". The globals that resume, stop, list and pause are the same functions under tools.*, resolved when called, so the measured spelling runs instead of failing. */
  /* read(op) is the one global whose name a tool already has (tools.read reads a FILE), so its tools.* spelling is read_op: the file tool keeps its name, the stream page keeps its own. */
  [['wait','wait'],['cancel','cancel'],['pending','pending'],['read_op','read']].forEach(function(pair){ var alias=pair[0], name=pair[1]; helpers[alias]=function(){ var own=globalThis[name]; if(typeof own!=='function'){ throw new TypeError(name+'() is not available in this script'); } return own.apply(null,arguments); }; });
  /* ONE FAILURE RULE (bash contract step 5): wait(op) on a command that exited non-zero rejects as the direct call does, and the caught error carries the same fields (commandFields), so the script's own wait is this wrapper, under both spellings. */
  var rawWait=helpers.wait; helpers.wait=function(){ return commandFields(rawWait.apply(null,arguments)); };
  helpers.sleep=timerSleep;
  /* Reference constructor only: no lookup, no secret in the JS heap, no authority. */
  function vaultRequest(action){
    return function(name){
      if(arguments.length!==1) throw new TypeError('vault operations accept a key name only');
      var ref=helpers.vault.key(name);
      return Object.freeze({ref:ref.ref,state:'operator_required',command:'/vault --'+action+' '+ref.name});
    };
  }
  helpers.vault=Object.freeze({add:vaultRequest('add'),update:vaultRequest('update'),remove:vaultRequest('remove'),key:function(name){
    if(typeof name!=='string'||!/^[a-zA-Z_][a-zA-Z0-9_-]{0,63}$/.test(name)) throw new TypeError('invalid vault key name');
    return Object.freeze({name:name,ref:'vault:'+name,value:'[...masked]'});
  }});
  /* Local conveniences, never catalogue tools or peer routes. One visible command, one ordinary bash operation. */
  if(LOCAL_PROGRAMS&&Object.prototype.hasOwnProperty.call(G.tools,'bash')){
   /* Resolve JS aliases before either loop parses discovery; keep listings unique. */
   function unqualify(s){
    return typeof s==='string'?s.replace(/(^|[:,])([ \t]*)tools\.(programResult|program|pipeline)(?=\s*(?:,|$))/g,'$1$2$3'):s;
   }
   function request(q){
    if(!q||typeof q!=='object'||arrayIsArray(q)){ return unqualify(q); }
    const out={...q};
    if('query' in q){ out.query=unqualify(q.query); }
    if('names' in q){ out.names=arrayIsArray(q.names)?q.names.map(unqualify):unqualify(q.names); }
    return out;
   }
   helpers.searchTools=makeGlobal('searchTools',function(...args){ return G.searchTools(...args.map(request)); });
   helpers.describeTool=makeGlobal('describeTool',function(...args){ return G.describeTool(...args.map(unqualify)); });
   function fields(q,names){
    if(!q||typeof q!=='object'||arrayIsArray(q)){ throw new TypeError('expected program options'); }
    for(const k of objectKeys(q)){ if(!names.includes(k)){ throw new TypeError('unsupported program field: '+k); } }
   }
   function word(s){
    if(typeof s!=='string'||s.includes('\0')){ throw new TypeError('program source and arguments must be strings without NUL'); }
    return "'"+s.replace(/'/g,"'\\''")+"'";
   }
   function stage(s){
    let argv,source;
    if(arrayIsArray(s)){
     if(s.length<2||objectKeys(s).some(k=>! /^(0|[1-9][0-9]*)$/.test(k)||Number(k)>=s.length)){ throw new TypeError('expected [runtime,source,...args]'); }
     if(s[0]==='bash'&&s[1]==='-c'){ throw new TypeError("Bash stages take source, not flags: use ['bash',source], not ['bash','-c',source]"); }
     source=word(s[1]); argv=s;
    }else{
     fields(s,['argv','files']); argv=s.argv;
     if(!arrayIsArray(argv)||argv.length<2||typeof argv[1]!=='string'||!/^([a-zA-Z0-9_.-]+\/)*[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/.test(argv[1])||argv[1].split('/').includes('..')){ throw new TypeError('expected a relative script name in argv[1]'); }
     if(s.files!==undefined){
      fields(s.files,[argv[1]]);
      if(objectKeys(s.files).length!==1||argv[1].includes('/')){ throw new TypeError('inline files must contain just the entry; use an existing script for imports'); }
      source=word(s.files[argv[1]]);
     }
    }
    const engine=argv[0];
    if(!['python3','node','bash'].includes(engine)){ throw new TypeError('program runtime must be python3, node or bash'); }
    const args=Array.from(argv.slice(2),word).join(' ');
    /* Source Bash inside a subshell, not a new bash -c that would lose the shell's path guard. */
    if(engine==='bash'){
     const script=source===undefined?word('./'+argv[1]):'/dev/fd/3 3<<<'+source;
     return '(set -- '+args+'; builtin source '+script+')';
    }
    if(source===undefined){ return engine+' '+word('./'+argv[1])+' '+args; }
    return engine==='node'?'node -e '+source+' -- '+args:'python3 -c '+source+' '+args;
   }
   const PROGRAM_PAGE=24*1024, PROGRAM_MAX=256*1024;
   /* Bash keeps the first 8 KiB even when clipped. Stop before a lossy replacement or a split code point. */
   function limitPreview(text,limit){
    let offset=0,end=0;
    const cap=Math.min(limit,4096);
    for(const ch of text){
     const size=utf8Bytes(ch);
     if(ch==='\ufffd'||offset+size>cap){ break; }
     offset+=size; end+=ch.length;
    }
    return {stdout:text.slice(0,end),next_offset:offset};
   }
   /* Start every page on a UTF-8 boundary. A split final character is read again from its first byte. */
   async function recordedStdout(op,total){
    const chunks=[];
    for(let offset=0;offset<total;){
     const limit=Math.min(PROGRAM_PAGE,total-offset);
     const p=await helpers.read_op(op,{offset,limit});
     if(!p||p.error||p.pending_output||p.op!==op||p.operation_id!==op||p.stream!=='stdout'||p.offset!==offset||p.next_offset!==offset+limit||p.available_bytes!==total){ throw Error('inconsistent stdout page'); }
     if(typeof p.text_lossy!=='boolean'||typeof p.content!=='string'){ throw Error('missing stdout bytes'); }
     let part=p.content;
     if(p.text_lossy){
      if(p.next_offset===total||!part.endsWith('\ufffd')){ throw Error('invalid UTF-8'); }
      part=part.slice(0,-1);
     }
     const size=utf8Bytes(part);
     if(p.text_lossy){
      if(size<limit-3||size>=limit){ throw Error('invalid UTF-8 boundary'); }
      /* A second replacement may be literal or invalid: verify the shorter prefix is lossless. */
      if(part.includes('\ufffd')){
       const clean=await helpers.read_op(op,{offset,limit:size});
       if(clean.op!==op||clean.operation_id!==op||clean.stream!=='stdout'||clean.text_lossy!==false||clean.offset!==offset||clean.next_offset!==offset+size||clean.available_bytes!==total||clean.content!==part){ throw Error('lossy stdout'); }
      }
     }else if(size!==limit){ throw Error('short stdout page'); }
     chunks.push(part); offset+=size;
    }
    return chunks.join('');
   }
   /* Save $? and PIPESTATUS together. The terminal frame belongs to stderr, never the JSON stream. */
   function programResult(r){
    if(r.state==='pending'){ return {state:'pending',op:r.op}; }
    const out={ok:false,op:r.op||r.operation_id,node:r.node,code:r.code,stderr:r.stderr};
    const fail=(error,hint)=>({...out,error,hint});
    const incomplete=()=>fail('incomplete','stdout incomplete or lossy; read the original op, not a replay.');
    const frame=/\nwa-pipe:(\d+):(\d+):([0-9 ]+)\n$/.exec(r.stderr||'');
    /* The clipped preview keeps the tail. Hide the wrapper there too, but never trust its codes after clipping. */
    if(frame){ out.stderr=r.stderr.slice(0,frame.index); }
    if(r.stderr_truncated||r.stderr_elided_bytes){ return fail('incomplete','stderr clipped; read the original op, not a replay.'); }
    if(!frame){ return fail(!r.output_complete?'incomplete':r.error||'missing_receipt','Inspect the recorded operation; no complete status frame. Do not replay.'); }
    const limit=Number(frame[1]); out.codes=frame[3].split(' ').map(Number);
    if(limit<1||limit>PROGRAM_MAX||out.codes.length>6||out.codes.length!==Number(frame[2])||out.codes.some(c=>!Number.isInteger(c)||c<0||c>255)){ return fail('invalid_receipt'); }
    const total=r.stdout_bytes, clipped=r.stdout_truncated||r.stdout_elided_bytes;
    if(!r.output_complete||typeof r.stdout!=='string'||!Number.isSafeInteger(total)||total<0||(!clipped&&utf8Bytes(r.stdout)!==total)){ return incomplete(); }
    if(r.code!==0||r.ok===false||r.success===false||out.codes.some(c=>c!==0)){
     const failed=out.codes.map((c,i)=>c?i+1:0).filter(Boolean);
     return fail('stage',(failed.length?'Failed stage(s) (1-based): '+failed.join(', '):'Bash failed')+'. Inspect codes and combined stderr; do not replay.');
    }
    if(total>limit){
     return {...fail('limit','stdout '+total+' bytes exceeds '+limit+'; continue with read(op,{offset:next_offset}). Do not replay.'),...limitPreview(r.stdout,limit),stdout_bytes:total,has_more:true};
    }
    function parse(text){
     try{ return {...out,ok:true,value:JSON.parse(text)}; }catch(e){ return fail('json','Expected one final JSON value on stdout. Inspect read(op); put logs on stderr.'); }
    }
    if(!clipped){ return parse(r.stdout); }
    if(total<=PROGRAM_PAGE||!out.op){ return incomplete(); }
    return track('tools.programResult',recordedStdout(out.op,total).then(parse,incomplete));
   }
   function pipeline(steps,options={}){
    fields(options,['input','maxBytes','wait_s','timeout_seconds']);
    const {input,maxBytes=PROGRAM_PAGE,wait_s,timeout_seconds}=options;
    if(!arrayIsArray(steps)||steps.length<1||steps.length>6){ throw new TypeError('expected 1 to 6 program stages'); }
    if(!Number.isInteger(maxBytes)||maxBytes<1||maxBytes>PROGRAM_MAX){ throw new TypeError('maxBytes must be 1 to '+PROGRAM_MAX); }
    const line=Array.from(steps,stage).join(' | ');
    const command='test -n "${BASH_VERSION:-}" || exit 125\nset +e\nset -o pipefail || exit 125\n'+line+'\nwa_pipe=("$?" "${PIPESTATUS[@]}")\nprintf "\\nwa-pipe:'+maxBytes+':'+steps.length+':%s\\n" "${wa_pipe[*]:1}" >&2\nexit "${wa_pipe[0]}"';
    const args={command,nothrow:true};
    if(input!==undefined){ args.stdin=typeof input==='string'?input:JSON.stringify(input,(_,v)=>{
     if(['undefined','function','symbol'].includes(typeof v)||typeof v==='number'&&!Number.isFinite(v)){ throw new TypeError('expected JSON input'); }
     return v;
    }); }
    if(wait_s!==undefined){ args.wait_s=wait_s; }
    if(timeout_seconds!==undefined){ args.timeout_seconds=timeout_seconds; }
    return track('tools.pipeline',boundTools.bash(args).then(programResult));
   }
   helpers.program=function(s,opts){
    if(arrayIsArray(s)){ return pipeline([s],opts); }
    if(opts!==undefined){ throw new TypeError('put options in the program object'); }
    fields(s,['argv','files','input','maxBytes','wait_s','timeout_seconds']);
    const {argv,files,...options}=s;
    return pipeline([{argv,files}],options);
   };
   helpers.pipeline=pipeline;
   helpers.programResult=programResult;
  }
  helpers.at=makeAt(G.tools);
  var boundTools=wrapTools(G.tools,helpers), boundConsole=makeConsole(G.console);
  vars.bind({ tools:boundTools, console:boundConsole, results:results, parallel:parallel, searchTools:helpers.searchTools });
  var drain=timerDrain();
  var value=await body(boundTools,boundConsole,helpers.searchTools,helpers.describeTool,helpers.showCall,makeGlobal('capabilities',G.capabilities),helpers.describe,results,parallel,text,store,load,image,G.exit,G.ALL_TOOLS,vars.proxy,btoa,atob,setTimeoutFn,clearTimerFn,setIntervalFn,clearTimerFn,setImmediateFn,timerSleep,helpers.wait);
  var out=await settleAll(value);
  timers.stopped=true;
  timerSignal();
  if(timers.entries.length){
   timerNote('timers still queued when the script ended were dropped: a wait inside a script ends with the script - schedule the work with await tools.wake({in_seconds: <n>, reason: "<why>"}) if it should outlive it.');
   timers.entries=[];
  }
  for(var noteIndex=0;noteIndex<timers.notes.length;noteIndex++){ boundConsole.warn(timers.notes[noteIndex]); }
  vars.flush();
  return out;
 }
};
})(globalThis)
]==]

-- The join above needs one line per statement: a `//` comment would swallow the rest of the joined
-- line, a backtick could open a template literal that spans lines, and a `/* */` comment that is not
-- closed on its own line would swallow code. Refused at load, not discovered as a guest SyntaxError.
local function join(source)
  local lines = {}
  for line in (source .. "\n"):gmatch("([^\n]*)\n") do
    if line:find("//", 1, true) then error("codemode_harness: a line comment cannot survive the join: " .. line) end
    if line:find("`", 1, true) then error("codemode_harness: a template literal cannot survive the join: " .. line) end
    local _, opens = line:gsub("/%*", "")
    local _, closes = line:gsub("%*/", "")
    if opens ~= closes then error("codemode_harness: a block comment must open and close on one line: " .. line) end
    if line:find("%S") then lines[#lines + 1] = line end
  end
  return table.concat(lines, " ")
end

local ONE = join(SOURCE)

-- The user's own code keeps its shape: it is the body of ONE function, whose parameters are the
-- wrapped values, so no global has to be reassigned (the prelude's globals are non-writable) and a
-- script that declares its own `const` still sees the wrapped `tools`/`text`/`store`.
-- The script runs in its own block, so `const text = ...` (or store, load, image, exit, results, parallel)
-- shadows the helper instead of being "invalid redefinition of parameter name" (14/11). The brace stays on
-- line 1, so script line N is still compiled line N+1.
-- The session's variables arrive as `{name: bytes}` on line 1 (names are identifiers and sizes integers,
-- so the text holds no newline and the script's line numbers do not move).
local OPEN = ONE .. ";return await __h.enter("
local BODY = ",async function(tools, console, searchTools, describeTool, showCall, capabilities, describe, results, parallel, text, store, load, image, exit, ALL_TOOLS, vars, btoa, atob, setTimeout, clearTimeout, setInterval, clearInterval, setImmediate, sleep, wait){{"
M.prologue = OPEN .. "{}" .. BODY
M.epilogue = "\n}});"

local function index_json(vars)
  local parts = {}
  for _, entry in ipairs(type(vars) == "table" and vars or {}) do
    if type(entry) == "table" and type(entry.name) == "string" and entry.name:match("^[%a_$][%w_$]*$") and tonumber(entry.bytes) then
      parts[#parts + 1] = '"' .. entry.name .. '":' .. string.format("%d", math.floor(tonumber(entry.bytes)))
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

-- The script the node sends: the harness on line 1, the model's code from line 2. `vars` is the
-- session's variable index, `{ {name=, bytes=} ... }` (lua/core/codemode.lua `session_vars`).
-- The pause budget the timers obey, handed in by the caller (lua/core/codemode.lua reads it from
-- lua/core/codemode_pending.lua, which owns it): one number for sleep, timers and wait, so a change
-- there reaches all three with no edit here.
local retired_lib = dofile("lua/core/retired.lua")
local json_lib = dofile("lua/vendor/json.lua")
-- The retired tool names' sentences, said by `tools.<name>` in a script as they are by the dispatcher (one copy:
-- lua/core/retired.lua).
local RETIRED = "var RETIRED_TOOLS=" .. json_lib.encode(retired_lib.TOOLS) .. ";var RETIRED_PEER="
  .. json_lib.encode(retired_lib.PEER_TEMPLATE) .. ";"
function M.decorate(code, vars, pause_ms, budget_ms, compose)
  if type(code) ~= "string" then return code end
  local limits = string.format("var TIMER_PAUSE_MS=%d;var TIMER_BUDGET_MS=%d;",
    math.max(1, math.floor(tonumber(pause_ms) or 5000)), math.max(0, math.floor(tonumber(budget_ms) or 300000))) .. RETIRED
  return limits .. 'var LOCAL_PROGRAMS=' .. tostring(compose == true) .. ';' .. OPEN .. index_json(vars) .. BODY .. "\n" .. code .. M.epilogue
end

return M
