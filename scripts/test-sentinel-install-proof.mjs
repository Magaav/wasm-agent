import assert from 'node:assert/strict';import fs from 'node:fs';import os from 'node:os';import path from 'node:path';import crypto from 'node:crypto';
import {installVerdict,artifactIdentity,UI_ASSET_NAME} from './sentinel-install-proof.mjs';
const now=Date.now(),at=new Date(now-1000).toISOString(),sha='a'.repeat(40),hash='b'.repeat(64);
const intent={id:'private',owner:'owner',session:'parent',expected_sha:sha,queued_at:Math.floor((now-10000)/1000)};
const result={ok:true,request_id:'private',expected_sha:sha,at};
const installed={resolved_commit:sha,source_provenance:'clean-built-by-deploy',record_role:'final',dirty:'0',at,tree:sha,node_sha256:hash,sentinel_sha256:hash,scripts_sha256:hash,ui_sha256:hash,listener_pid:1,watcher_pid:2};
const proof={...installed,suite:'verify-install',request_id:'private',expected_sha:sha,owner:'owner',parent:'parent',ok:true,exit:0,checks:50,failed:0,skipped:0};
assert.equal(installVerdict(intent,result,installed,proof,now).ok,true,'predicate only, not actual install evidence');
for(const changed of [{...proof,at:undefined},{...proof,at:new Date(now+10000).toISOString()},{...proof,failed:1},{...proof,owner:'victim'},{...proof,node_sha256:'c'.repeat(64)},{...proof,request_id:'other'},{...proof,tree:'c'.repeat(40)}])assert.equal(installVerdict(intent,result,installed,changed,now).ok,false);
for(const changed of [{...installed,dirty:'1'},{...installed,resolved_commit:sha.slice(0,7)},{...installed,record_role:'interim'},{...installed,source_provenance:'unverified-binary'}])assert.equal(installVerdict(intent,result,changed,proof,now).ok,false);
assert.equal(installVerdict(intent,result,installed,proof,now+10000).ok,false);
// WHICH BYTES THE INSTALL MEANT (07/12): a root that built answers with its own bytes; a root that built nothing (a
// proven pin, the Lua fast path, a downloaded release) is compared with the installer's record, never with a path
// that cannot exist there. The first case below is the one that failed on 2e9e37e08.
{
 const base=fs.mkdtempSync(path.join(os.tmpdir(),'wa-artifact-identity-')),root=path.join(base,'root'),install=path.join(base,'install');
 const suffix=process.platform==='win32'?'.exe':'',sum=text=>crypto.createHash('sha256').update(text).digest('hex');
 const put=(file,text)=>{fs.mkdirSync(path.dirname(file),{recursive:true});fs.writeFileSync(file,text);};
 const recordOf=fields=>put(path.join(install,'installed.txt'),Object.entries(fields).map(([k,v])=>`${k}=${v}`).join('\n')+'\n');
 try {
  put(path.join(install,'wa'+suffix),'node bytes');put(path.join(install,'wa-sentinel'+suffix),'sentinel bytes');fs.mkdirSync(root);
  recordOf({commit:'abc',sha256:sum('node bytes'),sentinel_sha256:sum('sentinel bytes')});
  assert.doesNotThrow(()=>artifactIdentity(root,install),'a root with no build is proven against the install record');
  recordOf({commit:'abc',sha256:sum('other bytes'),sentinel_sha256:sum('sentinel bytes')});
  assert.throws(()=>artifactIdentity(root,install),/recorded_artifact_mismatch:sha256/);
  recordOf({commit:'abc',sha256:sum('node bytes'),sentinel_sha256:sum('other bytes')});
  assert.throws(()=>artifactIdentity(root,install),/recorded_artifact_mismatch:sentinel_sha256/);
  recordOf({commit:'abc',sentinel_sha256:sum('sentinel bytes')});
  assert.throws(()=>artifactIdentity(root,install),/artifact_source_unrecorded:sha256/,'a record with no hash is refused, never believed');
  // A root that built keeps the old rule, whatever the record says.
  recordOf({commit:'abc',sha256:sum('node bytes'),sentinel_sha256:sum('sentinel bytes')});
  put(path.join(root,'rust/target/release/wa'+suffix),'a different build');put(path.join(root,'rust/wa-sentinel/target/release/wa-sentinel'+suffix),'sentinel bytes');
  assert.throws(()=>artifactIdentity(root,install),/built_artifact_mismatch/);
  put(path.join(root,'rust/target/release/wa'+suffix),'node bytes');
  recordOf({commit:'abc'});
  assert.doesNotThrow(()=>artifactIdentity(root,install),'a built root needs no recorded hash');
 } finally {fs.rmSync(base,{recursive:true,force:true});}
}
// The installer's own words (07/12): dirty=false is a clean record, and fonts/<file> is a declared UI asset.
assert.equal(installVerdict(intent,result,{...installed,dirty:'false'},proof,now).ok,true,'the record writes dirty=false');
for(const dirty of ['true','1',true,'unknown',undefined])assert.equal(installVerdict(intent,result,{...installed,dirty},proof,now).ok,false,'dirty='+dirty);
for(const name of ['index.html','fonts.css','icon-192.png','fonts/waIcons-Regular.ttf','fonts/LICENSE-SymbolsNerdFont-MIT.txt'])assert(UI_ASSET_NAME.test(name),name);
for(const name of ['../index.html','fonts/../x','/etc/passwd','fonts//x','a/b/c','.hidden','fonts/.hidden','x y','fonts/'])assert(!UI_ASSET_NAME.test(name),name);
console.log('install predicate ok (39 checks, 0 skipped; NOT an installed-success proof)');
